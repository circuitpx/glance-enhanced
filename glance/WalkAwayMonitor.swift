//
//  WalkAwayMonitor.swift
//  glance
//
//  Periodically checks (every 30s for up to 5s) whether the user is still at the Mac.
//  Stops the camera immediately (~0.3-0.5s) once presence is confirmed; locks the Mac
//  if nobody is present (and idle) or if an unauthorized person takes over the screen.
//

import AppKit
import CoreGraphics
import Darwin
import Foundation
import Observation
import os

@Observable
@MainActor
final class WalkAwayMonitor {
    @ObservationIgnored private let pipeline: FaceRecognitionPipeline
    @ObservationIgnored private let coordinator: FaceUnlockCoordinator
    @ObservationIgnored private let camera = CameraManager()

    private let checkInterval: TimeInterval = 30
    private let checkDuration: TimeInterval = 5
    /// Prevents locking while the user is actively typing/scrolling just out of camera view.
    /// Does NOT excuse an unauthorized stranger sitting at the Mac.
    private let minimumIdleSecondsForNoFaceLock: TimeInterval = 15
    /// Sustained stranger presence before locking, avoiding false locks from someone briefly walking past behind.
    private let unauthorizedGraceDuration: Duration = .milliseconds(1500)
    /// Consecutive missed checks while keyboard/mouse are active before locking (2 strikes ≈ 60s).
    private let maxActiveNoFaceStrikes = 2

