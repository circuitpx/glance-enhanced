//
//  AppLockMonitor.swift
//  glance
//
//  Dynamic Island App Lock gatekeeper:
//  - On fresh launch (`willLaunch`), immediately holds the app hidden in the background via `app.hide()`
//    (zero loading window flash!), blooms Glance's Dynamic Island ("Unlock <App>"), scans live face
//    (with Rim Light if dark), auto-jumps to Touch ID/Password if face fails, and cleanly terminates
//    the freshly-launched background app if cancelled/failed.
//  - On already-running background apps, keeps them hidden via `app.hide()` (zero Dock thumbnail or
//    Genie minimize-animation content leak) and never quits them on cancel so unsaved work is safe.
//  - Defaults to smooth multitasking (`On quit / Mac lock`), with optional 1 min / 5 min / immediate
//    background idle relock in Settings.
//

import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import Observation
import os

private nonisolated final class AXWatcherBox: @unchecked Sendable {
    weak var monitor: AppLockMonitor?
    init(_ monitor: AppLockMonitor) {
        self.monitor = monitor
    }
}

private nonisolated struct AXWatcherHandle: @unchecked Sendable {
    let pointer: OpaquePointer
    let box: AXWatcherBox
}

@Observable
@MainActor
final class AppLockMonitor {
    @ObservationIgnored private let pipeline: FaceRecognitionPipeline
    @ObservationIgnored private let coordinator: FaceUnlockCoordinator
    @ObservationIgnored private let camera = CameraManager()
    @ObservationIgnored private let island = AppLockShieldController()

    private(set) var unlockedBundleIDs: Set<String> = []
    private(set) var activeChallengeBundleID: String?

    /// True while App Lock owns (or is about to acquire) the camera so `WalkAwayMonitor` never fights over it.
    var isUsingCamera: Bool {
        activeChallengeBundleID != nil || camera.isRunning
    }
    /// Called immediately before App Lock opens the camera so `WalkAwayMonitor` yields instantly if mid-check.
    @ObservationIgnored var onBeforeCameraStart: (() -> Void)?

    @ObservationIgnored private var activeChallengeApp: NSRunningApplication?
    @ObservationIgnored private var activeChallengeEntry: LockedAppEntry?
    /// True if the active challenge was triggered by a fresh launch (app was not previously running),
    /// so cancelling or failing closes the background app cleanly via `terminate()`.
    @ObservationIgnored private var activeChallengeIsFreshLaunch = false
    /// Tracks bundle IDs currently in the middle of a fresh launch (set on `willLaunch`).
    @ObservationIgnored private var freshLaunchBundleIDs: Set<String> = []
    /// Tight suppression task (`app.hide()` every 25ms) while a locked app is gated so no window can flash.
    @ObservationIgnored private var holdHiddenTask: Task<Void, Never>?
    /// Post-cancel suppression sweeps that keep a cancelled/blocked locked app hidden while Touch ID sheets
    /// dismiss or apps like WhatsApp finish delayed window-reopen events.
    @ObservationIgnored private var postCancelSweepTasks: [String: Task<Void, Never>] = [:]
    /// Safety-net watcher (runs only while ≥1 locked app is unlocked) paired with native C `AXObserver`
    /// notifications to re-lock apps whose main window was closed via Cmd+Q / Dock Quit / Cmd+W / red X
    /// while the process stayed running in the background.
    @ObservationIgnored private var openWindowWatcherTask: Task<Void, Never>?
    @ObservationIgnored private var zeroWindowStreaks: [String: Int] = [:]
    @ObservationIgnored private var axWatchers: [String: AXWatcherHandle] = [:]
    @ObservationIgnored private var axCheckTasks: [pid_t: Task<Void, Never>] = [:]
    @ObservationIgnored private var faceScanTask: Task<Void, Never>?
    @ObservationIgnored private var touchIDTask: Task<Void, Never>?
    @ObservationIgnored private var relockTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var justUnlockedUntil: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var dismissCooldownUntil: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private weak var lastSafeRegularApp: NSRunningApplication?
    @ObservationIgnored private var observerTokens: [(NotificationCenter, NSObjectProtocol)] = []

