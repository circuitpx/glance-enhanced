//
//  SecuritySettingsPage.swift
//  glance
//
//  Master protection & watchdog controls, Walk-away auto-lock, App Lock gatekeeper,
//  intruder/spoof alerts & encrypted snapshots, repeat-intruder record, and activity viewer.
//

import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private enum SecuritySubTab: String, CaseIterable, Identifiable {
    case protection = "Protection"
    case appLock = "App Lock"
    case activity = "Activity"

    var id: String { rawValue }
}

private enum ActivityFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case alerts = "Alerts"
    case unlocks = "Unlocks"

    var id: String { rawValue }
}

private struct SnapshotPreviewItem: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let timestamp: Date
    let filename: String
}

struct SecuritySettingsPage: View {
    @Bindable var pocController: POCController
    var coordinator: FaceUnlockCoordinator
    var appLockMonitor: AppLockMonitor
    @Bindable private var settings = GlanceSettings.shared
    private let store = SecurityActivityStore.shared
    private let securityState = SecurityStateController.shared
    private let uninstallProtection = UninstallProtectionManager.shared

    @State private var selectedSubTab: SecuritySubTab = .protection
    @State private var isUnlocking = false
    @State private var sessionError: String?
    @State private var activityFilter: ActivityFilter = .all
    @State private var expandedIntruderIDs: Set<UUID> = []
    @State private var previewItem: SnapshotPreviewItem?
    @State private var installedApps: [DiscoverableApp] = []
    @State private var appSearchText = ""
    @State private var showingAppPicker = false

    private var isSessionUnlocked: Bool { pocController.isSessionUnlocked }

    private var isPreviewPresented: Binding<Bool> {
        Binding(
            get: { previewItem != nil },
            set: { shown in if !shown { previewItem = nil } }
        )
    }

    private var filteredEvents: [SecurityEvent] {
        let base: [SecurityEvent]
        switch activityFilter {
        case .all:
            base = store.events
        case .alerts:
            base = store.events.filter { $0.kind.isAlert || $0.kind == .walkAwayLocked }
        case .unlocks:
            base = store.events.filter { $0.kind == .unlocked }
        }
        return Array(base.prefix(50))
    }

    private var allSystemToolsProtected: Bool {
        let lockedIDs = Set(settings.lockedApps.map(\.bundleIdentifier))
        return AppLockCatalog.systemToolsBundleIDs.isSubset(of: lockedIDs)
    }

    private var availableAppsToAdd: [DiscoverableApp] {
        let lockedIDs = Set(settings.lockedApps.map(\.bundleIdentifier))
        let trimmed = appSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return installedApps.filter { app in
            guard !lockedIDs.contains(app.bundleIdentifier) else { return false }
            if trimmed.isEmpty { return true }
            return app.displayName.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            lockedState
                .opacity(isSessionUnlocked ? 0 : 1)
                .allowsHitTesting(!isSessionUnlocked)
                .accessibilityHidden(isSessionUnlocked)

            unlockedState
                .opacity(isSessionUnlocked ? 1 : 0)
                .allowsHitTesting(isSessionUnlocked)
                .accessibilityHidden(!isSessionUnlocked)
        }
        .animation(SettingsMetrics.stateTransitionAnimation, value: isSessionUnlocked)
        .onAppear { pocController.refreshCredentialStatus() }
        .onChange(of: NotchOverlayController.shared.phase) { _, newPhase in
            guard newPhase == .closed else { return }
            pocController.refreshCredentialStatus()
        }
        .task {
            if installedApps.isEmpty {
                installedApps = await Task.detached(priority: .utility) {
                    AppLockCatalog.loadInstalledApps()
                }.value
            }
        }
        .settingsPopup(isPresented: isPreviewPresented) {
            if let item = previewItem {
                SnapshotPreviewPopup(item: item, store: store)
            }
        }
    }

    // MARK: - Locked

    private var lockedState: some View {
        GlanceOffStateView(isUnlocking: isUnlocking, error: sessionError, action: unlock)
    }

    // MARK: - Unlocked

