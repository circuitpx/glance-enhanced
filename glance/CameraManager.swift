//
//  CameraManager.swift
//  glance
//
//  Owns the AVCaptureSession and publishes the newest camera frame as a CGImage. Runs entirely on-device.
//
//  Also keeps the session alive across sleep, runtime errors and device reconnects. After a deep sleep (mostly on Intel
//  Macs, where the FaceTime camera is a USB device that re-enumerates) the old `AVCaptureDeviceInput` is dead but keeps
//  the same `uniqueID`, and the session can still report `isRunning` while delivering nothing. See `recover(reason:)`.
//

@preconcurrency import AVFoundation
import AppKit
import CoreImage
import Observation
import os

enum CameraPermission {
    case notDetermined
    case granted
    case denied
}

/// `source` is a `CIImage` — a lazy recipe, not rendered pixels — so holding onto it costs nothing until `renderCrop` uses it.
struct CameraFrame {
    let id: UInt64
    let image: CGImage
    let source: CIImage
    let sourceSize: CGSize
}

/// A native-resolution crop plus the region of the working frame (`CameraFrame.image`, top-left origin) it covers,
/// so points measured on the working frame — face landmarks — can be placed on the crop's pixels.
nonisolated struct RenderedCrop {
    let image: CGImage
    let workingRect: CGRect

    func cropPoint(fromWorking point: CGPoint) -> CGPoint {
        guard workingRect.width > 0, workingRect.height > 0 else { return .zero }
        return CGPoint(
            x: (point.x - workingRect.minX) * CGFloat(image.width) / workingRect.width,
            y: (point.y - workingRect.minY) * CGFloat(image.height) / workingRect.height
        )
    }

    func cropRect(fromWorking rect: CGRect) -> CGRect {
        let origin = cropPoint(fromWorking: rect.origin)
        let far = cropPoint(fromWorking: CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: origin.x, y: origin.y, width: far.x - origin.x, height: far.y - origin.y)
    }
}

@Observable
@MainActor
final class CameraManager: NSObject {
    private(set) var permission: CameraPermission = .notDetermined
    private(set) var isRunning: Bool = false
    private(set) var currentFrame: CameraFrame?
    private(set) var errorMessage: String?

    /// Exposed read-only so `CameraPreviewView` can attach a preview layer to the same session.
    let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.jonathan.glance.camera.session")

    /// Handed to the delegate outside the actor; only ever touched via `Task { @MainActor ... }`.
    private let framePublisher = FramePublisher()

