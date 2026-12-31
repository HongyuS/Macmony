import AppKit
import MacmonyVMM
import SwiftUI

/// Full-width Mac App Store-style detail page pushed via `NavigationStack` inside App Center.
/// Displays asynchronous AppGallery editorial details, 5-column horizontal Info Strip, large
/// Retina 16:9 screenshot gallery, collapsible About, and a 2-column authoritative HOTA
/// Package Information grid with strictly zero duplicated metadata.
struct AppCenterDetailPageView: View {
    private struct DetailLoadKey: Equatable, Sendable {
        let bundleName: String
        let refreshID: Int
    }

    private struct LightboxSelection: Identifiable {
        let id = UUID()
        let screenshots: [AppGalleryScreenshot]
        let initialIndex: Int
    }

    let app: PreloadAppDescriptor
    let store: MacmonyAppStore
    let onRequestUninstall: (PreloadAppDescriptor) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedBundleID = false
    @State private var loadedDetail: AppGalleryAppDetail?
    @State private var loadedDetailBundle: String?
    @State private var isIntroExpanded = false
    @State private var showStickyToolbarHeader = false
    @State private var lightboxSelection: LightboxSelection?

    private static let stickyHeaderScrollThreshold: CGFloat = 112

    private static let packageGridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 24, alignment: .top),
        GridItem(.flexible(), spacing: 24, alignment: .top),
    ]

    private var appState: PreloadAppState {
        store.preloadManager.state(for: app.bundle)
    }

    private var isLocalArchiveAvailable: Bool {
        store.hasLocalPreloadArchive(for: app)
    }

    private var isBusy: Bool {
        store.busyAppCenterBundles.contains(app.bundle)
    }

    private var displayName: String {
        AppCenterPresentation.displayName(for: app)
    }

    /// Always resolves details for the currently presented `app.bundle`, preventing stale
    /// previous-app metadata or screenshots from flashing when switching apps.
    private var activeDetail: AppGalleryAppDetail? {
        if loadedDetailBundle == app.bundle, let loadedDetail {
            return loadedDetail
        }
        return store.cachedAppCenterDetail(for: app.bundle)
    }

    private var isSignatureVerified: Bool {
        switch appState {
        case .installing, .installed:
            return true
        default:
            return false
        }
    }

    private var installUnavailableHelp: String? {
        AppCenterPresentation.installUnavailableHelp(for: store.appCenterInstallUnavailableReason)
    }

    private var openUnavailableHelp: String? {
        AppCenterPresentation.openUnavailableHelp(for: store.appCenterOpenUnavailableReason)
    }

    private var compatibilityText: String {
        let formattedTypes = AppCenterPresentation.formattedDeviceTypes(app.entry.types)
        if formattedTypes.isEmpty {
            return L10n.fmt("appCenter.inspector.compatibilityAPIOnly", app.minAPIVersion)
        }
        return L10n.fmt("appCenter.inspector.compatibilityValue", app.minAPIVersion, formattedTypes)
    }

    private var isActiveTransfer: Bool {
        store.preloadManager.activeBundle == app.bundle
    }

    private var canShowUninstall: Bool {
        guard store.canUninstallInstalledApps else { return false }
        switch appState {
        case .installed, .updateAvailable:
            return true
        default:
            return false
        }
    }

    var body: some View {
        let detail = activeDetail

        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if AppCenterStatusBanner.hasBanner(for: store) {
                    AppCenterStatusBanner(store: store)
                }
                if store.appCenterError != nil || store.appCenterNotice != nil {
                    AppCenterFeedbackBanner(store: store)
                }

                heroHeader(detail: detail)

                horizontalInfoStrip(detail: detail)

                if let detail, !detail.screenshots.isEmpty {
                    AppCenterScreenshotStripView(
                        screenshots: detail.screenshots,
                        store: store,
                        onSelect: { index in
                            lightboxSelection = LightboxSelection(
                                screenshots: detail.screenshots,
                                initialIndex: index
                            )
                        }
                    )
                }

                if let introduction = trimmedNonEmpty(detail?.introduction) {
                    aboutSection(introduction: introduction)
                }

                Divider()

                packageInformationSection(detail: detail)

                if let privacyURL = detail?.privacyPolicyURL {
                    Divider()
                    footerPrivacySection(privacyURL: privacyURL)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            (geometry.contentOffset.y + geometry.contentInsets.top) > Self.stickyHeaderScrollThreshold
        } action: { _, scrolledPastHero in
            if reduceMotion {
                showStickyToolbarHeader = scrolledPastHero
            } else {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showStickyToolbarHeader = scrolledPastHero
                }
            }
        }
        .navigationTitle("")
        .toolbar {
            detailPageToolbar(detail: detail)
        }
        .onChange(of: app.bundle) { _, _ in
            copiedBundleID = false
            isIntroExpanded = false
            showStickyToolbarHeader = false
            lightboxSelection = nil
        }
        .task(id: DetailLoadKey(bundleName: app.bundle, refreshID: store.appCenterIconRefreshID)) {
            if let cached = store.cachedAppCenterDetail(for: app.bundle) {
                loadedDetailBundle = app.bundle
                loadedDetail = cached
                return
            }
            if loadedDetailBundle != app.bundle {
                loadedDetailBundle = app.bundle
                loadedDetail = nil
            }
            let fetched = await store.loadAppCenterDetail(for: app.bundle)
            guard !Task.isCancelled else { return }
            loadedDetailBundle = app.bundle
            if reduceMotion {
                loadedDetail = fetched
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    loadedDetail = fetched
                }
            }
        }
        .sheet(item: $lightboxSelection) { selection in
            AppCenterScreenshotLightboxView(
                appTitle: displayName,
                screenshots: selection.screenshots,
                initialIndex: selection.initialIndex,
                store: store
            )
        }
    }

    // MARK: - Two-State Mac App Store Detail Toolbar

    @ToolbarContentBuilder
    private func detailPageToolbar(detail: AppGalleryAppDetail?) -> some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if showStickyToolbarHeader {
                HStack(spacing: 8) {
                    AppCenterAppIconView(app: app, size: 20, store: store)
                    Text(displayName)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .transition(.opacity)
            }
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .primaryAction) {
            if showStickyToolbarHeader {
                stickyToolbarActionControl
                    .transition(.opacity)
            }
        }
        .sharedBackgroundVisibility(.hidden)

        if let webURL = detail?.appGalleryWebURL {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    NSWorkspace.shared.open(webURL)
                } label: {
                    Label(
                        L10n.tr("appCenter.inspector.viewInAppGallery"),
                        systemImage: "arrow.up.right.square"
                    )
                }
                .help(L10n.tr("appCenter.inspector.viewInAppGallery"))
            }
        }
    }

    @ViewBuilder
    private var stickyToolbarActionControl: some View {
        if isBusy {
            ProgressView()
                .controlSize(.small)
                .padding(.horizontal, 6)
        } else {
            switch appState {
            case .notInstalled:
                Button {
                    store.installPreloadApp(app.bundle)
                } label: {
                    Text(L10n.tr("appCenter.action.get"))
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .disabled(!store.canInstallAppCenterApps)
                .optionalHelp(installUnavailableHelp)

            case .updateAvailable:
                Button {
                    store.installPreloadApp(app.bundle)
                } label: {
                    Text(L10n.tr("appCenter.action.update"))
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .disabled(!store.canInstallAppCenterApps)
                .optionalHelp(installUnavailableHelp)

            case .queued:
                Button(L10n.tr("appCenter.state.queued")) {
                    store.cancelPreloadApp(app.bundle)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .help(L10n.tr("appCenter.action.cancel"))

            case .downloading(let progress, _, _):
                Button {
                    store.cancelPreloadApp(app.bundle)
                } label: {
                    HStack(spacing: 6) {
                        ZStack {
                            Circle()
                                .stroke(Color.primary.opacity(0.18), lineWidth: 2)
                            Circle()
                                .trim(from: 0, to: max(0.06, min(1.0, progress)))
                                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Image(systemName: "stop.fill")
                                .font(.system(size: 6, weight: .bold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .frame(width: 16, height: 16)

                        Text("\(Int((min(1.0, max(0.0, progress)) * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                    }
                    .padding(.horizontal, 4)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .help(L10n.tr("appCenter.action.cancel"))

            case .verifying, .installing:
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 6)

            case .installed:
                Button {
                    store.openInstalledApp(app.bundle)
                } label: {
                    Text(L10n.tr("appCenter.action.open"))
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .disabled(!store.canOpenInstalledApps)
                .optionalHelp(openUnavailableHelp)

            case .failed:
                Button {
                    store.retryPreloadApp(app.bundle)
                } label: {
                    Text(L10n.tr("appCenter.action.retry"))
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .tint(.red)
                .disabled(!store.canInstallAppCenterApps)
                .optionalHelp(installUnavailableHelp)
            }
        }
    }

    // MARK: - Hero Header

    private func heroHeader(detail: AppGalleryAppDetail?) -> some View {
        HStack(alignment: .top, spacing: 20) {
            AppCenterAppIconView(app: app, size: 88, store: store)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(displayName)
                        .font(.title.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    AppCenterPlatformBadge(isPCNative: app.isPCNative)
                        .fixedSize()

                    if isLocalArchiveAvailable {
                        AppCenterLocalArchiveBadge()
                            .fixedSize()
                    }
                }

                if let tagline = trimmedNonEmpty(detail?.tagline) {
                    Text(tagline)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                primaryActionRow
                    .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Compact Plain Capsule Action Row

    @ViewBuilder
    private var primaryActionRow: some View {
        if isBusy {
            ProgressView()
                .controlSize(.small)
                .padding(.vertical, 4)
        } else {
            switch appState {
            case .notInstalled:
                Button {
                    store.installPreloadApp(app.bundle)
                } label: {
                    Text(L10n.tr("appCenter.action.get"))
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 12)
                }
                .appCenterProminentCapsule(enabled: store.canInstallAppCenterApps)
                .controlSize(.large)
                .optionalHelp(installUnavailableHelp)

            case .updateAvailable:
                HStack(spacing: 10) {
                    Button {
                        store.installPreloadApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.update"))
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                    }
                    .appCenterProminentCapsule(enabled: store.canInstallAppCenterApps)
                    .controlSize(.large)
                    .optionalHelp(installUnavailableHelp)

                    Button(L10n.tr("appCenter.action.open")) {
                        store.openInstalledApp(app.bundle)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                    .disabled(!store.canOpenInstalledApps)
                    .optionalHelp(openUnavailableHelp)

                    if canShowUninstall {
                        uninstallButton
                    }
                }

            case .queued:
                HStack(spacing: 10) {
                    Label(L10n.tr("appCenter.state.queued"), systemImage: "clock")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)

                    Button(L10n.tr("appCenter.action.cancel")) {
                        store.cancelPreloadApp(app.bundle)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                }

            case .downloading(let progress, let bytesReceived, let totalBytes):
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: min(1.0, max(0.0, progress)), total: 1.0)
                            .progressViewStyle(.linear)
                            .frame(width: 180)

                        if isActiveTransfer, let transfer = store.preloadManager.activeTransferProgress {
                            let bytes = "\(OOBEFormatters.byteCount(transfer.bytesCompleted)) / \(OOBEFormatters.byteCount(transfer.totalBytes))"
                            let speed = transfer.bytesPerSecond > 0 ? " · \(OOBEFormatters.speed(transfer.bytesPerSecond))" : ""
                            Text("\(bytes)\(speed)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if totalBytes > 0 {
                            Text("\(OOBEFormatters.byteCount(bytesReceived)) / \(OOBEFormatters.byteCount(totalBytes))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button(L10n.tr("appCenter.action.cancel")) {
                        store.cancelPreloadApp(app.bundle)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                }

            case .verifying:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("appCenter.state.verifying"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }

            case .installing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("appCenter.state.installing"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }

            case .installed:
                HStack(spacing: 10) {
                    Button {
                        store.openInstalledApp(app.bundle)
                    } label: {
                        Text(L10n.tr("appCenter.action.open"))
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                    }
                    .appCenterProminentCapsule(enabled: store.canOpenInstalledApps)
                    .controlSize(.large)
                    .optionalHelp(openUnavailableHelp)

                    if canShowUninstall {
                        uninstallButton
                    }
                }

            case .failed(let reason):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            store.retryPreloadApp(app.bundle)
                        } label: {
                            Text(L10n.tr("appCenter.action.retry"))
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 12)
                        }
                        .appCenterProminentCapsule(enabled: store.canInstallAppCenterApps)
                        .controlSize(.large)
                        .optionalHelp(installUnavailableHelp)

                        Button(L10n.tr("appCenter.action.remove")) {
                            store.cancelPreloadApp(app.bundle)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.regular)
                    }

                    noteBox(
                        text: reason,
                        symbolName: "exclamationmark.triangle.fill",
                        tint: .red
                    )
                }
            }
        }
    }

    private var uninstallButton: some View {
        Button(role: .destructive) {
            onRequestUninstall(app)
        } label: {
            Label(L10n.tr("appCenter.action.uninstall"), systemImage: "trash")
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .disabled(isBusy)
    }

    // MARK: - Mac App Store Horizontal Info Strip

    private struct InfoStripColumn: Identifiable {
        let id: String
        let title: String
        let value: String
        let showsStar: Bool
        let sublabel: String?
        let sublabelTint: Color?
    }

    private func infoStripColumns(detail: AppGalleryAppDetail?) -> [InfoStripColumn] {
        var columns: [InfoStripColumn] = []

        if let score = detail?.ratingScore {
            let countSublabel: String? = {
                guard let count = detail?.ratingCount, count > 0 else { return nil }
                let formatted = count.formatted(
                    .number.locale(AppCenterPresentation.activeDisplayLocale)
                )
                return L10n.fmt("appCenter.inspector.ratingCount.help", formatted)
            }()
            columns.append(
                InfoStripColumn(
                    id: "ratings",
                    title: L10n.tr("appCenter.detail.info.ratings"),
                    value: String(format: "%.1f", score),
                    showsStar: true,
                    sublabel: countSublabel,
                    sublabelTint: nil
                )
            )
        }

        if let installs = trimmedNonEmpty(detail?.installCountText) {
            columns.append(
                InfoStripColumn(
                    id: "installs",
                    title: L10n.tr("appCenter.detail.info.installs"),
                    value: installs,
                    showsStar: false,
                    sublabel: nil,
                    sublabelTint: nil
                )
            )
        }

        if let category = trimmedNonEmpty(detail?.categoryName) {
            columns.append(
                InfoStripColumn(
                    id: "category",
                    title: L10n.tr("appCenter.detail.info.category"),
                    value: category,
                    showsStar: false,
                    sublabel: nil,
                    sublabelTint: nil
                )
            )
        }

        if let minAge = detail?.minAge, minAge > 0 {
            columns.append(
                InfoStripColumn(
                    id: "age",
                    title: L10n.tr("appCenter.detail.info.age"),
                    value: L10n.fmt("appCenter.inspector.ageRating", minAge),
                    showsStar: false,
                    sublabel: nil,
                    sublabelTint: nil
                )
            )
        }

        columns.append(
            InfoStripColumn(
                id: "size",
                title: L10n.tr("appCenter.detail.info.size"),
                value: OOBEFormatters.byteCount(app.loadBytes),
                showsStar: false,
                sublabel: isLocalArchiveAvailable ? L10n.tr("appCenter.pill.localArchive") : nil,
                sublabelTint: isLocalArchiveAvailable ? .teal : nil
            )
        )

        return columns
    }

    private func horizontalInfoStrip(detail: AppGalleryAppDetail?) -> some View {
        let columns = infoStripColumns(detail: detail)

        return VStack(spacing: 0) {
            Divider()

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 0) {
                    ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
                        if index > 0 {
                            Divider()
                                .frame(height: 34)
                        }
                        Spacer(minLength: 8)
                        infoStripCell(column)
                        Spacer(minLength: 8)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .center, spacing: 0) {
                        ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
                            if index > 0 {
                                Divider()
                                    .frame(height: 34)
                            }
                            infoStripCell(column)
                                .padding(.horizontal, 16)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .padding(.vertical, 12)

            Divider()
        }
    }

    private func infoStripCell(_ column: InfoStripColumn) -> some View {
        VStack(spacing: 3) {
            Text(column.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .lineLimit(1)

            HStack(spacing: 4) {
                Text(column.value)
                    .font(.headline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if column.showsStar {
                    Image(systemName: "star.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                }
            }

            if let sublabel = column.sublabel {
                Text(sublabel)
                    .font(.caption2)
                    .foregroundStyle(column.sublabelTint ?? .secondary)
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Description (About)

    private func aboutSection(introduction: String) -> some View {
        let canToggle = shouldOfferIntroToggle(for: introduction)

        return VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("appCenter.inspector.about"))
                .font(.title3.weight(.semibold))

            Text(introduction)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineSpacing(3.5)
                .lineLimit(isIntroExpanded ? nil : 5)
                .fixedSize(horizontal: false, vertical: true)

            if canToggle {
                Button(
                    isIntroExpanded
                        ? L10n.tr("appCenter.inspector.showLess")
                        : L10n.tr("appCenter.inspector.showMore")
                ) {
                    if reduceMotion {
                        isIntroExpanded.toggle()
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isIntroExpanded.toggle()
                        }
                    }
                }
                .buttonStyle(.link)
                .font(.callout.weight(.medium))
            }
        }
    }

    private func shouldOfferIntroToggle(for text: String) -> Bool {
        let paragraphs = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var estimatedLines = 0
        for paragraph in paragraphs {
            if paragraph.isEmpty {
                estimatedLines += 1
                continue
            }
            var weightedUnits = 0
            for scalar in paragraph.unicodeScalars {
                weightedUnits += scalar.isASCII ? 1 : 2
            }
            estimatedLines += max(1, (weightedUnits + 95) / 96)
            if estimatedLines > 5 {
                return true
            }
        }
        return false
    }

    // MARK: - 2-Column Authoritative HOTA Package Information

    private func packageInformationSection(detail: AppGalleryAppDetail?) -> some View {
        let breakdown = AppCenterPresentation.moduleBreakdown(for: app)
        let moduleText = breakdown.hspCount > 0
            ? L10n.fmt("appCenter.inspector.modulesSummary", app.fileCount, breakdown.hapCount, breakdown.hspCount)
            : L10n.fmt("appCenter.inspector.modulesHapOnly", breakdown.hapCount)

        return VStack(alignment: .leading, spacing: 14) {
            Text(L10n.tr("appCenter.inspector.packageInfo"))
                .font(.title3.weight(.semibold))

            LazyVGrid(columns: Self.packageGridColumns, alignment: .leading, spacing: 18) {
                if let developer = trimmedNonEmpty(detail?.developer) {
                    packageInfoCell(
                        label: L10n.tr("appCenter.detail.developer"),
                        value: developer
                    )
                }

                packageInfoCell(
                    label: L10n.tr("appCenter.inspector.version"),
                    value: versionMetadataText
                )

                packageInfoCell(
                    label: L10n.tr("appCenter.inspector.installedFootprint"),
                    value: OOBEFormatters.byteCount(app.size)
                )

                packageInfoCell(
                    label: L10n.tr("appCenter.inspector.modules"),
                    value: moduleText
                )

                packageInfoCell(
                    label: L10n.tr("appCenter.inspector.compatibility"),
                    value: compatibilityText
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("appCenter.inspector.signature"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if isSignatureVerified {
                        Label(L10n.tr("appCenter.inspector.signatureVerified"), systemImage: "checkmark.seal.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label(L10n.tr("appCenter.inspector.signaturePending"), systemImage: "checkmark.shield")
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(L10n.tr("appCenter.inspector.bundleID"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            copyBundleID()
                        } label: {
                            Label(
                                copiedBundleID
                                    ? L10n.tr("appCenter.action.copied")
                                    : L10n.tr("appCenter.action.copyBundleID"),
                                systemImage: copiedBundleID ? "checkmark" : "doc.on.doc"
                            )
                            .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                    }

                    Text(app.bundle)
                        .font(.callout.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("appCenter.inspector.sourceArchive"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(app.package.archiveFilename)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let icp = trimmedNonEmpty(detail?.icpFilingNumber) {
                    packageInfoCell(
                        label: L10n.tr("appCenter.inspector.icpFiling"),
                        value: icp,
                        selectable: true
                    )
                }
            }
        }
    }

    private func packageInfoCell(
        label: String,
        value: String,
        selectable: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            if selectable {
                Text(value)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(value)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Footer Legal Link

    private func footerPrivacySection(privacyURL: URL) -> some View {
        HStack(spacing: 12) {
            Link(destination: privacyURL) {
                Label(L10n.tr("appCenter.inspector.privacyPolicy"), systemImage: "hand.raised")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
    }

    // MARK: - Helpers

    private func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private var versionMetadataText: String {
        switch appState {
        case .updateAvailable(let installed, _, let latest, _):
            return L10n.fmt("appCenter.installed.versionTransition", installed, latest)
        case .installed(let installed, _):
            return installed
        default:
            return app.version
        }
    }

    private func noteBox(text: String, symbolName: String, tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbolName)
                .font(.callout)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: 520, alignment: .leading)
        .background(tint.opacity(0.10), in: shape)
        .overlay {
            shape.strokeBorder(tint.opacity(0.24), lineWidth: 1)
        }
    }

    private func copyBundleID() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(app.bundle, forType: .string)
        copiedBundleID = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await MainActor.run {
                copiedBundleID = false
            }
        }
    }
}
