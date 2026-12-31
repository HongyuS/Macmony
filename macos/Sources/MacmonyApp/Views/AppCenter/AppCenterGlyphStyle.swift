import MacmonyVMM
import SwiftUI

/// Clean-room SF Symbol and two-stop vertical gradient definition for a catalog app icon tile.
struct AppCenterGlyphStyle: Equatable, Sendable {
    let symbolName: String
    let topColor: Color
    let bottomColor: Color

    var gradient: LinearGradient {
        LinearGradient(
            colors: [topColor, bottomColor],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func style(for app: PreloadAppDescriptor) -> AppCenterGlyphStyle {
        if let mapped = stylesByBundle[app.bundle] {
            return mapped
        }
        return fallbackStyle(for: app)
    }

    // MARK: - Curated Mapping for All 37 Compatible Preload Apps

    private static let stylesByBundle: [String: AppCenterGlyphStyle] = [
        // PC Native (15)
        "cn.wps.office.hap": AppCenterGlyphStyle(
            symbolName: "doc.richtext.fill",
            topColor: Color(red: 0.15, green: 0.39, blue: 0.92),
            bottomColor: Color(red: 0.11, green: 0.31, blue: 0.85)
        ),
        "com.dingtalk.hmos.pc": AppCenterGlyphStyle(
            symbolName: "bubble.left.and.bubble.right.fill",
            topColor: Color(red: 0.01, green: 0.52, blue: 0.78),
            bottomColor: Color(red: 0.15, green: 0.39, blue: 0.92)
        ),
        "com.foxit.foxitpdfeditor": AppCenterGlyphStyle(
            symbolName: "doc.text.magnifyingglass",
            topColor: Color(red: 0.92, green: 0.35, blue: 0.05),
            bottomColor: Color(red: 0.76, green: 0.25, blue: 0.05)
        ),
        "com.lemon.lvpro": AppCenterGlyphStyle(
            symbolName: "scissors",
            topColor: Color(red: 0.49, green: 0.23, blue: 0.93),
            bottomColor: Color(red: 0.26, green: 0.22, blue: 0.79)
        ),
        "cn.wondershare.filmora.2in1": AppCenterGlyphStyle(
            symbolName: "film.stack.fill",
            topColor: Color(red: 0.05, green: 0.58, blue: 0.53),
            bottomColor: Color(red: 0.06, green: 0.46, blue: 0.43)
        ),
        "com.ss.ohpc.ugc.aweme": AppCenterGlyphStyle(
            symbolName: "play.tv.fill",
            topColor: Color(red: 0.88, green: 0.11, blue: 0.28),
            bottomColor: Color(red: 0.58, green: 0.20, blue: 0.92)
        ),
        "com.edrawsoft.edrawmax.pc": AppCenterGlyphStyle(
            symbolName: "rectangle.3.group.fill",
            topColor: Color(red: 0.23, green: 0.51, blue: 0.96),
            bottomColor: Color(red: 0.11, green: 0.31, blue: 0.85)
        ),
        "com.edrawsoft.mindmaster.pc": AppCenterGlyphStyle(
            symbolName: "point.3.connected.trianglepath.dotted",
            topColor: Color(red: 0.96, green: 0.62, blue: 0.04),
            bottomColor: Color(red: 0.85, green: 0.47, blue: 0.02)
        ),
        "com.zwsoft.zwcad.PE": AppCenterGlyphStyle(
            symbolName: "pencil.and.ruler.fill",
            topColor: Color(red: 0.01, green: 0.41, blue: 0.63),
            bottomColor: Color(red: 0.12, green: 0.23, blue: 0.54)
        ),
        "com.photosir.himirage": AppCenterGlyphStyle(
            symbolName: "wand.and.stars",
            topColor: Color(red: 0.58, green: 0.20, blue: 0.92),
            bottomColor: Color(red: 0.43, green: 0.16, blue: 0.85)
        ),
        "com.meitu.mtxxpro": AppCenterGlyphStyle(
            symbolName: "camera.filters",
            topColor: Color(red: 0.93, green: 0.28, blue: 0.60),
            bottomColor: Color(red: 0.86, green: 0.15, blue: 0.47)
        ),
        "com.haitai.htbrowser": AppCenterGlyphStyle(
            symbolName: "safari.fill",
            topColor: Color(red: 0.05, green: 0.58, blue: 0.53),
            bottomColor: Color(red: 0.03, green: 0.57, blue: 0.70)
        ),
        "com.xunlei.xmp": AppCenterGlyphStyle(
            symbolName: "play.rectangle.fill",
            topColor: Color(red: 0.15, green: 0.39, blue: 0.92),
            bottomColor: Color(red: 0.12, green: 0.25, blue: 0.69)
        ),
        "com.haozip2345.app": AppCenterGlyphStyle(
            symbolName: "archivebox.fill",
            topColor: Color(red: 0.31, green: 0.27, blue: 0.90),
            bottomColor: Color(red: 0.22, green: 0.19, blue: 0.64)
        ),
        "com.strato.webprinter": AppCenterGlyphStyle(
            symbolName: "printer.fill",
            topColor: Color(red: 0.28, green: 0.33, blue: 0.41),
            bottomColor: Color(red: 0.20, green: 0.25, blue: 0.33)
        ),

        // Universal Apps (22)
        "yylx.danmaku.bili": AppCenterGlyphStyle(
            symbolName: "tv.fill",
            topColor: Color(red: 0.96, green: 0.25, blue: 0.37),
            bottomColor: Color(red: 0.86, green: 0.15, blue: 0.47)
        ),
        "com.xingin.xhs_hos": AppCenterGlyphStyle(
            symbolName: "book.pages.fill",
            topColor: Color(red: 0.94, green: 0.27, blue: 0.27),
            bottomColor: Color(red: 0.86, green: 0.15, blue: 0.15)
        ),
        "com.amap.hmapp": AppCenterGlyphStyle(
            symbolName: "map.fill",
            topColor: Color(red: 0.02, green: 0.59, blue: 0.41),
            bottomColor: Color(red: 0.02, green: 0.47, blue: 0.34)
        ),
        "com.jd.hm.mall": AppCenterGlyphStyle(
            symbolName: "bag.fill",
            topColor: Color(red: 0.86, green: 0.15, blue: 0.15),
            bottomColor: Color(red: 0.73, green: 0.11, blue: 0.11)
        ),
        "com.sankuai.hmeituan": AppCenterGlyphStyle(
            symbolName: "fork.knife",
            topColor: Color(red: 0.96, green: 0.62, blue: 0.04),
            bottomColor: Color(red: 0.85, green: 0.47, blue: 0.02)
        ),
        "com.quark.ohosbrowser": AppCenterGlyphStyle(
            symbolName: "globe",
            topColor: Color(red: 0.23, green: 0.51, blue: 0.96),
            bottomColor: Color(red: 0.26, green: 0.22, blue: 0.79)
        ),
        "cn.wps.mobileoffice.hap": AppCenterGlyphStyle(
            symbolName: "doc.text.fill",
            topColor: Color(red: 0.05, green: 0.65, blue: 0.91),
            bottomColor: Color(red: 0.15, green: 0.39, blue: 0.92)
        ),
        "com.ss.hm.ugc.aweme": AppCenterGlyphStyle(
            symbolName: "music.note.tv.fill",
            topColor: Color(red: 0.66, green: 0.33, blue: 0.97),
            bottomColor: Color(red: 0.88, green: 0.11, blue: 0.28)
        ),
        "com.kuaishou.hmapp": AppCenterGlyphStyle(
            symbolName: "video.fill",
            topColor: Color(red: 0.98, green: 0.45, blue: 0.09),
            bottomColor: Color(red: 0.92, green: 0.35, blue: 0.05)
        ),
        "com.qiyi.video.hmy": AppCenterGlyphStyle(
            symbolName: "play.circle.fill",
            topColor: Color(red: 0.09, green: 0.64, blue: 0.29),
            bottomColor: Color(red: 0.08, green: 0.50, blue: 0.24)
        ),
        "com.youku.next": AppCenterGlyphStyle(
            symbolName: "film.fill",
            topColor: Color(red: 0.02, green: 0.71, blue: 0.83),
            bottomColor: Color(red: 0.15, green: 0.39, blue: 0.92)
        ),
        "com.xunlei.thunder": AppCenterGlyphStyle(
            symbolName: "bolt.fill",
            topColor: Color(red: 0.01, green: 0.52, blue: 0.78),
            bottomColor: Color(red: 0.11, green: 0.31, blue: 0.85)
        ),
        "com.ximalaya.ting.xmharmony": AppCenterGlyphStyle(
            symbolName: "headphones",
            topColor: Color(red: 0.98, green: 0.45, blue: 0.09),
            bottomColor: Color(red: 0.86, green: 0.15, blue: 0.15)
        ),
        "com.dragon.read.next": AppCenterGlyphStyle(
            symbolName: "book.fill",
            topColor: Color(red: 0.98, green: 0.45, blue: 0.09),
            bottomColor: Color(red: 0.88, green: 0.11, blue: 0.28)
        ),
        "com.phoenix.read.next": AppCenterGlyphStyle(
            symbolName: "theatermasks.fill",
            topColor: Color(red: 0.88, green: 0.11, blue: 0.28),
            bottomColor: Color(red: 0.75, green: 0.07, blue: 0.24)
        ),
        "com.baidu.baiduapp": AppCenterGlyphStyle(
            symbolName: "magnifyingglass",
            topColor: Color(red: 0.15, green: 0.39, blue: 0.92),
            bottomColor: Color(red: 0.12, green: 0.25, blue: 0.69)
        ),
        "com.ss.hm.article.news": AppCenterGlyphStyle(
            symbolName: "newspaper.fill",
            topColor: Color(red: 0.94, green: 0.27, blue: 0.27),
            bottomColor: Color(red: 0.73, green: 0.11, blue: 0.11)
        ),
        "com.xunmeng.pinduoduo.hos": AppCenterGlyphStyle(
            symbolName: "cart.fill",
            topColor: Color(red: 0.94, green: 0.27, blue: 0.27),
            bottomColor: Color(red: 0.86, green: 0.15, blue: 0.15)
        ),
        "com.vip.hosapp": AppCenterGlyphStyle(
            symbolName: "sparkles",
            topColor: Color(red: 0.93, green: 0.28, blue: 0.60),
            bottomColor: Color(red: 0.75, green: 0.09, blue: 0.36)
        ),
        "com.wuba.life": AppCenterGlyphStyle(
            symbolName: "house.fill",
            topColor: Color(red: 0.92, green: 0.35, blue: 0.05),
            bottomColor: Color(red: 0.76, green: 0.25, blue: 0.05)
        ),
        "com.kanyun.hos.leo": AppCenterGlyphStyle(
            symbolName: "brain.head.profile.fill",
            topColor: Color(red: 0.49, green: 0.23, blue: 0.93),
            bottomColor: Color(red: 0.31, green: 0.27, blue: 0.90)
        ),
        "com.zuoyebang.homework": AppCenterGlyphStyle(
            symbolName: "graduationcap.fill",
            topColor: Color(red: 0.06, green: 0.73, blue: 0.51),
            bottomColor: Color(red: 0.05, green: 0.58, blue: 0.53)
        ),
    ]

    private static func fallbackStyle(for app: PreloadAppDescriptor) -> AppCenterGlyphStyle {
        if app.isPCNative {
            return AppCenterGlyphStyle(
                symbolName: "desktopcomputer",
                topColor: Color(red: 0.23, green: 0.51, blue: 0.96),
                bottomColor: Color(red: 0.15, green: 0.39, blue: 0.92)
            )
        }
        return AppCenterGlyphStyle(
            symbolName: "square.grid.2x2.fill",
            topColor: Color(red: 0.31, green: 0.27, blue: 0.90),
            bottomColor: Color(red: 0.26, green: 0.22, blue: 0.79)
        )
    }
}

/// Clean-room squircle icon tile rendered for every catalog app across cards, inspector, and queue rows.
struct AppCenterGlyphTile: View {
    let app: PreloadAppDescriptor
    let size: CGFloat

    private var glyphStyle: AppCenterGlyphStyle {
        AppCenterGlyphStyle.style(for: app)
    }

    private var cornerRadius: CGFloat {
        (size * 0.24).rounded()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape
                .fill(glyphStyle.gradient)
                .overlay {
                    shape
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                }

            Image(systemName: glyphStyle.symbolName)
                .font(.system(size: (size * 0.44).rounded(), weight: .semibold))
                .foregroundStyle(.white)
                .symbolRenderingMode(.hierarchical)
        }
        .frame(width: size, height: size)
        .shadow(color: glyphStyle.bottomColor.opacity(0.22), radius: size >= 56 ? 6 : 3, y: size >= 56 ? 3 : 1.5)
        .accessibilityHidden(true)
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
