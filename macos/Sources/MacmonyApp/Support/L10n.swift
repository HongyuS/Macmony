import Foundation

/// Centralized localization lookup for `MacmonyApp` (`en` + `zh-Hans`).
///
/// Resolves `.lproj` resources seamlessly both inside the signed `Macmony.app` bundle
/// (`Bundle.main`) and in SwiftPM builds (`Bundle.module`), honoring macOS system language
/// preferences as well as `-AppleLanguages` launch overrides.
enum L10n {
    private static let supportedLocalizations = ["en", "zh-Hans"]

    private static let resourceBundle: Bundle = {
        if hasLocalizableStrings(in: .main) {
            return .main
        }
        return .module
    }()

    private static func hasLocalizableStrings(in bundle: Bundle) -> Bool {
        bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "en") != nil
            || bundle.path(forResource: "Localizable", ofType: "strings") != nil
    }

    /// Resolves the preferred `.lproj` sub-bundle for the active macOS language settings.
    static var activeBundle: Bundle {
        let preferred = Bundle.preferredLocalizations(
            from: supportedLocalizations,
            forPreferences: Locale.preferredLanguages
        )
        for lang in preferred {
            if let path = resourceBundle.path(forResource: lang, ofType: "lproj"),
               let localized = Bundle(path: path)
            {
                return localized
            }
        }
        if let fallbackPath = resourceBundle.path(forResource: "en", ofType: "lproj"),
           let fallback = Bundle(path: fallbackPath)
        {
            return fallback
        }
        return resourceBundle
    }

    static func tr(_ key: String) -> String {
        activeBundle.localizedString(forKey: key, value: nil, table: "Localizable")
    }

    static func fmt(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        // Use nil (POSIX) locale so integer specifiers such as resolutions (1440×900),
        // luminance (1600 nits), link speed (2401 Mbps), and HTTP/exit codes never
        // gain locale thousands separators (e.g. "1,440×900").
        return String(format: format, locale: nil, arguments: args)
    }
}