    private var unlockedState: some View {
        VStack(alignment: .leading, spacing: 18) {
            subTabBar

            switch selectedSubTab {
            case .protection:
                lendingModeSection
                masterProtectionSection
                walkAwaySection
                alertsAndSnapshotsSection
            case .appLock:
                appLockControlsSection
                lockedAppsSection
            case .activity:
                unknownFacesSection
                activitySection
            }
        }
    }

    private var subTabBar: some View {
        HStack(spacing: 6) {
            ForEach(SecuritySubTab.allCases) { tab in
                let selected = selectedSubTab == tab
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectedSubTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(tab.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                        if tab == .appLock && settings.appLockEnabled && !settings.lockedApps.isEmpty {
                            Text("\(settings.lockedApps.count)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(selected ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(SettingsMetrics.pickerPillFill))
                        } else if tab == .activity && !store.intruders.isEmpty {
                            Circle()
                                .fill(SettingsMetrics.destructiveFill)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .foregroundStyle(selected ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(
                        Capsule().fill(selected ? SettingsMetrics.selectedPillColor : SettingsMetrics.rowColor)
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            selected ? SettingsMetrics.selectedPillBorder : SettingsMetrics.rowBorder,
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Lending / Guest Mode (top-level, 1-click)

    private static let lendingPresets: [(label: String, minutes: Int)] = [
        ("5m", 5),
        ("10m", 10),
        ("15m", 15),
        ("30m", 30),
        ("60m", 60),
        ("No limit", 0),
    ]

    private var lendingModeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(text: "Lending mode")
            SettingsGroup {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(securityState.isLendingModeActive ? "Lending mode active" : "Lend your Mac safely")
                                .font(SettingsMetrics.rowFont.weight(.semibold))
                                .foregroundStyle(SettingsMetrics.textPrimary)
                            Text("Locks all private apps & Settings UI while pausing Walk-Away so a friend can use your Mac.")
                                .font(.system(size: 11))
                                .foregroundStyle(SettingsMetrics.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 6)
                        if securityState.isLendingModeActive {
                            Text(securityState.lendingRemainingText)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(SettingsMetrics.qualityGoodColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(SettingsMetrics.pickerPillFill))
                        }
                    }

                    // Simple duration presets + custom minutes stepper
                    HStack(spacing: 5) {
                        ForEach(Self.lendingPresets, id: \.minutes) { preset in
                            let selected = settings.lendingDurationMinutes == preset.minutes
                            Button {
                                settings.lendingDurationMinutes = preset.minutes
                            } label: {
                                Text(preset.label)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(selected ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule().fill(selected ? SettingsMetrics.selectedPillColor : SettingsMetrics.optionPreviewFill)
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? SettingsMetrics.selectedPillBorder : SettingsMetrics.rowBorder,
                                            lineWidth: 1
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        Text("Custom time:")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                        HStack(spacing: 6) {
                            Button {
                                settings.lendingDurationMinutes = max(0, settings.lendingDurationMinutes - 5)
                            } label: {
                                Image(systemName: "minus")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(SettingsMetrics.textPrimary)
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(SettingsMetrics.pickerPillFill))
                            }
                            .buttonStyle(.plain)

                            Text(settings.lendingDurationMinutes == 0 ? "No limit" : "\(settings.lendingDurationMinutes) min")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(SettingsMetrics.textPrimary)
                                .frame(minWidth: 58)

                            Button {
                                settings.lendingDurationMinutes = min(480, settings.lendingDurationMinutes + 5)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(SettingsMetrics.textPrimary)
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(SettingsMetrics.pickerPillFill))
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 4)

                        Button {
                            toggleLendingModeFromUI()
                        } label: {
                            Text(securityState.isLendingModeActive ? "End Lending" : "Start Lending")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 30)
                                .background(
                                    Capsule().fill(
                                        securityState.isLendingModeActive
                                            ? SettingsMetrics.destructiveFill
                                            : GlanceTheme.accent
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: - Master protection & Watchdog

    private var masterProtectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(text: "Master protection")
            SettingsGroup {
                SettingsRowContent(
                    title: "UI lock & AES-256 vault",
                    subtitle: "Settings & sensitive edits require Touch ID. Logs, snapshots, and security policy are encrypted on disk.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    Button {
                        SettingsAuthLock.shared.lockUI()
                    } label: {
                        Text("Lock UI")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SettingsMetrics.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(SettingsMetrics.neutralButtonFill))
                            .overlay(
                                Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Lock Settings UI immediately while keeping Face Unlock active")
                }
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Lock out after failed attempts",
                    subtitle: "Pauses Face Unlock after repeated failures or spoofs until unlocked once via Touch ID or Mac password.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: protectedBinding(
                        get: { settings.failedAttemptLockoutEnabled },
                        set: { settings.failedAttemptLockoutEnabled = $0 },
                        requireAuthWhen: false,
                        reason: "Disable failed-attempt lockout"
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Pause Face Unlock after",
                    subtitle: securityState.isFaceUnlockLockedOut
                        ? "Currently paused — unlock once with Touch ID or password."
                        : "Consecutive failed face attempts before requiring Touch ID.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    SettingsMenuPickerPill(label: "\(settings.failedAttemptLockoutLimit) tries") {
                        ForEach([3, 5, 10], id: \.self) { count in
                            Button("\(count) tries") {
                                updateFailedAttemptLimit(count)
                            }
                        }
                    }
                }
                .opacity(settings.failedAttemptLockoutEnabled ? 1 : 0.4)
                .allowsHitTesting(settings.failedAttemptLockoutEnabled)
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Auto-relaunch if force-quit",
                    subtitle: "Automatically restarts Glance if killed in Activity Monitor. Owner-authorized Quit still exits cleanly.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: protectedBinding(
                        get: { settings.keepAliveWatchdogEnabled },
                        set: { newValue in
                            settings.keepAliveWatchdogEnabled = newValue
                            KeepAliveWatchdog.setEnabled(newValue)
                        },
                        requireAuthWhen: false,
                        reason: "Disable auto-relaunch watchdog"
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "System uninstall protection",
                    subtitle: uninstallProtectionSubtitle,
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    if uninstallProtection.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 34, height: 20)
                    } else {
                        GlanceToggle(isOn: Binding(
                            get: { uninstallProtection.isProtected },
                            set: { newValue in
                                guard newValue != uninstallProtection.isProtected else { return }
                                Task {
                                    if !newValue {
                                        guard await SettingsAuthLock.shared.authorizeSensitiveAction(
                                            reason: "Disable system uninstall protection"
                                        ) else { return }
                                    }
                                    _ = await uninstallProtection.setProtected(newValue)
                                }
                            }
                        ))
                        .disabled(!uninstallProtection.isInApplicationsFolder)
                        .opacity(uninstallProtection.isInApplicationsFolder ? 1 : 0.4)
                    }
                }
            }
            .onAppear {
                uninstallProtection.refreshStatus()
            }
        }
    }

    private var uninstallProtectionSubtitle: String {
        if let err = uninstallProtection.lastError, !err.isEmpty {
            return err
        }
        if !uninstallProtection.isInApplicationsFolder {
            return "Move Glance Enhanced to /Applications to enable system-level uninstall protection."
        }
        if uninstallProtection.isProtected {
            return "Active — app bundle is locked with root:wheel + uchg so nobody can drag it to Trash."
        }
        return "Locks the app bundle with root:wheel + uchg. Requires administrator password to remove."
    }

    // MARK: - Walk-away auto-lock

    private var walkAwaySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(text: "Walk-away auto-lock")
            SettingsGroup {
                SettingsRowContent(
                    title: "Auto-lock when away",
                    subtitle: "Checks every 30s for 5s and locks if you leave or someone else sits down.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: protectedBinding(
                        get: { settings.walkAwayAutoLockEnabled },
                        set: { settings.walkAwayAutoLockEnabled = $0 },
                        requireAuthWhen: false,
                        reason: "Disable walk-away auto-lock"
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Keep unlocked for any face",
                    subtitle: "Stays unlocked while anyone is present; locks only when no face is seen.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: protectedBinding(
                        get: { settings.walkAwayAllowAnyFace },
                        set: { settings.walkAwayAllowAnyFace = $0 },
                        requireAuthWhen: true,
                        reason: "Allow any face to keep Mac unlocked"
                    ))
                }
                .opacity(settings.walkAwayAutoLockEnabled ? 1 : 0.4)
                .allowsHitTesting(settings.walkAwayAutoLockEnabled)
            }
        }
    }

    // MARK: - Alerts & snapshots

    private var alertsAndSnapshotsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(text: "Alerts & snapshots")
            SettingsGroup {
                SettingsRowContent(
                    title: "Save encrypted snapshots",
                    subtitle: "Captures unlocks, unknown faces, and spoof attempts encrypted inside Glance's core folder.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: protectedBinding(
                        get: { settings.securitySnapshotsEnabled },
                        set: { settings.securitySnapshotsEnabled = $0 },
                        requireAuthWhen: false,
                        reason: "Disable security snapshots"
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "False entry notifications",
                    subtitle: "Notify on failed face attempts, unknown faces, or spoof blocks everywhere. Logs and snapshots still record silently when off.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: $settings.falseEntryNotificationsEnabled)
                }
                SettingsGroupDivider()
                SettingsActionRowContent(
                    title: "Core security folder",
                    buttonTitle: "Open"
                ) {
                    store.openCoreFolder()
                }
            }
        }
    }

