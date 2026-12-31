import MacmonyVMM
import SwiftUI

/// Toolbar button presenting the active online installation queue popover, switching smoothly
/// between a live progress ring during active downloads and a badged icon when queued/failed.
struct AppCenterQueueToolbarButton: View {
    let store: MacmonyAppStore
    @Binding var isPresented: Bool
    let onOpenDetail: (PreloadAppDescriptor) -> Void

    private var totalQueueItems: Int {
        store.preloadManager.queuedBundles.count + store.preloadManager.failedBundles.count
    }

    private var activeProgress: Double? {
        guard let activeBundle = store.preloadManager.activeBundle,
              case .downloading(let progress, _, _) = store.preloadManager.state(for: activeBundle)
        else {
            return nil
        }
        return progress
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            if let progress = activeProgress {
                HStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .stroke(Color.primary.opacity(0.18), lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: max(0.06, min(1.0, progress)))
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 14, height: 14)

                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                }
                .accessibilityLabel(L10n.tr("appCenter.toolbar.queue"))
            } else {
                Label(L10n.tr("appCenter.toolbar.queue"), systemImage: "arrow.down.circle")
            }
        }
        .badge(activeProgress == nil ? totalQueueItems : 0)
        .help(L10n.tr("appCenter.toolbar.queue.help"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            AppCenterQueuePopoverView(store: store) { app in
                isPresented = false
                onOpenDetail(app)
            }
        }
    }
}

/// 340 pt popover listing active, queued, and failed online install tasks
/// with Cancel, Retry All, and Clear Failed controls.
struct AppCenterQueuePopoverView: View {
    let store: MacmonyAppStore
    let onOpenDetail: (PreloadAppDescriptor) -> Void

    private var installUnavailableHelp: String? {
        AppCenterPresentation.installUnavailableHelp(for: store.appCenterInstallUnavailableReason)
    }

    private var orderedBundles: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for bundle in store.preloadManager.queuedBundles + store.preloadManager.failedBundles {
            if seen.insert(bundle).inserted {
                result.append(bundle)
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(L10n.tr("appCenter.queue.title"))
                    .font(.headline)

                Spacer(minLength: 8)

                if !store.preloadManager.failedBundles.isEmpty {
                    Button(L10n.tr("appCenter.queue.retryAll")) {
                        store.retryAllFailedPreloadApps()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!store.canInstallAppCenterApps)
                    .optionalHelp(installUnavailableHelp)

                    Button(L10n.tr("appCenter.queue.clearFailed")) {
                        store.clearFailedPreloadApps()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if orderedBundles.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(L10n.tr("appCenter.queue.empty"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .padding(.horizontal, 16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(orderedBundles.enumerated()), id: \.element) { index, bundle in
                            queuePopoverRow(bundle: bundle)
                            if index < orderedBundles.count - 1 {
                                Divider().padding(.leading, 54)
                            }
                        }
                    }
                }
                .frame(maxHeight: 340)
            }
        }
        .frame(width: 340)
    }

    private func queuePopoverRow(bundle: String) -> some View {
        let app = store.preloadManager.descriptor(for: bundle)
        let state = store.preloadManager.state(for: bundle)
        let displayName = app.map(AppCenterPresentation.displayName(for:)) ?? bundle
        let isActive = store.preloadManager.activeBundle == bundle
        let transfer = isActive ? store.preloadManager.activeTransferProgress : nil

        return HStack(spacing: 10) {
            Button {
                if let app {
                    onOpenDetail(app)
                }
            } label: {
                HStack(spacing: 10) {
                    AppCenterAppIconView(bundleName: bundle, size: 32, store: store)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayName)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)

                        popoverStateSubtitle(state: state, transfer: transfer)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            popoverRowButtons(bundle: bundle, state: state)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func popoverStateSubtitle(
        state: PreloadAppState,
        transfer: PreloadFetchProgress?
    ) -> some View {
        switch state {
        case .downloading(let progress, let bytesReceived, let totalBytes):
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: min(1.0, max(0.0, progress)), total: 1.0)
                    .progressViewStyle(.linear)

                if let transfer {
                    let bytes = "\(OOBEFormatters.byteCount(transfer.bytesCompleted)) / \(OOBEFormatters.byteCount(transfer.totalBytes))"
                    let speed = transfer.bytesPerSecond > 0 ? " · \(OOBEFormatters.speed(transfer.bytesPerSecond))" : ""
                    Text("\(bytes)\(speed)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if totalBytes > 0 {
                    Text("\(OOBEFormatters.byteCount(bytesReceived)) / \(OOBEFormatters.byteCount(totalBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

        case .verifying:
            Text(L10n.tr("appCenter.state.verifying"))
                .font(.caption)
                .foregroundStyle(.secondary)

        case .installing:
            Text(L10n.tr("appCenter.state.installing"))
                .font(.caption)
                .foregroundStyle(.secondary)

        case .queued:
            Text(L10n.tr("appCenter.state.queued"))
                .font(.caption)
                .foregroundStyle(.secondary)

        case .failed(let reason):
            Text(reason)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(2)

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func popoverRowButtons(bundle: String, state: PreloadAppState) -> some View {
        switch state {
        case .failed:
            HStack(spacing: 4) {
                Button(L10n.tr("appCenter.action.retry"), systemImage: "arrow.clockwise") {
                    store.retryPreloadApp(bundle)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(!store.canInstallAppCenterApps)
                .help(installUnavailableHelp ?? L10n.tr("appCenter.action.retry"))

                Button(L10n.tr("appCenter.action.remove"), systemImage: "xmark") {
                    store.cancelPreloadApp(bundle)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help(L10n.tr("appCenter.action.remove"))
            }

        case .verifying, .installing:
            ProgressView()
                .controlSize(.mini)

        default:
            Button(L10n.tr("appCenter.action.cancel"), systemImage: "xmark") {
                store.cancelPreloadApp(bundle)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help(L10n.tr("appCenter.action.cancel"))
        }
    }
}
