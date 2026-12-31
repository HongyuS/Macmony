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

/// Curated editorial ordering and locale-consistent presentation helpers for App Center.
enum AppCenterCatalogCuration {
    /// Top 6 PC Native apps highlighted on the Featured landing page.
    static let pcSpotlightBundles: [String] = [
        "cn.wps.office.hap",
        "com.dingtalk.hmos.pc",
        "com.foxit.foxitpdfeditor",
        "com.lemon.lvpro",
        "com.ss.ohpc.ugc.aweme",
        "com.edrawsoft.mindmaster.pc",
    ]

    /// Top 6 Universal apps highlighted on the Featured landing page.
    static let universalSpotlightBundles: [String] = [
        "yylx.danmaku.bili",
        "com.xingin.xhs_hos",
        "com.amap.hmapp",
        "com.jd.hm.mall",
        "com.sankuai.hmeituan",
        "com.quark.ohosbrowser",
    ]

    private static let recommendedOrder: [String: Int] = {
        let ordered: [String] = [
            // PC Native recommended order
            "cn.wps.office.hap",
            "com.dingtalk.hmos.pc",
            "com.foxit.foxitpdfeditor",
            "com.lemon.lvpro",
            "com.ss.ohpc.ugc.aweme",
            "com.edrawsoft.mindmaster.pc",
            "com.edrawsoft.edrawmax.pc",
            "cn.wondershare.filmora.2in1",
            "com.zwsoft.zwcad.PE",
            "com.photosir.himirage",
            "com.meitu.mtxxpro",
            "com.haitai.htbrowser",
            "com.xunlei.xmp",
            "com.haozip2345.app",
            "com.strato.webprinter",
            // Universal recommended order
            "yylx.danmaku.bili",
            "com.xingin.xhs_hos",
            "com.amap.hmapp",
            "com.jd.hm.mall",
            "com.sankuai.hmeituan",
            "com.quark.ohosbrowser",
            "com.ss.hm.ugc.aweme",
            "com.kuaishou.hmapp",
            "cn.wps.mobileoffice.hap",
            "com.qiyi.video.hmy",
            "com.youku.next",
            "com.xunlei.thunder",
            "com.ximalaya.ting.xmharmony",
            "com.dragon.read.next",
            "com.phoenix.read.next",
            "com.baidu.baiduapp",
            "com.ss.hm.article.news",
            "com.xunmeng.pinduoduo.hos",
            "com.vip.hosapp",
            "com.wuba.life",
            "com.kanyun.hos.leo",
            "com.zuoyebang.homework",
        ]
        var dict: [String: Int] = [:]
        dict.reserveCapacity(ordered.count)
        for (idx, bundle) in ordered.enumerated() {
            dict[bundle] = idx
        }
        return dict
    }()

    static func recommendedRank(for bundle: String) -> Int {
        recommendedOrder[bundle] ?? Int.max
    }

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

    /// Returns the complementary alternate name (e.g., Chinese original when viewing in English,
    /// or English alias when viewing in Chinese) if distinct from the primary display name.
    static func secondaryDisplayName(for app: PreloadAppDescriptor) -> String? {
        let primary = displayName(for: app)
        if primary != app.name {
            return app.name
        }
        if let alias = app.englishAlias, !alias.isEmpty, alias != primary {
            return alias
        }
        return nil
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
}
