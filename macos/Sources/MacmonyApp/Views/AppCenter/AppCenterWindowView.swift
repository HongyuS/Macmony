import MacmonyVMM
import SwiftUI

/// Root standalone macOS 27 Liquid Glass App Center window hosting the floating source-list sidebar,
/// sidebar search, Mac App Store `NavigationStack` push-detail flow, contextual blocking banner,
/// adaptive store views, and whole-window drag-and-drop.
struct AppCenterWindowView: View {
    @Bindable var store: MacmonyAppStore

    @State private var selectedSection: AppCenterSection = .featured
    @State private var navigationPath: [String] = []
    @State private var searchQuery: String = ""
    @State private var sortOrder: AppCenterSortOrder = .catalogOrder
    @State private var showingQueuePopover: Bool = false
    @State private var isDropTargeted: Bool = false
    @State private var pendingUninstallApp: PreloadAppDescriptor?

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedSearchQuery.isEmpty
    }

    private var pcNativeApps: [PreloadAppDescriptor] {
        store.preloadManager.pcNativeApps
    }

    private var universalApps: [PreloadAppDescriptor] {
        store.preloadManager.universalApps
    }

    private var searchResultApps: [PreloadAppDescriptor] {
        guard isSearching else { return [] }
        return store.preloadManager.availableApps.filter { $0.matchesSearch(trimmedSearchQuery) }
    }

    private var installedSidebarBadgeCount: Int {
        store.preloadManager.updateAvailableCount
    }

    private var hasQueueActivity: Bool {
        store.hasActivePreloadQueue
    }

    private var detailNavigationTitle: String {
        if isSearching {
            return L10n.fmt("appCenter.search.resultsTitle", searchResultApps.count)
        }
        return selectedSection.title
    }

    private var formattedCatalogDate: String {
        store.preloadManager.catalogDocument.madeDate.formatted(
            Date.FormatStyle(
                date: .abbreviated,
                time: .omitted,
                locale: AppCenterPresentation.activeDisplayLocale
            )
        )
    }

    private var catalogSourceLabel: String {
        switch store.appCenterCatalogSource {
        case .bundled:
            return L10n.tr("appCenter.catalogInfo.source.bundled")
        case .cached:
            return L10n.tr("appCenter.catalogInfo.source.cached")
        case .remoteUpdated, .remoteNotModified:
            return L10n.tr("appCenter.catalogInfo.source.synced")
        }
    }

    var body: some View {
        NavigationSplitView {
            AppCenterSidebarView(
                selection: $selectedSection,
                store: store,
                pcNativeCount: pcNativeApps.count,
                universalCount: universalApps.count,
                installedBadgeCount: installedSidebarBadgeCount
            )
        } detail: {
            NavigationStack(path: $navigationPath) {
                detailContent
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .navigationTitle(detailNavigationTitle)
                    .toolbar {
                        appCenterBrowseToolbar
                    }
                    .navigationDestination(for: String.self) { bundleID in
                        if let app = store.preloadManager.descriptor(for: bundleID) {
                            AppCenterDetailPageView(
                                app: app,
                                store: store,
                                onRequestUninstall: { pendingUninstallApp = $0 }
                            )
                        } else {
                            ContentUnavailableView(
                                L10n.tr("appCenter.catalog.empty"),
                                systemImage: "app.dashed"
                            )
                        }
                    }
            }
            .background {
                if !navigationPath.isEmpty {
                    Button(action: navigateBack) {
                        EmptyView()
                    }
                    .keyboardShortcut("[", modifiers: [.command])
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .searchable(
            text: $searchQuery,
            placement: .sidebar,
            prompt: L10n.tr("appCenter.search.prompt")
        )
        .onSubmit(of: .search) {
            if !navigationPath.isEmpty {
                navigationPath.removeAll()
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8]))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            store.handleAppCenterDroppedURLs(urls)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .onAppear {
            store.handleAppCenterWindowAppeared()
        }
        .onChange(of: selectedSection) { _, _ in
            navigationPath.removeAll()
            if !searchQuery.isEmpty {
                searchQuery = ""
            }
        }
        .onChange(of: searchQuery) { _, _ in
            if !navigationPath.isEmpty {
                navigationPath.removeAll()
            }
        }
        .confirmationDialog(
            pendingUninstallApp.map {
                L10n.fmt("appCenter.inspector.uninstallDialog.title", AppCenterPresentation.displayName(for: $0))
            } ?? "",
            isPresented: Binding(
                get: { pendingUninstallApp != nil },
                set: { if !$0 { pendingUninstallApp = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let app = pendingUninstallApp {
                Button(L10n.tr("appCenter.inspector.uninstallDialog.confirm"), role: .destructive) {
                    pendingUninstallApp = nil
                    store.uninstallInstalledApp(app.bundle)
                }
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {
                pendingUninstallApp = nil
            }
        } message: {
            if let app = pendingUninstallApp {
                Text(
                    L10n.fmt(
                        "appCenter.inspector.uninstallDialog.message",
                        AppCenterPresentation.displayName(for: app)
                    )
                )
            }
        }
    }

    // MARK: - Detail Scroll Column

    private var detailContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if AppCenterStatusBanner.hasBanner(for: store) {
                    AppCenterStatusBanner(store: store)
                }
                if store.appCenterError != nil || store.appCenterNotice != nil {
                    AppCenterFeedbackBanner(store: store)
                }

                if isSearching {
                    AppCenterCatalogGridView(
                        subtitle: nil,
                        apps: searchResultApps,
                        isSearchResults: true,
                        store: store,
                        sortOrder: $sortOrder,
                        onOpenDetail: openAppDetail,
                        onRequestUninstall: { pendingUninstallApp = $0 }
                    )
                } else {
                    switch selectedSection {
                    case .featured:
                        AppCenterFeaturedView(
                            store: store,
                            onOpenDetail: openAppDetail,
                            onSelectSection: { selectedSection = $0 },
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )

                    case .pcNative:
                        AppCenterCatalogGridView(
                            subtitle: L10n.tr("appCenter.section.pcNative.subtitle"),
                            apps: pcNativeApps,
                            isSearchResults: false,
                            store: store,
                            sortOrder: $sortOrder,
                            onOpenDetail: openAppDetail,
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )

                    case .universal:
                        AppCenterCatalogGridView(
                            subtitle: L10n.tr("appCenter.section.universal.subtitle"),
                            apps: universalApps,
                            isSearchResults: false,
                            store: store,
                            sortOrder: $sortOrder,
                            onOpenDetail: openAppDetail,
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )

                    case .installed:
                        AppCenterInstalledView(
                            store: store,
                            onOpenDetail: openAppDetail,
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Minimal Mac App Store Browse Toolbar

    @ToolbarContentBuilder
    private var appCenterBrowseToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if hasQueueActivity {
                AppCenterQueueToolbarButton(
                    store: store,
                    isPresented: $showingQueuePopover,
                    onOpenDetail: openAppDetail
                )
            }

            Menu {
                Button {
                    store.chooseHAPPackageToSideload()
                } label: {
                    Label(L10n.tr("appCenter.menu.installLocal"), systemImage: "shippingbox")
                }
                .disabled(!store.canInstallLocalPackagesNow)

                if hasQueueActivity {
                    Button {
                        searchQuery = ""
                        selectedSection = .installed
                    } label: {
                        Label(L10n.tr("appCenter.menu.showQueue"), systemImage: "arrow.down.circle")
                    }
                }

                Divider()

                Button {
                    store.chooseLocalPreloadArchive()
                } label: {
                    Label(L10n.tr("appCenter.menu.importPreloadZip"), systemImage: "doc.zipper")
                }

                Divider()

                Section(L10n.tr("appCenter.menu.catalogInfo")) {
                    Text(L10n.fmt("appCenter.catalogInfo.updated", formattedCatalogDate))
                    Text(catalogSourceLabel)
                }
            } label: {
                Label(L10n.tr("appCenter.toolbar.more"), systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            .help(L10n.tr("appCenter.toolbar.more"))
        }
    }

    private func openAppDetail(_ app: PreloadAppDescriptor) {
        if navigationPath.last == app.bundle {
            return
        }
        navigationPath.append(app.bundle)
    }

    private func navigateBack() {
        if !navigationPath.isEmpty {
            navigationPath.removeLast()
        }
    }
}
