//
//  FaceUnlockCoordinator.swift
//  glance
//
//  Connects face recognition to the actual unlock path. Off by default; user opts in after validating accuracy in Face Lab.
//
//  Known limitation: LivenessAnalyzer defeats a photo but not a replayed video (real non-rigid motion looks live) — a successful spoof types the real macOS password.
//

import Foundation
import CoreGraphics
import Observation

@Observable
@MainActor
final class FaceUnlockCoordinator {
    private let pocController: POCController
    /// Places gate — when it says no, Face Unlock behaves as if switched off: no notch, no camera, nothing typed.
    let placesMonitor: PlacesMonitor
    let lockMonitor = LockMonitor()
    let camera = CameraManager()
    let pipeline = FaceRecognitionPipeline()

    /// Persisted via GlanceSettings. Setting to false cancels any in-flight scan and disarms the overlay immediately.
    var isEnabled: Bool {
        didSet {
            GlanceSettings.shared.isFaceUnlockEnabled = isEnabled
            if !isEnabled { disarmOverlay() }
        }
    }

    /// Kept independent from Face Lab's own `threshold` so tuning the debug tool never silently changes the real unlock gate.
    var matchThreshold: Float {
        didSet { GlanceSettings.shared.matchThreshold = matchThreshold }
    }
    /// Shares its setting with NotchOverlayController's scanning timeout, so the background loop stops in step with the UI collapsing.
    private var scanWindowDuration: TimeInterval {
        TimeInterval(GlanceSettings.shared.faceDetectionSeconds)
    }
    /// A wake often catches the owner while they are still looking away from
    /// the camera. Require a sustained non-match rather than a few early
    /// frames before giving the failure animation.
    private let wrongFaceGraceDuration: Duration = .seconds(2)

    private(set) var statusMessage = "Idle"
    private(set) var lastOutcome: String?

    private var hasArmedForCurrentLock = false
    /// The current arm is the Places "paused here" notice, not a face-unlock arm — so the gate opening must replace it.
    private var isShowingPlacesNotice = false
    /// One-shot per lock session — an auto-retry that could itself auto-retry would loop the camera for the whole lock session.
    private var hasAutoRetriedForCurrentLock = false
    private var scanTask: Task<Void, Never>?
    /// Bumped by every `startScanCycle()`; a cycle bails once superseded (see `runScanCycle(generation:)`).
    private var scanGeneration = 0
    /// When the last scan cycle was armed — collapses a single wake into a single arm (see `.wake` branch of `evaluateTrigger`).
    private var lastArmedAt: ContinuousClock.Instant?
    /// One lid-open fires several wake signals within a few hundred ms of each other; anything in this window counts as the same wake.
    private let rearmDebounce: Duration = .seconds(2)
    /// Held separately from `scanTask` since it's scheduled from inside the scan task it follows — reusing `scanTask` would self-cancel it.
    private var autoRetryTask: Task<Void, Never>?
    /// Gap between headless auto-retries, just to keep the camera from restarting in a tight loop.
    private let headlessRetryDelay: Duration = .seconds(1)

    /// When off, no notch/pill presence at all — every overlay call in this file is conditioned on this rather than just skipping the video.
    private var showsUI: Bool { GlanceSettings.shared.showUnlockAnimation }

    /// Reads the space key on the lock screen for the "On space" trigger; only runs while locked + opted in.
    private let spaceKeyMonitor = SpaceKeyMonitor()
    /// The fallback treats any keyDown as space, so turn off space monitor when unlocked.
    private var suppressSpaceMonitorUntilUnlocked = false
    /// Suppresses immediate `.onLock` auto-scan right after WalkAwayMonitor locks the Mac.
    private var suppressLockTriggerUntil: ContinuousClock.Instant?

    /// Prevents `On lock` from immediately burning a scan cycle right after WalkAwayMonitor locks the Mac.
    func suppressLockTrigger(for duration: Duration) {
        suppressLockTriggerUntil = ContinuousClock.now + duration
    }