    /// `nonisolated` so the device swap running on `sessionQueue` can log too.
    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "camera")

    // MARK: Recovery state

    /// What the caller asked for, independent of what the hardware is doing. Recovery only ever restarts toward this.
    @ObservationIgnored private var wantsRunning = false
    /// Bumped by every `stop()`; async work started before a stop compares against it and bails.
    @ObservationIgnored private var runGeneration = 0
    /// The current input can't be trusted: the Mac slept, the session hit a runtime error, or the device disconnected.
    /// Forces a fresh `AVCaptureDeviceInput` even when the resolved device has the same `uniqueID`.
    @ObservationIgnored private var inputIsStale = false
    @ObservationIgnored private var lastFrameAt: ContinuousClock.Instant?
    /// When `startRunning()` last returned (it blocks for a while on some Intel cameras), so the watchdog only times the
    /// sensor's warm-up, never a start that is still in progress. nil while a start is pending.
    @ObservationIgnored private var sessionStartedAt: ContinuousClock.Instant?
    /// Reset by a delivered frame, a new `start()`, a wake or a reconnect, so only back-to-back failures count.
    @ObservationIgnored private var recoveryAttempts = 0
    @ObservationIgnored private var isRecovering = false
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var observerTokens: [(NotificationCenter, NSObjectProtocol)] = []

    /// Covers the first frame and any later stall: tighter 1.2s on Apple Silicon built-in cameras for fast deep-sleep
    /// self-recovery, keeping 3.0s on Intel/external USB webcams whose sensors warm up more slowly.
    private var activeFrameTimeout: Duration {
        #if arch(arm64)
        if currentInput?.device.deviceType == .builtInWideAngleCamera {
            return .milliseconds(1200)
        }
        #endif
        return .seconds(3)
    }

    private var isUsingAppleSiliconBuiltInCamera: Bool {
        #if arch(arm64)
        return currentInput?.device.deviceType == .builtInWideAngleCamera
        #else
        return false
        #endif
    }

    /// Signals `FramePublisher` that an active scan loop is busy processing the current frame so incoming 30fps
    /// `captureOutput` callbacks skip wasted `CIContext.createCGImage` readbacks until the scan finishes.
    /// Always pair with `endScanFrameProcessing()` inside a `defer` block.
    func beginScanFrameProcessing() {
        framePublisher.beginScanBusy()
    }

    func endScanFrameProcessing() {
        framePublisher.endScanBusy()
    }
    private let maxRecoveryAttempts = 3
    /// Right after a deep-sleep wake the camera can still be re-enumerating, so "no device" is often only briefly true.
    private let deviceWaitAttempts = 4
    private let deviceWaitInterval: Duration = .milliseconds(500)
    /// Formats that can't sustain this are stills-oriented (e.g. a Logitech C920's 2304×1536 tops out at 2 fps).
    private let minimumFormatFrameRate: Float64 = 15
    /// Cameras whose highest-resolution format produced no frames — they get a conservative ≤1080p format from then on.
    /// Some webcams list formats they can't stream over the current link (a 4K mode behind a USB 2 hub). Set explicitly
    /// rather than left to the preset, since the device would otherwise keep the format that failed.
    @ObservationIgnored private var formatOverrideFailedDeviceIDs: Set<String> = []
    @ObservationIgnored private var currentInputUsesCustomFormat = false
    /// The device swap in flight, if any. A wake recovery and a fresh `start()` can both reach `reconcileDevice` at once;
    /// the second waits this out, so neither removes the other's input or leaves `currentInput` naming the wrong one.
    @ObservationIgnored private var deviceSwap: Task<Bool, Never>?
    @ObservationIgnored private var deviceSwapCount = 0
    /// In-flight `start()` task so a pre-warmed lock/wake start and the subsequent `runScanCycle()` join cleanly.
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// Continuations waiting for the next freshly published frame — eliminates 20ms polling latency in the scan loop.
    @ObservationIgnored private var frameWaiters: [UUID: CheckedContinuation<CameraFrame?, Never>] = [:]

    override init() {
        super.init()
        framePublisher.owner = self
        observeSessionAndSystemEvents()
    }

    deinit {
        for (center, token) in observerTokens {
            center.removeObserver(token)
        }
    }

    /// Fire-and-forget pre-warm so camera sensor wake-up overlaps lock-screen entrance animations.
    func prewarm() {
        guard !isRunning || inputIsStale, startTask == nil else { return }
        Task { [weak self] in
            await self?.start()
        }
    }

    func start() async {
        // Already running cleanly on a fresh input — nothing to restart.
        if isRunning, wantsRunning, !inputIsStale, currentInput != nil, errorMessage == nil {
            return
        }
        // Coalesce concurrent starts (e.g. prewarm() followed by runScanCycle() 100ms later).
        if let existing = startTask {
            await existing.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performStart()
        }
        startTask = task
        await task.value
        if startTask == task {
            startTask = nil
        }
    }

    private func performStart() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            permission = .granted
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permission = granted ? .granted : .denied
        default:
            permission = .denied
        }

        guard permission == .granted else {
            errorMessage = "Camera access not granted (status: \(describe(status))). " +
                (status == .restricted
                    ? "macOS reports this as *restricted* — not a simple user denial. This usually means Screen Time content restrictions or an MDM/profile policy is blocking camera access for this app; toggling it in System Settings > Privacy & Security > Camera won't help until that restriction is lifted."
                    : "Enable it in System Settings > Privacy & Security > Camera. If glance isn't listed there, quit the app, run `tccutil reset Camera com.jonathan.glance` in Terminal, then relaunch so macOS asks again.")
            return
        }

        errorMessage = nil
        wantsRunning = true
        recoveryAttempts = 0
        let generation = runGeneration
        await configureSessionIfNeeded()
        guard generation == runGeneration else { return }

        // A session left running on a dead input (e.g. across sleep) must really stop before the input is swapped —
        // otherwise `startRunning()` sees `isRunning` and does nothing, which is the "notch scans, light stays off" bug.
        if inputIsStale {
            await stopSessionOnQueue()
            guard generation == runGeneration else { return }
        }

        await attachDevice(generation: generation)
        guard generation == runGeneration, currentInput != nil else { return }

        startSessionOnQueue()
        isRunning = true
        startWatchdog()
    }

    func stop() {
        wantsRunning = false
        runGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        sessionQueue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
        }
        isRunning = false
        currentFrame = nil
        lastFrameAt = nil
        sessionStartedAt = nil
        resumeFrameWaiters(with: nil)
    }

    /// Suspends until a frame newer than `lastID` is published, or `timeout` elapses / the camera stops.
    func nextFrame(after lastID: UInt64?, timeout: Duration = .milliseconds(80)) async -> CameraFrame? {
        if let frame = currentFrame, frame.id != lastID {
            return frame
        }
        guard wantsRunning else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let frame = self.currentFrame, frame.id != lastID {
                    continuation.resume(returning: frame)
                    return
                }
                guard self.wantsRunning else {
                    continuation.resume(returning: nil)
                    return
                }
                self.frameWaiters[waiterID] = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.cancelFrameWaiter(waiterID)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelFrameWaiter(waiterID)
            }
        }
    }

    private func cancelFrameWaiter(_ id: UUID) {
        frameWaiters.removeValue(forKey: id)?.resume(returning: nil)
    }

    private func resumeFrameWaiters(with frame: CameraFrame?) {
        guard !frameWaiters.isEmpty else { return }
        let waiters = frameWaiters.values
        frameWaiters.removeAll(keepingCapacity: true)
        for continuation in waiters {
            continuation.resume(returning: frame)
        }
    }

    private func describe(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    private var isConfigured = false
    private var currentInput: AVCaptureDeviceInput?

    /// Every session change runs on `sessionQueue`, never the main thread: configuring a capture session (and above all
    /// opening a device, see `swapInput(to:)`) can block for tens to hundreds of ms, and a scan starts right as the notch
    /// animates in — on the main thread that work dropped frames from the animation.
    private func configureSessionIfNeeded() async {
        guard !isConfigured else { return }
        isConfigured = true

        await onSessionQueue { [session, videoOutput, framePublisher, sessionQueue] in
            session.beginConfiguration()
            // `.high` doesn't guarantee the sensor's max resolution; macOS (unlike iOS) doesn't fight an explicitly-set
            // `activeFormat`, so leaving this at `.high` and locking the format separately below is sufficient.
            session.sessionPreset = .high

            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(framePublisher, queue: sessionQueue)
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
            }

            session.commitConfiguration()
        }
    }

    /// Runs `work` on `sessionQueue` and waits for it. Session work is serialized there, so anything queued after this
    /// (a start, a stop, another swap) sees its result.
    private func onSessionQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    /// Retries a missing device only when the input went stale, since that's when the camera may still be reappearing.
    /// A Mac that simply has no camera gets its error right away.
    private func attachDevice(generation: Int) async {
        var attempt = 1
        while true {
            let device = await CameraDeviceCatalog.resolveDeviceForCapture(allowFastPath: attempt == 1)
            guard generation == runGeneration else { return }
            if let device, await reconcileDevice(device) { return }
            guard inputIsStale, attempt < deviceWaitAttempts else {
                errorMessage = "No camera device found."
                return
            }
            attempt += 1
            try? await Task.sleep(for: deviceWaitInterval)
            guard generation == runGeneration else { return }
        }
    }

    /// Called on every `start()` so a camera preference change in Settings takes effect without an app restart, and on
    /// every recovery. Returns whether a usable input is attached.
    private func reconcileDevice(_ device: AVCaptureDevice) async -> Bool {
        // The swap's own task clears `deviceSwap` before it completes, so this can't spin on a finished swap.
        while let inFlight = deviceSwap {
            _ = await inFlight.value
        }
        guard CameraDeviceCatalog.isUsable(device) else { return false }
        if let currentInput, !inputIsStale, CameraDeviceCatalog.isUsable(currentInput.device),
           currentInput.device.uniqueID == device.uniqueID {
            return true
        }

        deviceSwapCount &+= 1
        let token = deviceSwapCount
        let swap = Task { () -> Bool in
            let attached = await self.swapInput(to: device)
            if self.deviceSwapCount == token { self.deviceSwap = nil }
            return attached
        }
        deviceSwap = swap
        return await swap.value
    }

    /// Replaces the session's input with a fresh one for `device`. The AVFoundation work happens on `sessionQueue`; only
    /// the bookkeeping happens here.
    private func swapInput(to device: AVCaptureDevice) async -> Bool {
        Self.log.notice("Opening camera \(device.localizedName, privacy: .public) (\(device.deviceType.rawValue, privacy: .public))")
        currentInput = nil
        currentInputUsesCustomFormat = false
        let conservativeFormat = formatOverrideFailedDeviceIDs.contains(device.uniqueID)
        let minimumFrameRate = minimumFormatFrameRate

        let swap = await onSessionQueue { [session] in
            Self.replaceInput(
                of: session, with: device,
                conservativeFormat: conservativeFormat, minimumFrameRate: minimumFrameRate
            )
        }

        currentInput = swap.input
        currentInputUsesCustomFormat = swap.usesCustomFormat
        guard currentInput != nil else { return false }
        inputIsStale = false
        // Anything captured on the old input predates whatever made it stale (often a sleep), so it mustn't be scanned.
        currentFrame = nil
        return true
    }

    /// What a swap on `sessionQueue` produced — the only way its AVFoundation objects cross back to the main actor.
    private struct InputSwap: @unchecked Sendable {
        let input: AVCaptureDeviceInput?
        let usesCustomFormat: Bool
    }

    /// Runs on `sessionQueue`. Removes every existing input rather than a remembered one, so the session always ends up
    /// with exactly the input this swap attached.
    private nonisolated static func replaceInput(
        of session: AVCaptureSession,
        with device: AVCaptureDevice,
        conservativeFormat: Bool,
        minimumFrameRate: Float64
    ) -> InputSwap {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for input in session.inputs {
            session.removeInput(input)
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                log.error("Session refused input for \(device.localizedName, privacy: .public)")
                return InputSwap(input: nil, usesCustomFormat: false)
            }
            session.addInput(input)
            let usesCustomFormat = selectCaptureFormat(
                for: device, conservative: conservativeFormat, minimumFrameRate: minimumFrameRate
            )
            return InputSwap(input: input, usesCustomFormat: usesCustomFormat)
        } catch {
            log.error("Couldn't open \(device.localizedName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return InputSwap(input: nil, usesCustomFormat: false)
        }
    }

    /// Prefers a fast 30fps 720p-1080p stream so the sensor warms up quickly and delivers ~33ms frame cadence while
    /// preserving ample native pixels for the glare crop (`maxEdge = 288`). Falls back to the highest streamable format.
    private nonisolated static func selectCaptureFormat(
        for device: AVCaptureDevice, conservative: Bool, minimumFrameRate: Float64
    ) -> Bool {
        func bestResolution(in formats: [AVCaptureDevice.Format]) -> AVCaptureDevice.Format? {
            formats.max { lhs, rhs in
                let l = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
                let r = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
                return Int(l.width) * Int(l.height) < Int(r.width) * Int(r.height)
            }
        }

        let fastHD = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let longEdge = max(dimensions.width, dimensions.height)
            guard longEdge >= 720, longEdge <= 1920 else { return false }
            return format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29.5 }
        }

        let chosen: AVCaptureDevice.Format?
        if let preferred = bestResolution(in: fastHD) {
            chosen = preferred
        } else {
            let minRate = conservative ? 24 : minimumFrameRate
            let streamable = device.formats.filter { format in
                if conservative {
                    let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                    guard max(dimensions.width, dimensions.height) <= 1920 else { return false }
                }
                return format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= minRate }
            }
            chosen = bestResolution(in: streamable)
        }

        guard let best = chosen else { return false }
        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            device.unlockForConfiguration()
            return !conservative
        } catch {
            // Not fatal: the preset's default format still works, just at a lower resolution for spoof-cue crops.
            log.error("Couldn't select a high-resolution format: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: Session lifecycle

    private func startSessionOnQueue() {
        sessionStartedAt = nil
        lastFrameAt = nil
        let generation = runGeneration
        sessionQueue.async { [weak self, session] in
            if !session.isRunning {
                session.startRunning()
            }
            Task { @MainActor [weak self] in
                guard let self, generation == self.runGeneration else { return }
                self.sessionStartedAt = .now
            }
        }
    }

    /// Awaitable so a rebuild can be sure the session has actually stopped before swapping its input.
    private func stopSessionOnQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [session] in
                if session.isRunning {
                    session.stopRunning()
                }
                continuation.resume()
            }
        }
    }

    /// A session can look healthy and still deliver nothing (a dead input after wake, a stall the system never reports),
    /// so frame arrival is the only signal trusted here.
    private func startWatchdog() {
        watchdogTask?.cancel()
        let generation = runGeneration
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.wantsRunning, generation == self.runGeneration else { return }
                guard !self.isRecovering, let reference = self.lastFrameAt ?? self.sessionStartedAt else { continue }
                if ContinuousClock.now - reference >= self.activeFrameTimeout {
                    let neverDelivered = self.lastFrameAt == nil
                    if neverDelivered { self.distrustCustomFormatIfExternal() }
                    self.recover(reason: neverDelivered ? "no frames since start" : "frames stopped arriving")
                }
            }
        }
    }

    /// A webcam that never delivers a frame on its custom format may not be able to stream it; built-in cameras always can,
    /// and they're the ones a dead input after wake affects, so they keep their high-resolution format.
    private func distrustCustomFormatIfExternal() {
        guard currentInputUsesCustomFormat, let device = currentInput?.device,
              device.deviceType != .builtInWideAngleCamera else { return }
        formatOverrideFailedDeviceIDs.insert(device.uniqueID)
        Self.log.notice("No frames from \(device.localizedName, privacy: .public) on its custom format; using its default format from now on")
    }

    /// Tears the session down to a fresh input and restarts it — the in-process equivalent of relaunching the app.
    private func recover(reason: String) {
        inputIsStale = true
        guard wantsRunning, !isRecovering else { return }
        guard recoveryAttempts < maxRecoveryAttempts else {
            guard watchdogTask != nil else { return }
            Self.log.error("Camera still not delivering frames after \(self.maxRecoveryAttempts) restarts (\(reason, privacy: .public)); giving up until the next start")
            errorMessage = "The camera stopped responding. Try again, or quit and reopen glance."
            watchdogTask?.cancel()
            watchdogTask = nil
            return
        }
        recoveryAttempts += 1
        isRecovering = true
        Self.log.notice("Restarting camera session (\(reason, privacy: .public)), attempt \(self.recoveryAttempts)")

        let generation = runGeneration
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRecovering = false }
            await self.stopSessionOnQueue()
            guard self.wantsRunning, generation == self.runGeneration else { return }
            await self.attachDevice(generation: generation)
            guard self.wantsRunning, generation == self.runGeneration else { return }
            guard self.currentInput != nil else {
                // No device came back yet: the next attempt waits a full timeout rather than firing on the next tick.
                self.sessionStartedAt = .now
                return
            }
            self.errorMessage = nil
            self.startSessionOnQueue()
        }
    }

    // MARK: Events

    private func observeSessionAndSystemEvents() {
        let center = NotificationCenter.default
        observe(center, AVCaptureSession.runtimeErrorNotification, object: session) { manager, note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Self.log.error("Session runtime error: \(error?.localizedDescription ?? "unknown", privacy: .public) (\(error?.code ?? 0))")
            manager.recover(reason: "runtime error")
        }
        observe(center, AVCaptureSession.wasInterruptedNotification, object: session) { _, _ in
            // Usually followed by `interruptionEnded`; if not, the watchdog notices the missing frames.
            Self.log.notice("Session interrupted")
        }
        observe(center, AVCaptureSession.interruptionEndedNotification, object: session) { manager, _ in
            Self.log.notice("Session interruption ended")
            guard manager.wantsRunning, !manager.isRecovering else { return }
            manager.startSessionOnQueue()
        }
        observe(center, AVCaptureDevice.wasDisconnectedNotification, object: nil) { manager, note in
            guard let device = note.object as? AVCaptureDevice,
                  device.uniqueID == manager.currentInput?.device.uniqueID else { return }
            Self.log.notice("Camera disconnected: \(device.localizedName, privacy: .public)")
            manager.recover(reason: "device disconnected")
        }
        observe(center, AVCaptureDevice.wasConnectedNotification, object: nil) { manager, _ in
            guard manager.wantsRunning else { return }
            let inputIsDead = manager.currentInput.map { !$0.device.isConnected } ?? true
            guard manager.inputIsStale || inputIsDead else { return }
            // A reconnect is new information, so it earns a fresh set of attempts.
            manager.recoveryAttempts = 0
            manager.recover(reason: "device reconnected")
        }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification, object: nil) { manager, _ in
            // Stop the hardware now so nothing comes back from sleep claiming to be running, and drop the last frame so
            // a pre-sleep image can't be scanned after wake. On Apple Silicon built-in cameras we keep the AVCaptureDeviceInput
            // attached instead of tearing it down/rebuilding on every wake (saves 150-400 ms); the 1.2s frame watchdog
            // still rebuilds automatically if macOS deep sleep ever stalls the ISP.
            if !manager.isUsingAppleSiliconBuiltInCamera {
                manager.inputIsStale = true
            }
            manager.currentFrame = nil
            manager.lastFrameAt = nil
            manager.sessionQueue.async { [session = manager.session] in
                if session.isRunning {
                    session.stopRunning()
                }
            }
        }
        observe(workspace, NSWorkspace.didWakeNotification, object: nil) { manager, _ in
            if !manager.isUsingAppleSiliconBuiltInCamera {
                manager.inputIsStale = true
            }
            guard manager.wantsRunning else { return }
            manager.recoveryAttempts = 0
            if manager.isUsingAppleSiliconBuiltInCamera {
                manager.startSessionOnQueue()
            } else {
                manager.recover(reason: "system wake")
            }
        }
    }

    private func observe(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        object: AnyObject?,
        handler: @escaping @MainActor (CameraManager, Notification) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self, note)
            }
        }
        observerTokens.append((center, token))
    }

    fileprivate func publish(frame: CameraFrame) {
        // A frame already in flight when `stop()` ran would otherwise reappear after it.
        guard wantsRunning else { return }
        currentFrame = frame
        lastFrameAt = .now
        resumeFrameWaiters(with: frame)
        if recoveryAttempts > 0 {
            Self.log.notice("Camera recovered after \(self.recoveryAttempts) restart(s)")
            recoveryAttempts = 0
            errorMessage = nil
        }
    }

    /// Renders a native-resolution crop of `imageRect` from `frame.source`, for spoof-cue extraction which
    /// needs pixel detail (screen texture, moiré, gloss) the downscaled working frame throws away.
    nonisolated static func renderCrop(from frame: CameraFrame, imageRect: CGRect, maxEdge: CGFloat = 288) -> RenderedCrop? {
        let workingWidth = CGFloat(frame.image.width)
        let workingHeight = CGFloat(frame.image.height)
        guard workingWidth > 0, workingHeight > 0 else { return nil }
        let scaleX = frame.sourceSize.width / workingWidth
        let scaleY = frame.sourceSize.height / workingHeight

        // Expand ~1.3x so the jawline and forehead aren't clipped where Vision's box runs tight. The glare cue
        // then masks back down to the face oval, so the extra background here is never measured.
        let expanded = imageRect.insetBy(dx: -imageRect.width * 0.15, dy: -imageRect.height * 0.15)

        // Flip from `imageRect`'s top-left/y-down space to Core Image's bottom-left/y-up (reverse of FaceDetector.convertToImageSpace).
        let nativeX = expanded.origin.x * scaleX
        let nativeWidth = expanded.width * scaleX
        let nativeHeight = expanded.height * scaleY
        let nativeY = frame.sourceSize.height - (expanded.origin.y + expanded.height) * scaleY
        var nativeRect = CGRect(x: nativeX, y: nativeY, width: nativeWidth, height: nativeHeight)

        let sourceExtent = CGRect(origin: .zero, size: frame.sourceSize)
        nativeRect = nativeRect.intersection(sourceExtent)
        guard !nativeRect.isEmpty else { return nil }

        var cropped = frame.source.cropped(to: nativeRect)
            .transformed(by: CGAffineTransform(translationX: -nativeRect.minX, y: -nativeRect.minY))
        let longEdge = max(nativeRect.width, nativeRect.height)
        if longEdge > maxEdge {
            let scale = maxEdge / longEdge
            cropped = cropped.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        guard let image = cropRenderContext.createCGImage(cropped, from: cropped.extent) else { return nil }

        // Back to working-frame space, after clipping to the frame edge, so landmarks map onto the crop exactly.
        let workingRect = CGRect(
            x: nativeRect.minX / scaleX,
            y: (frame.sourceSize.height - nativeRect.maxY) / scaleY,
            width: nativeRect.width / scaleX,
            height: nativeRect.height / scaleY
        )
        return RenderedCrop(image: image, workingRect: workingRect)
    }

    /// `CIContext` is expensive to create and safe to reuse concurrently. Explicitly `nonisolated` since a `static let`
    /// on this `@MainActor` class would otherwise be main-actor-isolated, which the `nonisolated renderCrop` can't touch.
    private nonisolated static let cropRenderContext = CameraManager.makeBackgroundCIContext()

    /// Full-priority GPU CIContext without intermediate caching — fast frame downscales and crops on Apple Silicon.
    nonisolated static func makeBackgroundCIContext() -> CIContext {
        CIContext(options: [
            .cacheIntermediates: false,
            .useSoftwareRenderer: false,
        ])
    }

    /// Sample-buffer callbacks arrive on `sessionQueue`, off the main actor; this delegate converts there, then hops back.
    /// Explicitly `nonisolated` (the project defaults to the main actor) since it's handed to the output on `sessionQueue`
    /// and called there. `@unchecked Sendable`: its mutable state is only touched on `sessionQueue`, and `owner` once at init.
    private nonisolated final class FramePublisher: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        weak var owner: CameraManager?
        private let ciContext = CameraManager.makeBackgroundCIContext()
        /// Detection only needs a modest resolution; the live preview renders from the capture session directly and
        /// is unaffected. The undownscaled `source` is kept alongside for callers needing native pixels (`renderCrop`).
        private let maxLongEdge: CGFloat = 640
        private var nextFrameID: UInt64 = 0
        /// Lock-protected depth counter so `captureOutput` skips `CIContext.createCGImage` while a scan loop is actively
        /// running Vision/Core ML on the previous frame (prevents wasted 30fps GPU->CPU readbacks on M1 Air).
        private let busyLock = OSAllocatedUnfairLock(initialState: 0)

        func beginScanBusy() {
            busyLock.withLock { $0 += 1 }
        }

        func endScanBusy() {
            busyLock.withLock { $0 = max(0, $0 - 1) }
        }

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
            if busyLock.withLock({ $0 > 0 }) {
                return
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let sourceImage = CIImage(cvPixelBuffer: pixelBuffer)
            let sourceExtent = sourceImage.extent
            var ciImage = sourceImage
            let longEdge = max(ciImage.extent.width, ciImage.extent.height)
            if longEdge > maxLongEdge {
                let scale = maxLongEdge / longEdge
                ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }

            nextFrameID &+= 1
            let frame = CameraFrame(
                id: nextFrameID,
                image: cgImage,
                source: sourceImage,
                sourceSize: sourceExtent.size
            )

            Task { @MainActor [weak owner] in
                owner?.publish(frame: frame)
            }
        }
    }
}
