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
/// with a slim sort picker bar (relying on `.navigationTitle` for the section title).
struct AppCenterCatalogGridView: View {
    let subtitle: String?
    let apps: [PreloadAppDescriptor]
    let isSearchResults: Bool
    let store: MacmonyAppStore
    @Binding var sortOrder: AppCenterSortOrder
    let onOpenDetail: (PreloadAppDescriptor) -> Void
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

    var body: some View {
        let displayedApps = sortedApps
        let duplicateNames = AppCenterPresentation.duplicateDisplayNames(in: displayedApps)
        let hasSubtitle = subtitle.map { !$0.isEmpty } ?? false

        VStack(alignment: .leading, spacing: 14) {
            if hasSubtitle || !displayedApps.isEmpty {
                controlBar(hasApps: !displayedApps.isEmpty)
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
                            onOpenDetail: { onOpenDetail(app) },
                            onRequestUninstall: onRequestUninstall
                        )
                    }
                }
            }
        }
    }

    // MARK: - Slim Sort Bar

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
                        sortPicker
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if hasApps {
                        sortPicker
                    }
                }
            }
        } else if hasApps {
            HStack(alignment: .center, spacing: 12) {
                Spacer(minLength: 0)
                sortPicker
            }
        }
    }

    private var sortPicker: some View {
        Picker(L10n.tr("appCenter.sort.label"), selection: $sortOrder) {
            ForEach(AppCenterSortOrder.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityLabel(L10n.tr("appCenter.sort.label"))
    }
}
