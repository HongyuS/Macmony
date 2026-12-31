import MacmonyVMM
import SwiftUI

/// Library management view grouping Updates Available, Active & Queued items (including
/// `.waitingForOOBE` and `.readyForBoot`), and Installed Apps (live or cached snapshot).
struct AppCenterInstalledView: View {
    let store: MacmonyAppStore
    let inspectedBundleID: String?
    let onInspect: (PreloadAppDescriptor) -> Void
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    private struct UpdateItem: Identifiable {
        var id: String { app.bundle }
        let app: PreloadAppDescriptor
        let installedVersion: String
        let availableVersion: String
    }

    private struct InstalledItem: Identifiable {
        var id: String { app.bundle }
        let app: PreloadAppDescriptor
        let installedVersion: String
    }

    private var updateItems: [UpdateItem] {
        store.preloadManager.availableApps.compactMap { app in
            if case .updateAvailable(let installedName, _, let availableName, _) = store.preloadManager.state(for: app.bundle) {
                return UpdateItem(
                    app: app,
                    installedVersion: installedName,
                    availableVersion: availableName
                )
            }
            return nil
        }
    }

    private var activeAndQueuedApps: [PreloadAppDescriptor] {
        var seen: Set<String> = []
        var ordered: [PreloadAppDescriptor] = []
        for bundle in store.preloadManager.queuedBundles + store.preloadManager.failedBundles {
            guard seen.insert(bundle).inserted,
                  let app = store.preloadManager.descriptor(for: bundle)
            else {
                continue
            }
            ordered.append(app)
        }
        return ordered
    }

    private var installedItems: [InstalledItem] {
        store.preloadManager.availableApps.compactMap { app in
            if case .installed(let versionName, _) = store.preloadManager.state(for: app.bundle) {
                return InstalledItem(app: app, installedVersion: versionName)
            }
            return nil
        }
        .sorted { lhs, rhs in
            AppCenterCatalogCuration.displayName(for: lhs.app)
                .localizedStandardCompare(AppCenterCatalogCuration.displayName(for: rhs.app)) == .orderedAscending
        }
    }

    private var isCompletelyEmpty: Bool {
        updateItems.isEmpty && activeAndQueuedApps.isEmpty && installedItems.isEmpty
    }

    var body: some View {
        if isCompletelyEmpty {
            ContentUnavailableView(
                L10n.tr("appCenter.installed.emptyTitle"),
                systemImage: "square.grid.2x2",
                description: Text(L10n.tr("appCenter.installed.emptyDetail"))
            )
            .frame(maxWidth: .infinity, minHeight: 320)
        } else {
            VStack(alignment: .leading, spacing: 24) {
                if !updateItems.isEmpty {
                    updatesSection
                }
                if !activeAndQueuedApps.isEmpty {
                    activeQueueSection
                }
                if !installedItems.isEmpty {
                    installedSection
                }
            }
        }
    }

    // MARK: - 1. Updates Available

    private var updatesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                sectionTitle(
                    L10n.tr("appCenter.installed.section.updates"),
                    count: updateItems.count
                )
                Spacer()
                Button(L10n.fmt("appCenter.action.updateAll", updateItems.count)) {
                    store.installPreloadApps(updateItems.map(\.app.bundle))
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(!store.profile.enableSideload)
            }

