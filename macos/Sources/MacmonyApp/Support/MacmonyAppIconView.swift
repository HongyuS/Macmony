import AppKit
import SwiftUI

/// Renders the bundled Macmony `.icns` application icon cleanly in hero surfaces
/// (Control Window, Setup Assistant, Boot Overlay), falling back safely to SF Symbol
/// `desktopcomputer` if no icon asset is available.
struct MacmonyAppIconView: View {
    let size: CGFloat

    @MainActor
    private static let cachedAppIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url)
        {
            return image
        }
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url)
        {
            return image
        }
        if let appIcon = NSApplication.shared.applicationIconImage, appIcon.isValid {
            return appIcon
        }
        return nil
    }()

    var body: some View {
        if let icon = Self.cachedAppIcon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "desktopcomputer")
                .font(.system(size: size * 0.5, weight: .ultraLight))
                .foregroundStyle(Color.accentColor)
                .frame(width: size, height: size)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}
