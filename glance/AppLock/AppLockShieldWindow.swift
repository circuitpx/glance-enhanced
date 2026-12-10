//
//  AppLockShieldWindow.swift
//  glance
//
//  Dynamic Island / Notch App Lock overlay.
//  Blooms seamlessly out of the MacBook's physical notch (using Glance's `NotchShape`) or drops
//  as a jet-black Dynamic Island pill on non-notched displays — keeping the entire desktop
//  unobstructed while the locked app stays cleanly suppressed in the background via `app.hide()`.
//

import AppKit
import ApplicationServices
import Observation
import SwiftUI

@Observable
@MainActor
final class AppLockShieldState {
    var appName: String = ""
    var appIcon: NSImage = NSImage()
    var authMethod: AppLockAuthMethod = .faceOrTouchID
    var statusText: String = "Looking for your face…"
    var isScanningFace: Bool = false
    var isAuthenticatingTouchID: Bool = false
    var isUnlockedSuccess: Bool = false
    var errorText: String?
    /// Drives the spring bloom/collapse animation inside `AppLockIslandView`.
    var isExpanded: Bool = false
}

@MainActor
final class AppLockShieldController {
    let state = AppLockShieldState()

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var currentGeometry: NotchGeometry = .forMainScreen()

    private var onTouchIDTapped: (() -> Void)?
    private var onRetryFaceTapped: (() -> Void)?
    private var onCancelTapped: (() -> Void)?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    /// Returns `true` if `pid` currently has at least one real open window (ignoring 0x0/tiny helper windows),
    /// `false` when Accessibility confirms 0 real open windows (e.g. main window closed via Cmd+W / red X / Cmd+Q
    /// while the process stays alive in background), or `nil` if Accessibility couldn't query right now.
    static func hasRealOpenWindow(for pid: pid_t) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
        guard status == .success else { return nil }
        guard let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return false
        }
        for win in windows {
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let sizeVal = sizeRef
            else { continue }
            var size = CGSize.zero
            if AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
               size.width >= 80, size.height >= 60 {
                return true
            }
        }
        return false
    }

    /// Hardened hide: calls both `NSRunningApplication.hide()` and Accessibility `kAXHiddenAttribute = true`
    /// so macOS / Electron / Catalyst apps cannot silently ignore a hide request during reopen or sheet dismissal.
    static func forceHide(_ app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        app.hide()
        if AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue)
        }
    }

    /// Unhides and restores any minimized windows of `app` cleanly after successful unlock.
    static func restoreWindows(of app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        if app.isHidden {
            app.unhide()
        }
        if AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement] {
                for win in windows {
                    var minimizedRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
                       (minimizedRef as? Bool) == true {
                        AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    }
                }
            }
        }
        app.activate()
    }

    /// Expands the Dynamic Island / Notch at the top of the active display for `appName`.
    func show(
        appName: String,
        appIcon: NSImage,
        authMethod: AppLockAuthMethod,
        statusText: String,
        isScanningFace: Bool,
        onTouchID: @escaping () -> Void,
        onRetryFace: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        dismissTask?.cancel()
        dismissTask = nil

        state.appName = appName
        state.appIcon = appIcon
        state.authMethod = authMethod
        state.statusText = statusText
        state.isScanningFace = isScanningFace
        state.isAuthenticatingTouchID = false
        state.isUnlockedSuccess = false
        state.errorText = nil

        onTouchIDTapped = onTouchID
        onRetryFaceTapped = onRetryFace
        onCancelTapped = onCancel

        let screen = NotchGeometry.preferredScreen() ?? NSScreen.main ?? NSScreen.screens.first
        let geometry = screen.map(NotchGeometry.forScreen) ?? .forMainScreen()
        currentGeometry = geometry

        let window = ensurePanel(geometry: geometry)
        if let screen {
            let frame = islandWindowFrame(on: screen, geometry: geometry)
            window.setFrame(frame, display: true)
        }

        state.isExpanded = false
        window.alphaValue = 1
        window.makeKeyAndOrderFront(nil)

        // Trigger spring bloom on the next runloop turn so the notch visibly expands out of the camera housing.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) {
                self.state.isExpanded = true
            }
        }
    }

    /// Plays a quick green checkmark confirmation inside the Dynamic Island, then smoothly collapses back into the notch.
    func finishUnlockedAndHide() {
        dismissTask?.cancel()
        state.isScanningFace = false
        state.isAuthenticatingTouchID = false
        state.errorText = nil
        state.isUnlockedSuccess = true
        state.statusText = "Unlocked"

        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled, let self else { return }
            self.collapseAndHide()
        }
    }

    /// Smoothly collapses the Dynamic Island back into the notch and orders the panel out.
    func collapseAndHide() {
        dismissTask?.cancel()
        onTouchIDTapped = nil
        onRetryFaceTapped = nil
        onCancelTapped = nil

        withAnimation(.spring(response: 0.28, dampingFraction: 0.95)) {
            state.isExpanded = false
        }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled, let self else { return }
            self.panel?.orderOut(nil)
            self.state.isUnlockedSuccess = false
        }
    }

    /// Immediate tear-down (e.g. when Mac locks or sleeps so lock-screen NotchOverlay takes over cleanly).
    func hideImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        onTouchIDTapped = nil
        onRetryFaceTapped = nil
        onCancelTapped = nil
        state.isExpanded = false
        state.isUnlockedSuccess = false
        panel?.orderOut(nil)
    }

    // MARK: - Panel Layout

    private static let windowWidth: CGFloat = 416
    private static let windowHeight: CGFloat = 210

    private func islandWindowFrame(on screen: NSScreen, geometry: NotchGeometry) -> NSRect {
        let topY = screen.frame.maxY - Self.windowHeight
        let x = screen.frame.midX - Self.windowWidth / 2
        return NSRect(x: x, y: topY, width: Self.windowWidth, height: Self.windowHeight)
    }

    private func ensurePanel(geometry: NotchGeometry) -> NSPanel {
        if let panel {
            // Refresh content if screen style (notch vs pill) changed between displays.
            if let hosting = panel.contentView as? NSHostingView<AppLockIslandView> {
                hosting.rootView = makeRootView(geometry: geometry)
            }
            return panel
        }

        let rect = NSRect(x: 0, y: 0, width: Self.windowWidth, height: Self.windowHeight)
        let panel = IslandKeyPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // `.statusBar` seamlessly covers the menu bar over the physical notch while staying BELOW
        // macOS's Touch ID / password sheet (which draws centered in its own system authentication window).
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.animationBehavior = .none

        let hosting = NSHostingView(rootView: makeRootView(geometry: geometry))
        hosting.sizingOptions = []
        hosting.frame = rect
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.panel = panel
        return panel
    }

    private func makeRootView(geometry: NotchGeometry) -> AppLockIslandView {
        AppLockIslandView(
            state: state,
            geometry: geometry,
            onTouchID: { [weak self] in self?.onTouchIDTapped?() },
            onRetryFace: { [weak self] in self?.onRetryFaceTapped?() },
            onCancel: { [weak self] in self?.onCancelTapped?() }
        )
    }
}