            groupedCard {
                ForEach(Array(updateItems.enumerated()), id: \.element.id) { index, item in
                    updateRow(item)
                    if index < updateItems.count - 1 {
                        Divider().padding(.leading, 64)
                    }
                }
            }
        }
    }

    private func updateRow(_ item: UpdateItem) -> some View {
        let app = item.app
        let isLocal = store.hasLocalPreloadArchive(for: app)
        return HStack(spacing: 12) {
            Button {
                onInspect(app)
            } label: {
                HStack(spacing: 12) {
                    AppCenterAppIconView(app: app, size: 40, store: store)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(AppCenterCatalogCuration.displayName(for: app))
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            AppCenterPlatformBadge(isPCNative: app.isPCNative)
                                .fixedSize()
                        }

                        HStack(spacing: 5) {
                            Text(
                                L10n.fmt(
                                    "appCenter.installed.versionTransition",
                                    item.installedVersion,
                                    item.availableVersion
                                )
                            )
                            Text("·")
                                .accessibilityHidden(true)
                            if isLocal {
                                Text(L10n.tr("appCenter.pill.localArchive"))
                                    .foregroundStyle(.teal)
                            } else {
                                Text(OOBEFormatters.byteCount(app.loadBytes))
                                    .monospacedDigit()
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(L10n.tr("appCenter.action.update")) {
                store.installPreloadApp(app.bundle)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(!store.profile.enableSideload)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(inspectedBundleID == app.bundle ? Color.accentColor.opacity(0.08) : Color.clear)
    }

    // MARK: - 2. Active & Queued

    private var activeQueueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                sectionTitle(
                    L10n.tr("appCenter.installed.section.queue"),
                    count: activeAndQueuedApps.count
                )
                Spacer()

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

            groupedCard {
                ForEach(Array(activeAndQueuedApps.enumerated()), id: \.element.id) { index, app in
                    queueRow(app)
                    if index < activeAndQueuedApps.count - 1 {
                        Divider().padding(.leading, 64)
                    }
                }
            }
        }
    }

    private func queueRow(_ app: PreloadAppDescriptor) -> some View {
        let state = store.preloadManager.state(for: app.bundle)
        let isActive = store.preloadManager.activeBundle == app.bundle
        let transfer = isActive ? store.preloadManager.activeTransferProgress : nil

        return HStack(spacing: 12) {
            Button {
                onInspect(app)
            } label: {
                HStack(spacing: 12) {
                    AppCenterAppIconView(app: app, size: 40, store: store)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(AppCenterCatalogCuration.displayName(for: app))
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            AppCenterPlatformBadge(isPCNative: app.isPCNative)
                                .fixedSize()
                        }

                        queueRowDetail(for: state, app: app, transfer: transfer)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            queueRowControls(for: state, app: app)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(inspectedBundleID == app.bundle ? Color.accentColor.opacity(0.08) : Color.clear)
    }

    @ViewBuilder
    private func queueRowDetail(
        for state: PreloadAppState,
        app: PreloadAppDescriptor,
        transfer: PreloadFetchProgress?
    ) -> some View {
        switch state {
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: min(1.0, max(0.0, progress)), total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 260)

                if let transfer {
                    let transferred = "\(OOBEFormatters.byteCount(transfer.bytesCompleted)) / \(OOBEFormatters.byteCount(transfer.totalBytes))"
                    let speed = transfer.bytesPerSecond > 0 ? " · \(OOBEFormatters.speed(transfer.bytesPerSecond))" : ""
                    Text("\(transferred)\(speed)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(L10n.tr("appCenter.state.downloading")) · \(Int((progress * 100).rounded()))%")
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
            Text(L10n.tr("appCenter.inspector.waitingOOBENote"))
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)

        case .readyForBoot:
            Text(L10n.tr("appCenter.inspector.readyForBootNote"))
                .font(.caption)
                .foregroundStyle(.teal)
                .lineLimit(2)

        case .pendingDownload:
            Text("\(L10n.tr("appCenter.state.queued")) · \(OOBEFormatters.byteCount(app.loadBytes))")
                .font(.caption)
                .foregroundStyle(.secondary)

        case .failed(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)

        default:
            Text(OOBEFormatters.byteCount(app.loadBytes))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func queueRowControls(for state: PreloadAppState, app: PreloadAppDescriptor) -> some View {
        switch state {
        case .failed:
            HStack(spacing: 6) {
                Button(L10n.tr("appCenter.action.retry")) {
                    store.retryPreloadApp(app.bundle)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(.red)

                Button(L10n.tr("appCenter.action.remove"), systemImage: "xmark") {
                    store.cancelPreloadApp(app.bundle)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.tr("appCenter.action.remove"))
            }

        case .verifying, .installing:
            ProgressView()
                .controlSize(.small)
                .padding(.horizontal, 6)

        case .waitingForOOBE:
            HStack(spacing: 6) {
                Text(L10n.tr("appCenter.state.waitingForOOBE"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.14), in: Capsule())

                Button(L10n.tr("appCenter.action.remove"), systemImage: "xmark") {
                    store.cancelPreloadApp(app.bundle)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.tr("appCenter.action.remove"))
            }

        case .readyForBoot:
            HStack(spacing: 6) {
                Text(L10n.tr("appCenter.state.cached"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.teal)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.teal.opacity(0.14), in: Capsule())

                Button(L10n.tr("appCenter.action.remove"), systemImage: "xmark") {
                    store.cancelPreloadApp(app.bundle)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.tr("appCenter.action.remove"))
            }

        default:
            Button(L10n.tr("appCenter.action.cancel")) {
                store.cancelPreloadApp(app.bundle)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
        }
    }

    // MARK: - 3. Installed Apps

    private var installedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                sectionTitle(
                    L10n.tr("appCenter.installed.section.installed"),
                    count: installedItems.count
                )

                if !store.isGuestDesktopReady && store.preloadManager.installedCacheObservedAt != nil {
                    Label(L10n.tr("appCenter.installed.cachedCaption"), systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            groupedCard {
                ForEach(Array(installedItems.enumerated()), id: \.element.id) { index, item in
                    installedRow(item)
                    if index < installedItems.count - 1 {
                        Divider().padding(.leading, 64)
                    }
                }
            }
        }
    }

    private func installedRow(_ item: InstalledItem) -> some View {
        let app = item.app
        let isBusy = store.busyAppCenterBundles.contains(app.bundle)

        return HStack(spacing: 12) {
            Button {
                onInspect(app)
            } label: {
                HStack(spacing: 12) {
                    AppCenterAppIconView(app: app, size: 40, store: store)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(AppCenterCatalogCuration.displayName(for: app))
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            AppCenterPlatformBadge(isPCNative: app.isPCNative)
                                .fixedSize()
                        }

                        Text("v\(item.installedVersion) · \(OOBEFormatters.byteCount(app.size))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 8)
            } else {
                HStack(spacing: 6) {
                    if store.canOpenInstalledApps {
                        Button(L10n.tr("appCenter.action.open")) {
                            store.openInstalledApp(app.bundle)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }

                    if store.canUninstallInstalledApps {
                        Button(L10n.tr("appCenter.action.uninstall"), role: .destructive) {
                            onRequestUninstall(app)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                    }

                    if !store.canOpenInstalledApps && !store.canUninstallInstalledApps {
                        Label(L10n.tr("appCenter.state.installed"), systemImage: "checkmark")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(inspectedBundleID == app.bundle ? Color.accentColor.opacity(0.08) : Color.clear)
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text("\(count)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.07), in: Capsule())
        }
    }

    private func groupedCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(spacing: 0) {
            content()
        }
        .clipShape(shape)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }
}