    /// Supplied by `AppEnvironment` so Walk-Away skips/yields whenever App Lock is scanning.
    @ObservationIgnored var isExternalCameraBusy: (() -> Bool)?

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var isSleeping = false
    @ObservationIgnored private var consecutiveActiveNoFaceStrikes = 0
    private(set) var isChecking = false
    @ObservationIgnored private var observerTokens: [(NotificationCenter, NSObjectProtocol)] = []

    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "walkaway")

    init(pipeline: FaceRecognitionPipeline, coordinator: FaceUnlockCoordinator) {
        self.pipeline = pipeline
        self.coordinator = coordinator

        let timer = Timer(timeInterval: checkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerCheckIfNeeded()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let workspace = NSWorkspace.shared.notificationCenter
        let sleepToken = workspace.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSleeping = true
                self?.consecutiveActiveNoFaceStrikes = 0
                self?.cancelCheck()
            }
        }
        let wakeToken = workspace.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSleeping = false
                self?.consecutiveActiveNoFaceStrikes = 0
            }
        }
        observerTokens = [(workspace, sleepToken), (workspace, wakeToken)]
    }

    deinit {
        timer?.invalidate()
        checkTask?.cancel()
        for (center, token) in observerTokens {
            center.removeObserver(token)
        }
    }

    func cancelCheck() {
        checkTask?.cancel()
        checkTask = nil
        camera.stop()
        isChecking = false
    }

    private func triggerCheckIfNeeded() {
        let settings = GlanceSettings.shared
        guard settings.walkAwayAutoLockEnabled,
              !SecurityStateController.shared.isLendingModeActive,
              !isSleeping,
              !isChecking,
              SecureCredentialManager.isSessionUnlocked,
              !LockMonitor.isScreenActuallyLocked(),
              NotchOverlayController.shared.phase == .closed,
              !coordinator.camera.isRunning,
              !(isExternalCameraBusy?() ?? false)
        else { return }

        let allowAnyFace = settings.walkAwayAllowAnyFace
        if !allowAnyFace && FaceEnrollmentStore.shared.activeIdentities.isEmpty {
            return
        }

        checkTask?.cancel()
        checkTask = Task { [weak self] in
            await self?.runPresenceCheck(allowAnyFace: allowAnyFace)
        }
    }

    private func runPresenceCheck(allowAnyFace: Bool) async {
        isChecking = true
        defer {
            camera.stop()
            isChecking = false
        }

        await camera.start()
        guard !Task.isCancelled,
              GlanceSettings.shared.walkAwayAutoLockEnabled,
              !isSleeping,
              !LockMonitor.isScreenActuallyLocked(),
              camera.errorMessage == nil
        else { return }

        let deadline = Date().addingTimeInterval(checkDuration)
        let checkStartedAt = ContinuousClock.now
        let occlusionWarmup: Duration = .milliseconds(600)
        let matchThreshold = coordinator.matchThreshold
        let preparedIdentities = allowAnyFace
            ? []
            : FaceRecognitionPipeline.prepare(FaceEnrollmentStore.shared.activeIdentities)

        var lastProcessedFrameID: UInt64?
        var lastFaceBoundingBox: CGRect?
        var sawAnyFace = false
        var occludedFrames = 0
        var postWarmupFrames = 0
        var unauthorizedStartedAt: ContinuousClock.Instant?
        var unauthorizedSnapshot: CGImage?
        var unauthorizedEmbedding: [Float]?
        var unauthorizedSimilarity: Float = 0

        while Date() < deadline, !Task.isCancelled {
            guard GlanceSettings.shared.walkAwayAutoLockEnabled,
                  !SecurityStateController.shared.isLendingModeActive,
                  !isSleeping,
                  !LockMonitor.isScreenActuallyLocked(),
                  !(isExternalCameraBusy?() ?? false)
            else { return }

            guard let frame = await camera.nextFrame(after: lastProcessedFrameID, timeout: .milliseconds(120)),
                  frame.id != lastProcessedFrameID
            else { continue }
            lastProcessedFrameID = frame.id

            if ContinuousClock.now - checkStartedAt >= occlusionWarmup {
                postWarmupFrames += 1
                let frameImage = frame.image
                let occluded = await Task.detached(priority: .utility) {
                    Self.isCameraOccluded(frameImage)
                }.value
                if occluded {
                    occludedFrames += 1
                } else {
                    occludedFrames = 0
                }
            }

            if allowAnyFace {
                let previousBox = lastFaceBoundingBox
                let detected = await Task.detached(priority: .utility) {
                    try? FaceDetector.detectDominantFaceForUnlock(
                        in: frame.image,
                        preferNear: previousBox,
                        includeDeviceBezel: false
                    )
                }.value
                if detected != nil {
                    // Anyone is present — stop camera immediately and keep unlocked.
                    consecutiveActiveNoFaceStrikes = 0
                    return
                }
                continue
            }

            camera.beginScanFrameProcessing()
            defer { camera.endScanFrameProcessing() }

            let pipeline = self.pipeline
            let previousBox = lastFaceBoundingBox
            let evaluation = await Task.detached(priority: .utility) { () -> UnlockFrameEvaluation? in
                await pipeline.recognizeForUnlock(
                    in: frame,
                    preferNear: previousBox,
                    includeLiveness: false
                )
            }.value

            guard case .evaluated(let result, _) = evaluation else {
                lastFaceBoundingBox = nil
                unauthorizedStartedAt = nil
                continue
            }
            sawAnyFace = true
            lastFaceBoundingBox = result.face.normalizedBoundingBox

            let scored = pipeline.score(result.embedding, against: preparedIdentities)
            if pipeline.bestMatch(in: scored, threshold: matchThreshold) != nil {
                // Owner confirmed — stop camera immediately and keep unlocked.
                consecutiveActiveNoFaceStrikes = 0
                return
            }

            let bestSim = scored.first?.centroidSimilarity ?? 0
            if bestSim < SecurityActivityStore.completelyUnknownSimilarityCeiling {
                unauthorizedSnapshot = frame.image
                unauthorizedEmbedding = result.embedding
                unauthorizedSimilarity = bestSim
                if unauthorizedStartedAt == nil {
                    unauthorizedStartedAt = .now
                }
                if ContinuousClock.now - unauthorizedStartedAt! >= unauthorizedGraceDuration {
                    // Sustained unknown person sitting at the Mac — lock immediately regardless of input activity.
                    Self.log.notice("Walk-away lock triggered: unauthorized person detected (sim=\(bestSim, privacy: .public))")
                    lockMac(
                        reason: "Unauthorized person detected",
                        unauthorizedSimilarity: unauthorizedSimilarity,
                        embedding: unauthorizedEmbedding,
                        snapshot: unauthorizedSnapshot
                    )
                    return
                }
            } else {
                // Near-miss (likely owner in poor lighting/angle) — don't treat as an active stranger takeover.
                unauthorizedStartedAt = nil
            }
        }

        guard !Task.isCancelled,
              GlanceSettings.shared.walkAwayAutoLockEnabled,
              !SecurityStateController.shared.isLendingModeActive,
              !isSleeping,
              !LockMonitor.isScreenActuallyLocked(),
              !(isExternalCameraBusy?() ?? false)
        else { return }

        // Smart Occlusion check: if the webcam lens is physically covered (finger, tape, or slider -> pitch-black
        // or flat zero-detail image across ≥6 post-warmup frames with no face), lock immediately even while typing!
        let sustainedOcclusion = !sawAnyFace && postWarmupFrames >= 6 && occludedFrames >= 6
        if sustainedOcclusion {
            consecutiveActiveNoFaceStrikes = 0
            Self.log.notice("Walk-away lock triggered: webcam covered/occluded (frames=\(occludedFrames, privacy: .public))")
            lockMac(reason: "Camera covered or blocked")
            return
        }

        // 2-Strike Active-Typing rule: 1 missed check while typing gives the owner grace (e.g. leaning down briefly),
        // but 2 consecutive missed checks (~60s) with no face visible locks even if someone is typing off-camera.
        let idleSeconds = Self.secondsSinceLastUserInput()
        if idleSeconds < minimumIdleSecondsForNoFaceLock {
            consecutiveActiveNoFaceStrikes += 1
            if consecutiveActiveNoFaceStrikes < maxActiveNoFaceStrikes {
                Self.log.debug("Walk-away strike \(self.consecutiveActiveNoFaceStrikes, privacy: .public)/\(self.maxActiveNoFaceStrikes, privacy: .public): no face while active (idle=\(Int(idleSeconds), privacy: .public)s)")
                return
            }
            consecutiveActiveNoFaceStrikes = 0
            let reason = sawAnyFace ? "Owner not detected while active" : "No face visible while active"
            Self.log.notice("Walk-away lock triggered on strike 2: \(reason, privacy: .public)")
            lockMac(reason: reason)
            return
        }

        consecutiveActiveNoFaceStrikes = 0
        let reason = sawAnyFace ? "Owner not detected" : "No face detected"
        Self.log.notice("Walk-away lock triggered: \(reason, privacy: .public) (idle=\(Int(idleSeconds), privacy: .public)s)")
        lockMac(reason: reason)
    }

    /// Detects a physically covered/blocked webcam (finger, tape, webcam cover slider) by measuring
    /// luma mean, global standard deviation, and adjacent-pixel edge energy on a fast 32×18 downsample.
    /// A real user sitting in front of a lit MacBook display in a dark room always produces far more
    /// contrast and edge structure than an occluded lens.
    nonisolated static func isCameraOccluded(_ image: CGImage) -> Bool {
        let width = 32, height = 18
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return false }

        let n = Double(width * height)
        var sum = 0.0
        for p in pixels { sum += Double(p) / 255.0 }
        let mean = sum / n

        var varSum = 0.0
        for p in pixels {
            let d = (Double(p) / 255.0) - mean
            varSum += d * d
        }
        let stdDev = (varSum / n).squareRoot()

        var edgeSum = 0.0
        var edgeCount = 0.0
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let v = Double(pixels[row + x]) / 255.0
                if x + 1 < width {
                    edgeSum += abs(v - Double(pixels[row + x + 1]) / 255.0)
                    edgeCount += 1.0
                }
                if y + 1 < height {
                    edgeSum += abs(v - Double(pixels[row + width + x]) / 255.0)
                    edgeCount += 1.0
                }
            }
        }
        let edgeEnergy = edgeCount > 0 ? (edgeSum / edgeCount) : 0.0

        // Case 1: Pitch-black cover / slider / black tape.
        if mean < 0.025 && stdDev < 0.015 {
            return true
        }
        // Case 2: Finger / translucent tape pressed directly on lens (uniform muddy glow, zero real edges).
        if stdDev < 0.018 && edgeEnergy < 0.008 {
            return true
        }
        return false
    }

    private func lockMac(
        reason: String,
        unauthorizedSimilarity: Float? = nil,
        embedding: [Float]? = nil,
        snapshot: CGImage? = nil
    ) {
        coordinator.suppressLockTrigger(for: .seconds(5))
        SecurityActivityStore.shared.recordWalkAwayLock(
            reason: reason,
            unauthorizedSimilarity: unauthorizedSimilarity,
            embedding: embedding,
            modelIdentifier: embedding != nil ? pipeline.embedder.modelIdentifier : nil,
            snapshot: snapshot
        )
        Self.lockScreenImmediately()
    }

    private static func secondsSinceLastUserInput() -> TimeInterval {
        let inputTypes: [CGEventType] = [
            .keyDown,
            .flagsChanged,
            .mouseMoved,
            .leftMouseDown,
            .rightMouseDown,
            .leftMouseDragged,
            .scrollWheel,
        ]
        var shortest: TimeInterval = .greatestFiniteMagnitude
        for type in inputTypes {
            let elapsed = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if elapsed.isFinite && elapsed >= 0 && elapsed < shortest {
                shortest = elapsed
            }
        }
        return shortest
    }

    static func lockScreenImmediately() {
        if glance_lock_screen_immediate() {
            return
        }
        // Fallback if private login framework symbol is unavailable.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        try? process.run()
    }
}
