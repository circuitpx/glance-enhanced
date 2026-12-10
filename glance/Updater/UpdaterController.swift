//
//  UpdaterController.swift
//  glance
//
//  Zero-dependency, zero-token native macOS updater locked to the official public
//  GitHub Releases channel (`circuitpx/glance-enhanced`).
//  - Primary source: zero-rate-limit static `update-manifest.json` from Releases
//    (with automatic fallback to GitHub Releases API).
//  - Fast Smart Delta (~6.4 MB) updates via instant APFS local model cloning,
//    with automatic fallback to the full 89 MB DMG if AI models ever change.
//  - Strictly enforces SHA-256 + Apple `codesign --verify --deep --strict` +
//    hardcoded Team ID (`P9M4ZUY79Q`) & Bundle ID so only signed official releases install.
//  - Automatically handles `root:wheel` + `uchg` uninstall-protected installations
//    and re-applies uninstall protection after swapping.
//

import AppKit
import CryptoKit
import Darwin
import Foundation
import Observation
import os

struct ReleaseAssetInfo: Equatable, Sendable {
    let name: String
    let downloadURL: URL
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
    nonisolated static let repoOwner = "circuitpx"
    nonisolated static let repoName = "glance-enhanced"
    nonisolated static let releasesPageURL = URL(string: "https://circuitpx.github.io/glance-enhanced/")!
    /// Fastly edge CDN on GitHub Pages (much faster than objects.githubusercontent.com in India/APAC).
    nonisolated private static let primaryManifestURL = URL(string: "https://circuitpx.github.io/glance-enhanced/updates/update-manifest.json")!
    nonisolated private static let secondaryManifestURL = URL(string: "https://github.com/circuitpx/glance-enhanced/releases/latest/download/update-manifest.json")!
    nonisolated private static let fallbackAPIURL = URL(string: "https://api.github.com/repos/circuitpx/glance-enhanced/releases/latest")!
    nonisolated private static let expectedTeamID = "P9M4ZUY79Q"
    nonisolated private static let expectedBundleID = "com.jonathan.glance"
    nonisolated private static let legacyTokenKeychainAccount = "github-updater-token-v1"
    private static let autoCheckKey = "GlanceUpdater.automaticallyChecksForUpdates"
    private static let autoCheckInterval: TimeInterval = 24 * 60 * 60

    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "updater")

    private(set) var phase: UpdatePhase = .idle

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
        // Default ON for public releases (zero rate limits, zero tokens required).
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            self.automaticallyChecksForUpdates = true
        } else {
            self.automaticallyChecksForUpdates = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        // Clean up any legacy private-beta token left in Keychain from earlier builds.
        try? KeychainManager.delete(account: Self.legacyTokenKeychainAccount)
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

    // MARK: - Release Check (Zero-Rate-Limit Manifest + Public GitHub API Fallback)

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

    /// True if this Mac's installed app bundle has the large static Core ML models needed to apply a ~6 MB delta.
    static func canApplyDeltaLocally() -> Bool {
        let resDir = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let required = ["ArcFace.mlmodelc", "AntiSpoofV1SE.mlmodelc", "AntiSpoofV2.mlmodelc"]
        return required.allSatisfy { FileManager.default.fileExists(atPath: resDir.appendingPathComponent($0).path) }
    }

    private func downloadVerifyAndInstall(_ release: GitHubReleaseInfo) async {
        let currentAppURL = Bundle.main.bundleURL
        var stagedAppURL: URL?

        do {
            // Fast path: try the ~6.4 MB Smart Delta update first if available and local static models exist.
            // If delta verification fails for any reason (e.g., an AI model changed), automatically fall back to full DMG.
            if let deltaAsset = release.deltaAsset, Self.canApplyDeltaLocally() {
                do {
                    stagedAppURL = try await stageFromDeltaAsset(deltaAsset, release: release, installedAppURL: currentAppURL)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard !Task.isCancelled else { return }
                    Self.log.warning("Delta update fell back to full DMG: \(error.localizedDescription, privacy: .public)")
                    stagedAppURL = nil
                }
            }

            if stagedAppURL == nil {
                stagedAppURL = try await stageFromFullDMG(release.dmgAsset, release: release)
            }

            guard !Task.isCancelled, let stagingURL = stagedAppURL else { return }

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

    private func stageFromDeltaAsset(
        _ delta: ReleaseAssetInfo,
        release: GitHubReleaseInfo,
        installedAppURL: URL
    ) async throws -> URL {
        phase = .downloading(release, downloadedBytes: 0, totalBytes: delta.sizeBytes, isDelta: true)
        let archiveURL = try await Self.downloadAsset(delta, fileExtension: "tar.gz") { [weak self] written, total in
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
        release: GitHubReleaseInfo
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

        let dmgURL = try await Self.downloadAsset(dmgAsset, fileExtension: "dmg") { [weak self] written, total in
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

    /// Fetches the latest official release via the fast `circuitpx.github.io` CDN manifest first,
    /// falling back automatically to GitHub Releases manifest and public GitHub Releases API.
    private nonisolated static func fetchLatestRelease() async throws -> GitHubReleaseInfo {
        if let cdnRelease = try? await fetchFromManifest(url: primaryManifestURL) {
            return cdnRelease
        }
        if let ghManifestRelease = try? await fetchFromManifest(url: secondaryManifestURL) {
            return ghManifestRelease
        }
        return try await fetchFromPublicGitHubAPI()
    }

    private nonisolated static func fetchFromManifest(url: URL) async throws -> GitHubReleaseInfo {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("GlanceEnhanced-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdaterError.invalidResponse
        }

        let manifest = try JSONDecoder().decode(UpdateManifestDTO.self, from: data)

        // Support optional remote redirect to a backup manifest URL if repository location ever changes.
        if let backupRaw = manifest.backupManifestURL,
           let backupURL = URL(string: backupRaw),
           backupURL != url,
           isAllowedHTTPSURL(backupURL),
           let backupRelease = try? await fetchFromManifest(url: backupURL) {
            return backupRelease
        }

        guard let htmlURL = URL(string: manifest.htmlURL),
              let dmgURL = URL(string: manifest.dmg.downloadURL),
              isAllowedHTTPSURL(dmgURL)
        else {
            throw UpdaterError.invalidResponse
        }

        let dmgAsset = ReleaseAssetInfo(
            name: manifest.dmg.name,
            downloadURL: dmgURL,
            sizeBytes: manifest.dmg.sizeBytes,
            expectedSHA256: manifest.dmg.sha256
        )

        var deltaAsset: ReleaseAssetInfo?
        if let d = manifest.delta,
           let deltaURL = URL(string: d.downloadURL),
           isAllowedHTTPSURL(deltaURL) {
            deltaAsset = ReleaseAssetInfo(
                name: d.name,
                downloadURL: deltaURL,
                sizeBytes: d.sizeBytes,
                expectedSHA256: d.sha256
            )
        }

        return GitHubReleaseInfo(
            tagName: manifest.tagName,
            version: manifest.version.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")),
            title: manifest.title,
            notes: manifest.notes,
            htmlURL: htmlURL,
            dmgAsset: dmgAsset,
            deltaAsset: deltaAsset
        )
    }

    private nonisolated static func fetchFromPublicGitHubAPI() async throws -> GitHubReleaseInfo {
        var request = URLRequest(url: fallbackAPIURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GlanceEnhanced-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdaterError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw UpdaterError.httpStatus(http.statusCode)
        }

        let decoded = try JSONDecoder().decode(GHReleaseDTO.self, from: data)
        let body = decoded.body ?? ""
        guard let dmgRaw = decoded.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }),
              let dmgURL = URL(string: dmgRaw.browserDownloadURL),
              isAllowedHTTPSURL(dmgURL),
              let htmlURL = URL(string: decoded.htmlURL)
        else {
            throw UpdaterError.noDMGAssetFound
        }

        let dmgAsset = ReleaseAssetInfo(
            name: dmgRaw.name,
            downloadURL: dmgURL,
            sizeBytes: dmgRaw.size,
            expectedSHA256: extractSHA256(for: dmgRaw.name, from: body, allowFallbackSingleHash: true)
        )

        var deltaAsset: ReleaseAssetInfo?
        if let deltaRaw = decoded.assets.first(where: {
            let lower = $0.name.lowercased()
            return lower.contains("delta") && lower.hasSuffix(".tar.gz")
        }),
           let deltaURL = URL(string: deltaRaw.browserDownloadURL),
           isAllowedHTTPSURL(deltaURL) {
            deltaAsset = ReleaseAssetInfo(
                name: deltaRaw.name,
                downloadURL: deltaURL,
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

    private nonisolated static func isAllowedHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased()
        else { return false }
        return host == "circuitpx.github.io"
            || host == "github.com"
            || host == "api.github.com"
            || host == "raw.githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    private nonisolated static func downloadAsset(
        _ asset: ReleaseAssetInfo,
        fileExtension: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        guard isAllowedHTTPSURL(asset.downloadURL) else {
            throw UpdaterError.untrustedDownloadHost
        }

        var request = URLRequest(url: asset.downloadURL)
        request.setValue("GlanceEnhanced-Updater", forHTTPHeaderField: "User-Agent")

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

    /// Extracts a ~6.4 MB delta `.tar.gz` and locally clones unchanged static Core ML models and MP4 videos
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

private nonisolated struct UpdateManifestDTO: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let downloadURL: String
        let sizeBytes: Int64
        let sha256: String
    }

    let tagName: String
    let version: String
    let title: String
    let notes: String
    let htmlURL: String
    let dmg: Asset
    let delta: Asset?
    let backupManifestURL: String?
}

private nonisolated struct GHReleaseDTO: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let browserDownloadURL: String
        let size: Int64

        enum CodingKeys: String, CodingKey {
            case name, size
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

/// Delegate-backed `URLSessionDownloadTask` runner delivering real-time `didWriteData`
/// progress callbacks (~16 fps) with strict HTTPS redirect validation.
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
    case httpStatus(Int)
    case noDMGAssetFound
    case untrustedDownloadHost
    case downloadFailed(Int)
    case checksumMismatch
    case dmgMountFailed(String)
    case appNotFoundInDMG
    case signatureVerificationFailed(String)
    case untrustedDeveloperSignature
    case copyFailed(String)
    case adminAuthCancelled
    case elevatedInstallFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid response from GitHub."
        case .httpStatus(let code):
            return "GitHub returned HTTP \(code). Try again in a moment."
        case .noDMGAssetFound:
            return "Latest release does not contain a .dmg installer."
        case .untrustedDownloadHost:
            return "Update blocked: download host is not an official GitHub domain."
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
        case .copyFailed(let msg):
            return "Failed to stage update: \(msg)"
        case .adminAuthCancelled:
            return "Administrator authentication was cancelled."
        case .elevatedInstallFailed(let msg):
            return msg.isEmpty ? "Administrator update failed." : "Administrator update failed: \(msg)"
        }
    }
}
