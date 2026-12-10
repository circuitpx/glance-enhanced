//
//  SecurityStateController.swift
//  glance
//
//  Coordinates runtime security states:
//  - Failed-attempt auto-lockout (pauses Face Unlock after N consecutive failures/spoofs until Touch ID / password)
//  - Lending / Guest Mode with configurable timer (locks private apps + Settings UI, suspends Walk-Away)
//  - Global Panic Lock (1-click immediate lock of all apps, Settings UI, and Mac screen)
//

import Foundation
import Observation
import os

@Observable
@MainActor
final class SecurityStateController {
    static let shared = SecurityStateController()

    // MARK: - Failed-attempt lockout

    private(set) var consecutiveFailures = 0
    private(set) var consecutiveSpoofs = 0
    private(set) var isFaceUnlockLockedOut = false

    // MARK: - Lending / Guest mode

    private(set) var isLendingModeActive = false
    private(set) var lendingEndsAt: Date?
    private(set) var lendingRemainingText = ""

    @ObservationIgnored private var lendingTimer: Timer?
    @ObservationIgnored private weak var lendingAppLockMonitor: AppLockMonitor?
    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "securitystate")

    private init() {}

    deinit {
        lendingTimer?.invalidate()
    }

    // MARK: - Failed-attempt lockout API

    func recordFailure(isSpoof: Bool) {
        guard GlanceSettings.shared.failedAttemptLockoutEnabled else { return }
        consecutiveFailures += 1
        if isSpoof {
            consecutiveSpoofs += 1
        }
        let limit = max(2, GlanceSettings.shared.failedAttemptLockoutLimit)
        if !isFaceUnlockLockedOut, (consecutiveFailures >= limit || consecutiveSpoofs >= 2) {
            isFaceUnlockLockedOut = true
            Self.log.notice("Face Unlock locked out after \(self.consecutiveFailures) failed attempt(s) (\(self.consecutiveSpoofs) spoof)")
        }
    }

    func resetLockout() {
        consecutiveFailures = 0
        consecutiveSpoofs = 0
        isFaceUnlockLockedOut = false
    }

    // MARK: - Lending / Guest mode API

    /// Starts Lending Mode: locks all private apps + Settings UI and suspends Walk-Away Auto-Lock for `minutes`
    /// (`0` means no timer — stays active until manually ended with Touch ID).
    func startLendingMode(minutes: Int, appLockMonitor: AppLockMonitor) {
        lendingTimer?.invalidate()
        lendingTimer = nil
        lendingAppLockMonitor = appLockMonitor

        appLockMonitor.lockAllAppsNow()
        SettingsAuthLock.shared.lockUI()

        isLendingModeActive = true
        if minutes > 0 {
            lendingEndsAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
            updateLendingRemainingText()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickLendingTimer()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            lendingTimer = timer
        } else {
            lendingEndsAt = nil
            lendingRemainingText = "No timer"
        }
        Self.log.notice("Lending Mode started (minutes=\(minutes, privacy: .public))")
    }

    func endLendingMode(appLockMonitor: AppLockMonitor? = nil) {
        guard isLendingModeActive else { return }
        lendingTimer?.invalidate()
        lendingTimer = nil
        isLendingModeActive = false
        lendingEndsAt = nil
        lendingRemainingText = ""

        (appLockMonitor ?? lendingAppLockMonitor)?.lockAllAppsNow()
        lendingAppLockMonitor = nil
        Self.log.notice("Lending Mode ended")
    }

    private func tickLendingTimer() {
        guard isLendingModeActive, let endsAt = lendingEndsAt else { return }
        let remaining = endsAt.timeIntervalSinceNow
        if remaining <= 0 {
            endLendingMode()
            return
        }
        updateLendingRemainingText()
    }

    private func updateLendingRemainingText() {
        guard let endsAt = lendingEndsAt else {
            lendingRemainingText = "No timer"
            return
        }
        let secs = max(0, Int(endsAt.timeIntervalSinceNow.rounded(.up)))
        let mins = secs / 60
        let remSecs = secs % 60
        if mins >= 60 {
            let hrs = mins / 60
            let remMins = mins % 60
            lendingRemainingText = remMins > 0 ? "\(hrs)h \(remMins)m left" : "\(hrs)h left"
        } else if mins > 0 {
            lendingRemainingText = "\(mins)m \(String(format: "%02d", remSecs))s left"
        } else {
            lendingRemainingText = "\(remSecs)s left"
        }
    }

    // MARK: - Global Panic Lock

    /// Instant emergency lockdown: ends Lending Mode, hides & locks all apps, locks Settings UI,
    /// suppresses Face Unlock auto-scan for 10s, and immediately locks the Mac screen.
    func triggerPanicLock(coordinator: FaceUnlockCoordinator, appLockMonitor: AppLockMonitor) {
        if isLendingModeActive {
            endLendingMode(appLockMonitor: appLockMonitor)
        }
        appLockMonitor.lockAllAppsNow()
        SettingsAuthLock.shared.lockUI()
        coordinator.suppressLockTrigger(for: .seconds(10))
        Self.log.notice("Global Panic Lock triggered")
        WalkAwayMonitor.lockScreenImmediately()
    }
}
