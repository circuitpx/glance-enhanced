//
//  AboutSettingsPage.swift
//  glance
//

import SwiftUI
import AppKit

struct AboutSettingsPage: View {
    @Bindable var updater: UpdaterController
    let environment: AppEnvironment

    /// Secret-tap state for revealing the Debug/Face Lab sidebar section —
    /// see `AppEnvironment.isDebugSectionRevealed`. A pause over a second
    /// resets the count, so this requires 5 *consecutive* taps.
    @State private var iconTapCount = 0
    @State private var lastTapDate: Date?
    private let requiredTapCount = 5
    private let tapResetInterval: TimeInterval = 1.0

    /// Set once "Clear" has been held down — the popup is the second, final ask.
    @State private var isConfirmingClear = false
    @State private var isEditingToken = false
    @State private var tokenDraft = ""

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            header
            updatesGroup
            creditsSection
            SettingsGroup {
                SettingsRowContent(title: "Clear all data") {
                    HoldToConfirmButton(title: "Clear") {
                        withAnimation(SettingsMetrics.popupAnimation) { isConfirmingClear = true }
                    }
                }
            }
        }
        .clearAllDataPopup(isPresented: $isConfirmingClear)
    }

    private var header: some View {
        VStack(spacing: 2) {
            Image("appicon")
                .resizable()
                .frame(width: 80, height: 80)
                .padding(.top, 16)
                .padding(.bottom, 8)
                .contentShape(Rectangle())
                .onTapGesture(perform: handleIconTap)

            Text("Glance Enhanced")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(SettingsMetrics.textPrimary)

            Text(versionString)
                .font(.system(size: 12))
                .foregroundStyle(SettingsMetrics.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 16)
    }

    private var updatesGroup: some View {
        SettingsGroup {
            updateStatusRow

            SettingsGroupDivider()

            SettingsRowContent(title: "Automatically check for updates") {
                GlanceToggle(isOn: $updater.automaticallyChecksForUpdates)
            }

            SettingsGroupDivider()

            tokenConfigRow

            SettingsGroupDivider()

            SettingsActionRowContent(
                title: "GitHub Releases",
                buttonTitle: "Open"
            ) {
                NSWorkspace.shared.open(UpdaterController.releasesPageURL)
            }
        }
    }

    @ViewBuilder
    private var updateStatusRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(updateRowTitle)
                        .font(SettingsMetrics.rowFont)
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    if let subtitle = updateRowSubtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(updateRowSubtitleColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                updateActionControl
            }

            if case .downloading(_, let downloaded, let total, _) = updater.phase {
                let ratio = total > 0 ? min(1.0, max(0.0, Double(downloaded) / Double(total))) : 0
                ProgressView(value: ratio)
                    .tint(GlanceTheme.accent)
                    .animation(.linear(duration: 0.08), value: ratio)
            } else if case .verifying = updater.phase {
                ProgressView()
                    .controlSize(.small)
            } else if case .installing = updater.phase {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 10)
    }

    private var updateRowTitle: String {
        switch updater.phase {
        case .idle, .upToDate, .error:
            return "Check for Updates"
        case .checking:
            return "Checking GitHub Releases…"
        case .updateAvailable(let release):
            return "Update Available: v\(release.version)"
        case .downloading(let release, let downloaded, let total, _):
            let pct = total > 0 ? Int((Double(downloaded) / Double(total)) * 100.0) : 0
            return "Downloading v\(release.version) (\(pct)%)…"
        case .verifying(let step):
            return step
        case .installing:
            return "Installing & Relaunching…"
        }
    }

    private var updateRowSubtitle: String? {
        switch updater.phase {
        case .idle:
            return "Source: github.com/\(UpdaterController.repoOwner)/\(UpdaterController.repoName)"
        case .checking:
            return "Contacting GitHub Releases API…"
        case .upToDate(let date):
            return "You're up to date (checked \(date.formatted(date: .omitted, time: .shortened)))."
        case .updateAvailable(let release):
            if let delta = release.deltaAsset, UpdaterController.canApplyDeltaLocally() {
                let deltaMB = Double(delta.sizeBytes) / (1024 * 1024)
                let hashBadge = delta.expectedSHA256 != nil ? "SHA-256 + Apple signature verified" : "Apple signature verified"
                return String(format: "%.1f MB fast delta update · %@", deltaMB, hashBadge)
            }
            let mb = Double(release.dmgAsset.sizeBytes) / (1024 * 1024)
            let hashBadge = release.dmgAsset.expectedSHA256 != nil ? "SHA-256 + Apple signature verified" : "Apple signature verified"
            return String(format: "%.1f MB · %@", mb, hashBadge)
        case .downloading(_, let downloaded, let total, let isDelta):
            let doneMB = Double(downloaded) / (1024 * 1024)
            let totalMB = Double(max(total, 1)) / (1024 * 1024)
            let kind = isDelta ? "Fast delta" : "Full installer"
            return String(format: "%.1f MB of %.1f MB · %@", doneMB, totalMB, kind)
        case .verifying:
            return "Checking SHA-256 digest and Apple Developer Team ID."
        case .installing:
            return "Swapping bundle safely and relaunching Glance…"
        case .error(let msg):
            return msg
        }
    }

    private var updateRowSubtitleColor: Color {
        switch updater.phase {
        case .error:
            return SettingsMetrics.qualityFairColor
        default:
            return SettingsMetrics.textPrimary.opacity(0.70)
        }
    }

    @ViewBuilder
    private var updateActionControl: some View {
        switch updater.phase {
        case .updateAvailable(let release):
            Button {
                updater.installAvailableUpdate()
            } label: {
                Text("Install v\(release.version)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(GlanceTheme.accent))
            }
            .buttonStyle(.plain)
        case .checking, .downloading:
            Button {
                updater.cancelActiveOperation()
            } label: {
                Text("Cancel")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(SettingsMetrics.rowColor))
                    .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth))
            }
            .buttonStyle(.plain)
        case .verifying, .installing:
            EmptyView()
        default:
            Button {
                updater.checkForUpdates()
            } label: {
                Text("Check")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(SettingsMetrics.rowColor))
                    .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth))
            }
            .buttonStyle(.plain)
            .disabled(!updater.canCheckForUpdates)
        }
    }

    private var tokenConfigRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Private Repo Token")
                        .font(SettingsMetrics.rowFont)
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    Text(updater.hasSavedToken ? "Saved securely in macOS Keychain" : "Optional — needed for private GitHub repo updates")
                        .font(.system(size: 11))
                        .foregroundStyle(updater.hasSavedToken ? SettingsMetrics.textPrimary.opacity(0.70) : SettingsMetrics.textSecondary)
                }
                Spacer()
                if updater.hasSavedToken && !isEditingToken {
                    Button {
                        updater.removeGitHubToken()
                    } label: {
                        Text("Remove")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(SettingsMetrics.rowColor))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    isEditingToken.toggle()
                    tokenDraft = ""
                } label: {
                    Text(isEditingToken ? "Close" : (updater.hasSavedToken ? "Update" : "Set Token"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(SettingsMetrics.rowColor))
                        .overlay(Capsule().strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth))
                }
                .buttonStyle(.plain)
            }

            if isEditingToken {
                HStack(spacing: 8) {
                    SecureField("github_pat_… (Contents: Read-only)", text: $tokenDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button {
                        if updater.saveGitHubToken(tokenDraft) {
                            tokenDraft = ""
                            isEditingToken = false
                        }
                    } label: {
                        Text("Save")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(GlanceTheme.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 10)
    }

    private var creditsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(text: "Credits")
            SettingsGroup {
                ForEach(Array(Self.credits.enumerated()), id: \.element.name) { index, credit in
                    if index > 0 { SettingsGroupDivider() }
                    CreditRow(credit: credit)
                }
            }
        }
    }

    private static let credits: [Credit] = [
        Credit(name: "Glance (Original)", note: "Original creator Jonathan Zhou (@jonnyoo).", icon: "appicon",
               url: URL(string: "https://github.com/jonnyoo/glance")!),
        Credit(name: "The Boring Notch", note: "For the notch window physics.", icon: "CreditBoringNotch",
               url: URL(string: "https://github.com/TheBoredTeam/boring.notch")!),
        Credit(name: "InsightFace", note: "The ArcFace model doing the recognition.", icon: "CreditInsightFace",
               url: URL(string: "https://github.com/deepinsight/insightface")!),
        Credit(name: "Alcove", note: "Big design inspiration.", icon: "CreditAlcove",
               url: URL(string: "https://tryalcove.com")!),
    ]

    private func handleIconTap() {
        let now = Date()
        if let lastTapDate, now.timeIntervalSince(lastTapDate) > tapResetInterval {
            iconTapCount = 0
        }
        lastTapDate = now
        iconTapCount += 1
        guard iconTapCount >= requiredTapCount else { return }
        iconTapCount = 0
        environment.isDebugSectionRevealed = true
    }
}

