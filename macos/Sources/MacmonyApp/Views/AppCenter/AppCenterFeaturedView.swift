import MacmonyVMM
import SwiftUI

/// Translucent Liquid Glass editorial landing page featuring the MateBook Pro Essentials hero card,
/// PC Native Highlights grid, and Popular Universal Apps grid.
struct AppCenterFeaturedView: View {
    let store: MacmonyAppStore
    let inspectedBundleID: String?
    let onInspect: (PreloadAppDescriptor) -> Void
    let onSelectSection: (AppCenterSection) -> Void
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    private static let cardColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 255, maximum: .infinity), spacing: 12)
    ]

    private var essentialsApps: [PreloadAppDescriptor] {
        MacmonyAppStore.pcEssentialsBundleIDs.compactMap { bundle in
            store.preloadManager.descriptor(for: bundle)
        }
    }

    private var remainingEssentials: [PreloadAppDescriptor] {
        essentialsApps.filter { app in
            switch store.preloadManager.state(for: app.bundle) {
            case .notInstalled, .updateAvailable, .failed:
                return true
            default:
                return false
            }
        }
    }

    private var allEssentialsInstalled: Bool {
        !essentialsApps.isEmpty && essentialsApps.allSatisfy { app in
            if case .installed = store.preloadManager.state(for: app.bundle) {
                return true
            }
            return false
        }
    }

    private var remainingEssentialsBytes: Int64 {
        remainingEssentials.reduce(0) { total, app in
            total + (store.hasLocalPreloadArchive(for: app) ? 0 : app.loadBytes)
        }
    }

    private var pcSpotlightApps: [PreloadAppDescriptor] {
        let curated = AppCenterCatalogCuration.pcSpotlightBundles.compactMap {
            store.preloadManager.descriptor(for: $0)
        }
        if !curated.isEmpty {
            return curated
        }
        return Array(store.preloadManager.pcNativeApps.prefix(6))
    }

    private var universalSpotlightApps: [PreloadAppDescriptor] {
        let curated = AppCenterCatalogCuration.universalSpotlightBundles.compactMap {
            store.preloadManager.descriptor(for: $0)
        }
        if !curated.isEmpty {
            return curated
        }
        return Array(store.preloadManager.universalApps.prefix(6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            essentialsHeroCard

            if !pcSpotlightApps.isEmpty {
                spotlightSection(
                    title: L10n.tr("appCenter.featured.pcSpotlight"),
                    apps: pcSpotlightApps,
                    destination: .pcNative
                )
            }

            if !universalSpotlightApps.isEmpty {
                spotlightSection(
                    title: L10n.tr("appCenter.featured.universalSpotlight"),
                    apps: universalSpotlightApps,
                    destination: .universal
                )
            }
        }
    }

    // MARK: - PC Essentials Hero Surface

    private var essentialsHeroCard: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("appCenter.hero.kicker"))
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                        .foregroundStyle(Color.accentColor)

                    Text(L10n.tr("appCenter.hero.title"))
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)

                    Text(L10n.tr("appCenter.hero.subtitle"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 540, alignment: .leading)
                }

                Spacer(minLength: 8)
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    essentialsPreviewStrip
                    Spacer(minLength: 12)
                    essentialsHeroAction
                }

                VStack(alignment: .leading, spacing: 12) {
                    essentialsPreviewStrip
                    essentialsHeroAction
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background {
            shape
                .fill(.regularMaterial)
                .overlay {
                    shape.fill(
                        LinearGradient(
                            colors: [
                                Color.accentColor.opacity(0.11),
                                Color.indigo.opacity(0.06),
                                Color.clear,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
        }
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        }
    }

    private var essentialsPreviewStrip: some View {
        HStack(spacing: 8) {
            ForEach(essentialsApps) { app in
                Button {
                    onInspect(app)
                } label: {
                    AppCenterAppIconView(app: app, size: 30, store: store)
                }
                .buttonStyle(.plain)
                .help(AppCenterCatalogCuration.displayName(for: app))
                .accessibilityLabel(AppCenterCatalogCuration.displayName(for: app))
            }

            if !remainingEssentials.isEmpty && remainingEssentialsBytes > 0 {
                Text(OOBEFormatters.byteCount(remainingEssentialsBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var essentialsHeroAction: some View {
        if !remainingEssentials.isEmpty {
            Button {
                store.installPreloadApps(remainingEssentials.map(\.bundle))
            } label: {
                Text(
                    store.isGuestDesktopReady
                        ? L10n.fmt("appCenter.hero.installEssentials", remainingEssentials.count)
                        : L10n.fmt("appCenter.hero.downloadEssentials", remainingEssentials.count)
                )
                .font(.callout.weight(.semibold))
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(!store.profile.enableSideload)
        } else if allEssentialsInstalled {
            Label(L10n.tr("appCenter.hero.allEssentialsInstalled"), systemImage: "checkmark.seal.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
        } else {
            Label(L10n.tr("appCenter.hero.essentialsQueued"), systemImage: "arrow.down.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.accentColor)
        }
    }

    // MARK: - Spotlight Grid Sections

    private func spotlightSection(
        title: String,
        apps: [PreloadAppDescriptor],
        destination: AppCenterSection
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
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
