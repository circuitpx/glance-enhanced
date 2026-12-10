//
//  SecurityPolicyVault.swift
//  glance
//
//  Persists an AES-256-GCM encrypted copy of critical security settings (`policy.enc`)
//  under Glance's Keychain-protected session key. On session unlock, verifies `UserDefaults`
//  against the encrypted vault and automatically restores any setting tampered with externally
//  (e.g. via `defaults write` in Terminal).
//

import CryptoKit
import Foundation
import os

private nonisolated struct ProtectedSecurityPolicy: Codable, Equatable, Sendable {
    let isFaceUnlockEnabled: Bool
    let matchThreshold: Float
    let livenessChecksEnabled: Bool
    let livenessMode: String
    let requireOpenEyes: Bool
    let requireAttention: Bool
    let walkAwayAutoLockEnabled: Bool
    let walkAwayAllowAnyFace: Bool
    let securitySnapshotsEnabled: Bool
    let securityAlertsEnabled: Bool
    let falseEntryNotificationsEnabled: Bool
    let appLockEnabled: Bool
    let appLockEdgeLightEnabled: Bool
    let lockedApps: [LockedAppEntry]
    let appLockRelockPolicy: String
    let keepAliveWatchdogEnabled: Bool
    let builtInCameraOnly: Bool
    let defaultCameraID: String?
    let builtInDisplayCameraID: String?
    let externalDisplayCameraID: String?
    let placesEnabled: Bool
    let trustedNetworks: [TrustedNetwork]
    let trustedLocations: [TrustedLocation]
    let failedAttemptLockoutEnabled: Bool
    let failedAttemptLockoutLimit: Int
    let lendingDurationMinutes: Int

    init(
        isFaceUnlockEnabled: Bool,
        matchThreshold: Float,
        livenessChecksEnabled: Bool,
        livenessMode: String,
        requireOpenEyes: Bool,
        requireAttention: Bool,
        walkAwayAutoLockEnabled: Bool,
        walkAwayAllowAnyFace: Bool,
        securitySnapshotsEnabled: Bool,
        securityAlertsEnabled: Bool,
        falseEntryNotificationsEnabled: Bool,
        appLockEnabled: Bool,
        appLockEdgeLightEnabled: Bool,
        lockedApps: [LockedAppEntry],
        appLockRelockPolicy: String,
        keepAliveWatchdogEnabled: Bool,
        builtInCameraOnly: Bool,
        defaultCameraID: String?,
        builtInDisplayCameraID: String?,
        externalDisplayCameraID: String?,
        placesEnabled: Bool,
        trustedNetworks: [TrustedNetwork],
        trustedLocations: [TrustedLocation],
        failedAttemptLockoutEnabled: Bool,
        failedAttemptLockoutLimit: Int,
        lendingDurationMinutes: Int
    ) {
        self.isFaceUnlockEnabled = isFaceUnlockEnabled
        self.matchThreshold = matchThreshold
        self.livenessChecksEnabled = livenessChecksEnabled
        self.livenessMode = livenessMode
        self.requireOpenEyes = requireOpenEyes
        self.requireAttention = requireAttention
        self.walkAwayAutoLockEnabled = walkAwayAutoLockEnabled
        self.walkAwayAllowAnyFace = walkAwayAllowAnyFace
        self.securitySnapshotsEnabled = securitySnapshotsEnabled
        self.securityAlertsEnabled = securityAlertsEnabled
        self.falseEntryNotificationsEnabled = falseEntryNotificationsEnabled
        self.appLockEnabled = appLockEnabled
        self.appLockEdgeLightEnabled = appLockEdgeLightEnabled
        self.lockedApps = lockedApps
        self.appLockRelockPolicy = appLockRelockPolicy
        self.keepAliveWatchdogEnabled = keepAliveWatchdogEnabled
        self.builtInCameraOnly = builtInCameraOnly
        self.defaultCameraID = defaultCameraID
        self.builtInDisplayCameraID = builtInDisplayCameraID
        self.externalDisplayCameraID = externalDisplayCameraID
        self.placesEnabled = placesEnabled
        self.trustedNetworks = trustedNetworks
        self.trustedLocations = trustedLocations
        self.failedAttemptLockoutEnabled = failedAttemptLockoutEnabled
        self.failedAttemptLockoutLimit = failedAttemptLockoutLimit
        self.lendingDurationMinutes = lendingDurationMinutes
    }

    /// Backwards-compatible decoding so earlier `policy.enc` files upgrade seamlessly to v1.12.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isFaceUnlockEnabled = try c.decode(Bool.self, forKey: .isFaceUnlockEnabled)
        matchThreshold = try c.decode(Float.self, forKey: .matchThreshold)
        livenessChecksEnabled = try c.decode(Bool.self, forKey: .livenessChecksEnabled)
        livenessMode = try c.decode(String.self, forKey: .livenessMode)
        requireOpenEyes = try c.decode(Bool.self, forKey: .requireOpenEyes)
        requireAttention = try c.decode(Bool.self, forKey: .requireAttention)
        walkAwayAutoLockEnabled = try c.decode(Bool.self, forKey: .walkAwayAutoLockEnabled)
        walkAwayAllowAnyFace = try c.decode(Bool.self, forKey: .walkAwayAllowAnyFace)
        securitySnapshotsEnabled = try c.decode(Bool.self, forKey: .securitySnapshotsEnabled)
        securityAlertsEnabled = try c.decode(Bool.self, forKey: .securityAlertsEnabled)
        falseEntryNotificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .falseEntryNotificationsEnabled) ?? false
        appLockEnabled = try c.decodeIfPresent(Bool.self, forKey: .appLockEnabled) ?? false
        appLockEdgeLightEnabled = try c.decodeIfPresent(Bool.self, forKey: .appLockEdgeLightEnabled) ?? true
        lockedApps = try c.decodeIfPresent([LockedAppEntry].self, forKey: .lockedApps) ?? []
        appLockRelockPolicy = try c.decodeIfPresent(String.self, forKey: .appLockRelockPolicy) ?? AppLockRelockPolicy.onQuitOnly.rawValue
        keepAliveWatchdogEnabled = try c.decodeIfPresent(Bool.self, forKey: .keepAliveWatchdogEnabled) ?? false
        builtInCameraOnly = try c.decodeIfPresent(Bool.self, forKey: .builtInCameraOnly) ?? true
        defaultCameraID = try c.decodeIfPresent(String.self, forKey: .defaultCameraID)
        builtInDisplayCameraID = try c.decodeIfPresent(String.self, forKey: .builtInDisplayCameraID)
        externalDisplayCameraID = try c.decodeIfPresent(String.self, forKey: .externalDisplayCameraID)
        placesEnabled = try c.decodeIfPresent(Bool.self, forKey: .placesEnabled) ?? false
        trustedNetworks = try c.decodeIfPresent([TrustedNetwork].self, forKey: .trustedNetworks) ?? []
        trustedLocations = try c.decodeIfPresent([TrustedLocation].self, forKey: .trustedLocations) ?? []
        failedAttemptLockoutEnabled = try c.decodeIfPresent(Bool.self, forKey: .failedAttemptLockoutEnabled) ?? true
        failedAttemptLockoutLimit = try c.decodeIfPresent(Int.self, forKey: .failedAttemptLockoutLimit) ?? 5
        lendingDurationMinutes = try c.decodeIfPresent(Int.self, forKey: .lendingDurationMinutes) ?? 15
    }
}