// MARK: - Credits

private struct Credit {
    let name: String
    let note: String
    /// Asset-catalog image of the project's app icon or logo.
    let icon: String
    let url: URL
}

/// The whole row opens the project's page, with an outbound arrow marking it as a link.
private struct CreditRow: View {
    let credit: Credit

    var body: some View {
        Button {
            NSWorkspace.shared.open(credit.url)
        } label: {
            // `SettingsRowContent`'s layout and metrics, with the project's icon leading.
            HStack(spacing: 10) {
                Image(credit.icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(credit.name)
                        .font(SettingsMetrics.rowFont)
                        .foregroundStyle(SettingsMetrics.textPrimary)
                    Text(credit.note)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textSecondary)
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .frame(minHeight: SettingsMetrics.rowHeight)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .scrollEdgeBlur()
        }
        .buttonStyle(.plain)
        .help(credit.url.absoluteString)
    }
}

// MARK: - Clear all data popup

extension View {
    /// The "Clear all data" confirmation, shared by About's row and the locked pages' recovery button
    /// (`GlanceOffStateView`), so wiping everything always asks the same way.
    func clearAllDataPopup(isPresented: Binding<Bool>) -> some View {
        settingsPopup(isPresented: isPresented) {
            ClearAllDataPopup(
                onCancel: { withAnimation(SettingsMetrics.popupAnimation) { isPresented.wrappedValue = false } },
                onConfirm: {
                    Task {
                        guard await SettingsAuthLock.shared.authorizeSensitiveAction(reason: "Erase all Glance data") else { return }
                        GlanceDataReset.clearAllDataAndRelaunch()
                    }
                }
            )
        }
    }
}

/// The final ask after "Clear" has been held: what's about to go — one tile
/// each, wearing the matching tab's icon — then Go back beside a red Clear.
/// Deliberately no default-action shortcut, so Return can't wipe everything
/// by reflex.
private struct ClearAllDataPopup: View {
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 14) {
                DrawOnSymbol(name: "square.stack.3d.up.fill")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                // Broken by hand so the lines split evenly rather than
                // leaving "all Glance data?" to wrap wherever it falls.
                Text("Are you sure you want\nto clear all Glance data?")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)

