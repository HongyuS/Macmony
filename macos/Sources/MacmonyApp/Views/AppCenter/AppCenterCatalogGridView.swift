import MacmonyVMM
import SwiftUI

/// Sorting options for PC Native, Universal, and Search Results grids.
enum AppCenterSortOrder: String, CaseIterable, Identifiable {
    case catalogOrder
    case sizeAscending
    case sizeDescending
    case name

    var id: String { rawValue }

    var title: String {
        switch self {
        case .catalogOrder:
            return L10n.tr("appCenter.sort.default")
        case .sizeAscending:
            return L10n.tr("appCenter.sort.sizeAscending")
        case .sizeDescending:
            return L10n.tr("appCenter.sort.sizeDescending")
        case .name:
            return L10n.tr("appCenter.sort.name")
        }
    }
}

/// Adaptive card grid used for PC Native, Universal, and unified cross-catalog Search Results,
/// with a slim sort + batch-select control bar (relying on `.navigationTitle` for the section title).
struct AppCenterCatalogGridView: View {
    let subtitle: String?
    let apps: [PreloadAppDescriptor]
    let isSearchResults: Bool
    let store: MacmonyAppStore
    @Binding var sortOrder: AppCenterSortOrder
    @Binding var isBatchSelecting: Bool
    @Binding var batchSelectedBundles: Set<String>
    let inspectedBundleID: String?
    let onInspect: (PreloadAppDescriptor) -> Void
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    private static let cardColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 255, maximum: .infinity), spacing: 12)
    ]

    private var sortedApps: [PreloadAppDescriptor] {
        switch sortOrder {
        case .catalogOrder:
            if isSearchResults {
                return apps.filter(\.isPCNative) + apps.filter { !$0.isPCNative }
            }
            return apps
        case .sizeAscending:
            return apps.sorted { lhs, rhs in
                if lhs.loadBytes != rhs.loadBytes {
                    return lhs.loadBytes < rhs.loadBytes
                }
                return AppCenterPresentation.displayName(for: lhs)
                    .localizedStandardCompare(AppCenterPresentation.displayName(for: rhs)) == .orderedAscending
            }
        case .sizeDescending:
            return apps.sorted { lhs, rhs in
                if lhs.loadBytes != rhs.loadBytes {
                    return lhs.loadBytes > rhs.loadBytes
                }
                return AppCenterPresentation.displayName(for: lhs)
                    .localizedStandardCompare(AppCenterPresentation.displayName(for: rhs)) == .orderedAscending
            }
        case .name:
            return apps.sorted { lhs, rhs in
                let lhsName = AppCenterPresentation.displayName(for: lhs)
                let rhsName = AppCenterPresentation.displayName(for: rhs)
                let comparison = lhsName.localizedStandardCompare(rhsName)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.bundle < rhs.bundle
            }
        }
    }

    private func installableApps(in displayedApps: [PreloadAppDescriptor]) -> [PreloadAppDescriptor] {
        displayedApps.filter { app in
            switch store.preloadManager.state(for: app.bundle) {
            case .notInstalled, .updateAvailable, .failed:
                return true
            default:
                return false
            }
        }
    }

    private func selectedInstallableApps(in displayedApps: [PreloadAppDescriptor]) -> [PreloadAppDescriptor] {
        displayedApps.filter { batchSelectedBundles.contains($0.bundle) }
    }

    var body: some View {
        let displayedApps = sortedApps
        let duplicateNames = AppCenterPresentation.duplicateDisplayNames(in: displayedApps)
        let hasSubtitle = subtitle.map { !$0.isEmpty } ?? false

        VStack(alignment: .leading, spacing: 14) {
            if hasSubtitle || !displayedApps.isEmpty {
                controlBar(hasApps: !displayedApps.isEmpty)
            }

            if isBatchSelecting && !displayedApps.isEmpty {
                batchActionBar(displayedApps: displayedApps)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if displayedApps.isEmpty {
                if isSearchResults {
                    ContentUnavailableView(
                        L10n.tr("appCenter.search.empty"),
                        systemImage: "magnifyingglass",
                        description: Text(L10n.tr("appCenter.search.emptyDetail"))
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                } else {
                    ContentUnavailableView(
                        L10n.tr("appCenter.catalog.empty"),
                        systemImage: "square.grid.2x2"
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                }
            } else {
                LazyVGrid(columns: Self.cardColumns, spacing: 12) {
                    ForEach(displayedApps) { app in
                        AppStoreCardView(
                            app: app,
                            store: store,
                            showPlatformBadge: isSearchResults
                                || duplicateNames.contains(AppCenterPresentation.displayName(for: app)),
                            isSelectedInInspector: inspectedBundleID == app.bundle,
                            isBatchSelecting: isBatchSelecting,
                            isBatchChecked: batchSelectedBundles.contains(app.bundle),
                            onInspect: { onInspect(app) },
                            onToggleBatchSelect: { toggleBatchSelection(for: app.bundle) },
                            onRequestUninstall: onRequestUninstall
                        )
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: isBatchSelecting)
    }

    // MARK: - Slim Control Bar

    @ViewBuilder
    private func controlBar(hasApps: Bool) -> some View {
        if let subtitle, !subtitle.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    if hasApps {
                        headerControls
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if hasApps {
                        headerControls
                    }
                }
            }
        } else if hasApps {
            HStack(alignment: .center, spacing: 12) {
                Spacer(minLength: 0)
                headerControls
            }
        }
    }

    private var headerControls: some View {
        HStack(spacing: 8) {
            Picker(L10n.tr("appCenter.sort.label"), selection: $sortOrder) {
                ForEach(AppCenterSortOrder.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityLabel(L10n.tr("appCenter.sort.label"))

            Button(
                isBatchSelecting
                    ? L10n.tr("appCenter.batch.done")
                    : L10n.tr("appCenter.batch.selectMultiple")
            ) {
                toggleBatchMode()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .fixedSize()
        }
    }

    private func batchActionBar(displayedApps: [PreloadAppDescriptor]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let installable = installableApps(in: displayedApps)
        let selected = selectedInstallableApps(in: displayedApps)
        let selectedCount = selected.count
        let selectedBytes = selected.reduce(Int64(0)) { sum, app in
            sum + (store.hasLocalPreloadArchive(for: app) ? 0 : app.loadBytes)
        }
        let sizeText = OOBEFormatters.byteCount(selectedBytes)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                batchSelectionControls(selectedCount: selectedCount, installable: installable)
                Spacer(minLength: 8)
                batchPrimaryActionButton(selected: selected, sizeText: sizeText)
            }

            VStack(alignment: .leading, spacing: 8) {
                batchSelectionControls(selectedCount: selectedCount, installable: installable)
                batchPrimaryActionButton(selected: selected, sizeText: sizeText)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        }
    }

    private func batchSelectionControls(
        selectedCount: Int,
        installable: [PreloadAppDescriptor]
    ) -> some View {
        HStack(spacing: 8) {
            Text(L10n.fmt("appCenter.batch.selectedCount", selectedCount))
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .fixedSize()

            Button(L10n.tr("appCenter.batch.selectAll")) {
                batchSelectedBundles = Set(installable.map(\.bundle))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(installable.isEmpty || selectedCount == installable.count)

            if !batchSelectedBundles.isEmpty {
                Button(L10n.tr("appCenter.batch.clearSelection")) {
                    batchSelectedBundles.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func batchPrimaryActionButton(
        selected: [PreloadAppDescriptor],
        sizeText: String
    ) -> some View {
        Button {
            installBatchSelection(selected)
        } label: {
            Text(
                store.isGuestDesktopReady
                    ? L10n.fmt("appCenter.action.installSelected", selected.count, sizeText)
                    : L10n.fmt("appCenter.action.downloadSelected", selected.count, sizeText)
            )
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .fixedSize()
        .disabled(selected.isEmpty || !store.profile.enableSideload)
    }

    // MARK: - Selection Actions

    private func toggleBatchMode() {
        isBatchSelecting.toggle()
        if !isBatchSelecting {
            batchSelectedBundles.removeAll()
        }
    }

    private func toggleBatchSelection(for bundle: String) {
        if batchSelectedBundles.contains(bundle) {
            batchSelectedBundles.remove(bundle)
        } else {
            batchSelectedBundles.insert(bundle)
        }
    }

    private func installBatchSelection(_ selected: [PreloadAppDescriptor]) {
        let bundles = selected.map(\.bundle)
        guard !bundles.isEmpty else { return }
        store.installPreloadApps(bundles)
        batchSelectedBundles.removeAll()
        isBatchSelecting = false
    }
}