    /// Anti-loop guards.
    private let postUnlockGrace: Duration = .seconds(2)
    private let dismissCooldown: Duration = .milliseconds(800)
    private let faceScanTimeout: TimeInterval = 5.5
    private let wrongFaceGraceDuration: Duration = .milliseconds(1800)

    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "applock")

    init(pipeline: FaceRecognitionPipeline, coordinator: FaceUnlockCoordinator) {
        self.pipeline = pipeline
        self.coordinator = coordinator
        installObservers()
    }

    deinit {
        holdHiddenTask?.cancel()
        openWindowWatcherTask?.cancel()
        faceScanTask?.cancel()
        touchIDTask?.cancel()
        for task in postCancelSweepTasks.values { task.cancel() }
        for task in relockTasks.values { task.cancel() }
        for task in axCheckTasks.values { task.cancel() }
        for handle in axWatchers.values {
            glance_ax_watcher_destroy(handle.pointer)
        }
        for (center, token) in observerTokens {
            center.removeObserver(token)
        }
    }

    // MARK: - Public Controls

    /// Re-locks every currently unlocked app and hides any visible locked app windows (zero minimize animation).
    func lockAllAppsNow() {
        cancelActiveChallenge(activateFallback: false, immediateHideIsland: true)
        for task in relockTasks.values { task.cancel() }
        relockTasks.removeAll()
        unlockedBundleIDs.removeAll()
        zeroWindowStreaks.removeAll()
        destroyAllAXWatchers()
        stopOpenWindowWatcherIfIdle()
        justUnlockedUntil.removeAll()

        let lockedIDs = Set(GlanceSettings.shared.lockedApps.map(\.bundleIdentifier))
        guard !lockedIDs.isEmpty else { return }

        // Activate a safe non-locked app FIRST so macOS never ignores `hide()` on a frontmost locked app.
        if let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           lockedIDs.contains(frontID) {
            activateSafeFallbackApp()
        }

        for app in NSWorkspace.shared.runningApplications {
            if let id = app.bundleIdentifier, lockedIDs.contains(id), !app.isTerminated {
                AppLockShieldController.forceHide(app)
                startPostCancelSuppression(for: app, bundleID: id, wasFreshLaunch: false, durationMs: 600)
            }
        }
    }

    /// Immediately locks & hides a running app when the user adds it to Locked Apps in Settings,
    /// preventing background peeking or scrolling without activating it.
    func enforceLockedState(for bundleIdentifier: String) {
        unlockedBundleIDs.remove(bundleIdentifier)
        zeroWindowStreaks.removeValue(forKey: bundleIdentifier)
        destroyAXWatcher(for: bundleIdentifier)
        stopOpenWindowWatcherIfIdle()
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bundleIdentifier && !app.isTerminated {
            AppLockShieldController.forceHide(app)
            startPostCancelSuppression(for: app, bundleID: bundleIdentifier, wasFreshLaunch: false, durationMs: 600)
        }
    }

    /// Called when a locked app is removed from Settings so no stale relock timer remains.
    func clearState(for bundleIdentifier: String) {
        postCancelSweepTasks.removeValue(forKey: bundleIdentifier)?.cancel()
        relockTasks.removeValue(forKey: bundleIdentifier)?.cancel()
        unlockedBundleIDs.remove(bundleIdentifier)
        zeroWindowStreaks.removeValue(forKey: bundleIdentifier)
        destroyAXWatcher(for: bundleIdentifier)
        stopOpenWindowWatcherIfIdle()
        freshLaunchBundleIDs.remove(bundleIdentifier)
        justUnlockedUntil.removeValue(forKey: bundleIdentifier)
        dismissCooldownUntil.removeValue(forKey: bundleIdentifier)
        if activeChallengeBundleID == bundleIdentifier {
            activeChallengeIsFreshLaunch = false
            cancelActiveChallenge(activateFallback: false, immediateHideIsland: false)
        }
    }

    // MARK: - Observers

    private func installObservers() {
        let workspace = NSWorkspace.shared.notificationCenter

        let willLaunch = workspace.addObserver(
            forName: NSWorkspace.willLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let app else { return }
                self.handleAppLaunchOrActivation(app, isWillLaunch: true)
            }
        }

        let didLaunch = workspace.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let app else { return }
                self.handleAppLaunchOrActivation(app, isWillLaunch: false)
            }
        }

        let didActivate = workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let app else { return }
                self.handleAppLaunchOrActivation(app, isWillLaunch: false)
            }
        }

        let didTerminate = workspace.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let bundleID = app?.bundleIdentifier else { return }
                self.handleAppTerminated(bundleID)
            }
        }

        let didHide = workspace.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let bundleID = app?.bundleIdentifier else { return }
                self.handleAppHidden(bundleID)
            }
        }

        let willSleep = workspace.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lockAllAppsNow()
            }
        }

        let distributed = DistributedNotificationCenter.default()
        let screenLocked = distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lockAllAppsNow()
            }
        }

        observerTokens = [
            (workspace, willLaunch),
            (workspace, didLaunch),
            (workspace, didActivate),
            (workspace, didTerminate),
            (workspace, didHide),
            (workspace, willSleep),
            (distributed, screenLocked),
        ]
    }

    // MARK: - Event Handling & Anti-Loop Logic

    private func handleAppTerminated(_ bundleID: String) {
        postCancelSweepTasks.removeValue(forKey: bundleID)?.cancel()
        relockTasks.removeValue(forKey: bundleID)?.cancel()
        unlockedBundleIDs.remove(bundleID)
        zeroWindowStreaks.removeValue(forKey: bundleID)
        destroyAXWatcher(for: bundleID)
        stopOpenWindowWatcherIfIdle()
        freshLaunchBundleIDs.remove(bundleID)
        justUnlockedUntil.removeValue(forKey: bundleID)
        dismissCooldownUntil.removeValue(forKey: bundleID)
        if activeChallengeBundleID == bundleID {
            activeChallengeIsFreshLaunch = false
            cancelActiveChallenge(activateFallback: false, immediateHideIsland: false)
        }
    }

    /// Re-locks an app if the user explicitly hides it (Cmd+H) or if an app intercepts Cmd+Q by hiding itself to tray.
    private func handleAppHidden(_ bundleID: String) {
        guard unlockedBundleIDs.contains(bundleID),
              activeChallengeBundleID != bundleID
        else { return }
        if let graceUntil = justUnlockedUntil[bundleID], ContinuousClock.now < graceUntil {
            return
        }
        relockTasks.removeValue(forKey: bundleID)?.cancel()
        unlockedBundleIDs.remove(bundleID)
        zeroWindowStreaks.removeValue(forKey: bundleID)
        destroyAXWatcher(for: bundleID)
        stopOpenWindowWatcherIfIdle()
        Self.log.debug("Re-locked hidden app \(bundleID, privacy: .public)")
    }

    // MARK: - Native C AXObserver Window-Close Detection

    private nonisolated static let axWindowEventCallback: GlanceAXWindowEventCallback = { pid, context in
        guard let context else { return }
        let box = Unmanaged<AXWatcherBox>.fromOpaque(context).takeUnretainedValue()
        Task { @MainActor in
            box.monitor?.scheduleAXWindowCheck(for: pid)
        }
    }

    private func attachAXWatcher(for app: NSRunningApplication, bundleID: String) {
        destroyAXWatcher(for: bundleID)
        let pid = app.processIdentifier
        guard pid > 0 else { return }
        let box = AXWatcherBox(self)
        let context = Unmanaged.passUnretained(box).toOpaque()
        if let ptr = glance_ax_watcher_create(pid, Self.axWindowEventCallback, context) {
            axWatchers[bundleID] = AXWatcherHandle(pointer: ptr, box: box)
        }
    }

    private func destroyAXWatcher(for bundleID: String) {
        if let handle = axWatchers.removeValue(forKey: bundleID) {
            glance_ax_watcher_destroy(handle.pointer)
        }
    }

    private func destroyAllAXWatchers() {
        for task in axCheckTasks.values { task.cancel() }
        axCheckTasks.removeAll()
        for handle in axWatchers.values {
            glance_ax_watcher_destroy(handle.pointer)
        }
        axWatchers.removeAll()
    }

    /// Debounced (~120ms) check fired directly by native C `AXObserver` when a window is destroyed/minimized/hidden.
    private func scheduleAXWindowCheck(for pid: pid_t) {
        axCheckTasks[pid]?.cancel()
        axCheckTasks[pid] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.axCheckTasks.removeValue(forKey: pid)
            self.checkSingleUnlockedAppForClosedWindows(pid: pid)
        }
    }

    private func checkSingleUnlockedAppForClosedWindows(pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              unlockedBundleIDs.contains(bundleID),
              activeChallengeBundleID != bundleID
        else { return }

        if let graceUntil = justUnlockedUntil[bundleID], ContinuousClock.now < graceUntil {
            return
        }

        if app.isTerminated {
            handleAppTerminated(bundleID)
            return
        }

        if AppLockShieldController.hasRealOpenWindow(for: pid) == false {
            relockZeroWindowApp(app, bundleID: bundleID)
        }
    }

    private func relockZeroWindowApp(_ app: NSRunningApplication, bundleID: String) {
        relockTasks.removeValue(forKey: bundleID)?.cancel()
        unlockedBundleIDs.remove(bundleID)
        zeroWindowStreaks.removeValue(forKey: bundleID)
        destroyAXWatcher(for: bundleID)
        // Deactivate & hide the 0-window background app so clicking its Dock icon next time
        // reliably fires `didActivateApplicationNotification` and pops the Dynamic Island lock!
        if !app.isHidden {
            app.hide()
        }
        stopOpenWindowWatcherIfIdle()
        Self.log.notice("Re-locked background app with 0 open windows: \(bundleID, privacy: .public)")
    }

    /// Low-frequency 1.2s safety-net watcher (runs only while ≥1 locked app is unlocked), backing up the
    /// instant event-driven C `AXObserver` for apps that suppress standard Accessibility notifications.
    private func startOpenWindowWatcherIfNeeded() {
        guard openWindowWatcherTask == nil, !unlockedBundleIDs.isEmpty else { return }
        openWindowWatcherTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled, let self else { return }
                if self.unlockedBundleIDs.isEmpty {
                    self.openWindowWatcherTask = nil
                    return
                }
                self.checkUnlockedAppsForClosedWindows()
            }
        }
    }

    private func stopOpenWindowWatcherIfIdle() {
        guard unlockedBundleIDs.isEmpty else { return }
        openWindowWatcherTask?.cancel()
        openWindowWatcherTask = nil
        zeroWindowStreaks.removeAll()
    }

    private func checkUnlockedAppsForClosedWindows() {
        let now = ContinuousClock.now
        let currentUnlocked = Array(unlockedBundleIDs)
        for bundleID in currentUnlocked {
            guard activeChallengeBundleID != bundleID else { continue }
            if let graceUntil = justUnlockedUntil[bundleID], now < graceUntil {
                zeroWindowStreaks[bundleID] = 0
                continue
            }
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
                  !app.isTerminated else {
                handleAppTerminated(bundleID)
                continue
            }

            switch AppLockShieldController.hasRealOpenWindow(for: app.processIdentifier) {
            case .some(false):
                let streak = (zeroWindowStreaks[bundleID] ?? 0) + 1
                zeroWindowStreaks[bundleID] = streak
                // Require 2 consecutive checks so transient modal/window swaps never false-lock.
                if streak >= 2 {
                    relockZeroWindowApp(app, bundleID: bundleID)
                }
            case .some(true), .none:
                zeroWindowStreaks[bundleID] = 0
            }
        }
        stopOpenWindowWatcherIfIdle()
    }

    private func handleAppLaunchOrActivation(_ app: NSRunningApplication, isWillLaunch: Bool) {
        let settings = GlanceSettings.shared
        guard settings.appLockEnabled,
              !settings.lockedApps.isEmpty,
              !LockMonitor.isScreenActuallyLocked(),
              let bundleID = app.bundleIdentifier,
              !bundleID.isEmpty
        else { return }

        let isSystemCore = AppLockCatalog.isNeverLockable(bundleID)
        let lockedEntry = isSystemCore
            ? nil
            : settings.lockedApps.first(where: { $0.bundleIdentifier == bundleID })

        if isWillLaunch, lockedEntry != nil {
            freshLaunchBundleIDs.insert(bundleID)
        }

        // While a Dynamic Island unlock challenge is active, keep the target app strictly suppressed
        // AND block any *other* locked app from sneaking onto the screen via Dock/Spotlight switch!
        if let activeID = activeChallengeBundleID {
            if bundleID == activeID {
                AppLockShieldController.forceHide(app)
            } else if let otherLocked = lockedEntry, !unlockedBundleIDs.contains(otherLocked.bundleIdentifier) {
                AppLockShieldController.forceHide(app)
                activateSafeFallbackApp()
                startPostCancelSuppression(
                    for: app,
                    bundleID: otherLocked.bundleIdentifier,
                    wasFreshLaunch: isWillLaunch,
                    durationMs: 1200
                )
                Self.log.notice("Blocked concurrent launch/switch to locked app \(otherLocked.bundleIdentifier, privacy: .public) while challenge active")
            }
            return
        }

        // Track last safe regular user app so Cancel hands focus back cleanly.
        if !isWillLaunch,
           lockedEntry == nil,
           app.activationPolicy == .regular,
           bundleID != Bundle.main.bundleIdentifier {
            lastSafeRegularApp = app
        }

        // Schedule optional idle relock ONLY when a different real regular app activates.
        if !isWillLaunch,
           app.activationPolicy == .regular,
           !Self.isTransientSystemHelper(bundleID) {
            scheduleRelockForBackgroundedApps(activeBundleID: bundleID)
        }

        guard let entry = lockedEntry else { return }

        // Already unlocked: cancel any pending idle relock timer and let the user multitask freely.
        if unlockedBundleIDs.contains(bundleID) {
            relockTasks.removeValue(forKey: bundleID)?.cancel()
            return
        }

        // Post-unlock anti-loop grace window.
        if let graceUntil = justUnlockedUntil[bundleID], ContinuousClock.now < graceUntil {
            return
        }

        // Post-cancel cooldown: keep silently suppressed without re-popping the Dynamic Island.
        if let cooldownUntil = dismissCooldownUntil[bundleID], ContinuousClock.now < cooldownUntil {
            activateSafeFallbackApp()
            AppLockShieldController.forceHide(app)
            return
        }

        // Immediately suppress the app's windows (even before first paint on fresh launch!),
        // prewarm the built-in camera early so sensor wake-up overlaps Dynamic Island expansion,
        // and present Glance's Dynamic Island unlock pill at the top of the screen.
        postCancelSweepTasks.removeValue(forKey: bundleID)?.cancel()
        AppLockShieldController.forceHide(app)
        if entry.authMethod == .faceOrTouchID,
           !SecurityStateController.shared.isFaceUnlockLockedOut,
           !FaceEnrollmentStore.shared.activeIdentities.isEmpty {
            camera.prewarm()
        }
        let isFresh = isWillLaunch || freshLaunchBundleIDs.contains(bundleID)
        presentLockChallenge(for: app, entry: entry, isFreshLaunch: isFresh)
    }

    private func scheduleRelockForBackgroundedApps(activeBundleID: String) {
        guard let delay = GlanceSettings.shared.appLockRelockPolicy.switchAwayDelaySeconds else {
            // `.onQuitOnly` — uninterrupted multitasking until quit, Mac lock, or Lending Mode.
            return
        }

        for unlockedID in unlockedBundleIDs where unlockedID != activeBundleID {
            if let graceUntil = justUnlockedUntil[unlockedID], ContinuousClock.now < graceUntil {
                continue
            }
            if relockTasks[unlockedID] != nil { continue }

            relockTasks[unlockedID] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
                guard !Task.isCancelled, let self else { return }
                self.relockTasks.removeValue(forKey: unlockedID)
                // Re-verify user did not return to this app during the idle window.
                let frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                guard frontmostID != unlockedID, self.activeChallengeBundleID != unlockedID else { return }
                self.unlockedBundleIDs.remove(unlockedID)
                self.zeroWindowStreaks.removeValue(forKey: unlockedID)
                self.destroyAXWatcher(for: unlockedID)
                self.stopOpenWindowWatcherIfIdle()
                // Use `app.hide()` (NOT Dock minimize) so there is zero Dock thumbnail or Genie animation leak
                // while keeping the app running cleanly in the background.
                if let bgApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == unlockedID }),
                   !bgApp.isHidden {
                    bgApp.hide()
                }
                Self.log.debug("Idle-relocked backgrounded app \(unlockedID, privacy: .public)")
            }
        }
    }

    private static func isTransientSystemHelper(_ bundleID: String) -> Bool {
        if bundleID == Bundle.main.bundleIdentifier || bundleID == "com.jonathan.glance" { return true }
        if bundleID.hasPrefix("com.apple.CoreAuthentication")
            || bundleID.hasPrefix("com.apple.LocalAuthentication")
            || bundleID.hasPrefix("com.apple.SecurityAgent")
            || bundleID == "com.apple.UserNotificationCenter"
            || bundleID == "com.apple.Spotlight"
            || bundleID == "com.apple.controlcenter"
            || bundleID == "com.apple.systemuiserver"
            || bundleID == "com.apple.notificationcenterui" {
            return true
        }
        return false
    }

    // MARK: - Dynamic Island Challenge Flow

    private func presentLockChallenge(
        for app: NSRunningApplication,
        entry: LockedAppEntry,
        isFreshLaunch: Bool
    ) {
        let bundleID = entry.bundleIdentifier
        activeChallengeBundleID = bundleID
        activeChallengeApp = app
        activeChallengeEntry = entry
        activeChallengeIsFreshLaunch = isFreshLaunch

        // Continuously suppress the target app's windows while the Dynamic Island challenge is active
        // so even a freshly launching app cannot paint a loading screen before unlock succeeds.
        startHoldHiddenLoop(for: app, bundleID: bundleID)

        let isLockedOut = SecurityStateController.shared.isFaceUnlockLockedOut
        let canUseFace = entry.authMethod == .faceOrTouchID
            && !isLockedOut
            && SecureCredentialManager.isSessionUnlocked
            && !FaceEnrollmentStore.shared.activeIdentities.isEmpty
            && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            && !coordinator.camera.isRunning

        let icon = app.icon ?? AppLockCatalog.icon(for: bundleID)
        let initialStatus = canUseFace
            ? "Looking for your face…"
            : (isLockedOut ? "Face paused — use Touch ID" : "Touch ID or password required")

        island.show(
            appName: entry.displayName,
            appIcon: icon,
            authMethod: canUseFace ? .faceOrTouchID : .touchIDOnly,
            statusText: initialStatus,
            isScanningFace: canUseFace,
            onTouchID: { [weak self] in self?.triggerTouchIDForActiveChallenge() },
            onRetryFace: { [weak self] in self?.startFaceScanForActiveChallenge() },
            onCancel: { [weak self] in self?.cancelActiveChallenge(activateFallback: true, immediateHideIsland: false) }
        )

        if canUseFace {
            startFaceScanForActiveChallenge()
        } else {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, self.activeChallengeBundleID == bundleID else { return }
                self.triggerTouchIDForActiveChallenge()
            }
        }
    }

    /// Keeps the locked app suppressed in the background every 25ms during authentication so
    /// macOS never flashes its window or loading screen before Face ID / Touch ID succeeds.
    private func startHoldHiddenLoop(for app: NSRunningApplication, bundleID: String) {
        holdHiddenTask?.cancel()
        AppLockShieldController.forceHide(app)
        holdHiddenTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let self, self.activeChallengeBundleID == bundleID else { return }
                guard !app.isTerminated else { return }
                if !app.isHidden || app.isActive {
                    AppLockShieldController.forceHide(app)
                }
            }
        }
    }

    /// Switches focus to a safe, non-locked regular app (or Finder) BEFORE hiding a locked app,
    /// because macOS can silently ignore `NSRunningApplication.hide()` if the locked app is still frontmost.
    private func activateSafeFallbackApp() {
        let lockedIDs = Set(GlanceSettings.shared.lockedApps.map(\.bundleIdentifier))
        if let safe = lastSafeRegularApp,
           !safe.isTerminated,
           let safeID = safe.bundleIdentifier,
           !lockedIDs.contains(safeID) {
            safe.activate()
            return
        }
        if let otherVisible = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular
                && !$0.isTerminated
                && !$0.isHidden
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                && !lockedIDs.contains($0.bundleIdentifier ?? "")
        }) {
            otherVisible.activate()
            return
        }
        if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            finder.activate()
        }
    }

    /// Keeps suppressing a cancelled or blocked locked app across Touch ID sheet dismissal and delayed
    /// app reopen/shutdown animations so it can never pop onto the screen unauthenticated.
    private func startPostCancelSuppression(
        for app: NSRunningApplication,
        bundleID: String,
        wasFreshLaunch: Bool,
        durationMs: Int = 1600
    ) {
        postCancelSweepTasks.removeValue(forKey: bundleID)?.cancel()
        postCancelSweepTasks[bundleID] = Task { [weak self] in
            defer { self?.postCancelSweepTasks.removeValue(forKey: bundleID) }
            let pid = app.processIdentifier

            if wasFreshLaunch {
                // Keep hiding every 25ms during the 450ms graceful terminate window so no quit-confirm sheet flashes.
                app.terminate()
                let steps = 18
                for _ in 0..<steps {
                    try? await Task.sleep(for: .milliseconds(25))
                    guard !Task.isCancelled, let self else { return }
                    guard !self.unlockedBundleIDs.contains(bundleID),
                          self.activeChallengeBundleID != bundleID
                    else { return }
                    guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
                        return
                    }
                    AppLockShieldController.forceHide(running)
                }
                guard !Task.isCancelled, let self,
                      !self.unlockedBundleIDs.contains(bundleID),
                      self.activeChallengeBundleID != bundleID
                else { return }
                if let stillRunning = NSRunningApplication(processIdentifier: pid), !stillRunning.isTerminated {
                    stillRunning.forceTerminate()
                }
                Self.log.notice("Closed unauthenticated fresh-launched app \(bundleID, privacy: .public)")
                return
            }

            // Already-running app (e.g. WhatsApp reopened from background): sweep every 40ms across the
            // Touch ID dismissal + app reopen window so macOS can never un-hide it in front of the user.
            let intervalMs = 40
            let iterations = max(1, durationMs / intervalMs)
            for _ in 0..<iterations {
                guard !Task.isCancelled, let self else { return }
                guard !self.unlockedBundleIDs.contains(bundleID),
                      self.activeChallengeBundleID != bundleID
                else { return }
                guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
                    return
                }
                if running.isActive {
                    self.activateSafeFallbackApp()
                }
                if !running.isHidden || running.isActive {
                    AppLockShieldController.forceHide(running)
                }
                try? await Task.sleep(for: .milliseconds(intervalMs))
            }

            // Final zero-trust verification: never leave a still-locked app sitting un-hidden on screen.
            guard !Task.isCancelled, let self,
                  !self.unlockedBundleIDs.contains(bundleID),
                  self.activeChallengeBundleID != bundleID,
                  let running = NSRunningApplication(processIdentifier: pid),
                  !running.isTerminated
            else { return }
            if !running.isHidden || running.isActive {
                self.activateSafeFallbackApp()
                AppLockShieldController.forceHide(running)
            }
        }
    }

    private func startFaceScanForActiveChallenge() {
        guard let bundleID = activeChallengeBundleID,
              let entry = activeChallengeEntry
        else { return }

        faceScanTask?.cancel()
        island.state.isScanningFace = true
        island.state.errorText = nil
        island.state.statusText = "Looking for your face…"

        faceScanTask = Task { [weak self] in
            await self?.runFaceScan(bundleID: bundleID, entry: entry)
        }
    }

    private func runFaceScan(bundleID: String, entry: LockedAppEntry) async {
        defer {
            camera.stop()
            EdgeLightController.shared.hide()
            if activeChallengeBundleID == bundleID {
                island.state.isScanningFace = false
            }
        }

        onBeforeCameraStart?()
        await camera.start()
        guard !Task.isCancelled, activeChallengeBundleID == bundleID else { return }

        if camera.errorMessage != nil {
            island.state.statusText = "Camera unavailable — use Touch ID"
            triggerTouchIDForActiveChallenge()
            return
        }

        let livenessEnabled = GlanceSettings.shared.livenessChecksEnabled
        let requireOpenEyes = GlanceSettings.shared.requireOpenEyes
        let requireAttention = GlanceSettings.shared.requireAttention
        let rimLightEnabled = GlanceSettings.shared.appLockEdgeLightEnabled
        let matchThreshold = coordinator.matchThreshold
        let preparedIdentities = FaceRecognitionPipeline.prepare(FaceEnrollmentStore.shared.activeIdentities)
        let liveness = LivenessAnalyzer()
        liveness.modeProvider = { GlanceSettings.shared.livenessMode }

        let deadline = Date().addingTimeInterval(faceScanTimeout)
        let scanStartedAt = ContinuousClock.now
        let exposureWarmupWindow: Duration = .milliseconds(350)
        let darkWarmupLumaThreshold: Double = 0.045

        var edgeLight = EdgeLightDecider(alreadyOn: EdgeLightController.shared.isShown)
        var rimLightSettleUntil: ContinuousClock.Instant?
        var lastProcessedFrameID: UInt64?
        var lastFaceBoundingBox: CGRect?
        var livenessConfirmed = !livenessEnabled
        var consecutiveOpenEyeFrames = 0
        var consecutiveAttentionFrames = 0
        var readyMatch: ScoredIdentity?
        var wrongFaceStartedAt: ContinuousClock.Instant?
        var lastUnknownImage: CGImage?
        var lastUnknownEmbedding: [Float]?
        var lastUnknownSimilarity: Float = 0

        while Date() < deadline, !Task.isCancelled, activeChallengeBundleID == bundleID {
            guard let frame = await camera.nextFrame(after: lastProcessedFrameID, timeout: .milliseconds(80)),
                  frame.id != lastProcessedFrameID
            else { continue }
            lastProcessedFrameID = frame.id
            camera.beginScanFrameProcessing()
            defer { camera.endScanFrameProcessing() }

            let inWarmup = ContinuousClock.now - scanStartedAt < exposureWarmupWindow
            let wantsEdgeLightSample = rimLightEnabled && edgeLight.wantsSample
            var measuredLuma: Double?
            if wantsEdgeLightSample || inWarmup {
                let image = frame.image
                let luma = await Task.detached(priority: .high) { EdgeLightController.measureLuma(of: image) }.value
                guard !Task.isCancelled, activeChallengeBundleID == bundleID else { return }
                measuredLuma = luma.overall
                if wantsEdgeLightSample,
                   edgeLight.record(
                       overallLuma: luma.overall,
                       backgroundLuma: luma.background,
                       threshold: GlanceSettings.shared.edgeLightSensitivity.lumaThreshold
                   ) {
                    EdgeLightController.shared.show()
                    wrongFaceStartedAt = nil
                    rimLightSettleUntil = ContinuousClock.now + .milliseconds(350)
                }
            }
            let isDarkWarmupFrame = (inWarmup && (measuredLuma ?? 1.0) < darkWarmupLumaThreshold)
                || (rimLightSettleUntil.map { ContinuousClock.now < $0 } ?? false)

            let pipeline = self.pipeline
            let previousBox = lastFaceBoundingBox
            let runLiveness = livenessEnabled && !isDarkWarmupFrame
            let gateEyes = requireOpenEyes && !isDarkWarmupFrame
            let gateAttention = requireAttention && !isDarkWarmupFrame

            let evaluation = await Task.detached(priority: .high) { () -> UnlockFrameEvaluation? in
                await pipeline.recognizeForUnlock(
                    in: frame,
                    preferNear: previousBox,
                    includeLiveness: runLiveness,
                    shortCircuitEyesOpen: gateEyes,
                    shortCircuitAttention: gateAttention
                )
            }.value

            guard !Task.isCancelled, activeChallengeBundleID == bundleID else { return }

            guard let evaluation else {
                lastFaceBoundingBox = nil
                wrongFaceStartedAt = nil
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
                if readyMatch != nil {
                    if requireOpenEyes && consecutiveOpenEyeFrames < 2 {
                        island.state.statusText = "Open your eyes…"
                    } else if requireAttention && consecutiveAttentionFrames < 2 {
                        island.state.statusText = "Look at the screen…"
                    }
                }
                continue
            case .evaluated(let evaluatedResult, let evaluatedLiveness):
                result = evaluatedResult
                livenessFrame = evaluatedLiveness
            }
            lastFaceBoundingBox = result.face.normalizedBoundingBox

            if requireOpenEyes {
                if !isDarkWarmupFrame && LivenessScoring.areEyesOpen(livenessFrame) {
                    consecutiveOpenEyeFrames += 1
                } else {
                    consecutiveOpenEyeFrames = 0
                }
            }
            let eyesOK = !requireOpenEyes || consecutiveOpenEyeFrames >= 2

            if requireAttention {
                if !isDarkWarmupFrame && LivenessScoring.isLookingAtScreen(livenessFrame) {
                    consecutiveAttentionFrames += 1
                } else {
                    consecutiveAttentionFrames = 0
                }
            }
            let attentionOK = !requireAttention || consecutiveAttentionFrames >= 2

            if runLiveness {
                let snapshot = liveness.observe(livenessFrame)
                switch snapshot.decision {
                case .denied:
                    let reason = "Tried to open \(entry.displayName) (\(snapshot.decision.denialReason ?? "spoof suspected"))"
                    let scored = pipeline.score(result.embedding, against: preparedIdentities)
                    SecurityActivityStore.shared.recordSpoofAttempt(
                        reason: reason,
                        bestEnrolledSimilarity: scored.first?.centroidSimilarity,
                        embedding: result.embedding,
                        modelIdentifier: pipeline.embedder.modelIdentifier,
                        snapshot: frame.image
                    )
                    SecurityStateController.shared.recordFailure(isSpoof: true)
                    camera.stop()
                    EdgeLightController.shared.hide()
                    island.state.isScanningFace = false
                    island.state.statusText = "Spoof blocked — use Touch ID"
                    island.state.errorText = "Couldn't confirm a live face."
                    triggerTouchIDForActiveChallenge(preserveError: true)
                    return
                case .confirmed:
                    livenessConfirmed = true
                case .pending:
                    break
                }
            }

            let scored = pipeline.score(result.embedding, against: preparedIdentities)
            if let matched = pipeline.bestMatch(in: scored, threshold: matchThreshold) {
                wrongFaceStartedAt = nil
                readyMatch = matched
            } else if !isDarkWarmupFrame {
                readyMatch = nil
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
                        snapshot: lastUnknownImage ?? frame.image,
                        reason: "Tried to open \(entry.displayName)"
                    )
                    SecurityStateController.shared.recordFailure(isSpoof: false)
                    camera.stop()
                    EdgeLightController.shared.hide()
                    island.state.isScanningFace = false
                    island.state.statusText = "Face not recognized — use Touch ID"
                    island.state.errorText = "Use Touch ID or Mac password."
                    triggerTouchIDForActiveChallenge(preserveError: true)
                    return
                }
            }

            if readyMatch != nil, livenessConfirmed, eyesOK, attentionOK {
                completeUnlockForActiveChallenge()
                return
            } else if readyMatch != nil, !eyesOK {
                island.state.statusText = "Open your eyes…"
            } else if readyMatch != nil, !attentionOK {
                island.state.statusText = "Look at the screen…"
            }
        }

        if activeChallengeBundleID == bundleID && !Task.isCancelled {
            camera.stop()
            EdgeLightController.shared.hide()
            island.state.isScanningFace = false
            island.state.statusText = "Use Touch ID or password"
            triggerTouchIDForActiveChallenge(preserveError: false)
        }
    }

    private func triggerTouchIDForActiveChallenge(preserveError: Bool = false) {
        guard let bundleID = activeChallengeBundleID,
              let entry = activeChallengeEntry,
              touchIDTask == nil
        else { return }

        faceScanTask?.cancel()
        faceScanTask = nil
        camera.stop()
        EdgeLightController.shared.hide()
        island.state.isScanningFace = false
        island.state.isAuthenticatingTouchID = true
        if !preserveError {
            island.state.errorText = nil
        }
        island.state.statusText = "Waiting for Touch ID…"

        touchIDTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.touchIDTask = nil
                if self.activeChallengeBundleID == bundleID {
                    self.island.state.isAuthenticatingTouchID = false
                }
            }
            let ok = await SettingsAuthLock.shared.authorizeAppLock(
                reason: "Unlock \(entry.displayName)"
            )
            guard self.activeChallengeBundleID == bundleID else { return }
            if ok {
                self.completeUnlockForActiveChallenge()
            } else {
                // User cancelled or failed Touch ID: close freshly-launched apps cleanly, or keep already-running apps hidden.
                self.cancelActiveChallenge(activateFallback: true, immediateHideIsland: false)
            }
        }
    }

    private func completeUnlockForActiveChallenge() {
        guard let bundleID = activeChallengeBundleID else { return }
        let targetApp = activeChallengeApp

        holdHiddenTask?.cancel()
        holdHiddenTask = nil
        faceScanTask?.cancel()
        faceScanTask = nil
        touchIDTask?.cancel()
        touchIDTask = nil
        camera.stop()
        EdgeLightController.shared.hide()

        SecurityStateController.shared.resetLockout()
        postCancelSweepTasks.removeValue(forKey: bundleID)?.cancel()
        relockTasks.removeValue(forKey: bundleID)?.cancel()
        unlockedBundleIDs.insert(bundleID)
        zeroWindowStreaks[bundleID] = 0
        if let targetApp, !targetApp.isTerminated {
            attachAXWatcher(for: targetApp, bundleID: bundleID)
        }
        startOpenWindowWatcherIfNeeded()
        freshLaunchBundleIDs.remove(bundleID)
        justUnlockedUntil[bundleID] = ContinuousClock.now + postUnlockGrace
        dismissCooldownUntil.removeValue(forKey: bundleID)

        activeChallengeBundleID = nil
        activeChallengeApp = nil
        activeChallengeEntry = nil
        activeChallengeIsFreshLaunch = false

        island.finishUnlockedAndHide()

        if let targetApp, !targetApp.isTerminated {
            AppLockShieldController.restoreWindows(of: targetApp)
        }
    }

    private func cancelActiveChallenge(activateFallback: Bool, immediateHideIsland: Bool) {
        let bundleID = activeChallengeBundleID
        let targetApp = activeChallengeApp
        let wasFreshLaunch = activeChallengeIsFreshLaunch

        holdHiddenTask?.cancel()
        holdHiddenTask = nil
        faceScanTask?.cancel()
        faceScanTask = nil
        touchIDTask?.cancel()
        touchIDTask = nil
        camera.stop()
        EdgeLightController.shared.hide()

        if let bundleID {
            dismissCooldownUntil[bundleID] = ContinuousClock.now + dismissCooldown
            freshLaunchBundleIDs.remove(bundleID)
        }

        activeChallengeBundleID = nil
        activeChallengeApp = nil
        activeChallengeEntry = nil
        activeChallengeIsFreshLaunch = false

        if immediateHideIsland {
            island.hideImmediately()
        } else {
            island.collapseAndHide()
        }

        // Switch focus AWAY first so macOS reliably obeys `hide()`, then run the post-cancel suppression sweep
        // (or keep hidden during fresh-launch termination) so the locked app can never pop up after Cancel.
        if activateFallback {
            activateSafeFallbackApp()
        }

        if let targetApp, let bundleID, !targetApp.isTerminated {
            AppLockShieldController.forceHide(targetApp)
            startPostCancelSuppression(for: targetApp, bundleID: bundleID, wasFreshLaunch: wasFreshLaunch)
        }
    }
}
