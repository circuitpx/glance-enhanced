//
//  UninstallProtectionManager.swift
//  glance
//
//  Manages macOS system-level uninstall protection (`root:wheel` ownership + `chflags -R uchg`)
//  for `/Applications/glance.app`. Automatically prompts once on a fresh install from `/Applications`
//  so uninstall protection is engaged by default without needing Terminal, and exposes a clean
//  in-app toggle gated by Touch ID / Mac password + native macOS administrator authorization.
//

import Darwin
import Foundation
import Observation
import os

@MainActor
@Observable
final class UninstallProtectionManager {
    static let shared = UninstallProtectionManager()

    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "uninstall-protection")

    private(set) var isProtected: Bool = false
    private(set) var isBusy: Bool = false
    private(set) var lastError: String?

    var bundleURL: URL {
        Bundle.main.bundleURL.standardizedFileURL
    }

    /// Only allow locking an installed app inside `/Applications` (never DerivedData or mounted DMG volumes).
    var isInApplicationsFolder: Bool {
        bundleURL.path.hasPrefix("/Applications/")
    }

    private init() {
        refreshStatus()
    }

    /// Checks live filesystem ownership and immutable flags (`root:wheel` + `uchg`).
    func refreshStatus() {
        let path = bundleURL.path
        var st = stat()
        guard stat(path, &st) == 0 else {
            isProtected = false
            return
        }
        let isRootOwned = (st.st_uid == 0)
        let isImmutable = (st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE)) != 0
        isProtected = isRootOwned && isImmutable
    }

    /// Triggers a one-time native macOS Administrator prompt on fresh installs from `/Applications`
    /// so system-level uninstall protection is enabled by default without requiring Terminal.
    func promptEnableByDefaultIfNeeded() {
        refreshStatus()
        guard isInApplicationsFolder else {
            Self.log.info("Skipping default uninstall protection prompt: not running from /Applications.")
            return
        }
        guard !isProtected else {
            GlanceSettings.shared.hasPromptedSystemUninstallProtection = true
            return
        }
        guard !GlanceSettings.shared.hasPromptedSystemUninstallProtection, !isBusy else { return }

        GlanceSettings.shared.hasPromptedSystemUninstallProtection = true
        Task { [weak self] in
            // Let onboarding dismissal / Settings window settle cleanly before presenting admin sheet.
            try? await Task.sleep(for: .seconds(1.2))
            guard let self, !self.isProtected, !self.isBusy else { return }
            _ = await self.setProtected(true)
        }
    }

    /// Enables or disables `root:wheel` + `chflags -R uchg` via native macOS Administrator prompt.
    @discardableResult
    func setProtected(_ enable: Bool) async -> Bool {
        guard isInApplicationsFolder else {
            lastError = "Move Glance Enhanced into /Applications to enable uninstall protection."
            return false
        }
        guard !isBusy else { return false }

        isBusy = true
        lastError = nil
        defer {
            isBusy = false
            refreshStatus()
        }

        let appPath = bundleURL.path
        let currentUser = NSUserName()
        let result = await Task.detached(priority: .userInitiated) {
            Self.runElevatedProtectionCommand(appPath: appPath, enable: enable, currentUser: currentUser)
        }.value

        switch result {
        case .success:
            Self.log.info("System uninstall protection \(enable ? "enabled" : "disabled", privacy: .public) for \(appPath, privacy: .public)")
            return true
        case .cancelled:
            return false
        case .failed(let message):
            lastError = message
            Self.log.error("System uninstall protection failed: \(message, privacy: .public)")
            return false
        }
    }

    private nonisolated enum ElevationResult: Sendable {
        case success
        case cancelled
        case failed(String)
    }

    private nonisolated static func runElevatedProtectionCommand(
        appPath: String,
        enable: Bool,
        currentUser: String
    ) -> ElevationResult {
        let qPath = shellQuote(appPath)
        let shellCmd: String
        let prompt: String

        if enable {
            shellCmd = "/usr/sbin/chown -R root:wheel \(qPath) && /usr/bin/chflags -R uchg \(qPath)"
            prompt = "Glance Enhanced wants to enable system-level uninstall protection so nobody can delete the app without your administrator password."
        } else {
            let safeUser = currentUser.isEmpty ? "root" : currentUser
            let qOwner = shellQuote("\(safeUser):staff")
            shellCmd = "/usr/bin/chflags -R nouchg \(qPath) && /usr/sbin/chown -R \(qOwner) \(qPath)"
            prompt = "Glance Enhanced needs administrator permission to unlock the app bundle and disable uninstall protection."
        }

        let escapedCmd = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedPrompt = prompt
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let script = "do shell script \"\(escapedCmd)\" with administrator privileges with prompt \"\(escapedPrompt)\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let errPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return .failed("Could not request administrator authorization: \(error.localizedDescription)")
        }

        if process.terminationStatus == 0 {
            return .success
        }

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if errText.contains("-128") || errText.localizedCaseInsensitiveContains("User canceled") {
            return .cancelled
        }
        return .failed(errText.isEmpty ? "Administrator authorization failed." : errText)
    }

    private nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