    /// Re-syncs live coordinator toggles after `SecurityPolicyVault` restores tamper-protected settings.
    func syncFromSettings() {
        let desiredEnabled = GlanceSettings.shared.isFaceUnlockEnabled
        if isEnabled != desiredEnabled {
            isEnabled = desiredEnabled
        }
        let desiredThreshold = GlanceSettings.shared.matchThreshold
        if matchThreshold != desiredThreshold {
            matchThreshold = desiredThreshold
        }
    }

    init(pocController: POCController, placesMonitor: PlacesMonitor) {
        self.pocController = pocController
        self.placesMonitor = placesMonitor
        self.isEnabled = GlanceSettings.shared.isFaceUnlockEnabled
        self.matchThreshold = GlanceSettings.shared.matchThreshold
        spaceKeyMonitor.onSpaceKeyDown = { [weak self] in self?.handleSpaceKeyPress() }
        observeLockAndWakeEvents()
        observePlacesGate()
    }

    /// Opening the gate while locked arms right away — that's how Glance appears once the Mac joins a trusted network after
    /// waking somewhere new. Closing it tears down anything already showing, then re-evaluates so the Places notice (if
    /// turned on) takes its place. Either way the one-shot arm guard is cleared, since what was armed no longer applies.
    private func observePlacesGate() {
        withObservationTracking {
            _ = placesMonitor.allowsUnlock
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observePlacesGate()
                if !self.placesMonitor.allowsUnlock || self.isShowingPlacesNotice {
                    self.disarmOverlay()
                }
                self.hasArmedForCurrentLock = false
                self.evaluateTrigger()
            }
        }
    }

    /// Re-subscribes on every change — `withObservationTracking` only fires once per registration.
    private func observeLockAndWakeEvents() {
        withObservationTracking {
            _ = lockMonitor.isScreenLocked
            _ = lockMonitor.wakeEventCount
            _ = lockMonitor.isSleeping
            // Also tracked so screensaver-stop and display-only wakes still wake this up.
            _ = lockMonitor.eventCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeLockAndWakeEvents()
                // Fast-poll CGSession: 0ms delay when already locked, polling every 25ms up to 300ms only if wake lags.
                if !LockMonitor.isScreenActuallyLocked(),
                   self.lockMonitor.lastEvent == .wake || self.lockMonitor.lastEvent == .screenLocked {
                    for _ in 0..<12 {
                        try? await Task.sleep(for: .milliseconds(25))
                        if LockMonitor.isScreenActuallyLocked() { break }
                    }
                }
                self.evaluateTrigger()
            }
        }
    }

    private func evaluateTrigger() {
        guard LockMonitor.isScreenActuallyLocked() else {
            hasArmedForCurrentLock = false
            hasAutoRetriedForCurrentLock = false
            suppressSpaceMonitorUntilUnlocked = false
            SecurityStateController.shared.resetLockout()
            disarmOverlay()
            return
        }
        guard !lockMonitor.isSleeping else { return }

        // `.wake` (sleep, display sleep, or screensaver stopping) is an explicit "let me back in," so clear the one-shot guard.
        // `isWithinRecentArmBurst` keeps the several wake signals from one lid-open from each re-arming and fighting over the camera.
        if lockMonitor.lastEvent == .wake, !isWithinRecentArmBurst {
            hasArmedForCurrentLock = false
        }

        // Runs before the hasArmedForCurrentLock guard — the space monitor's lifetime is tied to "locked + opted in," not to whether a scan already ran.
        updateSpaceMonitor()

        guard isEnabled, !hasArmedForCurrentLock else { return }
        guard let signal = requiredTrigger(for: lockMonitor.lastEvent) else { return }
        // A pinned display that isn't connected bails entirely rather than showing up elsewhere; "Main display" (nil) always resolves.
        guard NotchGeometry.preferredScreen() != nil else { return }

        guard SecureCredentialManager.isSessionUnlocked else {
            statusMessage = "Face unlock is on, but the session is locked — authenticate once from Password settings first."
            return
        }
        guard SecureCredentialManager.hasStoredPassword() else {
            statusMessage = "Face unlock is on, but no password is stored yet."
            return
        }
        guard !SecurityStateController.shared.isFaceUnlockLockedOut else {
            statusMessage = "Face unlock paused after failed attempts — unlock with Touch ID or password."
            return
        }

        // Places has Glance paused here: no camera, no scan — at most the notice. A trusted result arriving later in this
        // lock still arms for real (see `observePlacesGate`).
        guard placesMonitor.allowsUnlock else {
            statusMessage = "Paused — not at a trusted place."
            guard GlanceSettings.shared.placesShowsLockScreenNotice else { return }
            hasArmedForCurrentLock = true
            isShowingPlacesNotice = true
            lastArmedAt = .now
            Task { [weak self] in
                // Same brief buffer past the login window's entrance as a face-unlock arm.
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.isShowingPlacesNotice, LockMonitor.isScreenActuallyLocked() else { return }
                NotchOverlayController.shared.armPlacesNotice()
            }
            return
        }

        // A deselected trigger means "don't auto-scan for this signal," not "do nothing" — the user can still opt in by hand.
        let isSuppressedLock = signal == .onLock && (suppressLockTriggerUntil.map { ContinuousClock.now < $0 } ?? false)
        let shouldAutoScan = !isSuppressedLock && GlanceSettings.shared.unlockTriggers.contains(signal)

        // Headless has nothing to arm/hover, so if this signal isn't selected there's nothing to do — and hasArmedForCurrentLock
        // must stay false, or a later selected signal could never fire (nothing else calls arm() to reset it).
        guard showsUI || shouldAutoScan else { return }

        hasArmedForCurrentLock = true
        lastArmedAt = .now
        // Start waking the camera sensor immediately so hardware warm-up overlaps the login window entrance.
        if shouldAutoScan {
            camera.prewarm()
        }
        Task { [weak self] in
            // Short buffer past the login window's entrance; camera is already warming up in parallel.
            try? await Task.sleep(for: .milliseconds(shouldAutoScan ? 100 : 250))
            await self?.arm(autoScan: shouldAutoScan)
        }
    }

    /// Whether the last arm was recent enough to be part of the same wake burst rather than a new one.
    private var isWithinRecentArmBurst: Bool {
        guard let lastArmedAt else { return false }
        return ContinuousClock.now - lastArmedAt < rearmDebounce
    }

    /// nil for signals that shouldn't arm anything — including a nil `lastEvent`, or the first observation would fire regardless of user selection.
    private func requiredTrigger(for event: LockEventKind?) -> UnlockTrigger? {
        switch event {
        case .wake: return .onWake
        case .screenLocked: return .onLock
        case .screenUnlocked, .willSleep, nil: return nil
        }
    }

    private func disarmOverlay() {
        isShowingPlacesNotice = false
        scanTask?.cancel()
        scanTask = nil
        // Bumping makes any cycle still suspended at `await camera.start()` inert, rather than resuming and re-showing the overlay.
        scanGeneration &+= 1
        autoRetryTask?.cancel()
        autoRetryTask = nil
        camera.stop()
        EdgeLightController.shared.hide()
        NotchOverlayController.shared.disarm()
        // Covers isEnabled being switched off directly, keeping "disarmed" and "not listening for space" in lockstep.
        spaceKeyMonitor.stop()
    }

    /// Idempotent and safe to call on every lock/wake event. Deliberately does not prompt for Input Monitoring — a missing grant just means "don't listen."
    private func updateSpaceMonitor() {
        let shouldListen = isEnabled
            && GlanceSettings.shared.unlockTriggers.contains(.onSpace)
            && placesMonitor.allowsUnlock
            && LockMonitor.isScreenActuallyLocked()
            && SpaceKeyMonitor.hasInputMonitoringAccess()
            && !suppressSpaceMonitorUntilUnlocked
        if shouldListen {
            spaceKeyMonitor.start()
        } else {
            spaceKeyMonitor.stop()
        }
    }

    /// Runs the same gate chain as `evaluateTrigger`, then starts a scan. Independent of `LockMonitor` events, so doesn't touch `hasArmedForCurrentLock`.
    private func handleSpaceKeyPress() {
        guard isEnabled,
              GlanceSettings.shared.unlockTriggers.contains(.onSpace),
              placesMonitor.allowsUnlock,
              LockMonitor.isScreenActuallyLocked(),
              NotchGeometry.preferredScreen() != nil,
              SecureCredentialManager.isSessionUnlocked,
              SecureCredentialManager.hasStoredPassword(),
              !SecurityStateController.shared.isFaceUnlockLockedOut
        else { return }

        // Already looking or resolving — swallows auto-repeat/double-presses, lets "On wake"/"On lock"
        // override "On space" with no special-casing, and ignores the fallback firing on password
        // keystrokes once success/collapse has started.
        switch NotchOverlayController.shared.phase {
        case .scanning, .success, .collapsing, .onboarding, .placesNotice:
            return
        case .closed, .failure:
            break
        }

        guard showsUI else {
            // Headless: no overlay, just scan.
            startScanCycle()
            return
        }
        if NotchOverlayController.shared.isArmed {
            // Closed pill/notch already up — expand and scan, like a hover retry.
            startScanCycle()
        } else {
            Task { [weak self] in await self?.arm(autoScan: true) }
        }
    }

    /// Either way the overlay still arms — a deselected trigger only skips the automatic scan, leaving hover-to-start available.
    private func arm(autoScan: Bool) async {
        guard LockMonitor.isScreenActuallyLocked() else { return }
        guard showsUI else {
            // Headless: evaluateTrigger() already guaranteed autoScan is true here, so this is just "start scanning."
            startScanCycle()
            return
        }
        NotchOverlayController.shared.arm { [weak self] in
            self?.startScanCycle()
        }
        if autoScan {
            startScanCycle()
        }
    }

    /// Called on arm, and again whenever the overlay hover-activates.
    private func startScanCycle() {
        guard placesMonitor.allowsUnlock else { return }
        guard !SecurityStateController.shared.isFaceUnlockLockedOut else {
            statusMessage = "Face unlock paused after failed attempts — unlock with Touch ID or password."
            disarmOverlay()
            return
        }
        if showsUI {
            switch NotchOverlayController.shared.phase {
            case .success, .collapsing:
                return
            default:
                break
            }
        }
        scanTask?.cancel()
        scanGeneration &+= 1
        let generation = scanGeneration
        scanTask = Task { [weak self] in
            await self?.runScanCycle(generation: generation)
        }
    }

    /// `generation` is what makes overlapping cycles safe: `Task.cancel()` is cooperative, so a superseded cycle still runs to the
    /// end of this function, and its global side effects (`camera.stop()` etc.) could otherwise land on the newer cycle instead
    /// of itself. This was a real bug — a superseded `camera.stop()` queued behind the newer cycle's `startRunning()` made the
    /// camera visibly switch on then die mid-warm-up, leaving the surviving cycle polling a dead session and never unlocking.
    private func runScanCycle(generation: Int) async {
        guard LockMonitor.isScreenActuallyLocked() else { return }

        await camera.start()
        guard generation == scanGeneration else { return }

        if let error = camera.errorMessage {
            statusMessage = error
            camera.stop()
            EdgeLightController.shared.hide()
            return
        }

        let showsUI = self.showsUI
        if showsUI {
            NotchOverlayController.shared.beginScanning()
        }
        statusMessage = "Looking for your face…"

        let outcome = await observeScanWindow(
            generation: generation,
            deadline: Date().addingTimeInterval(scanWindowDuration),
            requireOverlayScanning: showsUI
        )

        // A newer cycle now owns the camera and overlay — leave both alone, and leave the auto-retry one-shot unspent.
        guard generation == scanGeneration else { return }

        camera.stop()
        EdgeLightController.shared.hide()

        switch outcome {
        case .matched:
            SecurityStateController.shared.resetLockout()
            // The unlock already happened inside observeScanWindow — this only decides whether anything is shown about it.
            if showsUI {
                NotchOverlayController.shared.finish(success: true)
            }
        case .consistentlyWrongFace:
            SecurityStateController.shared.recordFailure(isSpoof: false)
            let lockedOut = SecurityStateController.shared.isFaceUnlockLockedOut
            statusMessage = lockedOut
                ? "Face unlock paused after failed attempts — use Touch ID or password."
                : "Face not recognized."
            if showsUI {
                NotchOverlayController.shared.finish(success: false)
                if lockedOut {
                    let delay = NotchOverlayController.shared.failureHoldDuration
                    Task { [weak self] in
                        try? await Task.sleep(for: delay)
                        guard let self, SecurityStateController.shared.isFaceUnlockLockedOut else { return }
                        self.disarmOverlay()
                    }
                } else {
                    statusMessage = "Face not recognized — hover the notch to try again."
                    scheduleAutoRetryIfEnabled(after: NotchOverlayController.shared.failureHoldDuration)
                }
            } else if !lockedOut {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
        case .spoofSuspected:
            SecurityStateController.shared.recordFailure(isSpoof: true)
            let lockedOut = SecurityStateController.shared.isFaceUnlockLockedOut
            statusMessage = lockedOut
                ? "Face unlock paused after spoof attempts — use Touch ID or password."
                : "Couldn't confirm a live face."
            if showsUI {
                NotchOverlayController.shared.finish(success: false)
                if lockedOut {
                    let delay = NotchOverlayController.shared.failureHoldDuration
                    Task { [weak self] in
                        try? await Task.sleep(for: delay)
                        guard let self, SecurityStateController.shared.isFaceUnlockLockedOut else { return }
                        self.disarmOverlay()
                    }
                } else {
                    statusMessage = "Couldn't confirm a live face — hover the notch to try again."
                    scheduleAutoRetryIfEnabled(after: NotchOverlayController.shared.failureHoldDuration)
                }
            } else if !lockedOut {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
        case .noResolution:
            statusMessage = "No face detected."
            if showsUI {
                // No explicit collapse call: NotchOverlayController's own scanning timeout fires on the same mark and collapses itself.
                statusMessage = "No face detected — hover the notch to try again."
                scheduleAutoRetryIfEnabled(after: NotchOverlayController.shared.collapseAnimationDuration)
            } else {
                scheduleAutoRetryIfEnabled(after: headlessRetryDelay)
            }
        }
    }

    /// `delay` waits out whatever the overlay is still showing so the retry doesn't start underneath the previous outcome.
    private func scheduleAutoRetryIfEnabled(after delay: Duration) {
        guard GlanceSettings.shared.autoRetryOnce, !hasAutoRetriedForCurrentLock else { return }
        hasAutoRetriedForCurrentLock = true
        autoRetryTask?.cancel()
        autoRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            // Re-check rather than trust the delay: the user may have unlocked by password or retried manually while this waited.
            guard LockMonitor.isScreenActuallyLocked(), self.isEnabled else { return }
            if self.showsUI {
                guard NotchOverlayController.shared.phase == .closed else { return }
            }
            self.startScanCycle()
        }
    }

    private enum ScanOutcome {
        case matched
        case consistentlyWrongFace
        /// A deny cue (glare, device rectangle) fired — actively rejected as a spoof regardless of match. Same failure path as `.consistentlyWrongFace`.
        case spoofSuspected
        case noResolution
    }

    /// Recognition and liveness run concurrently and each latches when it succeeds, so unlock fires the moment the second lands;
    /// liveness never fails the scan by staying undecided, it just keeps scanning until `deadline`.
    /// `requireOverlayScanning` bails early once the overlay's own timeout collapses the UI — only applied when there is an
    /// overlay, since headlessly `phase` never becomes `.scanning` at all.
    private func observeScanWindow(generation: Int, deadline: Date, requireOverlayScanning: Bool) async -> ScanOutcome {
        let livenessEnabled = GlanceSettings.shared.livenessChecksEnabled
        let requireOpenEyes = GlanceSettings.shared.requireOpenEyes
        let requireAttention = GlanceSettings.shared.requireAttention
        let liveness = LivenessAnalyzer()
        liveness.modeProvider = { GlanceSettings.shared.livenessMode }
        /// Set by the first consecutive non-match. A gap in face detection or
        /// a valid match clears it, so only a sustained wrong face resolves the scan.
        var wrongFaceStartedAt: ContinuousClock.Instant?

        /// Cleared the moment a detected face fails to match, so a latched match can't be handed to whoever steps in next.
        var readyMatch: ScoredIdentity?
        var readyMatchEmbedding: [Float]?
        var readyMatchAlignment: AlignmentTier?
        var readyMatchImage: CGImage?
        /// Tracks the latest unrecognized face frame/embedding so failed scans can log snapshots & repeat-intruder profiles.
        var lastUnknownImage: CGImage?
        var lastUnknownEmbedding: [Float]?
        var lastUnknownSimilarity: Float = 0
        /// Turning liveness off in Settings makes this half permanently ready.
        var livenessConfirmed = !livenessEnabled
        /// Requires 2 consecutive open-eye frames right up to the unlocking frame so closed eyes / sleeping can never unlock.
        var consecutiveOpenEyeFrames = 0
        let requiredOpenEyeFrames = 2
        /// Requires 2 consecutive attentive frames right up to the unlocking frame so looking away can never unlock.
        var consecutiveAttentionFrames = 0
        let requiredAttentionFrames = 2
        /// Last frame's selected face, passed back so `selectDominantFace` stays on the same person instead of flip-flopping.
        var lastFaceBoundingBox: CGRect?
        /// Cheap way to detect "no new camera frame yet" vs. "fresh frame" — without it a repeat frame would corrupt the liveness motion signal.
        var lastProcessedFrameID: UInt64?
        /// Inherits an already-lit light from a superseded cycle rather than re-measuring a room the light itself brightened.
        var edgeLight = EdgeLightDecider(alreadyOn: EdgeLightController.shared.isShown)
        /// Precompute identity templates once per scan cycle instead of averaging every sample on every frame.
        let preparedIdentities = FaceRecognitionPipeline.prepare(FaceEnrollmentStore.shared.activeIdentities)
        /// Tracks camera auto-exposure settle window so pitch-dark initial frames don't trigger wrong-face or glare faults.
        let scanStartedAt = ContinuousClock.now
        let exposureWarmupWindow: Duration = .milliseconds(350)
        let darkWarmupLumaThreshold: Double = 0.045

        while Date() < deadline, !Task.isCancelled,
              !requireOverlayScanning || NotchOverlayController.shared.phase == .scanning {
            guard LockMonitor.isScreenActuallyLocked() else { return .noResolution }

            guard let frame = await camera.nextFrame(after: lastProcessedFrameID, timeout: .milliseconds(80)),
                  frame.id != lastProcessedFrameID else {
                continue
            }
            lastProcessedFrameID = frame.id
            camera.beginScanFrameProcessing()
            defer { camera.endScanFrameProcessing() }

            let inExposureWarmup = ContinuousClock.now - scanStartedAt < exposureWarmupWindow
            let wantsEdgeLightSample = GlanceSettings.shared.edgeLightEnabled && edgeLight.wantsSample
            var measuredLuma: Double?
            // Measured before recognition, which fails outright in the dark — also guards against dark initial sensor frames.
            if wantsEdgeLightSample || inExposureWarmup {
                let image = frame.image
                let luma = await Task.detached(priority: .high) { EdgeLightController.measureLuma(of: image) }.value
                guard generation == scanGeneration else { return .noResolution }
                measuredLuma = luma.overall
                if wantsEdgeLightSample,
                   edgeLight.record(
                       overallLuma: luma.overall,
                       backgroundLuma: luma.background,
                       threshold: GlanceSettings.shared.edgeLightSensitivity.lumaThreshold
                   ) {
                    EdgeLightController.shared.show()
                }
            }
            let isDarkWarmupFrame = inExposureWarmup && (measuredLuma ?? 1.0) < darkWarmupLumaThreshold

            let pipeline = self.pipeline
            let previousBoundingBox = lastFaceBoundingBox
            let runLivenessOnFrame = livenessEnabled && !isDarkWarmupFrame
            let gateEyes = requireOpenEyes && !isDarkWarmupFrame
            let gateAttention = requireAttention && !isDarkWarmupFrame
            let evaluation = await Task.detached(priority: .high) { () -> UnlockFrameEvaluation? in
                await pipeline.recognizeForUnlock(
                    in: frame,
                    preferNear: previousBoundingBox,
                    includeLiveness: runLivenessOnFrame,
                    shortCircuitEyesOpen: gateEyes,
                    shortCircuitAttention: gateAttention
                )
            }.value

            guard let evaluation else {
                wrongFaceStartedAt = nil
                lastFaceBoundingBox = nil
                consecutiveOpenEyeFrames = 0
                consecutiveAttentionFrames = 0
                continue
            }

            let result: UnlockRecognitionResult
            let livenessFrame: LivenessFrame
            switch evaluation {
            case .attentionBlocked(let face, let prelimLiveness):
                lastFaceBoundingBox = face.normalizedBoundingBox
                if requireOpenEyes {
                    if !isDarkWarmupFrame && LivenessScoring.areEyesOpen(prelimLiveness) {
                        consecutiveOpenEyeFrames += 1
                    } else {
                        consecutiveOpenEyeFrames = 0
                    }
                }
                if requireAttention {
                    if !isDarkWarmupFrame && LivenessScoring.isLookingAtScreen(prelimLiveness) {
                        consecutiveAttentionFrames += 1
                    } else {
                        consecutiveAttentionFrames = 0
                    }
                }
                continue
            case .evaluated(let evaluatedResult, let evaluatedLiveness):
                result = evaluatedResult
                livenessFrame = evaluatedLiveness
            }
            lastFaceBoundingBox = result.face.normalizedBoundingBox

            // Attention checks: never latch across closed eyes or looking away — either immediately resets its count.
            if requireOpenEyes {
                if !isDarkWarmupFrame && LivenessScoring.areEyesOpen(livenessFrame) {
                    consecutiveOpenEyeFrames += 1
                } else {
                    consecutiveOpenEyeFrames = 0
                }
            }
            let eyesOpenConfirmed = !requireOpenEyes || consecutiveOpenEyeFrames >= requiredOpenEyeFrames

            if requireAttention {
                if !isDarkWarmupFrame && LivenessScoring.isLookingAtScreen(livenessFrame) {
                    consecutiveAttentionFrames += 1
                } else {
                    consecutiveAttentionFrames = 0
                }
            }
            let attentionConfirmed = !requireAttention || consecutiveAttentionFrames >= requiredAttentionFrames

            // Fed regardless of match (except pitch-dark sensor warmup frames), so liveness stays an independent gate.
            var confirmingCue: LivenessCue?
            if runLivenessOnFrame {
                let snapshot = liveness.observe(livenessFrame)
                switch snapshot.decision {
                case .denied:
                    // Overrides everything, including a match and any confirmation that already happened.
                    let denialReason = snapshot.decision.denialReason ?? "Couldn't confirm a live face"
                    lastOutcome = denialReason
                    let deniedScored = pipeline.score(result.embedding, against: preparedIdentities)
                    SecurityActivityStore.shared.recordSpoofAttempt(
                        reason: denialReason,
                        bestEnrolledSimilarity: deniedScored.first?.centroidSimilarity,
                        embedding: result.embedding,
                        modelIdentifier: pipeline.embedder.modelIdentifier,
                        snapshot: frame.image
                    )
                    return .spoofSuspected
                case .confirmed(let cue):
                    livenessConfirmed = true
                    confirmingCue = cue
                case .pending:
                    break
                }
            }

            let scored = pipeline.score(result.embedding, against: preparedIdentities)
            let matched = pipeline.bestMatch(in: scored, threshold: matchThreshold)

            if let matched {
                wrongFaceStartedAt = nil
                readyMatch = matched
                readyMatchEmbedding = result.embedding
                readyMatchAlignment = result.alignmentTier
                readyMatchImage = frame.image
            } else if !isDarkWarmupFrame {
                readyMatch = nil
                readyMatchEmbedding = nil
                readyMatchAlignment = nil
                readyMatchImage = nil
                lastUnknownImage = frame.image
                lastUnknownEmbedding = result.embedding
                lastUnknownSimilarity = scored.first?.centroidSimilarity ?? 0
                if wrongFaceStartedAt == nil {
                    wrongFaceStartedAt = .now
                }
                if ContinuousClock.now - wrongFaceStartedAt! >= wrongFaceGraceDuration {
                    SecurityActivityStore.shared.recordUnknownFace(
                        bestEnrolledSimilarity: lastUnknownSimilarity,
                        embedding: lastUnknownEmbedding,
                        modelIdentifier: pipeline.embedder.modelIdentifier,
                        snapshot: lastUnknownImage ?? frame.image
                    )
                    return .consistentlyWrongFace
                }
            }

            if let readyMatch, livenessConfirmed, eyesOpenConfirmed, attentionConfirmed {
                // Cancellation is cooperative, so a superseded cycle can still land a match in this iteration. Only the
                // current cycle may type — `injectStoredPassword` also refuses a second injection, this just avoids trying.
                guard !Task.isCancelled, generation == scanGeneration else { return .noResolution }
                // The gate can close mid-scan (left the trusted network); never type the password after that.
                guard placesMonitor.allowsUnlock else { return .noResolution }
                statusMessage = "Recognized — unlocking…"
                let livenessNote = livenessEnabled
                    ? (confirmingCue.map { "live via \($0.title)" } ?? "liveness clear")
                    : "liveness off"
                lastOutcome = "Matched \(readyMatch.identity.name) at \(String(format: "%.3f", readyMatch.centroidSimilarity)), \(livenessNote)."
                // Stop before typing
                suppressSpaceMonitorUntilUnlocked = true
                spaceKeyMonitor.stop()
                UnlockSound.armIfEnabled()
                let unlocked = await pocController.injectStoredPassword(requireAuthoritativeLock: true)
                if !unlocked {
                    UnlockSound.disarm()
                } else {
                    let elapsed = ContinuousClock.now - scanStartedAt
                    let elapsedMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                    SecurityActivityStore.shared.recordUnlock(
                        identityName: readyMatch.identity.name,
                        similarity: readyMatch.centroidSimilarity,
                        durationMs: max(0, elapsedMs),
                        snapshot: readyMatchImage ?? frame.image
                    )
                    if let embedding = readyMatchEmbedding,
                       readyMatchAlignment == .fivePoint,
                       readyMatch.centroidSimilarity >= matchThreshold - 0.03,
                       readyMatch.maxSampleSimilarity >= matchThreshold {
                        // Record into rolling adaptive cache AFTER password injection (0ms added to unlock latency),
                        // strictly anchored to the permanent enrolled base to prevent template drift.
                        FaceEnrollmentStore.shared.recordVerifiedUnlock(
                            embedding: embedding,
                            for: readyMatch.identity.id,
                            embedder: pipeline.embedder
                        )
                    }
                }
                return .matched
            } else if readyMatch != nil, !eyesOpenConfirmed {
                statusMessage = "Open your eyes to unlock…"
            } else if readyMatch != nil, !attentionConfirmed {
                statusMessage = "Look at the screen to unlock…"
            }
        }
        return .noResolution
    }
}