    // MARK: - App Lock

    private var appLockControlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(text: "App Lock gatekeeper")
            SettingsGroup {
                SettingsRowContent(
                    title: "Enable App Lock",
                    subtitle: "Requires Face ID or Touch ID before opening locked apps. Logs failed attempts with snapshots.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: protectedBinding(
                        get: { settings.appLockEnabled },
                        set: { newValue in
                            settings.appLockEnabled = newValue
                            if !newValue {
                                appLockMonitor.lockAllAppsNow()
                            }
                        },
                        requireAuthWhen: false,
                        reason: "Disable App Lock"
                    ))
                }
                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Rim light in App Lock",
                    subtitle: "Lights the screen edges during App Lock face scans in dim rooms or dark backgrounds.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: $settings.appLockEdgeLightEnabled)
                }
                .opacity(settings.appLockEnabled ? 1 : 0.4)
                .allowsHitTesting(settings.appLockEnabled)

                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Multitasking idle lock",
                    subtitle: "Keep unlocked while multitasking until quit/Mac lock, or auto-hide after 5 min / 1 min idle.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    SettingsMenuPickerPill(label: settings.appLockRelockPolicy.title) {
                        ForEach(AppLockRelockPolicy.allCases) { policy in
                            Button(policy.title) {
                                updateRelockPolicy(policy)
                            }
                        }
                    }
                }
                .opacity(settings.appLockEnabled ? 1 : 0.4)
                .allowsHitTesting(settings.appLockEnabled)

                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Protect system tools",
                    subtitle: "Locks Activity Monitor, Terminal, and System Settings with Touch ID to prevent tampering.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    GlanceToggle(isOn: Binding(
                        get: { allSystemToolsProtected },
                        set: { newValue in toggleSystemToolsPreset(newValue) }
                    ))
                }
                .opacity(settings.appLockEnabled ? 1 : 0.4)
                .allowsHitTesting(settings.appLockEnabled)

                SettingsGroupDivider()
                SettingsRowContent(
                    title: "Quick lockdown",
                    subtitle: appLockMonitor.unlockedBundleIDs.isEmpty
                        ? "Panic Lock immediately locks all apps, Settings, and your Mac screen."
                        : "\(appLockMonitor.unlockedBundleIDs.count) unlocked app(s) right now.",
                    subtitleMaxWidth: SettingsMetrics.rowSubtitleMaxWidth
                ) {
                    HStack(spacing: 6) {
                        if settings.appLockEnabled && !appLockMonitor.unlockedBundleIDs.isEmpty {
                            Button("Lock Apps") {
                                appLockMonitor.lockAllAppsNow()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(SettingsMetrics.textPrimary)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(Capsule().fill(SettingsMetrics.neutralButtonFill))
                            .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: 1))
                        }

                        Button {
                            SecurityStateController.shared.triggerPanicLock(
                                coordinator: coordinator,
                                appLockMonitor: appLockMonitor
                            )
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.shield.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("Panic Lock")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(Capsule().fill(SettingsMetrics.destructiveFill))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var lockedAppsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                SettingsSectionTitle(text: "Locked apps")
                HStack(spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showingAppPicker.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showingAppPicker ? "xmark" : "plus")
                                .font(.system(size: 10, weight: .bold))
                            Text(showingAppPicker ? "Done" : "Add App")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(SettingsMetrics.neutralButtonFill))
                        .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button {
                        browseForAppBundle()
                    } label: {
                        Text("Browse…")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(SettingsMetrics.rowColor))
                            .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Choose any .app bundle from Finder")
                }
                .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
                .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
            }

            if showingAppPicker {
                appPickerCard
            }

            SettingsGroup {
                if settings.lockedApps.isEmpty {
                    emptyInfoRow(
                        icon: "lock.app.dashed",
                        text: "No apps locked yet. Click \"Add App\" above or toggle \"Protect system tools\"."
                    )
                } else {
                    ForEach(Array(settings.lockedApps.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { SettingsGroupDivider() }
                        lockedAppRow(entry)
                    }
                }
            }
        }
    }

    private var appPickerCard: some View {
        SettingsGroup {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                    TextField("Search installed apps…", text: $appSearchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    if !appSearchText.isEmpty {
                        Button {
                            appSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(SettingsMetrics.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsMetrics.optionPreviewFill))

                if availableAppsToAdd.isEmpty {
                    Text("No matching unlocked apps found.")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                        .padding(.vertical, 6)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(availableAppsToAdd.prefix(40)) { app in
                                Button {
                                    addLockedApp(bundleID: app.bundleIdentifier, displayName: app.displayName)
                                } label: {
                                    HStack(spacing: 9) {
                                        Image(nsImage: AppLockCatalog.icon(for: app.bundleIdentifier))
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 22, height: 22)
                                        Text(app.displayName)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(SettingsMetrics.textPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Image(systemName: "plus.circle.fill")
                                            .font(.system(size: 14))
                                            .foregroundStyle(GlanceTheme.accent)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 170)
                }
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 10)
        }
    }

    private func lockedAppRow(_ entry: LockedAppEntry) -> some View {
        let isCurrentlyUnlocked = appLockMonitor.unlockedBundleIDs.contains(entry.bundleIdentifier)
        return HStack(spacing: 10) {
            Image(nsImage: AppLockCatalog.icon(for: entry.bundleIdentifier))
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.displayName)
                        .font(SettingsMetrics.rowFont.weight(.medium))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .lineLimit(1)
                    if isCurrentlyUnlocked {
                        Circle()
                            .fill(SettingsMetrics.qualityGoodColor)
                            .frame(width: 6, height: 6)
                            .help("Currently unlocked")
                    }
                }
                Text(entry.authMethod == .touchIDOnly ? "Touch ID / Password only" : "Face + Touch ID fallback")
                    .font(.system(size: 10))
                    .foregroundStyle(SettingsMetrics.textTertiary)
            }

            Spacer(minLength: 6)

            Button {
                toggleAuthMethod(for: entry)
            } label: {
                Text(entry.authMethod.shortTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(SettingsMetrics.pickerPillFill))
                    .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Click to switch between Face + Touch ID and Touch ID only")

            Button {
                removeLockedApp(entry)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(SettingsMetrics.pickerPillFill))
            }
            .buttonStyle(.plain)
            .help("Unlock and remove \(entry.displayName)")
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 9)
    }

    // MARK: - App Lock Mutations

    private func addLockedApp(bundleID: String, displayName: String, authMethod: AppLockAuthMethod? = nil) {
        guard !AppLockCatalog.isNeverLockable(bundleID),
              !settings.lockedApps.contains(where: { $0.bundleIdentifier == bundleID })
        else { return }
        let method = authMethod ?? (AppLockCatalog.systemToolsBundleIDs.contains(bundleID) ? .touchIDOnly : .faceOrTouchID)
        settings.lockedApps.append(
            LockedAppEntry(bundleIdentifier: bundleID, displayName: displayName, authMethod: method)
        )
        if !settings.appLockEnabled {
            settings.appLockEnabled = true
        }
        appLockMonitor.enforceLockedState(for: bundleID)
    }

    private func browseForAppBundle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK,
              let url = panel.url,
              let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier,
              !AppLockCatalog.isNeverLockable(bundleID)
        else { return }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        addLockedApp(bundleID: bundleID, displayName: name)
    }

    private func toggleAuthMethod(for entry: LockedAppEntry) {
        let next: AppLockAuthMethod = entry.authMethod == .faceOrTouchID ? .touchIDOnly : .faceOrTouchID
        let apply = {
            if let idx = settings.lockedApps.firstIndex(where: { $0.bundleIdentifier == entry.bundleIdentifier }) {
                settings.lockedApps[idx].authMethod = next
            }
        }
        // Weakening from Touch ID only -> Face + Touch ID requires fresh Touch ID confirmation.
        if next == .faceOrTouchID {
            Task {
                guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Allow Face Unlock for \(entry.displayName)") else { return }
                apply()
            }
        } else {
            apply()
        }
    }

    private func removeLockedApp(_ entry: LockedAppEntry) {
        Task {
            guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Remove App Lock from \(entry.displayName)") else { return }
            settings.lockedApps.removeAll { $0.bundleIdentifier == entry.bundleIdentifier }
            appLockMonitor.clearState(for: entry.bundleIdentifier)
        }
    }

    private func toggleSystemToolsPreset(_ enable: Bool) {
        if enable {
            for tool in AppLockCatalog.systemToolsEntries {
                addLockedApp(bundleID: tool.bundleIdentifier, displayName: tool.displayName, authMethod: .touchIDOnly)
            }
        } else {
            Task {
                guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Unlock system tools (Activity Monitor, Terminal, System Settings)") else { return }
                settings.lockedApps.removeAll { AppLockCatalog.systemToolsBundleIDs.contains($0.bundleIdentifier) }
                for id in AppLockCatalog.systemToolsBundleIDs {
                    appLockMonitor.clearState(for: id)
                }
            }
        }
    }

    private func toggleLendingModeFromUI() {
        if securityState.isLendingModeActive {
            Task {
                guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "End Lending Mode") else { return }
                securityState.endLendingMode(appLockMonitor: appLockMonitor)
            }
        } else {
            let mins = settings.lendingDurationMinutes
            Task {
                guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Start Lending Mode") else { return }
                securityState.startLendingMode(minutes: mins, appLockMonitor: appLockMonitor)
            }
        }
    }

    private func updateFailedAttemptLimit(_ count: Int) {
        guard count != settings.failedAttemptLockoutLimit else { return }
        if count > settings.failedAttemptLockoutLimit {
            Task {
                guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Increase failed-attempt lockout limit") else { return }
                settings.failedAttemptLockoutLimit = count
            }
        } else {
            settings.failedAttemptLockoutLimit = count
        }
    }

    private func updateRelockPolicy(_ next: AppLockRelockPolicy) {
        let current = settings.appLockRelockPolicy
        guard next != current else { return }
        // Stricter (shorter idle time) applies immediately; relaxing requires Touch ID.
        let order: [AppLockRelockPolicy] = [.immediately, .oneMinute, .fiveMinutes, .onQuitOnly]
        let curRank = order.firstIndex(of: current) ?? 3
        let nextRank = order.firstIndex(of: next) ?? 3
        if nextRank > curRank {
            Task {
                guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Relax App Lock idle timeout") else { return }
                settings.appLockRelockPolicy = next
            }
        } else {
            settings.appLockRelockPolicy = next
        }
    }

    // MARK: - Unknown faces (repeat-attempt record)

    private var unknownFacesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                SettingsSectionTitle(text: "Unknown faces")
                if !store.intruders.isEmpty {
                    Text("\(store.intruders.count)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(SettingsMetrics.pickerPillFill))
                        .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
                        .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
                }
            }

            SettingsGroup {
                if store.intruders.isEmpty {
                    emptyInfoRow(
                        icon: "person.fill.questionmark",
                        text: "Completely unknown people who try to unlock your Mac or locked apps are tracked here across repeat attempts."
                    )
                } else {
                    ForEach(Array(store.intruders.enumerated()), id: \.element.id) { index, profile in
                        if index > 0 { SettingsGroupDivider() }
                        intruderRow(profile)
                    }
                }
            }
        }
    }

    private func intruderRow(_ profile: IntruderProfile) -> some View {
        let isExpanded = expandedIntruderIDs.contains(profile.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                snapshotThumbnail(
                    filename: profile.latestSnapshotFilename,
                    size: 40,
                    fallbackIcon: "person.crop.circle.badge.exclamationmark",
                    fallbackTint: SettingsMetrics.destructiveFill
                ) {
                    if let file = profile.latestSnapshotFilename {
                        openPreview(
                            title: profile.label,
                            subtitle: "\(profile.attemptCount) recorded attempt\(profile.attemptCount == 1 ? "" : "s")",
                            timestamp: profile.lastSeen,
                            filename: file
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(profile.label)
                            .font(SettingsMetrics.rowFont.weight(.medium))
                            .foregroundStyle(SettingsMetrics.textPrimary)
                        Text("\(profile.attemptCount) \(profile.attemptCount == 1 ? "attempt" : "attempts")")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(SettingsMetrics.destructiveFill.opacity(0.85)))
                    }
                    Text("Last seen \(Self.relativeDateString(profile.lastSeen))")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                }

                Spacer(minLength: 6)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if isExpanded {
                            expandedIntruderIDs.remove(profile.id)
                        } else {
                            expandedIntruderIDs.insert(profile.id)
                        }
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(SettingsMetrics.pickerPillFill))
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "Hide attempts" : "Show attempts")

                Button {
                    Task {
                        guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Delete \(profile.label) record") else { return }
                        store.deleteIntruder(profile)
                        expandedIntruderIDs.remove(profile.id)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(SettingsMetrics.pickerPillFill))
                }
                .buttonStyle(.plain)
                .help("Remove record")
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 10)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(profile.attempts.prefix(15)) { attempt in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(SettingsMetrics.destructiveFill.opacity(0.75))
                                .frame(width: 5, height: 5)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(attempt.reason)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(SettingsMetrics.textPrimary)
                                Text(Self.fullDateString(attempt.timestamp))
                                    .font(.system(size: 10))
                                    .foregroundStyle(SettingsMetrics.textTertiary)
                            }
                            Spacer(minLength: 4)
                            if let file = attempt.snapshotFilename, store.snapshotURL(for: file) != nil {
                                Button("View") {
                                    openPreview(
                                        title: profile.label,
                                        subtitle: attempt.reason,
                                        timestamp: attempt.timestamp,
                                        filename: file
                                    )
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(GlanceTheme.accent)
                            }
                        }
                    }
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalInset + 8)
                .padding(.bottom, 10)
            }
        }
    }

    // MARK: - Activity log

    private var activitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                SettingsSectionTitle(text: "Activity")
                if !store.events.isEmpty {
                    Button("Clear") {
                        Task {
                            guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Clear security activity log") else { return }
                            store.clearEvents()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
                    .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
                }
            }

            HStack(spacing: 6) {
                ForEach(ActivityFilter.allCases) { filter in
                    let selected = activityFilter == filter
                    Button {
                        activityFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(selected ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                Capsule().fill(selected ? SettingsMetrics.selectedPillColor : SettingsMetrics.rowColor)
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? SettingsMetrics.selectedPillBorder : SettingsMetrics.rowBorder,
                                    lineWidth: 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }

            SettingsGroup {
                if filteredEvents.isEmpty {
                    emptyInfoRow(
                        icon: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                        text: "No security or unlock activity recorded yet."
                    )
                } else {
                    ForEach(Array(filteredEvents.enumerated()), id: \.element.id) { index, event in
                        if index > 0 { SettingsGroupDivider() }
                        activityRow(event)
                    }
                }
            }
        }
    }

    private func activityRow(_ event: SecurityEvent) -> some View {
        HStack(spacing: 10) {
            snapshotThumbnail(
                filename: event.snapshotFilename,
                size: 36,
                fallbackIcon: iconName(for: event.kind),
                fallbackTint: accentColor(for: event.kind)
            ) {
                if let file = event.snapshotFilename {
                    openPreview(
                        title: event.kind.title,
                        subtitle: event.detail,
                        timestamp: event.timestamp,
                        filename: file
                    )
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accentColor(for: event.kind))
                        .frame(width: 6, height: 6)
                    Text(event.kind.title)
                        .font(SettingsMetrics.rowFont.weight(.medium))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    if let ms = event.durationMs, ms > 0 {
                        Text("\(ms)ms")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(SettingsMetrics.pickerPillFill))
                    }
                }
                Text(event.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.fullDateString(event.timestamp))
                    .font(.system(size: 10))
                    .foregroundStyle(SettingsMetrics.textTertiary)
            }

            Spacer(minLength: 4)

            if let file = event.snapshotFilename, store.snapshotURL(for: file) != nil {
                Button {
                    openPreview(
                        title: event.kind.title,
                        subtitle: event.detail,
                        timestamp: event.timestamp,
                        filename: file
                    )
                } label: {
                    Image(systemName: "photo")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(SettingsMetrics.pickerPillFill))
                }
                .buttonStyle(.plain)
                .help("View snapshot")
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 9)
    }

    // MARK: - Helpers

    private func snapshotThumbnail(
        filename: String?,
        size: CGFloat,
        fallbackIcon: String,
        fallbackTint: Color,
        onTap: @escaping () -> Void
    ) -> some View {
        let image = store.snapshotImage(for: filename)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button(action: onTap) {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        SettingsMetrics.optionPreviewFill
                        Image(systemName: fallbackIcon)
                            .font(.system(size: size * 0.42, weight: .medium))
                            .foregroundStyle(fallbackTint)
                    }
                }
            }
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(shape.strokeBorder(SettingsMetrics.rowBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(image == nil)
    }

    private func emptyInfoRow(icon: String, text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(SettingsMetrics.textTertiary)
                .frame(width: 24)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(SettingsMetrics.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 12)
    }

    private func openPreview(title: String, subtitle: String, timestamp: Date, filename: String) {
        withAnimation(SettingsMetrics.popupAnimation) {
            previewItem = SnapshotPreviewItem(
                title: title,
                subtitle: subtitle,
                timestamp: timestamp,
                filename: filename
            )
        }
    }

    private func iconName(for kind: SecurityEventKind) -> String {
        switch kind {
        case .unlocked: return "checkmark.shield.fill"
        case .unknownFace: return "person.fill.xmark"
        case .spoofAttempt: return "exclamationmark.shield.fill"
        case .walkAwayLocked: return "lock.fill"
        case .tamperDetected: return "exclamationmark.lock.fill"
        }
    }

    private func accentColor(for kind: SecurityEventKind) -> Color {
        switch kind {
        case .unlocked: return SettingsMetrics.qualityGoodColor
        case .unknownFace, .spoofAttempt, .tamperDetected: return SettingsMetrics.destructiveFill
        case .walkAwayLocked: return SettingsMetrics.cautionColor
        }
    }

    private func protectedBinding(
        get: @escaping () -> Bool,
        set: @escaping (Bool) -> Void,
        requireAuthWhen targetValue: Bool,
        reason: String
    ) -> Binding<Bool> {
        Binding(
            get: get,
            set: { newValue in
                guard newValue != get() else { return }
                if newValue == targetValue {
                    Task {
                        guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: reason) else { return }
                        set(newValue)
                    }
                } else {
                    set(newValue)
                }
            }
        )
    }

    private func unlock() {
        isUnlocking = true
        sessionError = nil
        Task {
            await pocController.unlockSession()
            sessionError = pocController.sessionError
            isUnlocking = false
        }
    }

    private static func relativeDateString(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }

    private static func fullDateString(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct SnapshotPreviewPopup: View {
    let item: SnapshotPreviewItem
    let store: SecurityActivityStore

    var body: some View {
        VStack(spacing: 12) {
            if let image = store.snapshotImage(for: item.filename) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(SettingsMetrics.rowBorder, lineWidth: 1)
                    )
            } else {
                Text("Snapshot file is no longer available.")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .padding(.vertical, 24)
            }

            VStack(spacing: 3) {
                Text(item.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                Text(item.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.timestamp.formatted(date: .abbreviated, time: .standard))
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsMetrics.textTertiary)
            }

            if store.snapshotURL(for: item.filename) != nil {
                Button {
                    Task {
                        guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Export security snapshot") else { return }
                        let safeTitle = item.title.replacingOccurrences(of: " ", with: "_")
                        store.exportSnapshot(filename: item.filename, suggestedName: "Glance_\(safeTitle).jpg")
                    }
                } label: {
                    Text("Export JPEG…")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(Capsule().fill(SettingsMetrics.neutralButtonFill))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 16)
    }
}
