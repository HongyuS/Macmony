import MacmonyVMM
import SwiftUI

/// Contextual top status banner explaining HarmonyOS guest readiness (Pre-OOBE, Stopped,
/// Booting, or Sideload Disabled). Renders nothing when MateBook Pro is running and desktop-ready.
struct AppCenterStatusBanner: View {
    let store: MacmonyAppStore

    private enum BannerKind: Equatable {
        case sideloadDisabled
        case inOOBE
        case booting
        case stopped
        case hidden
    }

    private var kind: BannerKind {
        Self.bannerKind(for: store)
    }

    static func hasBanner(for store: MacmonyAppStore) -> Bool {
        bannerKind(for: store) != .hidden
    }

    private static func bannerKind(for store: MacmonyAppStore) -> BannerKind {
        if !store.profile.enableSideload {
            return .sideloadDisabled
        }
        if store.isGuestDesktopReady {
            return .hidden
        }
        if store.isGuestInOOBE {
            return .inOOBE
        }
        if store.runState == .starting
            || store.isUpgradingRuntime
            || (store.runState == .running && !store.guestBootCompleted)
        {
            return .booting
        }
        if store.runState == .paused {
            return .hidden
        }
        return .stopped
    }

    var body: some View {
        Group {
            switch kind {
            case .sideloadDisabled:
                bannerContainer(
                    fill: Color.red.opacity(0.08),
                    stroke: Color.red.opacity(0.24)
                ) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                        .frame(width: 22)
                } content: {
                    bannerCopy(
                        title: L10n.tr("appCenter.banner.sideloadDisabled.title"),
                        message: L10n.tr("appCenter.banner.sideloadDisabled.body")
                    )
                } action: {
                    SettingsLink {
                        Text(L10n.tr("appCenter.banner.sideloadDisabled.action"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

            case .inOOBE:
                bannerContainer(
                    fill: Color.orange.opacity(0.10),
                    stroke: Color.orange.opacity(0.28)
                ) {
                    Image(systemName: "wand.and.stars")
                        .font(.title3)
                        .foregroundStyle(.orange)
                        .frame(width: 22)
                } content: {
                    bannerCopy(
                        title: L10n.tr("appCenter.banner.oobe.title"),
                        message: L10n.tr("appCenter.banner.oobe.body")
                    )
                } action: {
                    Button(L10n.tr("appCenter.banner.oobe.action")) {
                        store.focusDisplayWindow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

            case .booting:
                bannerContainer(
                    material: true,
                    stroke: Color.primary.opacity(0.09)
                ) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 22)
                } content: {
                    bannerCopy(
                        title: L10n.tr("appCenter.banner.booting.title"),
                        message: L10n.tr("appCenter.banner.booting.body")
                    )
                } action: {
                    EmptyView()
                }

            case .stopped:
                bannerContainer(
                    material: true,
                    stroke: Color.primary.opacity(0.09)
                ) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 22)
                } content: {
                    bannerCopy(
                        title: L10n.tr("appCenter.banner.stopped.title"),
                        message: L10n.tr("appCenter.banner.stopped.body")
                    )
                } action: {
                    Button(L10n.tr("appCenter.banner.stopped.action")) {
                        store.startVMAndShowDisplay()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!store.profile.isReadyToBoot || store.isAnyMaintenanceBusy)
                }

            case .hidden:
                EmptyView()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: kind)
    }

    private func bannerCopy(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.callout.weight(.semibold))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
    }

    private func bannerContainer<Icon: View, Content: View, Action: View>(
        fill: Color? = nil,
        material: Bool = false,
        stroke: Color,
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder content: () -> Content,
        @ViewBuilder action: () -> Action
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(alignment: .center, spacing: 12) {
            icon()
            content()
            Spacer(minLength: 10)
            action()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background {
            if material {
                shape.fill(.regularMaterial)
            } else if let fill {
                shape.fill(fill)
            }
        }
        .overlay {
            shape.strokeBorder(stroke, lineWidth: 1)
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Dismissible transient notice or error banner for local archive drops, cache clears, and app actions.
struct AppCenterFeedbackBanner: View {
    let store: MacmonyAppStore

    var body: some View {
        if let errorText = store.appCenterError {
            feedbackRow(
                text: errorText,
                symbolName: "exclamationmark.triangle.fill",
                tint: .red,
                onDismiss: { store.appCenterError = nil }
            )
        } else if let noticeText = store.appCenterNotice {
            feedbackRow(
                text: noticeText,
                symbolName: "checkmark.circle.fill",
                tint: .green,
                onDismiss: { store.appCenterNotice = nil }
            )
        }
    }

    private func feedbackRow(
        text: String,
        symbolName: String,
        tint: Color,
        onDismiss: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 9) {
            Image(systemName: symbolName)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(L10n.tr("common.dismiss"), systemImage: "xmark", action: onDismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L10n.tr("common.dismiss"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.10), in: shape)
        .overlay {
            shape.strokeBorder(tint.opacity(0.24), lineWidth: 1)
        }
    }
}