/// Allows single-click buttons & Esc key to work inside a non-activating notch panel.
private final class IslandKeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct AppLockIslandView: View {
    let state: AppLockShieldState
    let geometry: NotchGeometry
    let onTouchID: () -> Void
    let onRetryFace: () -> Void
    let onCancel: () -> Void

    private var openWidth: CGFloat { 356 }
    private var notchTopClearance: CGFloat {
        geometry.isPhysicalNotch ? max(geometry.closedSize.height, 30) : 12
    }
    private var openHeight: CGFloat {
        let base: CGFloat = state.errorText == nil ? 124 : 142
        return notchTopClearance + base
    }

    private var currentWidth: CGFloat {
        state.isExpanded ? openWidth : geometry.closedSize.width
    }
    private var currentHeight: CGFloat {
        state.isExpanded ? openHeight : geometry.closedSize.height
    }
    private var topRadius: CGFloat {
        if geometry.isPhysicalNotch {
            return state.isExpanded ? 14 : NotchGeometry.closedTopRadius
        }
        return state.isExpanded ? 26 : geometry.closedSize.height / 2
    }
    private var bottomRadius: CGFloat {
        if geometry.isPhysicalNotch {
            return state.isExpanded ? 28 : NotchGeometry.closedBottomRadius
        }
        return state.isExpanded ? 26 : geometry.closedSize.height / 2
    }

