import MacmonyVMM
import SwiftUI

/// Toolbar button presenting the downloads & installation queue popover, switching smoothly
/// between a live progress ring during active transfers and a badged icon when queued/waiting.
struct AppCenterQueueToolbarButton: View {
    let store: MacmonyAppStore
    @Binding var isPresented: Bool
    let onInspect: (PreloadAppDescriptor) -> Void

    private var totalQueueItems: Int {
        store.preloadManager.queuedBundles.count + store.preloadManager.failedBundles.count
    }

    private var activeProgress: Double? {
        guard let activeBundle = store.preloadManager.activeBundle,
              case .downloading(let progress) = store.preloadManager.state(for: activeBundle)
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
                onInspect(app)
            }
        }
    }
}

/// 340 pt popover listing active, waiting-for-OOBE, cached-for-boot, and failed preload tasks
/// with Pause All / Resume All / Retry All / Clear Failed controls.
struct AppCenterQueuePopoverView: View {
    let store: MacmonyAppStore
    let onInspect: (PreloadAppDescriptor) -> Void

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

                    Button(L10n.tr("appCenter.queue.clearFailed")) {
                        store.clearFailedPreloadApps()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if !store.preloadManager.queuedBundles.isEmpty {
                    Button(
                        store.preloadManager.isPaused
                            ? L10n.tr("appCenter.queue.resumeAll")
                            : L10n.tr("appCenter.queue.pauseAll")
                    ) {
                        if store.preloadManager.isPaused {
                            store.resumePreloadQueue()
                        } else {
                            store.pausePreloadQueue()
                        }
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
        let displayName = app.map(AppCenterCatalogCuration.displayName(for:)) ?? bundle
        let isActive = store.preloadManager.activeBundle == bundle
        let transfer = isActive ? store.preloadManager.activeTransferProgress : nil

        return HStack(spacing: 10) {
            Button {
                if let app {
                    onInspect(app)
                }
            } label: {
                HStack(spacing: 10) {
                    if let app {
                        AppCenterGlyphTile(app: app, size: 32)
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.secondary.opacity(0.2))
                            .frame(width: 32, height: 32)
                    }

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
        case .downloading(let progress):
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

        case .waitingForOOBE:
            Text(L10n.tr("appCenter.state.waitingForOOBE"))
                .font(.caption)
                .foregroundStyle(.orange)

        case .readyForBoot:
            Text(L10n.tr("appCenter.state.cached"))
                .font(.caption)
                .foregroundStyle(.teal)

        case .pendingDownload:
            Text(
                store.preloadManager.isPaused
                    ? L10n.tr("appCenter.queue.paused")
                    : L10n.tr("appCenter.state.queued")
            )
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
                .help(L10n.tr("appCenter.action.retry"))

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

/// Floating Liquid Glass bottom queue status capsule shown inside `GlassEffectContainer`
/// whenever downloads, installs, cached apps, waiting-for-OOBE items, or failures are present.
struct AppCenterFloatingQueueBar: View {
    let store: MacmonyAppStore
    @Binding var showingPopover: Bool

    private var activeDescriptor: PreloadAppDescriptor? {
        guard let bundle = store.preloadManager.activeBundle else { return nil }
        return store.preloadManager.descriptor(for: bundle)
    }

    private var activeState: PreloadAppState? {
        guard let bundle = store.preloadManager.activeBundle else { return nil }
        return store.preloadManager.state(for: bundle)
    }

    private var activeDisplayName: String {
        if let app = activeDescriptor {
            return AppCenterCatalogCuration.displayName(for: app)
        }
        return store.preloadManager.activeBundle ?? ""
    }

    private var hasQueuedWork: Bool {
        !store.preloadManager.queuedBundles.isEmpty
    }

    private var failedCount: Int {
        store.preloadManager.failedBundles.count
    }

    var body: some View {
        HStack(spacing: 12) {
            leadingGlyph

            Text(summaryText)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .monospacedDigit()

            Spacer(minLength: 6)

            Button(L10n.tr("appCenter.queue.showQueue")) {
                showingPopover.toggle()
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)

            if hasQueuedWork {
                Button(
                    store.preloadManager.isPaused
                        ? L10n.tr("appCenter.queue.resumeAll")
                        : L10n.tr("appCenter.queue.pauseAll"),
                    systemImage: store.preloadManager.isPaused ? "play.fill" : "pause.fill"
                ) {
                    if store.preloadManager.isPaused {
                        store.resumePreloadQueue()
                    } else {
                        store.pausePreloadQueue()
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .help(
                    store.preloadManager.isPaused
                        ? L10n.tr("appCenter.queue.resumeAll")
                        : L10n.tr("appCenter.queue.pauseAll")
                )
            } else if failedCount > 0 {
                Button(L10n.tr("appCenter.queue.retryAll")) {
                    store.retryAllFailedPreloadApps()
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 620)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    @ViewBuilder
    private var leadingGlyph: some View {
        if case .downloading(let progress) = activeState {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.16), lineWidth: 2.2)
                Circle()
                    .trim(from: 0, to: max(0.06, min(1.0, progress)))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
        } else if case .verifying = activeState {
            ProgressView().controlSize(.small)
        } else if case .installing = activeState {
            ProgressView().controlSize(.small)
        } else if store.preloadManager.isPaused && hasQueuedWork {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(.orange)
        } else if store.preloadManager.waitingForOOBECount > 0 {
            Circle()
                .fill(.orange)
                .frame(width: 8, height: 8)
        } else if store.preloadManager.readyForBootCount > 0 {
            Circle()
                .fill(.teal)
                .frame(width: 8, height: 8)
        } else if failedCount > 0 {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private var summaryText: String {
        if case .downloading(let progress) = activeState {
            let prefix = L10n.fmt("appCenter.queue.downloadingLabel", activeDisplayName)
            if let transfer = store.preloadManager.activeTransferProgress {
                let bytes = "\(OOBEFormatters.byteCount(transfer.bytesCompleted)) / \(OOBEFormatters.byteCount(transfer.totalBytes))"
                let speed = transfer.bytesPerSecond > 0 ? " · \(OOBEFormatters.speed(transfer.bytesPerSecond))" : ""
                return "\(prefix) · \(bytes)\(speed)"
            }
            return "\(prefix) · \(Int((progress * 100).rounded()))%"
        }
        if case .verifying = activeState {
            return L10n.fmt("appCenter.queue.verifyingLabel", activeDisplayName)
        }
        if case .installing = activeState {
            return L10n.fmt("appCenter.queue.installingLabel", activeDisplayName)
        }
        if store.preloadManager.isPaused && hasQueuedWork {
            return L10n.tr("appCenter.queue.paused")
        }
        if store.preloadManager.waitingForOOBECount > 0 {
            return L10n.fmt("appCenter.queue.waitingOOBESummary", store.preloadManager.waitingForOOBECount)
        }
        if store.preloadManager.readyForBootCount > 0 {
            return L10n.fmt("appCenter.queue.readyForBootSummary", store.preloadManager.readyForBootCount)
        }
        if failedCount > 0 {
            return L10n.fmt("appCenter.queue.failedSummary", failedCount)
        }
        return L10n.tr("appCenter.state.queued")
    }
}
