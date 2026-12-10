//
//  SettingsAuthLock.swift
//  glance
//
//  Independent UI-level Touch ID / macOS password gate.
//  Decoupled from `SecureCredentialManager` so the Settings UI locks automatically on close,
//  idle, screen lock, or sleep while background Face Unlock and Walk-Away Auto-Lock keep running.
//

import AppKit
import Foundation
import LocalAuthentication
import Observation

@Observable
@MainActor
final class SettingsAuthLock {
    static let shared = SettingsAuthLock()

    /// Whether the Settings window is currently unlocked for viewing/editing.
    /// Always starts `false`; closing Settings, locking the Mac, or 3 min idle resets this to `false`.
    private(set) var isUIUnlocked = false
    /// Prevents stacking multiple concurrent Touch ID sheets.
    private(set) var isAuthenticating = false
    private(set) var lastError: String?

    /// Set true only after Touch ID confirms an intentional Quit or authorized data reset.
    @ObservationIgnored private(set) var isQuitAuthorized = false
    /// Set true when macOS begins shutdown/reboot/logout so Glance never blocks system power-off.
    @ObservationIgnored private(set) var isSystemPoweringOff = false

    @ObservationIgnored private var idleTimer: Timer?
    @ObservationIgnored private var observerTokens: [(NotificationCenter, NSObjectProtocol)] = []
    /// Settings UI auto-relocks after 3 minutes of inactivity if left open.
    private let uiIdleTimeout: TimeInterval = 180

    private init() {
        let workspace = NSWorkspace.shared.notificationCenter
        let sleepToken = workspace.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.lockUI() }
        }
        let powerOffToken = workspace.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.isSystemPoweringOff = true }
        }

        let distributed = DistributedNotificationCenter.default()
        let lockToken = distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.lockUI() }
        }

        observerTokens = [
            (workspace, sleepToken),
            (workspace, powerOffToken),
            (distributed, lockToken),
        ]
    }

    deinit {
        idleTimer?.invalidate()
        for (center, token) in observerTokens {
            center.removeObserver(token)
        }
    }

    /// Stage 1: Unlock the Settings window itself. Does not affect the background Face Unlock session.
    @discardableResult
    func authenticateUI(reason: String = "Unlock Glance settings") async -> Bool {
        if isUIUnlocked {
            touchActivity()
            return true
        }
        guard !isAuthenticating else { return false }
        isAuthenticating = true
        lastError = nil
        defer { isAuthenticating = false }

        let result = await Self.evaluateDeviceOwnerAuth(reason: reason)
        switch result {
        case .success:
            isUIUnlocked = true
            touchActivity()
            return true
        case .failure(let message):
            lastError = message
            return false
        }
    }

    /// Stage 2: Always prompts a fresh Touch ID / Mac password check right before high-risk mutations
    /// (enrolling/deleting faces, changing password, weakening security guards, deleting logs, or quitting).
    @discardableResult
    func authorizeSensitiveAction(reason: String) async -> Bool {
        guard !isAuthenticating else { return false }
        isAuthenticating = true
        lastError = nil
        defer { isAuthenticating = false }

        let result = await Self.evaluateDeviceOwnerAuth(reason: reason)
        switch result {
        case .success:
            if isUIUnlocked { touchActivity() }
            return true
        case .failure(let message):
            lastError = message
            return false
        }
    }

    /// Independent Touch ID / password check dedicated to App Lock challenges.
    /// Does not share `isAuthenticating` with Settings UI prompts so concurrent prompts never falsely cancel each other.
    @discardableResult
    func authorizeAppLock(reason: String) async -> Bool {
        let result = await Self.evaluateDeviceOwnerAuth(reason: reason)
        switch result {
        case .success:
            return true
        case .failure:
            return false
        }
    }

    /// Immediately re-locks the Settings UI while leaving background Face Unlock & Walk-Away active.
    func lockUI() {
        idleTimer?.invalidate()
        idleTimer = nil
        isUIUnlocked = false
        lastError = nil
    }

    /// Used once immediately after first-run onboarding completes so the user isn't prompted twice in a row.
    func grantPostOnboardingAccess() {
        isUIUnlocked = true
        lastError = nil
        touchActivity()
    }

    /// Marks the current termination as Touch-ID-authorized (used by Menu Bar Quit & Clear All Data).
    func authorizeQuit() {
        isQuitAuthorized = true
    }

    /// Extends the UI auto-relock countdown while the owner is actively interacting with Settings.
    func touchActivity() {
        guard isUIUnlocked else { return }
        idleTimer?.invalidate()
        let timer = Timer(timeInterval: uiIdleTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.lockUI() }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private enum AuthResult: Sendable {
        case success
        case failure(String?)
    }

    private nonisolated static func evaluateDeviceOwnerAuth(reason: String) async -> AuthResult {
        let context = LAContext()
        // Never reuse a cached biometric unlock from seconds earlier for sensitive actions.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .success : .failure("Authentication failed.")
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel:
                return .failure(nil)
            default:
                return .failure(error.localizedDescription)
            }
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}
