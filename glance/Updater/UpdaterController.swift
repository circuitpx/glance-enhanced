//
//  UpdaterController.swift
//  glance
//
//  Zero-dependency native macOS updater powered directly by GitHub Releases
//  (`circuit184/glance-enhanced`). Supports both private repos (via an optional
//  read-only GitHub token stored in macOS Keychain) and public repos.
//  Verifies SHA-256 checksum + Apple `codesign` signature & Team ID before
//  atomically replacing the installed app bundle and relaunching.
//

import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation
import os

struct ReleaseAssetInfo: Equatable, Sendable {
    let name: String
    let apiURL: URL
    let browserURL: URL
    let sizeBytes: Int64
    let expectedSHA256: String?
}

struct GitHubReleaseInfo: Equatable, Sendable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let htmlURL: URL
    let dmgAsset: ReleaseAssetInfo
    let deltaAsset: ReleaseAssetInfo?
}

enum UpdatePhase: Equatable {
    case idle
    case checking
    case upToDate(lastChecked: Date)
    case updateAvailable(GitHubReleaseInfo)
    case downloading(GitHubReleaseInfo, downloadedBytes: Int64, totalBytes: Int64, isDelta: Bool)
    case verifying(String)
    case installing
    case error(String)
}

@Observable
@MainActor
final class UpdaterController {
    nonisolated static let repoOwner = "circuit184"
    nonisolated static let repoName = "glance-enhanced"
    nonisolated static let releasesPageURL = URL(string: "https://github.com/circuit184/glance-enhanced/releases")!
    nonisolated private static let expectedTeamID = "P9M4ZUY79Q"
    nonisolated private static let expectedBundleID = "com.jonathan.glance"
    nonisolated static let tokenKeychainAccount = "github-updater-token-v1"
    private static let autoCheckKey = "GlanceUpdater.automaticallyChecksForUpdates"
    private static let autoCheckInterval: TimeInterval = 24 * 60 * 60

    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "updater")

    private(set) var phase: UpdatePhase = .idle
    private(set) var hasSavedToken: Bool = KeychainManager.exists(account: tokenKeychainAccount)

    var automaticallyChecksForUpdates: Bool {
        didSet {
            UserDefaults.standard.set(automaticallyChecksForUpdates, forKey: Self.autoCheckKey)
            rescheduleAutomaticChecks()
        }
    }

    var canCheckForUpdates: Bool {
        switch phase {
        case .checking, .downloading, .verifying, .installing:
            return false
        default:
            return true
        }
    }

    /// True while downloading, verifying, or installing an update so `AppDelegate` keeps the app
    /// alive/authorized during the swap and relaunch.
    var isPresentingUpdateUI: Bool {
        switch phase {
        case .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    @ObservationIgnored private var periodicTimer: Timer?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var hasStarted = false

    init() {
        self.automaticallyChecksForUpdates = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
    }

    deinit {
        periodicTimer?.invalidate()
        activeTask?.cancel()
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        rescheduleAutomaticChecks()
        if automaticallyChecksForUpdates {
            // Gentle delayed background check so launch stays instant.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.automaticallyChecksForUpdates else { return }
                await self.performCheck(userInitiated: false)
            }
        }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.performCheck(userInitiated: true)
        }
    }

    func installAvailableUpdate() {
        guard case .updateAvailable(let release) = phase else { return }
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.downloadVerifyAndInstall(release)
        }
    }

    func cancelActiveOperation() {
        activeTask?.cancel()
        activeTask = nil
        if case .downloading(let release, _, _, _) = phase {
            phase = .updateAvailable(release)
        } else if case .checking = phase {
            phase = .idle
        }
    }

    // MARK: - Private Repo Keychain Token

    func saveGitHubToken(_ rawToken: String) -> Bool {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        do {
            try KeychainManager.save(account: Self.tokenKeychainAccount, data: data)
            hasSavedToken = true
            return true
        } catch {
            Self.log.error("Failed to store GitHub updater token: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func removeGitHubToken() {
        try? KeychainManager.delete(account: Self.tokenKeychainAccount)
        hasSavedToken = false
    }

    nonisolated private static func readGitHubToken() -> String? {
        guard let data = try? KeychainManager.read(account: tokenKeychainAccount),
              let token = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Periodic Scheduling

    private func rescheduleAutomaticChecks() {
        periodicTimer?.invalidate()
        periodicTimer = nil
        guard hasStarted, automaticallyChecksForUpdates else { return }
        let timer = Timer(timeInterval: Self.autoCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.performCheck(userInitiated: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    // MARK: - Release Check

    private func performCheck(userInitiated: Bool) async {
        if userInitiated {
            phase = .checking
        }
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"

        do {
            let release = try await Self.fetchLatestRelease()
            guard !Task.isCancelled else { return }
            if Self.isVersion(release.version, newerThan: currentVersion) {
                phase = .updateAvailable(release)
                Self.log.notice("Update available: v\(release.version, privacy: .public) (current \(currentVersion, privacy: .public))")
            } else {
                phase = .upToDate(lastChecked: Date())
            }
        } catch {
            guard !Task.isCancelled else { return }
            if userInitiated {
                phase = .error(error.localizedDescription)
            }
            Self.log.warning("Update check failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Download, Verify & Atomic Install

    /// True if this Mac's installed app bundle has the large static Core ML models needed to apply a ~3 MB delta.
    static func canApplyDeltaLocally() -> Bool {
        let resDir = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let required = ["ArcFace.mlmodelc", "AntiSpoofV1SE.mlmodelc", "AntiSpoofV2.mlmodelc"]
        return required.allSatisfy { FileManager.default.fileExists(atPath: resDir.appendingPathComponent($0).path) }
    }

    private func downloadVerifyAndInstall(_ release: GitHubReleaseInfo) async {
        let token = Self.readGitHubToken()
        let currentAppURL = Bundle.main.bundleURL
        var stagedAppURL: URL?

        do {
            // Fast path: try the ~3-4 MB Smart Delta update first if available and local static models exist.
            // If delta verification fails for any reason (e.g., an AI model changed), automatically fall back to full DMG.
            if let deltaAsset = release.deltaAsset, Self.canApplyDeltaLocally() {
                do {
                    stagedAppURL = try await stageFromDeltaAsset(deltaAsset, release: release, token: token, installedAppURL: currentAppURL)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard !Task.isCancelled else { return }
                    Self.log.warning("Delta update fell back to full DMG: \(error.localizedDescription, privacy: .public)")
                    stagedAppURL = nil
                }
            }

            // Full DMG path (fresh install or automatic fallback if delta didn't verify).
            if stagedAppURL == nil {
                stagedAppURL = try await stageFromFullDMG(release.dmgAsset, release: release, token: token)
            }

            guard !Task.isCancelled, let stagingURL = stagedAppURL else { return }

            // Check whether the installed app has `sudo` uninstall protection (`root:wheel` / `uchg`)
            // or sits in a non-writable directory.
            phase = .installing
            let protection = Self.inspectInstallProtection(for: currentAppURL)
            if protection.requiresElevation {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.performElevatedSwap(
                            stagingApp: stagingURL,
                            targetApp: currentAppURL,
                            preserveRootOwner: protection.isRootOwned,
                            preserveImmutableFlag: protection.isImmutable
                        )
                    }.value
                } catch UpdaterError.adminAuthCancelled {
                    try? FileManager.default.removeItem(at: stagingURL)
                    phase = .updateAvailable(release)
                    return
                } catch {
                    try? FileManager.default.removeItem(at: stagingURL)
                    throw error
                }

                SettingsAuthLock.shared.authorizeQuit()
                Self.spawnUserRelaunch(targetApp: currentAppURL)
                NSApp.terminate(nil)
            } else {
                SettingsAuthLock.shared.authorizeQuit()
                Self.spawnAtomicSwapAndRelaunch(stagingApp: stagingURL, targetApp: currentAppURL)
                NSApp.terminate(nil)
            }
        } catch {
            if let stagedAppURL {
                try? FileManager.default.removeItem(at: stagedAppURL)
            }
            guard !Task.isCancelled else { return }
            phase = .error(error.localizedDescription)
            Self.log.error("Update install failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Downloads the tiny (~3-4 MB) delta archive, verifies its SHA-256, clones unchanged local Core ML models
    /// & animations from the installed app, and runs full Apple `codesign --verify --deep --strict` + Team ID check.
    private func stageFromDeltaAsset(
        _ delta: ReleaseAssetInfo,
        release: GitHubReleaseInfo,
        token: String?,
        installedAppURL: URL
    ) async throws -> URL {
        phase = .downloading(release, downloadedBytes: 0, totalBytes: delta.sizeBytes, isDelta: true)
        let archiveURL = try await Self.downloadAsset(delta, token: token, fileExtension: "tar.gz") { [weak self] written, total in
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.phase else { return }
                self.phase = .downloading(release, downloadedBytes: written, totalBytes: total, isDelta: true)
            }
        }
        defer { try? FileManager.default.removeItem(at: archiveURL) }
        try Task.checkCancellation()

        if let expectedHash = delta.expectedSHA256 {
            phase = .verifying("Verifying delta SHA-256 checksum…")
            let actualHash = try await Task.detached(priority: .userInitiated) {
                try Self.sha256Hex(of: archiveURL)
            }.value
            guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                throw UpdaterError.checksumMismatch
            }
        }

        phase = .verifying("Assembling delta with local AI models…")
        let stagingURL = try await Task.detached(priority: .userInitiated) {
            try Self.assembleDeltaApp(from: archiveURL, cloningStaticResourcesFrom: installedAppURL)
        }.value

        do {
            phase = .verifying("Verifying Apple code signature…")
            try await Task.detached(priority: .userInitiated) {
                try Self.verifyAppCodeSignature(at: stagingURL)
            }.value
            Self.log.notice("Delta update assembled and passed strict Apple codesign verification.")
            return stagingURL
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }
    }

    private func stageFromFullDMG(
        _ dmgAsset: ReleaseAssetInfo,
        release: GitHubReleaseInfo,
        token: String?
    ) async throws -> URL {
        phase = .downloading(release, downloadedBytes: 0, totalBytes: dmgAsset.sizeBytes, isDelta: false)
        var downloadedDMG: URL?
        var mountedVolume: URL?

        defer {
            if let mountedVolume {
                Self.detachDMG(at: mountedVolume)
            }
            if let downloadedDMG {
                try? FileManager.default.removeItem(at: downloadedDMG)
            }
        }

        let dmgURL = try await Self.downloadAsset(dmgAsset, token: token, fileExtension: "dmg") { [weak self] written, total in
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.phase else { return }
                self.phase = .downloading(release, downloadedBytes: written, totalBytes: total, isDelta: false)
            }
        }
        downloadedDMG = dmgURL
        try Task.checkCancellation()

        if let expectedHash = dmgAsset.expectedSHA256 {
            phase = .verifying("Verifying SHA-256 checksum…")
            let actualHash = try await Task.detached(priority: .userInitiated) {
                try Self.sha256Hex(of: dmgURL)
            }.value
            guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                throw UpdaterError.checksumMismatch
            }
        }

        phase = .verifying("Mounting disk image…")
        let mountPoint = try await Task.detached(priority: .userInitiated) {
            try Self.attachDMG(at: dmgURL)
        }.value
        mountedVolume = mountPoint

        let mountedApp = try Self.findAppBundle(in: mountPoint)

        phase = .verifying("Verifying Apple code signature…")
        try await Task.detached(priority: .userInitiated) {
            try Self.verifyAppCodeSignature(at: mountedApp)
        }.value

        let stagingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlanceUpdateStaging-\(UUID().uuidString).app")
        try? FileManager.default.removeItem(at: stagingURL)
        try await Task.detached(priority: .userInitiated) {
            try Self.copyAppBundle(from: mountedApp, to: stagingURL)
        }.value
        return stagingURL
    }

    // MARK: - Networking & Verification Helpers

    private nonisolated static func fetchLatestRelease() async throws -> GitHubReleaseInfo {
        let endpoint = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
        var request = URLRequest(url: endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GlanceEnhanced-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let token = readGitHubToken()
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdaterError.invalidResponse
        }
        switch http.statusCode {
        case 200:
            break
        case 401, 403, 404:
            if token == nil {
                throw UpdaterError.privateRepoTokenRequired
            } else {
                throw UpdaterError.githubAuthFailed(http.statusCode)
            }
        default:
            throw UpdaterError.httpStatus(http.statusCode)
        }

        let decoded = try JSONDecoder().decode(GHReleaseDTO.self, from: data)
        let body = decoded.body ?? ""
        guard let dmgRaw = decoded.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }),
              let dmgAPIURL = URL(string: dmgRaw.url),
              let dmgBrowserURL = URL(string: dmgRaw.browserDownloadURL),
              let htmlURL = URL(string: decoded.htmlURL)
        else {
            throw UpdaterError.noDMGAssetFound
        }

        let dmgAsset = ReleaseAssetInfo(
            name: dmgRaw.name,
            apiURL: dmgAPIURL,
            browserURL: dmgBrowserURL,
            sizeBytes: dmgRaw.size,
            expectedSHA256: extractSHA256(for: dmgRaw.name, from: body, allowFallbackSingleHash: true)
        )

        var deltaAsset: ReleaseAssetInfo?
        if let deltaRaw = decoded.assets.first(where: {
            let lower = $0.name.lowercased()
            return lower.contains("delta") && lower.hasSuffix(".tar.gz")
        }),
           let deltaAPIURL = URL(string: deltaRaw.url),
           let deltaBrowserURL = URL(string: deltaRaw.browserDownloadURL) {
            deltaAsset = ReleaseAssetInfo(
                name: deltaRaw.name,
                apiURL: deltaAPIURL,
                browserURL: deltaBrowserURL,
                sizeBytes: deltaRaw.size,
                expectedSHA256: extractSHA256(for: deltaRaw.name, from: body, allowFallbackSingleHash: false)
            )
        }

        let version = decoded.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        return GitHubReleaseInfo(
            tagName: decoded.tagName,
            version: version,
            title: decoded.name?.isEmpty == false ? decoded.name! : "Glance Enhanced \(decoded.tagName)",
            notes: body,
            htmlURL: htmlURL,
            dmgAsset: dmgAsset,
            deltaAsset: deltaAsset
        )
    }

    private nonisolated static func downloadAsset(
        _ asset: ReleaseAssetInfo,
        token: String?,
        fileExtension: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        // Private GitHub repos require `GET <asset.url>` with `Accept: application/octet-stream` and Bearer auth.
        // Uses `URLSession.downloadTask(with:)` (NOT async `download(for:)`) because Foundation only fires
        // `URLSessionDownloadDelegate.didWriteData` continuously on delegate-backed download tasks!
        let url = (token != nil) ? asset.apiURL : asset.browserURL
        var request = URLRequest(url: url)
        request.setValue("GlanceEnhanced-Updater", forHTTPHeaderField: "User-Agent")
        if let token {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlanceUpdate-\(UUID().uuidString).\(fileExtension)")
        try? FileManager.default.removeItem(at: destURL)

        let worker = AssetDownloadWorker(
            expectedBytes: asset.sizeBytes,
            destinationURL: destURL,
            onProgress: onProgress
        )
        return try await worker.run(request: request)
    }

    /// Extracts a ~3-4 MB delta `.tar.gz` and locally clones unchanged static Core ML models and MP4 videos
    /// from the currently installed app bundle using APFS copy-on-write (`cp -cR`).
    private nonisolated static func assembleDeltaApp(
        from archiveURL: URL,
        cloningStaticResourcesFrom installedAppURL: URL
    ) throws -> URL {
        let fm = FileManager.default
        let extractDir = fm.temporaryDirectory.appendingPathComponent("GlanceDeltaExtract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractDir) }

        let (tarStatus, _, tarErr) = runProcess("/usr/bin/tar", arguments: ["-xzf", archiveURL.path, "-C", extractDir.path])
        guard tarStatus == 0 else {
            throw UpdaterError.copyFailed("Failed to extract delta archive: \(tarErr)")
        }

        let extractedApp = try findAppBundle(in: extractDir)
        let stagingURL = fm.temporaryDirectory.appendingPathComponent("GlanceUpdateStaging-\(UUID().uuidString).app")
        try? fm.removeItem(at: stagingURL)
        try fm.moveItem(at: extractedApp, to: stagingURL)

        let srcResources = installedAppURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let dstResources = stagingURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        if let existingItems = try? fm.contentsOfDirectory(atPath: srcResources.path) {
            for item in existingItems {
                let isStaticAsset = item.hasSuffix(".mlmodelc") || item.hasSuffix(".mp4")
                guard isStaticAsset else { continue }
                let dstItem = dstResources.appendingPathComponent(item)
                // Never overwrite a model/video if the delta archive intentionally shipped an updated one.
                guard !fm.fileExists(atPath: dstItem.path) else { continue }
                let srcItem = srcResources.appendingPathComponent(item)
                let (cloneStatus, _, _) = runProcess("/bin/cp", arguments: ["-cR", srcItem.path, dstItem.path])
                if cloneStatus != 0 {
                    let (copyStatus, _, copyErr) = runProcess("/bin/cp", arguments: ["-R", srcItem.path, dstItem.path])
                    guard copyStatus == 0 else {
                        try? fm.removeItem(at: stagingURL)
                        throw UpdaterError.copyFailed("Failed to clone \(item): \(copyErr)")
                    }
                }
            }
        }

        // Ensure staged files carry no stale immutable flags before codesign verification or swap.
        _ = runProcess("/usr/bin/chflags", arguments: ["-R", "nouchg", stagingURL.path])
        return stagingURL
    }

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func extractSHA256(
        for assetName: String,
        from releaseNotes: String,
        allowFallbackSingleHash: Bool
    ) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b[0-9a-fA-F]{64}\b"#) else { return nil }
        let lowerAsset = assetName.lowercased()
        for line in releaseNotes.components(separatedBy: .newlines) {
            guard line.lowercased().contains(lowerAsset) else { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if let match = regex.firstMatch(in: line, range: range),
               let swiftRange = Range(match.range, in: line) {
                return String(line[swiftRange]).lowercased()
            }
        }
        guard allowFallbackSingleHash else { return nil }
        let fullRange = NSRange(releaseNotes.startIndex..<releaseNotes.endIndex, in: releaseNotes)
        let allMatches = regex.matches(in: releaseNotes, range: fullRange)
        if allMatches.count == 1, let swiftRange = Range(allMatches[0].range, in: releaseNotes) {
            return String(releaseNotes[swiftRange]).lowercased()
        }
        return nil
    }

    private nonisolated static func attachDMG(at dmgURL: URL) throws -> URL {
        let (status, stdout, stderr) = runProcess(
            "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path]
        )
        guard status == 0 else {
            throw UpdaterError.dmgMountFailed(stderr)
        }
        guard let plist = try PropertyListSerialization.propertyList(from: stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPath = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw UpdaterError.dmgMountFailed("Could not locate mounted volume path.")
        }
        return URL(fileURLWithPath: mountPath)
    }

    private nonisolated static func detachDMG(at mountPoint: URL) {
        _ = runProcess("/usr/bin/hdiutil", arguments: ["detach", "-force", mountPoint.path])
    }

    private nonisolated static func findAppBundle(in volumeURL: URL) throws -> URL {
        let items = try FileManager.default.contentsOfDirectory(at: volumeURL, includingPropertiesForKeys: nil)
        guard let appURL = items.first(where: { $0.pathExtension.lowercased() == "app" }) else {
            throw UpdaterError.appNotFoundInDMG
        }
        return appURL
    }

    private nonisolated static func verifyAppCodeSignature(at appURL: URL) throws {
        let (verifyStatus, _, verifyErr) = runProcess(
            "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", appURL.path]
        )
        guard verifyStatus == 0 else {
            throw UpdaterError.signatureVerificationFailed(verifyErr)
        }

        let (infoStatus, _, infoStderr) = runProcess(
            "/usr/bin/codesign",
            arguments: ["-dv", appURL.path]
        )
        guard infoStatus == 0,
              infoStderr.contains("TeamIdentifier=\(expectedTeamID)"),
              infoStderr.contains("Identifier=\(expectedBundleID)")
        else {
            throw UpdaterError.untrustedDeveloperSignature
        }
    }

    private nonisolated static func copyAppBundle(from source: URL, to destination: URL) throws {
        let (status, _, stderr) = runProcess("/usr/bin/ditto", arguments: [source.path, destination.path])
        guard status == 0 else {
            throw UpdaterError.copyFailed(stderr)
        }
    }

    private nonisolated struct InstallProtection: Sendable {
        let isRootOwned: Bool
        let isImmutable: Bool
        let parentWritable: Bool

        var requiresElevation: Bool {
            isRootOwned || isImmutable || !parentWritable
        }
    }

    private nonisolated static func inspectInstallProtection(for appURL: URL) -> InstallProtection {
        var st = stat()
        let statOK = stat(appURL.path, &st) == 0
        let isRootOwned = statOK && (st.st_uid == 0)
        let isImmutable = statOK && ((st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE)) != 0)
        let parentWritable = FileManager.default.isWritableFile(atPath: appURL.deletingLastPathComponent().path)
        return InstallProtection(
            isRootOwned: isRootOwned,
            isImmutable: isImmutable,
            parentWritable: parentWritable
        )
    }

    private nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs an administrator-authenticated swap via macOS's native authorization sheet when the installed app
    /// is protected by `root:wheel` ownership and/or `chflags uchg`. Automatically re-applies both protections
    /// to the updated bundle so uninstall prevention stays active after every update.
    private nonisolated static func performElevatedSwap(
        stagingApp: URL,
        targetApp: URL,
        preserveRootOwner: Bool,
        preserveImmutableFlag: Bool
    ) throws {
        let backupApp = targetApp.deletingLastPathComponent()
            .appendingPathComponent(".GlanceUpdateBackup-\(UUID().uuidString).app")

        let qStaging = shellQuote(stagingApp.path)
        let qTarget = shellQuote(targetApp.path)
        let qBackup = shellQuote(backupApp.path)

        var relockSteps: [String] = []
        if preserveRootOwner {
            relockSteps.append("/usr/sbin/chown -R root:wheel \(qTarget)")
        }
        if preserveImmutableFlag {
            relockSteps.append("/usr/bin/chflags -R uchg \(qTarget)")
        }
        let relockCmd = relockSteps.isEmpty ? ":" : relockSteps.joined(separator: " && ")

        let shellCmd = """
        /usr/bin/chflags -R nouchg \(qTarget) 2>/dev/null || true; \
        /bin/mv \(qTarget) \(qBackup) && \
        if /usr/bin/ditto \(qStaging) \(qTarget); then \
            /bin/rm -rf \(qBackup) \(qStaging); \
            /usr/bin/xattr -dr com.apple.quarantine \(qTarget) 2>/dev/null || true; \
            \(relockCmd); \
        else \
            /bin/mv \(qBackup) \(qTarget); \
            \(relockCmd); \
            exit 1; \
        fi
        """

        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escapedForAppleScript)\" with administrator privileges with prompt \"Glance Enhanced needs administrator permission to update your uninstall-protected app.\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"]
        let inPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = Pipe()
        process.standardError = errPipe

        try process.run()
        if let scriptData = appleScript.data(using: .utf8) {
            inPipe.fileHandleForWriting.write(scriptData)
        }
        try? inPipe.fileHandleForWriting.close()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            if errText.contains("-128") || errText.lowercased().contains("user canceled") {
                throw UpdaterError.adminAuthCancelled
            }
            throw UpdaterError.elevatedInstallFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Relaunches the newly replaced app as the current logged-in user (never as root) once the old process exits.
    private nonisolated static func spawnUserRelaunch(targetApp: URL) {
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        let script = """
        PID="$1"
        TARGET="$2"
        while /bin/kill -0 "$PID" 2>/dev/null; do /bin/sleep 0.1; done
        /usr/bin/open "$TARGET"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "--", pid, targetApp.path]
        try? proc.run()
    }

    private nonisolated static func spawnAtomicSwapAndRelaunch(stagingApp: URL, targetApp: URL) {
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        let backupApp = targetApp.deletingLastPathComponent()
            .appendingPathComponent(".GlanceUpdateBackup-\(UUID().uuidString).app")

        let script = """
        PID="$1"
        STAGING="$2"
        TARGET="$3"
        BACKUP="$4"
        while /bin/kill -0 "$PID" 2>/dev/null; do /bin/sleep 0.1; done
        /bin/mv "$TARGET" "$BACKUP" || exit 1
        if /usr/bin/ditto "$STAGING" "$TARGET"; then
            /bin/rm -rf "$BACKUP" "$STAGING"
            /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
            /usr/bin/open "$TARGET"
        else
            /bin/mv "$BACKUP" "$TARGET"
            /usr/bin/open "$TARGET"
        fi
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "--", pid, stagingApp.path, targetApp.path, backupApp.path]
        try? proc.run()
    }

    private nonisolated static func runProcess(_ executable: String, arguments: [String]) -> (Int32, Data, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let errText = String(data: errData, encoding: .utf8) ?? ""
            return (process.terminationStatus, outData, errText)
        } catch {
            return (-1, Data(), error.localizedDescription)
        }
    }

    nonisolated static func isVersion(_ remote: String, newerThan local: String) -> Bool {
        let parse: (String) -> [Int] = { raw in
            raw.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                .split(separator: ".")
                .map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let r = parse(remote)
        let l = parse(local)
        let maxCount = max(r.count, l.count)
        for i in 0..<maxCount {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}

// MARK: - Helpers & Models

private nonisolated struct GHReleaseDTO: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let url: String
        let browserDownloadURL: String
        let size: Int64

        enum CodingKeys: String, CodingKey {
            case name, url, size
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case name, body, assets
        case tagName = "tag_name"
        case htmlURL = "html_url"
    }
}

/// Delegate-backed `URLSessionDownloadTask` runner that delivers genuine real-time `didWriteData`
/// progress callbacks (~16 fps) and safely strips GitHub `Authorization` on cross-host asset redirects.
private nonisolated final class AssetDownloadWorker: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let destinationURL: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var downloadTask: URLSessionDownloadTask?
    private var session: URLSession?
    private var movedFile = false
    private var moveError: Error?
    private var lastReportTime: TimeInterval = 0

    init(
        expectedBytes: Int64,
        destinationURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.destinationURL = destinationURL
        self.onProgress = onProgress
    }

    func run(request: URLRequest) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let cfg = URLSessionConfiguration.ephemeral
                let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
                let task = sess.downloadTask(with: request)
                lock.lock()
                self.continuation = cont
                self.session = sess
                self.downloadTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let task = self.downloadTask
            lock.unlock()
            task?.cancel()
        }
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let sess = session
        session = nil
        downloadTask = nil
        lock.unlock()
        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    /// Strip GitHub `Authorization` header when redirected to cross-host pre-signed S3/Azure asset storage.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if request.url?.host != task.originalRequest?.url?.host {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
            redirected.setValue(nil, forHTTPHeaderField: "Accept")
        }
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let shouldReport = (now - lastReportTime >= 0.06) || (total > 0 && totalBytesWritten >= total)
        if shouldReport {
            lastReportTime = now
        }
        lock.unlock()
        if shouldReport {
            onProgress(totalBytesWritten, max(total, totalBytesWritten))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            lock.lock()
            self.moveError = UpdaterError.downloadFailed(http.statusCode)
            lock.unlock()
            return
        }
        do {
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.moveItem(at: location, to: destinationURL)
            lock.lock()
            self.movedFile = true
            lock.unlock()
        } catch {
            lock.lock()
            self.moveError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(error))
            }
            return
        }
        lock.lock()
        let ok = movedFile
        let mErr = moveError
        lock.unlock()
        if let mErr {
            finish(with: .failure(mErr))
        } else if ok {
            let total = task.countOfBytesExpectedToReceive > 0 ? task.countOfBytesExpectedToReceive : expectedBytes
            let done = task.countOfBytesReceived > 0 ? task.countOfBytesReceived : total
            onProgress(done, max(total, done))
            finish(with: .success(destinationURL))
        } else {
            let code = (task.response as? HTTPURLResponse)?.statusCode ?? -1
            finish(with: .failure(UpdaterError.downloadFailed(code)))
        }
    }
}