    var body: some View {
        let shape = NotchShape(topRadius: topRadius, bottomRadius: bottomRadius, style: geometry.style)

        ZStack(alignment: .top) {
            ZStack(alignment: .top) {
                shape
                    .fill(Color.black)
                    .shadow(color: .black.opacity(state.isExpanded ? 0.45 : 0), radius: 18, y: 8)

                if state.isExpanded {
                    islandContent
                        .padding(.top, notchTopClearance + 4)
                        .padding(.horizontal, geometry.isPhysicalNotch ? 26 : 18)
                        .padding(.bottom, 14)
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
                }
            }
            .frame(width: currentWidth, height: currentHeight, alignment: .top)
            .clipShape(shape)
            .overlay(
                shape.stroke(.white.opacity(state.isExpanded ? 0.12 : 0), lineWidth: 1)
            )
            .padding(.top, geometry.isPhysicalNotch ? 0 : 8)
            .opacity(geometry.isPhysicalNotch ? 1 : (state.isExpanded ? 1 : 0))
            .offset(y: geometry.isPhysicalNotch ? 0 : (state.isExpanded ? 0 : -14))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onExitCommand(perform: onCancel)
    }

    private var islandContent: some View {
        VStack(spacing: 10) {
            HStack(spacing: 11) {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: state.appIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 38, height: 38)

                    Image(systemName: state.isUnlockedSuccess ? "checkmark.circle.fill" : "lock.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(state.isUnlockedSuccess ? SettingsMetrics.qualityGoodColor : GlanceTheme.accent))
                        .overlay(Circle().strokeBorder(.black, lineWidth: 1.5))
                        .offset(x: 3, y: 3)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.isUnlockedSuccess ? "\(state.appName) Unlocked" : "Unlock \(state.appName)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        if state.isScanningFace {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else if state.isUnlockedSuccess {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(SettingsMetrics.qualityGoodColor)
                        } else {
                            Image(systemName: state.authMethod == .touchIDOnly ? "touchid" : "faceid")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        Text(state.statusText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                // Live status indicator badge on the right
                ZStack {
                    Circle()
                        .fill(.white.opacity(0.10))
                        .frame(width: 32, height: 32)
                    Image(systemName: statusSymbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(statusSymbolColor)
                        .contentTransition(.symbolEffect(.replace))
                }
            }

            if let error = state.errorText, !state.isUnlockedSuccess {
                Text(error)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(SettingsMetrics.qualityFairColor)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !state.isUnlockedSuccess {
                HStack(spacing: 8) {
                    Button(action: onTouchID) {
                        HStack(spacing: 5) {
                            Image(systemName: "touchid")
                                .font(.system(size: 11, weight: .semibold))
                            Text(state.isAuthenticatingTouchID ? "Authenticating…" : "Touch ID")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(Capsule().fill(GlanceTheme.accent))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(state.isAuthenticatingTouchID)

                    if state.authMethod == .faceOrTouchID && !state.isScanningFace {
                        Button(action: onRetryFace) {
                            HStack(spacing: 4) {
                                Image(systemName: "faceid")
                                    .font(.system(size: 11, weight: .medium))
                                Text("Retry")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(Capsule().fill(.white.opacity(0.14)))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button(action: onCancel) {
                        Text("Cancel")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(Capsule().fill(.white.opacity(0.14)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var statusSymbol: String {
        if state.isUnlockedSuccess { return "checkmark" }
        if state.isAuthenticatingTouchID || state.authMethod == .touchIDOnly { return "touchid" }
        return "faceid"
    }

    private var statusSymbolColor: Color {
        if state.isUnlockedSuccess { return SettingsMetrics.qualityGoodColor }
        if state.errorText != nil { return SettingsMetrics.qualityFairColor }
        return GlanceTheme.accent
    }
}
