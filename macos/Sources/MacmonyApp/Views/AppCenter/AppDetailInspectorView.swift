import AppKit
import MacmonyVMM
import SwiftUI

/// Trailing `.inspector` detail pane displaying full package metadata, official Huawei SHA-256
/// verification seal, copyable bundle ID, and strictly wired live actions.
struct AppDetailInspectorView: View {
    let app: PreloadAppDescriptor
    let store: MacmonyAppStore
    let onClose: () -> Void
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    @State private var copiedBundleID = false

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

    private var alternateName: String? {
        AppCenterCatalogCuration.secondaryDisplayName(for: app)
    }

    private var isActiveTransfer: Bool {
        store.preloadManager.activeBundle == app.bundle
    }

    private var canShowUninstall: Bool {
        guard store.canUninstallInstalledApps else { return false }
        switch appState {
        case .installed, .updateAvailable:
            return true
        default:
            return false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection

                primaryActionSection

                Divider()

                metadataSection

                if canShowUninstall {
                    Divider()

                    Button(role: .destructive) {
                        onRequestUninstall(app)
                    } label: {
                        Label(L10n.tr("appCenter.action.uninstall"), systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(isBusy)
                }
            }
            .padding(16)
        }
        .onChange(of: app.bundle) { _, _ in
            copiedBundleID = false
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                AppCenterAppIconView(app: app, size: 64, store: store)

                Spacer()

                Button(L10n.tr("common.close"), systemImage: "xmark.circle.fill", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .help(L10n.tr("common.close"))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(displayName)
                    .font(.title3.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)

                if let alternateName {
                    Text(alternateName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    AppCenterPlatformBadge(isPCNative: app.isPCNative)

                    if isLocalArchiveAvailable {
                        Text(L10n.tr("appCenter.pill.localArchive"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.teal.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: - Primary Action & State Notes

    @ViewBuilder
    private var primaryActionSection: some View {
        if isBusy {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        } else {
            switch appState {
            case .notInstalled:
                Button {
                    store.installPreloadApp(app.bundle)
                } label: {
                    Text(
                        store.isGuestDesktopReady
                            ? L10n.tr("appCenter.action.get")
                            : L10n.tr("appCenter.action.download")
                    )
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(!store.profile.enableSideload)

            case .updateAvailable(let installedName, _, let availableName, _):
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        store.installPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.update"))
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .disabled(!store.profile.enableSideload)

                    Text(L10n.fmt("appCenter.installed.versionTransition", installedName, availableName))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)

                    if store.canOpenInstalledApps {
                        Button {
                            store.openInstalledApp(app.bundle)
                        } label: {
                            Text(L10n.tr("appCenter.action.open"))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }

            case .pendingDownload:
                VStack(spacing: 8) {
                    Label(L10n.tr("appCenter.state.queued"), systemImage: "clock")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)

                    Button(L10n.tr("appCenter.action.cancel")) {
                        store.cancelPreloadApp(app.bundle)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity)
                }

            case .downloading(let progress):
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: min(1.0, max(0.0, progress)), total: 1.0)
                        .progressViewStyle(.linear)

                    if isActiveTransfer, let transfer = store.preloadManager.activeTransferProgress {
                        let bytes = "\(OOBEFormatters.byteCount(transfer.bytesCompleted)) / \(OOBEFormatters.byteCount(transfer.totalBytes))"
                        let speed = transfer.bytesPerSecond > 0 ? " · \(OOBEFormatters.speed(transfer.bytesPerSecond))" : ""
                        Text("\(bytes)\(speed)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        store.cancelPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.cancel"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

            case .verifying:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("appCenter.state.verifying"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)

            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("appCenter.state.installing"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)

            case .waitingForOOBE:
                VStack(alignment: .leading, spacing: 10) {
                    noteBox(
                        text: L10n.tr("appCenter.inspector.waitingOOBENote"),
                        symbolName: "wand.and.stars",
                        tint: .orange
                    )

                    Button {
                        store.focusDisplayWindow()
                    } label: {
                        Text(L10n.tr("appCenter.banner.oobe.action"))
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)

                    Button {
                        store.cancelPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.remove"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

            case .readyForBoot:
                VStack(alignment: .leading, spacing: 10) {
                    noteBox(
                        text: L10n.tr("appCenter.inspector.readyForBootNote"),
                        symbolName: "checkmark.circle.fill",
                        tint: .teal
                    )

                    if store.runState == .stopped && store.profile.isReadyToBoot {
                        Button {
                            store.startVMAndShowDisplay()
                        } label: {
                            Text(L10n.tr("appCenter.banner.stopped.action"))
                                .font(.callout.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.regular)
                        .disabled(store.isAnyMaintenanceBusy)
                    }

                    Button {
                        store.cancelPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.remove"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

            case .installed:
                if store.canOpenInstalledApps {
                    Button {
                        store.openInstalledApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.open"))
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                } else {
                    Label(L10n.tr("appCenter.state.installed"), systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.green)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }

            case .failed(let reason):
                VStack(alignment: .leading, spacing: 10) {
                    noteBox(
                        text: reason,
                        symbolName: "exclamationmark.triangle.fill",
                        tint: .red
                    )

                    Button {
                        store.retryPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.retry"))
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)

                    Button {
                        store.cancelPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.remove"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            }
        }
    }

    // MARK: - Metadata Grid

    private var metadataSection: some View {
        let breakdown = AppCenterCatalogCuration.moduleBreakdown(for: app)
        let moduleText = breakdown.hspCount > 0
            ? L10n.fmt("appCenter.inspector.modulesSummary", app.fileCount, breakdown.hapCount, breakdown.hspCount)
            : L10n.fmt("appCenter.inspector.modulesHapOnly", breakdown.hapCount)

        return VStack(alignment: .leading, spacing: 12) {
            metadataRow(
                label: L10n.tr("appCenter.inspector.version"),
                value: versionMetadataText
            )

            metadataRow(
                label: L10n.tr("appCenter.inspector.downloadSize"),
                value: isLocalArchiveAvailable
                    ? L10n.tr("appCenter.inspector.localArchiveZeroNetwork")
                    : OOBEFormatters.byteCount(app.loadBytes),
                tint: isLocalArchiveAvailable ? .teal : nil
            )

            metadataRow(
                label: L10n.tr("appCenter.inspector.installedFootprint"),
                value: OOBEFormatters.byteCount(app.size)
            )

            metadataRow(
                label: L10n.tr("appCenter.inspector.modules"),
                value: moduleText
            )

            metadataRow(
                label: L10n.tr("appCenter.inspector.compatibility"),
                value: L10n.fmt("appCenter.inspector.compatibilityValue", app.minAPIVersion)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("appCenter.inspector.signature"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label(L10n.tr("appCenter.inspector.signatureValue"), systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.tr("appCenter.inspector.bundleID"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        copyBundleID()
                    } label: {
                        Label(
                            copiedBundleID
                                ? L10n.tr("appCenter.action.copied")
                                : L10n.tr("appCenter.action.copyBundleID"),
                            systemImage: copiedBundleID ? "checkmark" : "doc.on.doc"
                        )
                        .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                }

                Text(app.bundle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("appCenter.inspector.sourceArchive"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(app.package.archiveFilename)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
    }

    private var versionMetadataText: String {
        switch appState {
        case .updateAvailable(let installed, _, let latest, _):
            return L10n.fmt("appCenter.installed.versionTransition", installed, latest)
        case .installed(let installed, _):
            return installed
        default:
            return app.version
        }
    }

    private func metadataRow(label: String, value: String, tint: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()

            Spacer(minLength: 8)

            Text(value)
                .font(.callout.monospacedDigit())
                .foregroundStyle(tint ?? .primary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func noteBox(text: String, symbolName: String, tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbolName)
                .font(.callout)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: shape)
        .overlay {
            shape.strokeBorder(tint.opacity(0.24), lineWidth: 1)
        }
    }

    private func copyBundleID() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(app.bundle, forType: .string)
        copiedBundleID = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await MainActor.run {
                copiedBundleID = false
            }
        }
    }
}
