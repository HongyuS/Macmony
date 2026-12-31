import AppKit
import MacmonyVMM
import SwiftUI

/// Unified neutral empty/placeholder app icon rendered while online icons load or when offline.
struct AppCenterPlaceholderIconView: View {
    static let symbolName = "app.dashed"

    let size: CGFloat

    private var cornerRadius: CGFloat {
        (size * 0.225).rounded()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape
                .fill(Color.primary.opacity(0.06))
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                }

            Image(systemName: Self.symbolName)
                .font(.system(size: (size * 0.48).rounded(), weight: .regular))
                .foregroundStyle(.secondary)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Asynchronous AppGallery icon view backed by off-main-thread fetching and ImageIO decoding,
/// falling back cleanly to `AppCenterPlaceholderIconView` with zero per-app SF Symbol mappings.
struct AppCenterAppIconView: View {
    private struct IconLoadKey: Equatable, Sendable {
        let bundleName: String
        let refreshID: Int
    }

    let bundleName: String
    let size: CGFloat
    let store: MacmonyAppStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var loadedBundleName: String

    init(bundleName: String, size: CGFloat, store: MacmonyAppStore) {
        self.bundleName = bundleName
        self.size = size
        self.store = store
        self._loadedImage = State(initialValue: store.cachedAppCenterIcon(for: bundleName))
        self._loadedBundleName = State(initialValue: bundleName)
    }

    init(app: PreloadAppDescriptor, size: CGFloat, store: MacmonyAppStore) {
        self.init(bundleName: app.bundle, size: size, store: store)
    }

    private var cornerRadius: CGFloat {
        (size * 0.225).rounded()
    }

    private var displayedImage: NSImage? {
        if loadedBundleName == bundleName, let loadedImage {
            return loadedImage
        }
        return store.cachedAppCenterIcon(for: bundleName)
    }

    var body: some View {
        let clipShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        ZStack {
            if let image = displayedImage {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(clipShape)
                    .shadow(
                        color: Color.black.opacity(0.10),
                        radius: size >= 56 ? 3 : 1.5,
                        y: 1
                    )
                    .transition(.opacity)
            } else {
                AppCenterPlaceholderIconView(size: size)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: IconLoadKey(bundleName: bundleName, refreshID: store.appCenterIconRefreshID)) {
            if let cached = store.cachedAppCenterIcon(for: bundleName) {
                loadedBundleName = bundleName
                loadedImage = cached
                return
            }
            if loadedBundleName != bundleName {
                loadedBundleName = bundleName
                loadedImage = nil
            }
            let image = await store.loadAppCenterIcon(for: bundleName)
            guard !Task.isCancelled else { return }
            loadedBundleName = bundleName
            if reduceMotion {
                loadedImage = image
            } else {
                withAnimation(.easeOut(duration: 0.18)) {
                    loadedImage = image
                }
            }
        }
    }
}

/// Locale-consistent presentation and dynamic metadata formatting helpers for App Center.
enum AppCenterPresentation {
    /// Resolves the active app display locale matching `L10n.activeBundle` (`-AppleLanguages` safe).
    static var activeDisplayLocale: Locale {
        let preferred = Bundle.preferredLocalizations(
            from: ["en", "zh-Hans"],
            forPreferences: Locale.preferredLanguages
        ).first ?? "en"
        return Locale(identifier: preferred)
    }

    static func displayName(for app: PreloadAppDescriptor) -> String {
        app.displayName(for: activeDisplayLocale)
    }

    /// Returns display names shared by two or more distinct bundle IDs in `apps`
    /// so homogeneous grids can dynamically reveal platform badges when needed.
    static func duplicateDisplayNames(in apps: [PreloadAppDescriptor]) -> Set<String> {
        var bundlesByName: [String: Set<String>] = [:]
        bundlesByName.reserveCapacity(apps.count)
        for app in apps {
            bundlesByName[displayName(for: app), default: []].insert(app.bundle)
        }
        return Set(bundlesByName.compactMap { name, bundles in
            bundles.count > 1 ? name : nil
        })
    }

    /// Formats manifest `types` dynamically (e.g. `["2in1", "tablet", "phone"]`)
    /// in canonical desktop-first order without hardcoding device assumptions.
    static func formattedDeviceTypes(_ types: [String]) -> String {
        let priority: [String: Int] = [
            "2in1": 0,
            "tablet": 1,
            "phone": 2,
            "car": 3,
        ]
        var seen: Set<String> = []
        let normalized = types
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { lhs, rhs in
                let lKey = lhs.lowercased()
                let rKey = rhs.lowercased()
                let lRank = priority[lKey] ?? Int.max
                let rRank = priority[rKey] ?? Int.max
                if lRank != rRank {
                    return lRank < rRank
                }
                return lKey < rKey
            }

        let labels = normalized.map { token -> String in
            switch token.lowercased() {
            case "2in1":
                return L10n.tr("appCenter.deviceType.2in1")
            case "tablet":
                return L10n.tr("appCenter.deviceType.tablet")
            case "phone":
                return L10n.tr("appCenter.deviceType.phone")
            case "car":
                return L10n.tr("appCenter.deviceType.car")
            default:
                return token
            }
        }
        return labels.joined(separator: " / ")
    }

    static func moduleBreakdown(for app: PreloadAppDescriptor) -> (hapCount: Int, hspCount: Int) {
        var haps = 0
        var hsps = 0
        for filename in app.files.keys {
            if filename.hasSuffix(".hsp") {
                hsps += 1
            } else {
                haps += 1
            }
        }
        return (haps, hsps)
    }

    static func installUnavailableHelp(
        for reason: AppCenterInstallUnavailableReason?
    ) -> String? {
        guard let reason else { return nil }
        switch reason {
        case .sideloadDisabled:
            return L10n.tr("appCenter.unavailable.install.sideloadDisabled")
        case .vmStopped:
            return L10n.tr("appCenter.unavailable.install.vmStopped")
        case .vmPaused:
            return L10n.tr("appCenter.unavailable.install.vmPaused")
        case .vmStarting:
            return L10n.tr("appCenter.unavailable.vmStarting")
        case .guestInOOBE:
            return L10n.tr("appCenter.unavailable.install.guestInOOBE")
        }
    }

    static func openUnavailableHelp(
        for reason: AppCenterInstallUnavailableReason?
    ) -> String? {
        guard let reason else { return nil }
        switch reason {
        case .sideloadDisabled:
            return L10n.tr("appCenter.unavailable.open.sideloadDisabled")
        case .vmStopped:
            return L10n.tr("appCenter.unavailable.open.vmStopped")
        case .vmPaused:
            return L10n.tr("appCenter.unavailable.open.vmPaused")
        case .vmStarting:
            return L10n.tr("appCenter.unavailable.vmStarting")
        case .guestInOOBE:
            return L10n.tr("appCenter.unavailable.open.guestInOOBE")
        }
    }
}

extension View {
    @ViewBuilder
    func optionalHelp(_ text: String?) -> some View {
        if let text, !text.isEmpty {
            self.help(text)
        } else {
            self
        }
    }

    /// Renders a plain Mac App Store prominent blue capsule when enabled, and a true neutral
    /// gray disabled capsule (`.bordered`) when unavailable rather than washed-out light blue.
    @ViewBuilder
    func appCenterProminentCapsule(enabled: Bool) -> some View {
        if enabled {
            self
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
        } else {
            self
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(true)
        }
    }
}
