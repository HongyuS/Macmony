import AppKit
import SwiftUI

/// Ultra-clean, fixed-size (~380×290) native Mac Control Window showing the strictly centered
/// HarmonyOS PC identity, subtle corner status dot on the app icon, quiet version + disk usage
/// line, single primary action, and Settings-only toolbar.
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

            VStack(spacing: isShowingError ? 10 : 14) {
                Spacer(minLength: 0)

                ZStack(alignment: .bottomTrailing) {
                    MacmonyAppIconView(size: isShowingError ? 56 : 80)

                    if let dotColor = statusDotColor {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 13, height: 13)
                            .overlay {
                                Circle()
                                    .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 2.5)
                            }
                            .offset(x: -4, y: -4)
                    }
                }

                VStack(spacing: 5) {
                    Text(L10n.tr("window.display.title"))
                        .font(.title2.weight(.semibold))

                    Text(store.controlWindowSubtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if case .error(let errText) = store.runState {
                    VStack(spacing: 8) {
                        Text(errText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .help(errText)
                        VMErrorRecoveryButtons(store: store, openDisplayOnRetry: true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.85))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
                            }
                    )
                } else if let busyMsg = activeMaintenanceMessage {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(busyMsg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 6)
                } else {
                    actionControls
                        .padding(.top, 4)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 16)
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
            ToolbarItem(placement: .primaryAction) {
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

    @ViewBuilder
    private var actionControls: some View {
        if store.runState.isActive || store.isUpgradingRuntime {
            HStack(spacing: 10) {
                Button {
                    openWindow(id: "display", value: "primary")
                } label: {
                    Label(L10n.tr("control.action.showDisplay"), systemImage: "macwindow")
                        .frame(minWidth: 112)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)

                Button(role: .destructive) {
                    store.stopVM()
                } label: {
                    Label(L10n.tr("control.action.stop"), systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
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
                    .frame(minWidth: 120)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(store.isAnyMaintenanceBusy)
        } else {
            Button {
                store.beginWindowTransition()
                openWindow(id: "setup")
                dismissWindow(id: "control")
            } label: {
                Text(L10n.tr("control.action.setup"))
                    .frame(minWidth: 120)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
    }
}

/// Reusable actionable recovery buttons shown alongside VM errors in both `ControlWindowView`
/// and `DisplayWindowView`, wrapping cleanly when multiple recovery actions apply simultaneously.
struct VMErrorRecoveryButtons: View {
    let store: MacmonyAppStore
    let openDisplayOnRetry: Bool
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        WrappingHStack(horizontalSpacing: 8, verticalSpacing: 6) {
            if openDisplayOnRetry && !store.canRetryWithMoltenVK && !store.canRepairSystemDisk && store.profile.isReadyToBoot {
                Button {
                    store.clearErrorDiagnostics()
                    store.startVM()
                    if store.runState.isActive || store.isUpgradingRuntime {
                        store.beginWindowTransition()
                        openWindow(id: "display", value: "primary")
                        dismissWindow(id: "control")
                    }
                } label: {
                    Label(L10n.tr("common.retry"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isAnyMaintenanceBusy)
            }

            if store.canRetryWithMoltenVK {
                Button {
                    store.retryWithMoltenVK()
                    if openDisplayOnRetry && (store.runState.isActive || store.isUpgradingRuntime) {
                        store.beginWindowTransition()
                        openWindow(id: "display", value: "primary")
                        dismissWindow(id: "control")
                    }
                } label: {
                    Label(L10n.tr("recovery.retryMoltenVK"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if store.canRepairSystemDisk {
                Button {
                    store.repairRootfsDisk()
                } label: {
                    Label(L10n.tr("recovery.repairDisk"), systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isAnyMaintenanceBusy)
            }

            Button {
                store.revealBootLogInFinder()
            } label: {
                Label(L10n.tr("recovery.showBootLog"), systemImage: "doc.text.magnifyingglass")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!store.bootSerialLogExists && !FileManager.default.fileExists(atPath: store.profile.containerDirectoryURL.path))

            SettingsLink {
                Label(L10n.tr("recovery.settings"), systemImage: "gearshape")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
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

/// Lightweight flow layout wrapping action buttons onto subsequent rows without clipping.
struct WrappingHStack: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, x - horizontalSpacing)
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, max(0, x - horizontalSpacing))
        return CGSize(width: maxRowWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
