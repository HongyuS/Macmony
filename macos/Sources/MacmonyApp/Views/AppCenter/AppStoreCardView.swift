import MacmonyVMM
import SwiftUI

/// Crafted macOS App Store card for a single HarmonyOS catalog app with async online icon,
/// uniform 2-row metadata (`v<version> · <size>` + contextual pills), and online-only action control.
struct AppStoreCardView: View {
    let app: PreloadAppDescriptor
    let store: MacmonyAppStore
    let showPlatformBadge: Bool
    let onOpenDetail: () -> Void
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    @State private var isHovering = false
    @State private var showingErrorPopover = false

    private var appState: PreloadAppState {
        store.preloadManager.state(for: app.bundle)
    }

    private var isLocalArchiveAvailable: Bool {
        store.hasLocalPreloadArchive(for: app)
    }

    private var isBusy: Bool {
        store.busyAppCenterBundles.contains(app.bundle)
    }

    private var displayName: String {
        AppCenterPresentation.displayName(for: app)
    }

    private var installUnavailableHelp: String? {
        AppCenterPresentation.installUnavailableHelp(for: store.appCenterInstallUnavailableReason)
    }

    private var openUnavailableHelp: String? {
        AppCenterPresentation.openUnavailableHelp(for: store.appCenterOpenUnavailableReason)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        HStack(alignment: .center, spacing: 11) {
            Button(action: onOpenDetail) {
                HStack(alignment: .center, spacing: 11) {
                    AppCenterAppIconView(app: app, size: 44, store: store)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        HStack(spacing: 6) {
                            if showPlatformBadge {
                                AppCenterPlatformBadge(isPCNative: app.isPCNative)
                                    .fixedSize()
                            }

                            Text("v\(app.version) · \(OOBEFormatters.byteCount(app.loadBytes))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if isLocalArchiveAvailable {
                                AppCenterLocalArchiveBadge()
                                    .fixedSize()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            trailingControl
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background {
            shape
                .fill(.regularMaterial)
                .overlay {
                    if isHovering {
                        shape.fill(Color.primary.opacity(0.03))
                    }
                }
        }
        .overlay {
            shape.strokeBorder(
                Color.primary.opacity(isHovering ? 0.16 : 0.08),
                lineWidth: 1
            )
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .contextMenu {
            cardContextMenu
        }
    }

    // MARK: - Trailing Action State Machine

    @ViewBuilder
    private var trailingControl: some View {
        if isBusy {
            ProgressView()
                .controlSize(.small)
                .padding(.horizontal, 8)
        } else {
            switch appState {
            case .notInstalled:
                Button(L10n.tr("appCenter.action.get")) {
                    store.installPreloadApp(app.bundle)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(store.canInstallAppCenterApps ? .accentColor : nil)
                .disabled(!store.canInstallAppCenterApps)
                .optionalHelp(installUnavailableHelp)

            case .updateAvailable:
                Button(L10n.tr("appCenter.action.update")) {
                    store.installPreloadApp(app.bundle)
                }
                .appCenterProminentCapsule(enabled: store.canInstallAppCenterApps)
                .controlSize(.small)
                .optionalHelp(installUnavailableHelp)

            case .queued:
                Button(L10n.tr("appCenter.state.queued")) {
                    store.cancelPreloadApp(app.bundle)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .help(L10n.tr("appCenter.action.cancel"))

            case .downloading(let progress, _, _):
                AppCenterCircularProgressStopButton(progress: progress) {
                    store.cancelPreloadApp(app.bundle)
                }

            case .verifying:
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L10n.tr("appCenter.state.verifying"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)

            case .installing:
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L10n.tr("appCenter.state.installing"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)

            case .installed:
                Button(L10n.tr("appCenter.action.open")) {
                    store.openInstalledApp(app.bundle)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(!store.canOpenInstalledApps)
                .optionalHelp(openUnavailableHelp)

            case .failed(let reason):
                HStack(spacing: 5) {
                    Button(L10n.tr("appCenter.state.failed"), systemImage: "exclamationmark.circle.fill") {
                        showingErrorPopover.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .popover(isPresented: $showingErrorPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(displayName)
                                .font(.headline)
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Spacer()
                                Button(L10n.tr("appCenter.action.retry")) {
                                    showingErrorPopover = false
                                    store.retryPreloadApp(app.bundle)
                                }
                                .appCenterProminentCapsule(enabled: store.canInstallAppCenterApps)
                                .controlSize(.small)
                                .optionalHelp(installUnavailableHelp)
                            }
                        }
                        .padding(14)
                        .frame(width: 280)
                    }

                    Button(L10n.tr("appCenter.action.retry")) {
                        store.retryPreloadApp(app.bundle)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .tint(.red)
                    .disabled(!store.canInstallAppCenterApps)
                    .optionalHelp(installUnavailableHelp)
                }
            }
        }
    }

    // MARK: - Context Menu (Strictly Wired Real Actions Only)

    @ViewBuilder
    private var cardContextMenu: some View {
        Button(L10n.tr("appCenter.action.details"), systemImage: "info.circle", action: onOpenDetail)

        Divider()

        switch appState {
        case .notInstalled:
            Button(L10n.tr("appCenter.action.get"), systemImage: "arrow.down.circle") {
                store.installPreloadApp(app.bundle)
            }
            .disabled(!store.canInstallAppCenterApps)

        case .updateAvailable:
            Button(L10n.tr("appCenter.action.update"), systemImage: "arrow.down.circle") {
                store.installPreloadApp(app.bundle)
            }
            .disabled(!store.canInstallAppCenterApps)

            Button(L10n.tr("appCenter.action.open"), systemImage: "arrow.up.forward.app") {
                store.openInstalledApp(app.bundle)
            }
            .disabled(!store.canOpenInstalledApps)

            if store.canUninstallInstalledApps {
                Divider()
                Button(L10n.tr("appCenter.action.uninstall"), systemImage: "trash", role: .destructive) {
                    onRequestUninstall(app)
                }
            }

        case .queued, .downloading:
            Button(L10n.tr("appCenter.action.cancel"), systemImage: "xmark.circle") {
                store.cancelPreloadApp(app.bundle)
            }

        case .failed:
            Button(L10n.tr("appCenter.action.retry"), systemImage: "arrow.clockwise") {
                store.retryPreloadApp(app.bundle)
            }
            .disabled(!store.canInstallAppCenterApps)

            Button(L10n.tr("appCenter.action.remove"), systemImage: "xmark.circle") {
                store.cancelPreloadApp(app.bundle)
            }

        case .installed:
            Button(L10n.tr("appCenter.action.open"), systemImage: "arrow.up.forward.app") {
                store.openInstalledApp(app.bundle)
            }
            .disabled(!store.canOpenInstalledApps)

            if store.canUninstallInstalledApps {
                Divider()
                Button(L10n.tr("appCenter.action.uninstall"), systemImage: "trash", role: .destructive) {
                    onRequestUninstall(app)
                }
            }

        case .verifying, .installing:
            EmptyView()
        }
    }
}

/// Compact pill distinguishing MateBook Pro PC Native builds from Universal cross-device builds.
struct AppCenterPlatformBadge: View {
    let isPCNative: Bool

    var body: some View {
        Text(isPCNative ? L10n.tr("appCenter.pill.pcNative") : L10n.tr("appCenter.pill.universal"))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isPCNative ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isPCNative ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.07),
                in: Capsule()
            )
    }
}

/// Compact pill marking apps backed by an attached local Huawei preload archive (0 network transfer).
struct AppCenterLocalArchiveBadge: View {
    var body: some View {
        Text(L10n.tr("appCenter.pill.localArchive"))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.teal)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.teal.opacity(0.14), in: Capsule())
    }
}

/// Native macOS App Store 26 pt circular progress ring with centered stop square and percentage caption.
struct AppCenterCircularProgressStopButton: View {
    let progress: Double
    let onCancel: () -> Void

    private var clamped: Double {
        min(1.0, max(0.0, progress.isFinite ? progress : 0.0))
    }

    var body: some View {
        Button(action: onCancel) {
            VStack(spacing: 2) {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.14), lineWidth: 2.5)

                    Circle()
                        .trim(from: 0, to: max(0.04, clamped))
                        .stroke(
                            Color.accentColor,
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.2), value: clamped)

                    Image(systemName: "stop.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 26, height: 26)

                Text("\(Int((clamped * 100).rounded()))%")
                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.tr("appCenter.action.cancel"))
        .accessibilityLabel(L10n.tr("appCenter.action.cancel"))
    }
}
