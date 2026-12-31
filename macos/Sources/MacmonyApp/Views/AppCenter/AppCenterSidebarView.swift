import SwiftUI

/// Primary sidebar destinations for the standalone App Center window.
enum AppCenterSection: String, CaseIterable, Identifiable, Hashable {
    case featured
    case pcNative
    case universal
    case installed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .featured:
            return L10n.tr("appCenter.section.featured")
        case .pcNative:
            return L10n.tr("appCenter.section.pcNative")
        case .universal:
            return L10n.tr("appCenter.section.universal")
        case .installed:
            return L10n.tr("appCenter.section.installed")
        }
    }

    var symbolName: String {
        switch self {
        case .featured:
            return "sparkles"
        case .pcNative:
            return "desktopcomputer"
        case .universal:
            return "square.grid.2x2"
        case .installed:
            return "arrow.down.circle"
        }
    }
}

/// Native macOS 27 floating Liquid Glass source-list sidebar with live guest readiness footer
/// and attached local preload archive chips.
struct AppCenterSidebarView: View {
    @Binding var selection: AppCenterSection
    let store: MacmonyAppStore
    let pcNativeCount: Int
    let universalCount: Int
    let installedBadgeCount: Int

    var body: some View {
        List(selection: $selection) {
            Section(L10n.tr("appCenter.sidebar.explore")) {
                Label(AppCenterSection.featured.title, systemImage: AppCenterSection.featured.symbolName)
                    .tag(AppCenterSection.featured)

                Label(AppCenterSection.pcNative.title, systemImage: AppCenterSection.pcNative.symbolName)
                    .badge(pcNativeCount)
                    .tag(AppCenterSection.pcNative)

                Label(AppCenterSection.universal.title, systemImage: AppCenterSection.universal.symbolName)
                    .badge(universalCount)
                    .tag(AppCenterSection.universal)
            }

            Section(L10n.tr("appCenter.sidebar.library")) {
                if installedBadgeCount > 0 {
                    Label(AppCenterSection.installed.title, systemImage: AppCenterSection.installed.symbolName)
                        .badge(installedBadgeCount)
                        .tag(AppCenterSection.installed)
                } else {
                    Label(AppCenterSection.installed.title, systemImage: AppCenterSection.installed.symbolName)
                        .tag(AppCenterSection.installed)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 200, ideal: 215, max: 240)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarStatusFooter
        }
    }

    // MARK: - Guest Readiness Footer & Local Archive Chips

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()

            HStack(spacing: 7) {
                guestStatusIndicator
                Text(guestStatusLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            if !store.attachedLocalPreloadArchives.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(store.attachedLocalPreloadArchives) { archive in
                        localArchiveChip(archive)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .padding(.top, 2)
    }

    @ViewBuilder
    private var guestStatusIndicator: some View {
        if store.isGuestDesktopReady {
            Circle()
                .fill(.green)
                .frame(width: 7, height: 7)
        } else if store.isGuestInOOBE || store.runState == .paused {
            Circle()
                .fill(.orange)
                .frame(width: 7, height: 7)
        } else if store.runState == .starting
            || store.isUpgradingRuntime
            || (store.runState == .running && !store.guestBootCompleted)
        {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 10, height: 10)
        } else {
            Circle()
                .fill(.secondary.opacity(0.55))
                .frame(width: 7, height: 7)
        }
    }

    private var guestStatusLabel: String {
        if store.isGuestDesktopReady {
            return L10n.tr("appCenter.status.desktopReady")
        }
        if store.isGuestInOOBE {
            return L10n.tr("appCenter.status.inOOBE")
        }
        if store.runState == .paused {
            return L10n.tr("appCenter.status.paused")
        }
        if store.runState == .starting
            || store.isUpgradingRuntime
            || (store.runState == .running && !store.guestBootCompleted)
        {
            return L10n.tr("appCenter.status.starting")
        }
        return L10n.tr("appCenter.status.stopped")
    }

    private func localArchiveChip(_ archive: PreloadLocalArchiveMatch) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.zipper")
                .font(.caption2)
                .foregroundStyle(.teal)

            Text(
                L10n.fmt(
                    "appCenter.sidebar.localArchiveChip",
                    compactArchiveName(archive.archiveFilename),
                    archive.matchedAppCount
                )
            )
            .font(.caption2.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(archive.archiveFilename)

            Spacer(minLength: 2)

            Button(
                L10n.tr("appCenter.sidebar.detachLocalArchive.help"),
                systemImage: "xmark.circle.fill"
            ) {
                store.detachLocalPreloadArchive(url: archive.url)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help(L10n.tr("appCenter.sidebar.detachLocalArchive.help"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.teal.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.teal.opacity(0.24), lineWidth: 0.75)
        }
    }

    private func compactArchiveName(_ filename: String) -> String {
        var name = filename
        if name.hasPrefix("update_full_preload_") {
            name.removeFirst("update_full_preload_".count)
        }
        if name.hasSuffix(".zip") {
            name.removeLast(".zip".count)
        }
        name = name.replacingOccurrences(of: "_all_cn_", with: " ")
        name = name.replacingOccurrences(of: "_", with: " ")
        return name.isEmpty ? filename : name
    }
}
