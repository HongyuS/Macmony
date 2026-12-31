import MacmonyVMM
import SwiftUI

/// Hard-blocking top banner rendered ONLY when App Installation (sideloading) is disabled.
/// Routine VM states (Ready / Stopped / Paused / Booting / Pre-OOBE) live exclusively in the
/// sidebar footer so VM status never appears in two places simultaneously.
struct AppCenterStatusBanner: View {
    let store: MacmonyAppStore

    static func hasBanner(for store: MacmonyAppStore) -> Bool {
        !store.profile.enableSideload
    }

    var body: some View {
        Group {
            if !store.profile.enableSideload {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.tr("appCenter.banner.sideloadDisabled.title"))
                            .font(.callout.weight(.semibold))
                        Text(L10n.tr("appCenter.banner.sideloadDisabled.body"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .lineSpacing(1.5)
                    }

                    Spacer(minLength: 10)

                    SettingsLink {
                        Text(L10n.tr("appCenter.banner.sideloadDisabled.action"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color.red.opacity(0.08), in: shape)
                .overlay {
                    shape.strokeBorder(Color.red.opacity(0.24), lineWidth: 1)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.profile.enableSideload)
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
