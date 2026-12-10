//
//  KeepAliveWatchdog.swift
//  glance
//
//  Optional user LaunchAgent (`KeepAlive: { SuccessfulExit: false }`) that automatically
//  relaunches Glance if it is force-quit from Activity Monitor or killed via `kill`, while
//  still allowing clean exit when the owner authorizes Quit via Touch ID / Mac password.
//  Can be toggled on or off anytime from Settings → Security.
//

import Darwin
import Foundation
import os

@MainActor
enum KeepAliveWatchdog {
    private static let label = "com.jonathan.glance.watchdog"
    private nonisolated static let log = Logger(subsystem: "com.jonathan.glance", category: "watchdog")

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// Enables or disables the LaunchAgent cleanly via `launchctl bootstrap` / `bootout`.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        let domain = "gui/\(getuid())"
        if enabled {
            return installAndBootstrap(domain: domain)
        } else {
            return bootoutAndRemove(domain: domain)
        }
    }

    /// Re-syncs the plist path if Glance was moved (e.g. upgraded to `/Applications/Glance.app`) while enabled.
    static func syncWithSetting() {
        let desired = GlanceSettings.shared.keepAliveWatchdogEnabled
        if desired {
            _ = setEnabled(true)
        } else if isInstalled {
            _ = setEnabled(false)
        }
    }

    private static func installAndBootstrap(domain: String) -> Bool {
        guard let executablePath = Bundle.main.executablePath else {
            log.error("Cannot install watchdog: missing executablePath")
            return false
        }

        let agentsDir = plistURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [executablePath],
                // Restart ONLY on crash / Force Quit / SIGKILL / SIGTERM (non-zero exit).
                // Owner-authorized Quit exits with status 0 and will NOT relaunch.
                "KeepAlive": ["SuccessfulExit": false],
                "RunAtLoad": false,
                "ThrottleInterval": 2,
                "ProcessType": "Interactive",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            // Unload any prior version first so updated paths take effect cleanly.
            runLaunchctl(["bootout", "\(domain)/\(label)"])
            try data.write(to: plistURL, options: .atomic)
            let ok = runLaunchctl(["bootstrap", domain, plistURL.path])
            if !ok {
                log.warning("launchctl bootstrap returned non-zero; plist still written for next login.")
            }
            return true
        } catch {
            log.error("Failed to write watchdog LaunchAgent: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func bootoutAndRemove(domain: String) -> Bool {
        runLaunchctl(["bootout", "\(domain)/\(label)"])
        runLaunchctl(["bootout", domain, plistURL.path])
        try? FileManager.default.removeItem(at: plistURL)
        return !isInstalled
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
