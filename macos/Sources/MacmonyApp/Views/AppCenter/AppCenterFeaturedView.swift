import MacmonyVMM
import SwiftUI

/// Translucent Liquid Glass landing page dynamically surfacing the top PC Native
/// and Universal catalog apps with zero hardcoded bundle IDs or duplicate hero packs.
struct AppCenterFeaturedView: View {
    let store: MacmonyAppStore
    let inspectedBundleID: String?
    let onInspect: (PreloadAppDescriptor) -> Void
    let onSelectSection: (AppCenterSection) -> Void
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    private static let cardColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 255, maximum: .infinity), spacing: 12)
    ]

    private var pcSpotlightApps: [PreloadAppDescriptor] {
        Array(store.preloadManager.pcNativeApps.prefix(6))
    }

    private var universalSpotlightApps: [PreloadAppDescriptor] {
        Array(store.preloadManager.universalApps.prefix(6))
    }

    var body: some View {
        let pcApps = pcSpotlightApps
        let universalApps = universalSpotlightApps

        if pcApps.isEmpty && universalApps.isEmpty {
            ContentUnavailableView(
                L10n.tr("appCenter.catalog.empty"),
                systemImage: "square.grid.2x2"
            )
            .frame(maxWidth: .infinity, minHeight: 280)
        } else {
            VStack(alignment: .leading, spacing: 24) {
                if !pcApps.isEmpty {
                    spotlightSection(
                        title: AppCenterSection.pcNative.title,
                        apps: pcApps,
                        destination: .pcNative
                    )
                }

                if !universalApps.isEmpty {
                    spotlightSection(
                        title: AppCenterSection.universal.title,
                        apps: universalApps,
                        destination: .universal
                    )
                }
            }
        }
    }

    // MARK: - Spotlight Grid Sections

    private func spotlightSection(
        title: String,
        apps: [PreloadAppDescriptor],
        destination: AppCenterSection
    ) -> some View {
        let duplicateNames = AppCenterPresentation.duplicateDisplayNames(in: apps)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.title3.weight(.semibold))

                Spacer()

                Button {
                    onSelectSection(destination)
                } label: {
                    HStack(spacing: 4) {
                        Text(L10n.tr("appCenter.featured.seeAll"))
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.callout)
                }
                .buttonStyle(.link)
            }

            LazyVGrid(columns: Self.cardColumns, spacing: 12) {
                ForEach(apps) { app in
                    AppStoreCardView(
                        app: app,
                        store: store,
                        showPlatformBadge: duplicateNames.contains(AppCenterPresentation.displayName(for: app)),
                        isSelectedInInspector: inspectedBundleID == app.bundle,
                        isBatchSelecting: false,
                        isBatchChecked: false,
                        onInspect: { onInspect(app) },
                        onToggleBatchSelect: {},
                        onRequestUninstall: onRequestUninstall
                    )
                }
            }
        }
    }
}
