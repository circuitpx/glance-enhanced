//
//  SecurityActivityStore.swift
//  glance
//
//  Persists AES-256-GCM encrypted unlock activity, spoof/unknown-face snapshots, and
//  repeat-intruder ("criminal record") profiles inside Glance's core Application Support
//  folder (`~/Library/Application Support/glance/security/`).
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

enum SecurityEventKind: String, Codable, CaseIterable, Sendable {
    case unlocked
    case unknownFace
    case spoofAttempt
    case walkAwayLocked
    case tamperDetected

    var title: String {
        switch self {
        case .unlocked: return "Unlocked"
        case .unknownFace: return "Unknown face"
        case .spoofAttempt: return "Spoof blocked"
        case .walkAwayLocked: return "Walk-away lock"
        case .tamperDetected: return "Tamper blocked"
        }
    }

    var isAlert: Bool {
        self == .unknownFace || self == .spoofAttempt || self == .tamperDetected
    }
}

struct SecurityEvent: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let kind: SecurityEventKind
    let detail: String
    /// Best similarity against enrolled profiles (0...1), when measured.
    let matchSimilarity: Float?
    /// Scan-to-unlock time in milliseconds (for `.unlocked` events).
    let durationMs: Int?
    /// Filename inside `security/snapshots/` (not an absolute path). Encrypted snapshots use `.enc`.
    let snapshotFilename: String?
    /// Linked repeat-intruder profile ID, if this event belonged to a completely unknown person.
    let intruderID: UUID?
    /// Human-readable intruder label at the time of capture (e.g. "Unknown #1").
    let intruderLabel: String?
}

struct IntruderAttempt: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let reason: String
    let ownerSimilarity: Float?
    let snapshotFilename: String?
}

/// Persistent record of a completely unknown person (`< 42%` similarity to any enrolled user)
/// mapped across repeated login/unlock attempts via ArcFace embeddings.
struct IntruderProfile: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var label: String
    var firstSeen: Date
    var lastSeen: Date
    var attemptCount: Int
    /// L2-normalized ArcFace centroid for recognizing the same unknown person on repeat attempts.
    var embedding: [Float]
    var modelIdentifier: String
    var latestSnapshotFilename: String?
    var attempts: [IntruderAttempt]
}

@Observable
@MainActor
final class SecurityActivityStore {
    static let shared = SecurityActivityStore()

    /// Below this cosine similarity against all enrolled profiles, a failed face is treated as
    /// a *completely unknown* person rather than the owner failing in poor lighting/angles.
    static let completelyUnknownSimilarityCeiling: Float = 0.42
    /// Minimum cosine similarity to link a new sighting to an existing `IntruderProfile`.
    static let intruderMatchThreshold: Float = 0.52

    private static let maxStoredEvents = 200
    private static let maxStoredIntruders = 50
    private static let maxAttemptsPerIntruder = 50

    private(set) var events: [SecurityEvent] = []
    private(set) var intruders: [IntruderProfile] = []
    @ObservationIgnored private var sessionObserver: NSObjectProtocol?

