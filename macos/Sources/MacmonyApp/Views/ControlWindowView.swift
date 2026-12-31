import AppKit
import SwiftUI

/// Ultra-clean, fixed-size (~380×290) native Mac Control Window showing the upper-centered
/// MateBook Pro identity, subtle corner status dot on the app icon, quiet version + disk usage
/// line, prominent Liquid Glass Start capsule, unified Liquid Glass error recovery, and
/// Settings-only toolbar.
struct ControlWindowView: View {
    @Bindable var store: MacmonyAppStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismiss) private var dismiss
    @State private var isRedirectingAway = false
    @State private var hostingWindow: NSWindow?

    private var statusDotColor: Color? {
        if store.isUpgradingRuntime && store.runState != .stopping {
            return .accentColor
        }
        switch store.runState {
        case .running: return .green
        case .paused, .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return nil
        }
    }

    private var activeMaintenanceMessage: String? {
        if store.isUpgradingFirmware {
            return store.firmwareUpgradeStatus.isEmpty
                ? L10n.tr("settings.system.upgrade.installing")
                : store.firmwareUpgradeStatus
        }
        if store.isMigratingData {
            return OOBEBridge.localizedMigrationPhase(store.dataMigrationProgress?.phase ?? "copying")
        }
        if store.diskOperationInProgress {
            return store.diskOperationStatus
        }
        return nil
    }

    private var isShowingError: Bool {
        if case .error = store.runState { return true }
        return false
    }

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)

            if case .error(let errText) = store.runState {
                errorRecoveryContent(errText: errText)
            } else {
                standardControlContent
            }
        }
        .frame(width: 380, height: 290)
        .opacity(isRedirectingAway ? 0 : 1)
        .background(HostingWindowAccessor { window in
            hostingWindow = window
        })
        .navigationTitle(L10n.tr("window.control.title"))
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarSpacer(.flexible)
            ToolbarItemGroup(placement: .primaryAction) {
                if store.profile.isReadyToBoot {
                    Button {
                        openWindow(id: "app-center")
                    } label: {
                        Label(L10n.tr("control.toolbar.appCenter"), systemImage: "square.grid.2x2")
                    }
                    .badge(store.appCenterToolbarBadgeCount)
                    .help(L10n.tr("control.toolbar.appCenter.help"))
                }

                SettingsLink {
                    Label(L10n.tr("control.toolbar.settings"), systemImage: "gearshape")
                }
                .help(L10n.tr("control.toolbar.settings.help"))
            }
        }
        .onAppear {
            if let redirect = store.consumeInitialLaunchRedirect(from: .control) {
                isRedirectingAway = true
                store.beginWindowTransition()
                switch redirect {
                case .setup:
                    openWindow(id: "setup")
                case .display:
                    openWindow(id: "display", value: "primary")
                case .control:
                    break
                }
                Task { @MainActor in
                    await Task.yield()
                    dismiss()
                    dismissWindow(id: "control")
                    try? await Task.sleep(for: .milliseconds(50))
                    dismiss()
                    dismissWindow(id: "control")
                    if let win = hostingWindow, win.isVisible {
                        win.close()
                    }
                }
                return
            }
            store.refreshDiskUsage()
            store.refreshInstalledFirmware()
        }
    }

    private var standardControlContent: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                MacmonyAppIconView(size: 84)

                if let dotColor = statusDotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 14, height: 14)
                        .overlay {
                            Circle()
                                .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 2.5)
                        }
                        .offset(x: -4, y: -4)
                }
            }
            .padding(.top, 28)

            VStack(spacing: 4) {
                Text(L10n.tr("window.display.title"))
                    .font(.title2.weight(.semibold))

                Text(store.controlWindowSubtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.top, 12)

            Spacer(minLength: 10)

            if let busyMsg = activeMaintenanceMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busyMsg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.bottom, 34)
            } else {
                let showQueuedCaption = store.runState == .stopped
                    && !store.isUpgradingRuntime
                    && store.profile.isReadyToBoot
                    && store.preloadQueuedCount > 0

                if showQueuedCaption {
                    Button {
                        openWindow(id: "app-center")
                    } label: {
                        Label(
                            L10n.fmt("control.preload.queuedSummary", store.preloadQueuedCount),
                            systemImage: "arrow.down.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                }

                actionControls
                    .padding(.bottom, showQueuedCaption ? 22 : 30)
            }
        }
        .padding(.horizontal, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
    }

    private func errorRecoveryContent(errText: String) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.orange)
                    .symbolRenderingMode(.multicolor)
                Text(L10n.tr("display.vmError.title"))
                    .font(.headline)
                    .lineLimit(1)
            }

            Text(errText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .help(errText)
                .frame(maxWidth: 320)

            ScrollView(.vertical) {
                VMErrorRecoveryStack(
                    store: store,
                    compact: true,
                    onRetry: {
                        store.clearErrorDiagnostics()
                        store.startVM()
                        if store.runState.isActive || store.isUpgradingRuntime {
                            store.beginWindowTransition()
                            openWindow(id: "display", value: "primary")
                            dismissWindow(id: "control")
                        }
                    },
                    onClose: {
                        store.clearErrorDiagnostics()
                    },
                    onRepairedAndStarted: {
                        store.beginWindowTransition()
                        openWindow(id: "display", value: "primary")
                        dismissWindow(id: "control")
                    }
                )
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.top, 26)
        .padding(.bottom, 12)
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var actionControls: some View {
        if store.runState.isActive || store.isUpgradingRuntime {
            HStack(spacing: 10) {
                Button {
                    openWindow(id: "display", value: "primary")
                } label: {
                    Label(L10n.tr("control.action.showDisplay"), systemImage: "macwindow")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(minWidth: 124, minHeight: 34)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)

                Button {
                    store.stopVM()
                } label: {
                    Label(L10n.tr("control.action.stop"), systemImage: "stop.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.red)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
            }
        } else if store.profile.isReadyToBoot {
            Button {
                store.startVM()
                if store.runState.isActive || store.isUpgradingRuntime {
                    store.beginWindowTransition()
                    openWindow(id: "display", value: "primary")
                    dismissWindow(id: "control")
                }
            } label: {
                Label(L10n.tr("control.action.start"), systemImage: "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(minWidth: 184, minHeight: 46)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .disabled(store.isAnyMaintenanceBusy)
        } else {
            Button {
                store.beginWindowTransition()
                openWindow(id: "setup")
                dismissWindow(id: "control")
            } label: {
                Text(L10n.tr("control.action.setup"))
                    .font(.system(size: 16, weight: .semibold))
                    .frame(minWidth: 184, minHeight: 46)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
        }
    }
}

/// Unified macOS 27 Liquid Glass boot failure recovery stack shared between `DisplayWindowView`
/// (full-size `260×40` capsules + `50×50` circular Retry/Close buttons) and `ControlWindowView`
/// (compact proportions fitting the `380×290` window without clipping).
struct VMErrorRecoveryStack: View {
    let store: MacmonyAppStore
    let compact: Bool
    let onRetry: () -> Void
    let onClose: () -> Void
    let onRepairedAndStarted: (@MainActor @Sendable () -> Void)?

    private var capsuleWidth: CGFloat { compact ? 236 : 260 }
    private var capsuleHeight: CGFloat { compact ? 32 : 40 }
    private var capsuleSpacing: CGFloat { compact ? 7 : 10 }
    private var circleSize: CGFloat { compact ? 42 : 50 }
    private var circleSpacing: CGFloat { compact ? 18 : 20 }
    private var labelFont: Font { compact ? .caption.weight(.medium) : .callout.weight(.medium) }

    var body: some View {
        GlassEffectContainer(spacing: compact ? 10 : 14) {
            VStack(spacing: compact ? 12 : 20) {
                VStack(spacing: capsuleSpacing) {
                    if store.canRepairSystemDisk {
                        glassCapsuleButton(
                            title: L10n.tr("recovery.repairAndRestart"),
                            systemImage: "wrench.and.screwdriver",
                            tint: .orange.opacity(0.36),
                            disabled: store.isAnyMaintenanceBusy
                        ) {
                            store.repairRootfsDisk(
                                autoStartOnSuccess: true,
                                onAutoStarted: onRepairedAndStarted
                            )
                        }
                    }

                    if store.canRetryWithMoltenVK {
                        glassCapsuleButton(
                            title: L10n.tr("recovery.retryMoltenVK"),
                            systemImage: "sparkles",
                            tint: .indigo.opacity(0.36),
                            disabled: store.isAnyMaintenanceBusy
                        ) {
                            store.retryWithMoltenVK()
                            if store.runState.isActive || store.isUpgradingRuntime {
                                onRepairedAndStarted?()
                            }
                        }
                    }

                    glassCapsuleButton(
                        title: L10n.tr("recovery.exportDiagnostics"),
                        systemImage: "doc.zipper",
                        tint: .teal.opacity(0.32),
                        disabled: store.isExportingDiagnostics
                    ) {
                        store.exportDiagnosticsReport()
                    }

                    glassCapsuleButton(
                        title: L10n.tr("recovery.showBootLog"),
                        systemImage: "doc.text.magnifyingglass",
                        tint: nil,
                        disabled: !store.bootSerialLogExists
                            && !FileManager.default.fileExists(atPath: store.profile.containerDirectoryURL.path)
                    ) {
                        store.revealBootLogInFinder()
                    }

                    SettingsLink {
                        HStack(spacing: 8) {
                            Image(systemName: "gearshape")
                                .font(compact ? .caption : .callout)
                            Text(L10n.tr("recovery.openSettings"))
                                .font(labelFont)
                                .lineLimit(1)
                        }
                        .frame(width: capsuleWidth, height: capsuleHeight)
                        .contentShape(Capsule())
                        .glassEffect(.regular.interactive(), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Centered colored circular quick actions: Retry (blue) & Close (red/coral)
                HStack(spacing: circleSpacing) {
                    Button(action: onRetry) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: compact ? 16 : 19, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: circleSize, height: circleSize)
                            .contentShape(Circle())
                            .glassEffect(.regular.tint(.blue.opacity(0.62)).interactive(), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("common.retry"))
                    .accessibilityLabel(L10n.tr("common.retry"))
                    .disabled(!store.profile.isReadyToBoot || store.isAnyMaintenanceBusy)

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: compact ? 15 : 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: circleSize, height: circleSize)
                            .contentShape(Circle())
                            .glassEffect(.regular.tint(.red.opacity(0.58)).interactive(), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("common.close"))
                    .accessibilityLabel(L10n.tr("common.close"))
                }
            }
        }
    }

    private func glassCapsuleButton(
        title: String,
        systemImage: String,
        tint: Color?,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(compact ? .caption : .callout)
                Text(title)
                    .font(labelFont)
                    .lineLimit(1)
            }
            .frame(width: capsuleWidth, height: capsuleHeight)
            .contentShape(Capsule())
            .glassEffect(
                tint.map { .regular.tint($0).interactive() } ?? .regular.interactive(),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1.0)
    }
}

/// Lightweight AppKit bridge exposing the hosting `NSWindow` for safe deferred close during
/// one-shot launch redirection.
struct HostingWindowAccessor: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            if let win = view?.window {
                onWindow(win)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window {
            DispatchQueue.main.async {
                onWindow(win)
            }
        }
    }
}
