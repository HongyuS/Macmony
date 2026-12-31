import MacmonyVMM
import SwiftUI

/// Root standalone macOS 27 Liquid Glass App Center window hosting the floating source-list sidebar,
/// unified toolbar + search, contextual guest-readiness banners, adaptive store views, trailing
/// app inspector, whole-window drag-and-drop, and floating bottom queue bar.
struct AppCenterWindowView: View {
    @Bindable var store: MacmonyAppStore

    @State private var selectedSection: AppCenterSection = .featured
    @State private var searchQuery: String = ""
    @State private var sortOrder: AppCenterSortOrder = .recommended
    @State private var inspectedBundleID: String?
    @State private var showingInspector: Bool = false
    @State private var showingQueuePopover: Bool = false
    @State private var isBatchSelecting: Bool = false
    @State private var batchSelectedBundles: Set<String> = []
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

    private var inspectedApp: PreloadAppDescriptor? {
        guard let inspectedBundleID else { return nil }
        return store.preloadManager.descriptor(for: inspectedBundleID)
    }

    private var installedSidebarBadgeCount: Int {
        let updates = store.preloadManager.updateAvailableCount
        if updates > 0 {
            return updates
        }
        return store.preloadManager.queuedBundles.count + store.preloadManager.failedBundles.count
    }

    private var shouldShowFloatingQueueBar: Bool {
        store.hasActiveOrWaitingPreloadItems || !store.preloadManager.failedBundles.isEmpty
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
                locale: AppCenterCatalogCuration.activeDisplayLocale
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
            detailContent
                .scrollEdgeEffectStyle(.soft, for: .top)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if shouldShowFloatingQueueBar {
                        GlassEffectContainer {
                            AppCenterFloatingQueueBar(
                                store: store,
                                showingPopover: $showingQueuePopover
                            )
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 14)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: shouldShowFloatingQueueBar)
                .inspector(isPresented: $showingInspector) {
                    if let app = inspectedApp {
                        AppDetailInspectorView(
                            app: app,
                            store: store,
                            onClose: { showingInspector = false },
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )
                        .inspectorColumnWidth(min: 260, ideal: 300, max: 330)
                    }
                }
        }
        .navigationTitle(detailNavigationTitle)
        .searchable(
            text: $searchQuery,
            placement: .toolbar,
            prompt: L10n.tr("appCenter.search.prompt")
        )
        .toolbar {
            appCenterToolbar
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
        .onChange(of: selectedSection) { _, newSection in
            batchSelectedBundles.removeAll()
            if newSection == .featured || newSection == .installed {
                isBatchSelecting = false
            }
        }
        .onChange(of: showingInspector) { _, isShown in
            if !isShown {
                inspectedBundleID = nil
            }
        }
        .onChange(of: store.preloadManager.isWorking) { _, _ in
            store.refreshCachedPreloadBytes()
        }
        .onChange(of: store.preloadManager.queuedBundles.count) { _, _ in
            store.refreshCachedPreloadBytes()
        }
        .confirmationDialog(
            pendingUninstallApp.map {
                L10n.fmt("appCenter.inspector.uninstallDialog.title", AppCenterCatalogCuration.displayName(for: $0))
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
                        AppCenterCatalogCuration.displayName(for: app)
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
                        title: L10n.fmt("appCenter.search.resultsTitle", searchResultApps.count),
                        subtitle: nil,
                        apps: searchResultApps,
                        isSearchResults: true,
                        store: store,
                        sortOrder: $sortOrder,
                        isBatchSelecting: $isBatchSelecting,
                        batchSelectedBundles: $batchSelectedBundles,
                        inspectedBundleID: inspectedBundleID,
                        onInspect: inspectApp,
                        onRequestUninstall: { pendingUninstallApp = $0 }
                    )
                } else {
                    switch selectedSection {
                    case .featured:
                        AppCenterFeaturedView(
                            store: store,
                            inspectedBundleID: inspectedBundleID,
                            onInspect: inspectApp,
                            onSelectSection: { selectedSection = $0 },
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )

                    case .pcNative:
                        AppCenterCatalogGridView(
                            title: AppCenterSection.pcNative.title,
                            subtitle: L10n.tr("appCenter.section.pcNative.subtitle"),
                            apps: pcNativeApps,
                            isSearchResults: false,
                            store: store,
                            sortOrder: $sortOrder,
                            isBatchSelecting: $isBatchSelecting,
                            batchSelectedBundles: $batchSelectedBundles,
                            inspectedBundleID: inspectedBundleID,
                            onInspect: inspectApp,
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )

                    case .universal:
                        AppCenterCatalogGridView(
                            title: AppCenterSection.universal.title,
                            subtitle: L10n.tr("appCenter.section.universal.subtitle"),
                            apps: universalApps,
                            isSearchResults: false,
                            store: store,
                            sortOrder: $sortOrder,
                            isBatchSelecting: $isBatchSelecting,
                            batchSelectedBundles: $batchSelectedBundles,
                            inspectedBundleID: inspectedBundleID,
                            onInspect: inspectApp,
                            onRequestUninstall: { pendingUninstallApp = $0 }
                        )

                    case .installed:
                        AppCenterInstalledView(
                            store: store,
                            inspectedBundleID: inspectedBundleID,
                            onInspect: inspectApp,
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

    // MARK: - Unified macOS 27 Toolbar

    @ToolbarContentBuilder
    private var appCenterToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            AppCenterQueueToolbarButton(
                store: store,
                isPresented: $showingQueuePopover,
                onInspect: inspectApp
            )

            Button {
                Task { await store.refreshAppCenter() }
            } label: {
                Label(L10n.tr("appCenter.toolbar.refresh"), systemImage: "arrow.clockwise")
            }
            .help(L10n.tr("appCenter.toolbar.refresh.help"))
            .disabled(store.isRefreshingAppCenter)
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                store.chooseHAPPackageToSideload()
            } label: {
                Label(L10n.tr("appCenter.toolbar.installLocal"), systemImage: "shippingbox")
            }
            .help(L10n.tr("appCenter.toolbar.installLocal.help"))
            .disabled(!store.canInstallLocalPackagesNow)

            Menu {
                Button {
                    store.chooseLocalPreloadArchive()
                } label: {
                    Label(L10n.tr("appCenter.menu.importPreloadZip"), systemImage: "doc.zipper")
                }

                Toggle(isOn: batchSelectionMenuBinding) {
                    Label(L10n.tr("appCenter.menu.selectMultiple"), systemImage: "checklist")
                }

                if store.cachedPreloadBytes > 0 {
                    Divider()
                    Button(role: .destructive) {
                        store.clearCachedPreloadDownloads()
                    } label: {
                        Label(
                            L10n.fmt(
                                "appCenter.menu.clearCacheWithSize",
                                OOBEFormatters.byteCount(store.cachedPreloadBytes)
                            ),
                            systemImage: "trash"
                        )
                    }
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

    private var batchSelectionMenuBinding: Binding<Bool> {
        Binding(
            get: { isBatchSelecting },
            set: { enabled in
                isBatchSelecting = enabled
                if enabled {
                    if !isSearching && (selectedSection == .featured || selectedSection == .installed) {
                        selectedSection = .pcNative
                    }
                } else {
                    batchSelectedBundles.removeAll()
                }
            }
        )
    }

    private func inspectApp(_ app: PreloadAppDescriptor) {
        inspectedBundleID = app.bundle
        showingInspector = true
    }
}