@MainActor
enum SecurityPolicyVault {
    nonisolated private static let policyFileURL: URL = {
        SecurityActivityStore.coreFolderURL.appendingPathComponent("policy.enc")
    }()
    nonisolated private static let keychainSealAccount = "security-policy-seal-v1"

    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "policyvault")

    /// True while restoring verified values into `GlanceSettings`, preventing recursive saves.
    private(set) static var isRestoring = false

    /// Encrypts and writes the current critical security settings to `policy.enc` and records its
    /// SHA-256 seal in the macOS Keychain so deleting or rolling back `policy.enc` is detected.
    /// No-op while the session is locked or during a restore pass.
    static func saveCurrentPolicy() {
        guard !isRestoring, SecureCredentialManager.isSessionUnlocked else { return }
        let policy = currentSnapshot()
        Task.detached(priority: .utility) {
            do {
                let plaintext = try JSONEncoder().encode(policy)
                let ciphertext = try SecureCredentialManager.encrypt(plaintext)
                try FileManager.default.createDirectory(
                    at: SecurityActivityStore.coreFolderURL,
                    withIntermediateDirectories: true
                )
                try ciphertext.write(to: policyFileURL, options: .atomic)
                let digest = Data(SHA256.hash(data: ciphertext))
                try? KeychainManager.save(account: keychainSealAccount, data: digest)
            } catch {
                log.error("Failed to save encrypted security policy: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Decrypts `policy.enc` once the session unlocks and restores any setting that was externally tampered with.
    /// Detects deletion or rollback of `policy.enc` using the Keychain SHA-256 seal.
    static func restoreAndVerify() {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let expectedSeal = try? KeychainManager.read(account: keychainSealAccount)
        let hasKeychainSeal = (expectedSeal != nil) || KeychainManager.exists(account: keychainSealAccount)

        guard FileManager.default.fileExists(atPath: policyFileURL.path) else {
            if hasKeychainSeal {
                log.warning("Encrypted policy.enc was deleted externally! Re-engaging protective defaults.")
                isRestoring = true
                let settings = GlanceSettings.shared
                settings.livenessChecksEnabled = true
                settings.requireOpenEyes = true
                settings.requireAttention = true
                settings.failedAttemptLockoutEnabled = true
                settings.builtInCameraOnly = true
                isRestoring = false
                SecurityActivityStore.shared.recordTamperRestored(
                    detail: "Encrypted security policy file was deleted — core protections automatically re-engaged."
                )
            }
            saveCurrentPolicy()
            return
        }

        do {
            let ciphertext = try Data(contentsOf: policyFileURL)
            if let expectedSeal, Data(SHA256.hash(data: ciphertext)) != expectedSeal {
                log.warning("policy.enc digest mismatch against Keychain seal — possible rollback tampering.")
                SecurityActivityStore.shared.recordTamperRestored(
                    detail: "Detected rollback/tampering of encrypted policy file — verify security settings."
                )
            }
            let plaintext = try SecureCredentialManager.decrypt(ciphertext)
            let verified = try JSONDecoder().decode(ProtectedSecurityPolicy.self, from: plaintext)
            let current = currentSnapshot()

            if expectedSeal == nil {
                // Upgrade existing policy.enc seamlessly by writing its Keychain SHA-256 seal.
                let digest = Data(SHA256.hash(data: ciphertext))
                try? KeychainManager.save(account: keychainSealAccount, data: digest)
            }

            guard verified != current else { return }

            log.warning("Detected external modification of Glance security settings; restoring encrypted policy.")
            isRestoring = true
            defer { isRestoring = false }

            let settings = GlanceSettings.shared
            settings.isFaceUnlockEnabled = verified.isFaceUnlockEnabled
            settings.matchThreshold = verified.matchThreshold
            settings.livenessChecksEnabled = verified.livenessChecksEnabled
            if let mode = LivenessMode(rawValue: verified.livenessMode) {
                settings.livenessMode = mode
            }
            settings.requireOpenEyes = verified.requireOpenEyes
            settings.requireAttention = verified.requireAttention
            settings.walkAwayAutoLockEnabled = verified.walkAwayAutoLockEnabled
            settings.walkAwayAllowAnyFace = verified.walkAwayAllowAnyFace
            settings.securitySnapshotsEnabled = verified.securitySnapshotsEnabled
            settings.securityAlertsEnabled = verified.securityAlertsEnabled
            settings.falseEntryNotificationsEnabled = verified.falseEntryNotificationsEnabled
            settings.appLockEnabled = verified.appLockEnabled
            settings.appLockEdgeLightEnabled = verified.appLockEdgeLightEnabled
            settings.lockedApps = verified.lockedApps.filter { !AppLockCatalog.isNeverLockable($0.bundleIdentifier) }
            if let relock = AppLockRelockPolicy(rawValue: verified.appLockRelockPolicy) {
                settings.appLockRelockPolicy = relock
            }
            settings.keepAliveWatchdogEnabled = verified.keepAliveWatchdogEnabled
            settings.builtInCameraOnly = verified.builtInCameraOnly
            settings.defaultCameraID = verified.defaultCameraID
            settings.builtInDisplayCameraID = verified.builtInDisplayCameraID
            settings.externalDisplayCameraID = verified.externalDisplayCameraID
            settings.placesEnabled = verified.placesEnabled
            settings.trustedNetworks = verified.trustedNetworks
            settings.trustedLocations = verified.trustedLocations
            settings.failedAttemptLockoutEnabled = verified.failedAttemptLockoutEnabled
            settings.failedAttemptLockoutLimit = verified.failedAttemptLockoutLimit
            settings.lendingDurationMinutes = verified.lendingDurationMinutes
            KeepAliveWatchdog.syncWithSetting()

            SecurityActivityStore.shared.recordTamperRestored(
                detail: "External settings change blocked — encrypted security policy restored."
            )
        } catch {
            log.error("Could not verify encrypted security policy: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func removeVault() {
        try? FileManager.default.removeItem(at: policyFileURL)
        try? KeychainManager.delete(account: keychainSealAccount)
    }

    private static func currentSnapshot() -> ProtectedSecurityPolicy {
        let s = GlanceSettings.shared
        return ProtectedSecurityPolicy(
            isFaceUnlockEnabled: s.isFaceUnlockEnabled,
            matchThreshold: s.matchThreshold,
            livenessChecksEnabled: s.livenessChecksEnabled,
            livenessMode: s.livenessMode.rawValue,
            requireOpenEyes: s.requireOpenEyes,
            requireAttention: s.requireAttention,
            walkAwayAutoLockEnabled: s.walkAwayAutoLockEnabled,
            walkAwayAllowAnyFace: s.walkAwayAllowAnyFace,
            securitySnapshotsEnabled: s.securitySnapshotsEnabled,
            securityAlertsEnabled: s.securityAlertsEnabled,
            falseEntryNotificationsEnabled: s.falseEntryNotificationsEnabled,
            appLockEnabled: s.appLockEnabled,
            appLockEdgeLightEnabled: s.appLockEdgeLightEnabled,
            lockedApps: s.lockedApps,
            appLockRelockPolicy: s.appLockRelockPolicy.rawValue,
            keepAliveWatchdogEnabled: s.keepAliveWatchdogEnabled,
            builtInCameraOnly: s.builtInCameraOnly,
            defaultCameraID: s.defaultCameraID,
            builtInDisplayCameraID: s.builtInDisplayCameraID,
            externalDisplayCameraID: s.externalDisplayCameraID,
            placesEnabled: s.placesEnabled,
            trustedNetworks: s.trustedNetworks,
            trustedLocations: s.trustedLocations,
            failedAttemptLockoutEnabled: s.failedAttemptLockoutEnabled,
            failedAttemptLockoutLimit: s.failedAttemptLockoutLimit,
            lendingDurationMinutes: s.lendingDurationMinutes
        )
    }
}