            HStack(spacing: 8) {
                ClearedDataTile(icon: SettingsTab.yourFace.icon, title: "Face data")
                ClearedDataTile(icon: SettingsTab.password.icon, title: "Password")
                ClearedDataTile(icon: SettingsTab.general.icon, title: "Settings")
            }
            // Keeps the tiles one shared height whatever their labels.
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                popupButton("Go back", fill: SettingsMetrics.neutralButtonFill,
                            foreground: SettingsMetrics.textPrimary, action: onCancel)
                popupButton("Clear", fill: SettingsMetrics.destructiveFill,
                            foreground: .white, action: onConfirm)
            }
        }
    }
}

private extension ClearAllDataPopup {
    /// The popup's two equal-width capsule buttons.
    func popupButton(_ title: String, fill: Color, foreground: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(Capsule().fill(fill))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// An SF Symbol that draws itself on (SF Symbols 7's Draw On) once it's on
/// screen. Fresh state each time the popup opens, so it redraws every time.
/// Before macOS 26 it's simply shown.
private struct DrawOnSymbol: View {
    let name: String

    @State private var isDrawn = false

    var body: some View {
        if #available(macOS 26.0, *) {
            Image(systemName: name)
                // Active = not yet drawn; turning it off plays the draw.
                .symbolEffect(.drawOn, isActive: !isDrawn)
                .task {
                    // Lets the card's scale-up mostly settle first, so the
                    // stroke isn't half over before the popup is readable.
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled else { return }
                    isDrawn = true
                }
        } else {
            Image(systemName: name)
        }
    }
}

/// One thing "Clear" removes: its tab's glyph over a short label, on a
/// row-styled tile.
private struct ClearedDataTile: View {
    let icon: SettingsTabIcon
    let title: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 8) {
            glyph
                .foregroundStyle(SettingsMetrics.textPrimary)
                .frame(height: 22)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SettingsMetrics.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(shape.fill(SettingsMetrics.rowColor))
        .overlay(shape.strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var glyph: some View {
        switch icon {
        case .system(let name):
            Image(systemName: name)
                .font(.system(size: 18, weight: .medium))
        case .asset(let name):
            Image(name)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
        }
    }
}
