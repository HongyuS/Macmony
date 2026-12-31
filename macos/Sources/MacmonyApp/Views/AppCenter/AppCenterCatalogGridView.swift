import MacmonyVMM
import SwiftUI

/// Sorting options for PC Native, Universal, and Search Results grids.
enum AppCenterSortOrder: String, CaseIterable, Identifiable {
    case recommended
    case sizeAscending
    case sizeDescending
    case name

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recommended:
            return L10n.tr("appCenter.sort.recommended")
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
/// with clean sort picker and optional multi-select batch install bar.
struct AppCenterCatalogGridView: View {
    let title: String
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
        case .recommended:
            return apps.sorted { lhs, rhs in
                if lhs.isPCNative != rhs.isPCNative {
                    return lhs.isPCNative && !rhs.isPCNative
                }
                let lhsRank = AppCenterCatalogCuration.recommendedRank(for: lhs.bundle)
                let rhsRank = AppCenterCatalogCuration.recommendedRank(for: rhs.bundle)
                if lhsRank != rhsRank {
                    return lhsRank < rhsRank
                }
                return lhs.loadBytes < rhs.loadBytes
            }
        case .sizeAscending:
            return apps.sorted { lhs, rhs in
                if lhs.loadBytes != rhs.loadBytes {
                    return lhs.loadBytes < rhs.loadBytes
                }
                return AppCenterCatalogCuration.displayName(for: lhs)
                    .localizedStandardCompare(AppCenterCatalogCuration.displayName(for: rhs)) == .orderedAscending
            }
        case .sizeDescending:
            return apps.sorted { lhs, rhs in
                if lhs.loadBytes != rhs.loadBytes {
                    return lhs.loadBytes > rhs.loadBytes
                }
                return AppCenterCatalogCuration.displayName(for: lhs)
                    .localizedStandardCompare(AppCenterCatalogCuration.displayName(for: rhs)) == .orderedAscending
            }
        case .name:
            return apps.sorted { lhs, rhs in
                let lhsName = AppCenterCatalogCuration.displayName(for: lhs)
                let rhsName = AppCenterCatalogCuration.displayName(for: rhs)
                let comparison = lhsName.localizedStandardCompare(rhsName)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return lhs.bundle < rhs.bundle
            }
        }
    }

    private var installableApps: [PreloadAppDescriptor] {
        sortedApps.filter { app in
            switch store.preloadManager.state(for: app.bundle) {
            case .notInstalled, .updateAvailable, .failed:
                return true
            default:
                return false
            }
        }
    }

    private var selectedInstallableApps: [PreloadAppDescriptor] {
        sortedApps.filter { batchSelectedBundles.contains($0.bundle) }
    }

    private var selectedTotalDownloadBytes: Int64 {
        selectedInstallableApps.reduce(0) { sum, app in
            sum + (store.hasLocalPreloadArchive(for: app) ? 0 : app.loadBytes)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar

            if isBatchSelecting && !sortedApps.isEmpty {
                batchActionBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if sortedApps.isEmpty {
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
                    ForEach(sortedApps) { app in
                        AppStoreCardView(
                            app: app,
                            store: store,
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

    // MARK: - Section Header & Controls

    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                headerTitleStack
                Spacer(minLength: 12)
                if !sortedApps.isEmpty {
                    headerControls
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                headerTitleStack
                if !sortedApps.isEmpty {
                    headerControls
                }
            }
        }
    }

    private var headerTitleStack: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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

    private var batchActionBar: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let selectedCount = selectedInstallableApps.count
        let sizeText = OOBEFormatters.byteCount(selectedTotalDownloadBytes)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                batchSelectionControls(selectedCount: selectedCount)
                Spacer(minLength: 8)
                batchPrimaryActionButton(selectedCount: selectedCount, sizeText: sizeText)
            }

            VStack(alignment: .leading, spacing: 8) {
                batchSelectionControls(selectedCount: selectedCount)
                batchPrimaryActionButton(selectedCount: selectedCount, sizeText: sizeText)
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

    private func batchSelectionControls(selectedCount: Int) -> some View {
        HStack(spacing: 8) {
            Text(L10n.fmt("appCenter.batch.selectedCount", selectedCount))
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .fixedSize()

            Button(L10n.tr("appCenter.batch.selectAll")) {
                batchSelectedBundles = Set(installableApps.map(\.bundle))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(installableApps.isEmpty || selectedCount == installableApps.count)

            if !batchSelectedBundles.isEmpty {
                Button(L10n.tr("appCenter.batch.clearSelection")) {
                    batchSelectedBundles.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func batchPrimaryActionButton(selectedCount: Int, sizeText: String) -> some View {
        Button {
            installBatchSelection()
        } label: {
            Text(
                store.isGuestDesktopReady
                    ? L10n.fmt("appCenter.action.installSelected", selectedCount, sizeText)
                    : L10n.fmt("appCenter.action.downloadSelected", selectedCount, sizeText)
            )
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .fixedSize()
        .disabled(selectedCount == 0 || !store.profile.enableSideload)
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

    private func installBatchSelection() {
        let bundles = selectedInstallableApps.map(\.bundle)
        guard !bundles.isEmpty else { return }
        store.installPreloadApps(bundles)
        batchSelectedBundles.removeAll()
        isBatchSelecting = false
    }
}
