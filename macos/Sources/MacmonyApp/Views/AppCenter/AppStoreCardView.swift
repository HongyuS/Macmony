import MacmonyVMM
import SwiftUI

/// Crafted macOS App Store card for a single HarmonyOS catalog app with async online icon,
/// PC Native / Universal pill, disambiguated subtitle, local-archive indicator, and live action control.
struct AppStoreCardView: View {
    let app: PreloadAppDescriptor
    let store: MacmonyAppStore
    let isSelectedInInspector: Bool
    let isBatchSelecting: Bool
    let isBatchChecked: Bool
    let onInspect: () -> Void
    let onToggleBatchSelect: () -> Void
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
        AppCenterCatalogCuration.displayName(for: app)
    }

    private var disambiguationSubtitle: String? {
        switch app.bundle {
        case "cn.wps.office.hap":
            return L10n.tr("appCenter.card.wpsPCSubtitle")
        case "cn.wps.mobileoffice.hap":
            return L10n.tr("appCenter.card.wpsUniversalSubtitle")
        case "com.ss.ohpc.ugc.aweme":
            return L10n.tr("appCenter.card.douyinPCSubtitle")
        case "com.ss.hm.ugc.aweme":
            return L10n.tr("appCenter.card.douyinUniversalSubtitle")
        default:
            return nil
        }
    }

    private var subtitlePrefix: String {
        if let custom = disambiguationSubtitle {
            return custom
        }
        return "v\(app.version)"
    }

    private var isHighlighted: Bool {
        isSelectedInInspector || (isBatchSelecting && isBatchChecked)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        HStack(alignment: .center, spacing: 11) {
            Button(action: handleCardPrimaryTap) {
                HStack(alignment: .center, spacing: 11) {
                    if isBatchSelecting {
                        Image(systemName: isBatchChecked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(isBatchChecked ? Color.accentColor : Color.secondary.opacity(0.65))
                            .accessibilityHidden(true)
                    }

                    AppCenterAppIconView(app: app, size: 44, store: store)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(subtitlePrefix)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        HStack(spacing: 6) {
                            AppCenterPlatformBadge(isPCNative: app.isPCNative)
                                .fixedSize()

                            if isLocalArchiveAvailable {
                                Text(L10n.tr("appCenter.pill.localArchive"))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.teal)
                                    .lineLimit(1)
                            } else {
                                Text(OOBEFormatters.byteCount(app.loadBytes))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.top, 1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isBatchSelecting {
                trailingControl
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background {
            shape
                .fill(.regularMaterial)
                .overlay {
                    if isHighlighted {
                        shape.fill(Color.accentColor.opacity(0.08))
                    } else if isHovering {
                        shape.fill(Color.primary.opacity(0.03))
                    }
                }
        }
        .overlay {
            shape.strokeBorder(
                isHighlighted
                    ? Color.accentColor.opacity(0.55)
                    : Color.primary.opacity(isHovering ? 0.16 : 0.08),
                lineWidth: isHighlighted ? 1.5 : 1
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
                Button(
                    store.isGuestDesktopReady
                        ? L10n.tr("appCenter.action.get")
                        : L10n.tr("appCenter.action.download")
                ) {
                    store.installPreloadApp(app.bundle)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(store.isGuestDesktopReady ? .accentColor : nil)
                .disabled(!store.profile.enableSideload)

            case .updateAvailable:
                Button(L10n.tr("appCenter.action.update")) {
                    store.installPreloadApp(app.bundle)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(!store.profile.enableSideload)

            case .pendingDownload:
                Button(L10n.tr("appCenter.state.queued")) {
                    store.cancelPreloadApp(app.bundle)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .help(L10n.tr("appCenter.action.cancel"))

            case .downloading(let progress):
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

            case .readyForBoot:
                Button(action: onInspect) {
                    Text(L10n.tr("appCenter.state.cached"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.teal.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("appCenter.inspector.readyForBootNote"))

            case .waitingForOOBE:
                Button(action: onInspect) {
                    Text(L10n.tr("appCenter.state.waitingForOOBE"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("appCenter.inspector.waitingOOBENote"))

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
                if store.canOpenInstalledApps {
                    Button(L10n.tr("appCenter.action.open")) {
                        store.openInstalledApp(app.bundle)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                } else {
                    Label(L10n.tr("appCenter.state.installed"), systemImage: "checkmark")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                }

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
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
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
                }
            }
        }
    }

    // MARK: - Context Menu (Strictly Wired Real Actions Only)

    @ViewBuilder
    private var cardContextMenu: some View {
        Button(L10n.tr("appCenter.action.details"), systemImage: "info.circle", action: onInspect)

        Divider()

        switch appState {
        case .notInstalled:
            Button(
                store.isGuestDesktopReady
                    ? L10n.tr("appCenter.action.get")
                    : L10n.tr("appCenter.action.download"),
                systemImage: "arrow.down.circle"
            ) {
                store.installPreloadApp(app.bundle)
            }
            .disabled(!store.profile.enableSideload)

        case .updateAvailable:
            Button(L10n.tr("appCenter.action.update"), systemImage: "arrow.down.circle") {
                store.installPreloadApp(app.bundle)
            }
            .disabled(!store.profile.enableSideload)

            if store.canOpenInstalledApps {
                Button(L10n.tr("appCenter.action.open"), systemImage: "arrow.up.forward.app") {
                    store.openInstalledApp(app.bundle)
                }
            }
            if store.canUninstallInstalledApps {
                Divider()
                Button(L10n.tr("appCenter.action.uninstall"), systemImage: "trash", role: .destructive) {
                    onRequestUninstall(app)
                }
            }

        case .pendingDownload, .downloading:
            Button(L10n.tr("appCenter.action.cancel"), systemImage: "xmark.circle") {
                store.cancelPreloadApp(app.bundle)
            }

        case .readyForBoot, .waitingForOOBE:
            Button(L10n.tr("appCenter.action.remove"), systemImage: "trash", role: .destructive) {
                store.cancelPreloadApp(app.bundle)
            }

        case .failed:
            Button(L10n.tr("appCenter.action.retry"), systemImage: "arrow.clockwise") {
                store.retryPreloadApp(app.bundle)
            }
            Button(L10n.tr("appCenter.action.remove"), systemImage: "xmark.circle") {
                store.cancelPreloadApp(app.bundle)
            }

        case .installed:
            if store.canOpenInstalledApps {
                Button(L10n.tr("appCenter.action.open"), systemImage: "arrow.up.forward.app") {
                    store.openInstalledApp(app.bundle)
                }
            }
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

    private func handleCardPrimaryTap() {
        if isBatchSelecting {
            onToggleBatchSelect()
        } else {
            onInspect()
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