enum UpdaterError: LocalizedError {
    case invalidResponse
    case privateRepoTokenRequired
    case githubAuthFailed(Int)
    case httpStatus(Int)
    case noDMGAssetFound
    case downloadFailed(Int)
    case checksumMismatch
    case dmgMountFailed(String)
    case appNotFoundInDMG
    case signatureVerificationFailed(String)
    case untrustedDeveloperSignature
    case installLocationNotWritable(String)
    case copyFailed(String)
    case adminAuthCancelled
    case elevatedInstallFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid response from GitHub."
        case .privateRepoTokenRequired:
            return "Add a read-only GitHub token below to check updates from your private repo."
        case .githubAuthFailed(let code):
            return "GitHub token rejected (HTTP \(code)). Check that it has Contents read access."
        case .httpStatus(let code):
            return "GitHub returned HTTP \(code)."
        case .noDMGAssetFound:
            return "Latest release does not contain a .dmg installer."
        case .downloadFailed(let code):
            return "Download failed (HTTP \(code))."
        case .checksumMismatch:
            return "SHA-256 checksum mismatch — download aborted for safety."
        case .dmgMountFailed(let msg):
            return "Could not mount downloaded DMG: \(msg)"
        case .appNotFoundInDMG:
            return "No Glance app bundle found inside the DMG."
        case .signatureVerificationFailed:
            return "Downloaded app failed Apple code signature verification."
        case .untrustedDeveloperSignature:
            return "Update rejected: developer Team ID does not match Glance Enhanced."
        case .installLocationNotWritable(let dir):
            return "Cannot write to \(dir). Move Glance to /Applications first."
        case .copyFailed(let msg):
            return "Failed to stage update: \(msg)"
        case .adminAuthCancelled:
            return "Administrator authentication was cancelled."
        case .elevatedInstallFailed(let msg):
            return msg.isEmpty ? "Administrator update failed." : "Administrator update failed: \(msg)"
        }
    }
}
