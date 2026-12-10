//
//  AppLockModels.swift
//  glance
//
//  Data types, system-core exclusion list (to prevent self-lockout / focus loops),
//  and installed-application discovery for Glance's App Lock gatekeeper.
//

import AppKit
import Foundation

nonisolated enum AppLockAuthMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Checks live face (with liveness, open eyes & attention) while also offering instant Touch ID / Mac password.
    case faceOrTouchID
    /// Requires Touch ID or Mac password every time — never unlocks by face.
    case touchIDOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .faceOrTouchID: return "Face + Touch ID"
        case .touchIDOnly: return "Touch ID only"
        }
    }

    var shortTitle: String {
        switch self {
        case .faceOrTouchID: return "Face + Touch ID"
        case .touchIDOnly: return "Touch ID"
        }
    }
}

nonisolated enum AppLockRelockPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case onQuitOnly
    case fiveMinutes
    case oneMinute
    case immediately

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onQuitOnly: return "On quit / Mac lock"
        case .fiveMinutes: return "After 5 min idle"
        case .oneMinute: return "After 1 min idle"
        case .immediately: return "Immediately"
        }
    }

    /// Delay after switching away to another regular app before hiding & re-locking.
    /// `.onQuitOnly` keeps multitasking completely uninterrupted until quit, Mac lock, or Lending Mode.
    var switchAwayDelaySeconds: TimeInterval? {
        switch self {
        case .onQuitOnly: return nil
        case .fiveMinutes: return 300
        case .oneMinute: return 60
        case .immediately: return 1.5
        }
    }
}

nonisolated struct LockedAppEntry: Codable, Identifiable, Equatable, Sendable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    var displayName: String
    var authMethod: AppLockAuthMethod
}

nonisolated struct DiscoverableApp: Identifiable, Hashable, Sendable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    let displayName: String
    let bundlePath: String
}

enum AppLockCatalog {
    /// System UI, authentication agents, and Glance itself are NEVER lockable so a lock-open-lock
    /// loop or Touch ID / login deadlock is structurally impossible.
    nonisolated static let neverLockBundleIDs: Set<String> = [
        "com.jonathan.glance",
        "com.apple.SecurityAgent",
        "com.apple.CoreAuthentication.agent",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.loginwindow",
        "com.apple.UserNotificationCenter",
        "com.apple.Spotlight",
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.systemuiserver",
        "com.apple.WindowManager",
        "com.apple.notificationcenterui",
        "com.apple.ScreenSaver.Engine",
        "com.apple.universalcontrol",
        "com.apple.OSDUIHelper",
    ]

    /// Quick-protect preset preventing casual Force Quit, Terminal tampering, or permission revocation.
    /// Defaults to Touch ID / Password only for maximum security.
    static let systemToolsEntries: [LockedAppEntry] = [
        LockedAppEntry(bundleIdentifier: "com.apple.ActivityMonitor", displayName: "Activity Monitor", authMethod: .touchIDOnly),
        LockedAppEntry(bundleIdentifier: "com.apple.Terminal", displayName: "Terminal", authMethod: .touchIDOnly),
        LockedAppEntry(bundleIdentifier: "com.apple.systempreferences", displayName: "System Settings", authMethod: .touchIDOnly),
    ]

    static let systemToolsBundleIDs: Set<String> = Set(systemToolsEntries.map(\.bundleIdentifier))

    nonisolated static func isNeverLockable(_ bundleIdentifier: String) -> Bool {
        if neverLockBundleIDs.contains(bundleIdentifier) { return true }
        if let ownID = Bundle.main.bundleIdentifier, bundleIdentifier == ownID { return true }
        // Exclude macOS internal auth/security helper agents by prefix.
        if bundleIdentifier.hasPrefix("com.apple.CoreAuthentication")
            || bundleIdentifier.hasPrefix("com.apple.LocalAuthentication")
            || bundleIdentifier.hasPrefix("com.apple.SecurityAgent") {
            return true
        }
        return false
    }

    /// Scans standard macOS application directories off the main thread for the "Lock an App" picker.
    nonisolated static func loadInstalledApps() -> [DiscoverableApp] {
        let searchRoots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]
        let fm = FileManager.default
        var seen = Set<String>()
        var results: [DiscoverableApp] = []

        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items where item.hasSuffix(".app") {
                let fullPath = (root as NSString).appendingPathComponent(item)
                guard let bundle = Bundle(path: fullPath),
                      let bundleID = bundle.bundleIdentifier,
                      !bundleID.isEmpty,
                      !isNeverLockable(bundleID),
                      !seen.contains(bundleID)
                else { continue }
                seen.insert(bundleID)
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? (item as NSString).deletingPathExtension
                results.append(DiscoverableApp(bundleIdentifier: bundleID, displayName: name, bundlePath: fullPath))
            }
        }

        return results.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    @MainActor
    static func icon(for bundleIdentifier: String) -> NSImage {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) ?? NSImage()
    }
}