    nonisolated static let coreFolderURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport
            .appendingPathComponent("glance", isDirectory: true)
            .appendingPathComponent("security", isDirectory: true)
    }()

    nonisolated static let snapshotsFolderURL: URL = {
        coreFolderURL.appendingPathComponent("snapshots", isDirectory: true)
    }()

    nonisolated private static let encryptedEventsFileURL = coreFolderURL.appendingPathComponent("events.enc")
    nonisolated private static let encryptedIntrudersFileURL = coreFolderURL.appendingPathComponent("intruders.enc")
    /// Legacy v1.7 plaintext files — transparently migrated to `.enc` and removed on first unlock.
    nonisolated private static let legacyEventsFileURL = coreFolderURL.appendingPathComponent("events.json")
    nonisolated private static let legacyIntrudersFileURL = coreFolderURL.appendingPathComponent("intruders.json")

    private init() {
        ensureDirectories()
        sessionObserver = NotificationCenter.default.addObserver(
            forName: .secureCredentialSessionDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSessionStateChange()
            }
        }
        reloadIfUnlocked()
    }

    deinit {
        if let sessionObserver {
            NotificationCenter.default.removeObserver(sessionObserver)
        }
    }

    private func handleSessionStateChange() {
        if SecureCredentialManager.isSessionUnlocked {
            reloadIfUnlocked()
            SecurityPolicyVault.restoreAndVerify()
        } else {
            events = []
            intruders = []
        }
    }

    func reloadIfUnlocked() {
        guard SecureCredentialManager.isSessionUnlocked else {
            events = []
            intruders = []
            return
        }
        loadFromDisk()
    }

    // MARK: - Recording

    func recordUnlock(
        identityName: String,
        similarity: Float,
        durationMs: Int,
        snapshot: CGImage?
    ) {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let filename = saveSnapshotIfEnabled(snapshot)
        let event = SecurityEvent(
            id: UUID(),
            timestamp: Date(),
            kind: .unlocked,
            detail: "\(identityName) • \(Int((similarity * 100).rounded()))% match",
            matchSimilarity: similarity,
            durationMs: durationMs,
            snapshotFilename: filename,
            intruderID: nil,
            intruderLabel: nil
        )
        appendEvent(event)
    }

    func recordUnknownFace(
        bestEnrolledSimilarity: Float,
        embedding: [Float]?,
        modelIdentifier: String,
        snapshot: CGImage?,
        reason: String = "Unrecognized face"
    ) {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let filename = saveSnapshotIfEnabled(snapshot)
        let linked = matchOrCreateIntruderIfCompletelyUnknown(
            bestEnrolledSimilarity: bestEnrolledSimilarity,
            embedding: embedding,
            modelIdentifier: modelIdentifier,
            reason: reason,
            snapshotFilename: filename
        )
        let pct = Int((max(0, bestEnrolledSimilarity) * 100).rounded())
        let detail = linked.map { "\($0.label) • \(reason) (\(pct)% match)" }
            ?? "\(reason) (\(pct)% match)"

        let event = SecurityEvent(
            id: UUID(),
            timestamp: Date(),
            kind: .unknownFace,
            detail: detail,
            matchSimilarity: bestEnrolledSimilarity,
            durationMs: nil,
            snapshotFilename: filename,
            intruderID: linked?.id,
            intruderLabel: linked?.label
        )
        appendEvent(event)

        if GlanceSettings.shared.falseEntryNotificationsEnabled {
            if let intruder = linked {
                postSecurityNotification(
                    title: "Unknown face blocked",
                    body: "\(intruder.label) tried to unlock your Mac (attempt #\(intruder.attemptCount))."
                )
            } else {
                postSecurityNotification(
                    title: "Failed unlock attempt",
                    body: "\(reason) at \(Self.shortTimeString(event.timestamp))."
                )
            }
        }
    }

    func recordSpoofAttempt(
        reason: String,
        bestEnrolledSimilarity: Float?,
        embedding: [Float]?,
        modelIdentifier: String,
        snapshot: CGImage?
    ) {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let filename = saveSnapshotIfEnabled(snapshot)
        let linked: IntruderProfile?
        if let sim = bestEnrolledSimilarity {
            linked = matchOrCreateIntruderIfCompletelyUnknown(
                bestEnrolledSimilarity: sim,
                embedding: embedding,
                modelIdentifier: modelIdentifier,
                reason: reason,
                snapshotFilename: filename
            )
        } else {
            linked = nil
        }

        let detail = linked.map { "\($0.label) • \(reason)" } ?? reason
        let event = SecurityEvent(
            id: UUID(),
            timestamp: Date(),
            kind: .spoofAttempt,
            detail: detail,
            matchSimilarity: bestEnrolledSimilarity,
            durationMs: nil,
            snapshotFilename: filename,
            intruderID: linked?.id,
            intruderLabel: linked?.label
        )
        appendEvent(event)

        if GlanceSettings.shared.falseEntryNotificationsEnabled {
            postSecurityNotification(
                title: "Spoof attempt blocked",
                body: "\(reason) at \(Self.shortTimeString(event.timestamp))."
            )
        }
    }

    func recordWalkAwayLock(
        reason: String,
        unauthorizedSimilarity: Float? = nil,
        embedding: [Float]? = nil,
        modelIdentifier: String? = nil,
        snapshot: CGImage? = nil
    ) {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let filename = saveSnapshotIfEnabled(snapshot)
        let linked: IntruderProfile?
        if let sim = unauthorizedSimilarity, let modelID = modelIdentifier {
            linked = matchOrCreateIntruderIfCompletelyUnknown(
                bestEnrolledSimilarity: sim,
                embedding: embedding,
                modelIdentifier: modelID,
                reason: reason,
                snapshotFilename: filename
            )
        } else {
            linked = nil
        }

        let detail = linked.map { "\($0.label) • \(reason)" } ?? reason
        let event = SecurityEvent(
            id: UUID(),
            timestamp: Date(),
            kind: .walkAwayLocked,
            detail: detail,
            matchSimilarity: unauthorizedSimilarity,
            durationMs: nil,
            snapshotFilename: filename,
            intruderID: linked?.id,
            intruderLabel: linked?.label
        )
        appendEvent(event)

        if GlanceSettings.shared.falseEntryNotificationsEnabled, let intruder = linked {
            postSecurityNotification(
                title: "Mac auto-locked",
                body: "\(intruder.label) was detected at your Mac (incident #\(intruder.attemptCount))."
            )
        }
    }

    func recordTamperRestored(detail: String) {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let event = SecurityEvent(
            id: UUID(),
            timestamp: Date(),
            kind: .tamperDetected,
            detail: detail,
            matchSimilarity: nil,
            durationMs: nil,
            snapshotFilename: nil,
            intruderID: nil,
            intruderLabel: nil
        )
        appendEvent(event)
        if GlanceSettings.shared.falseEntryNotificationsEnabled {
            postSecurityNotification(
                title: "Glance settings tamper blocked",
                body: detail
            )
        }
    }

    // MARK: - Intruder Criminal-Record Mapping

    private func matchOrCreateIntruderIfCompletelyUnknown(
        bestEnrolledSimilarity: Float,
        embedding: [Float]?,
        modelIdentifier: String,
        reason: String,
        snapshotFilename: String?
    ) -> IntruderProfile? {
        // Near-misses (e.g. owner in dim lighting or odd angle) stay in Activity but never enter the intruder record.
        guard bestEnrolledSimilarity < Self.completelyUnknownSimilarityCeiling,
              let rawEmbedding = embedding,
              !rawEmbedding.isEmpty
        else { return nil }

        let normalized = FaceEmbedding.l2Normalized(rawEmbedding)
        let now = Date()
        let attempt = IntruderAttempt(
            id: UUID(),
            timestamp: now,
            reason: reason,
            ownerSimilarity: bestEnrolledSimilarity,
            snapshotFilename: snapshotFilename
        )

        // Find the closest matching known intruder from the same embedding model.
        var bestIndex: Int?
        var bestSim: Float = -1
        for (idx, profile) in intruders.enumerated()
        where profile.modelIdentifier == modelIdentifier && profile.embedding.count == normalized.count {
            let sim = FaceEmbedding.cosineSimilarity(normalized, profile.embedding)
            if sim > bestSim {
                bestSim = sim
                bestIndex = idx
            }
        }

        let updatedProfile: IntruderProfile
        if let idx = bestIndex, bestSim >= Self.intruderMatchThreshold {
            var existing = intruders[idx]
            existing.lastSeen = now
            existing.attemptCount += 1
            if let snapshotFilename {
                existing.latestSnapshotFilename = snapshotFilename
            }
            // Gently update centroid (weighted toward existing record) so future matches stay stable.
            if let blended = FaceEmbedding.average([existing.embedding, existing.embedding, normalized]) {
                existing.embedding = blended
            }
            existing.attempts.insert(attempt, at: 0)
            if existing.attempts.count > Self.maxAttemptsPerIntruder {
                existing.attempts.removeLast(existing.attempts.count - Self.maxAttemptsPerIntruder)
            }
            intruders.remove(at: idx)
            intruders.insert(existing, at: 0)
            updatedProfile = existing
        } else {
            let nextNumber = nextIntruderNumber()
            let profile = IntruderProfile(
                id: UUID(),
                label: "Unknown #\(nextNumber)",
                firstSeen: now,
                lastSeen: now,
                attemptCount: 1,
                embedding: normalized,
                modelIdentifier: modelIdentifier,
                latestSnapshotFilename: snapshotFilename,
                attempts: [attempt]
            )
            intruders.insert(profile, at: 0)
            if intruders.count > Self.maxStoredIntruders {
                intruders.removeLast(intruders.count - Self.maxStoredIntruders)
            }
            updatedProfile = profile
        }

        persistIntruders()
        return updatedProfile
    }

    private func nextIntruderNumber() -> Int {
        let existingNumbers = intruders.compactMap { profile -> Int? in
            guard profile.label.hasPrefix("Unknown #") else { return nil }
            return Int(profile.label.dropFirst("Unknown #".count))
        }
        return (existingNumbers.max() ?? 0) + 1
    }

    // MARK: - Management & Retrieval

    func snapshotURL(for filename: String?) -> URL? {
        guard let filename, !filename.isEmpty else { return nil }
        let url = Self.snapshotsFolderURL.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Reads and decrypts `.enc` snapshots in memory (also supports legacy `.jpg` files).
    func snapshotData(for filename: String?) -> Data? {
        guard let url = snapshotURL(for: filename),
              let raw = try? Data(contentsOf: url)
        else { return nil }
        if url.pathExtension == "enc" {
            return try? SecureCredentialManager.decrypt(raw)
        }
        return raw
    }

    func snapshotImage(for filename: String?) -> NSImage? {
        guard let jpegData = snapshotData(for: filename) else { return nil }
        return NSImage(data: jpegData)
    }

    /// Exports a decrypted JPEG snapshot to a user-chosen destination via `NSSavePanel`.
    func exportSnapshot(filename: String, suggestedName: String) {
        guard let jpegData = snapshotData(for: filename) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedName.hasSuffix(".jpg") ? suggestedName : "\(suggestedName).jpg"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        try? jpegData.write(to: destination, options: .atomic)
    }

    func openCoreFolder() {
        ensureDirectories()
        NSWorkspace.shared.open(Self.coreFolderURL)
    }

    func deleteIntruder(_ profile: IntruderProfile) {
        intruders.removeAll { $0.id == profile.id }
        persistIntruders()
        pruneOrphanedSnapshots()
    }

    func clearEvents() {
        events.removeAll()
        persistEvents()
        pruneOrphanedSnapshots()
    }

    func clearAll() {
        events.removeAll()
        intruders.removeAll()
        SecurityPolicyVault.removeVault()
        try? FileManager.default.removeItem(at: Self.coreFolderURL)
        ensureDirectories()
    }

    // MARK: - Encrypted Persistence

    private func appendEvent(_ event: SecurityEvent) {
        events.insert(event, at: 0)
        if events.count > Self.maxStoredEvents {
            events.removeLast(events.count - Self.maxStoredEvents)
        }
        persistEvents()
        pruneOrphanedSnapshots()
    }

    private func saveSnapshotIfEnabled(_ image: CGImage?) -> String? {
        guard GlanceSettings.shared.securitySnapshotsEnabled,
              SecureCredentialManager.isSessionUnlocked,
              let image
        else { return nil }
        ensureDirectories()
        let filename = "\(UUID().uuidString).enc"
        let destinationURL = Self.snapshotsFolderURL.appendingPathComponent(filename)
        Task.detached(priority: .utility) {
            Self.writeEncryptedJPEG(image, to: destinationURL)
        }
        return filename
    }

    nonisolated private static func writeEncryptedJPEG(_ image: CGImage, to url: URL) {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            buffer as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest) else { return }
        guard let ciphertext = try? SecureCredentialManager.encrypt(buffer as Data) else { return }
        try? ciphertext.write(to: url, options: .atomic)
    }

    private func ensureDirectories() {
        try? FileManager.default.createDirectory(at: Self.snapshotsFolderURL, withIntermediateDirectories: true)
    }

    private func loadFromDisk() {
        let decoder = JSONDecoder()

        if let ciphertext = try? Data(contentsOf: Self.encryptedEventsFileURL),
           let plaintext = try? SecureCredentialManager.decrypt(ciphertext),
           let decoded = try? decoder.decode([SecurityEvent].self, from: plaintext) {
            events = decoded
        } else if let legacyData = try? Data(contentsOf: Self.legacyEventsFileURL),
                  let decoded = try? decoder.decode([SecurityEvent].self, from: legacyData) {
            // Migrate v1.7 plaintext log to AES-256-GCM encrypted file and remove plaintext.
            events = decoded
            persistEvents()
            try? FileManager.default.removeItem(at: Self.legacyEventsFileURL)
        } else {
            events = []
        }

        if let ciphertext = try? Data(contentsOf: Self.encryptedIntrudersFileURL),
           let plaintext = try? SecureCredentialManager.decrypt(ciphertext),
           let decoded = try? decoder.decode([IntruderProfile].self, from: plaintext) {
            intruders = decoded
        } else if let legacyData = try? Data(contentsOf: Self.legacyIntrudersFileURL),
                  let decoded = try? decoder.decode([IntruderProfile].self, from: legacyData) {
            intruders = decoded
            persistIntruders()
            try? FileManager.default.removeItem(at: Self.legacyIntrudersFileURL)
        } else {
            intruders = []
        }
    }

    private func persistEvents() {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let snapshot = events
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: Self.coreFolderURL, withIntermediateDirectories: true)
            if let plaintext = try? JSONEncoder().encode(snapshot),
               let ciphertext = try? SecureCredentialManager.encrypt(plaintext) {
                try? ciphertext.write(to: Self.encryptedEventsFileURL, options: .atomic)
            }
        }
    }

    private func persistIntruders() {
        guard SecureCredentialManager.isSessionUnlocked else { return }
        let snapshot = intruders
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: Self.coreFolderURL, withIntermediateDirectories: true)
            if let plaintext = try? JSONEncoder().encode(snapshot),
               let ciphertext = try? SecureCredentialManager.encrypt(plaintext) {
                try? ciphertext.write(to: Self.encryptedIntrudersFileURL, options: .atomic)
            }
        }
    }

    private func pruneOrphanedSnapshots() {
        var referenced = Set<String>()
        for event in events {
            if let name = event.snapshotFilename { referenced.insert(name) }
        }
        for intruder in intruders {
            if let name = intruder.latestSnapshotFilename { referenced.insert(name) }
            for attempt in intruder.attempts {
                if let name = attempt.snapshotFilename { referenced.insert(name) }
            }
        }
        let keep = referenced
        Task.detached(priority: .utility) {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: Self.snapshotsFolderURL.path) else { return }
            for file in files where !keep.contains(file) {
                try? FileManager.default.removeItem(at: Self.snapshotsFolderURL.appendingPathComponent(file))
            }
        }
    }

    private func postSecurityNotification(title: String, body: String) {
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "glance.security.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }

    private static func shortTimeString(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
