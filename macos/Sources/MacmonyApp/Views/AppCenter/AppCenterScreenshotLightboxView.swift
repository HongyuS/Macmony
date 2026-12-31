import AppKit
import MacmonyVMM
import SwiftUI

/// Horizontal official AppGallery screenshot gallery for `AppCenterDetailPageView`.
/// Uses `LazyHStack` so off-screen screenshots are only downloaded when scrolled into view,
/// decoded off-main-thread at `maxPixelSize: 960` for crisp Retina `@2x` sharpness on `440×248` cards.
struct AppCenterScreenshotStripView: View {
    let screenshots: [AppGalleryScreenshot]
    let store: MacmonyAppStore
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("appCenter.inspector.screenshots"))
                .font(.title3.weight(.semibold))

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(Array(screenshots.enumerated()), id: \.offset) { index, screenshot in
                        let thumbWidth: CGFloat = screenshot.isLandscape ? 440 : 150
                        let thumbHeight: CGFloat = screenshot.isLandscape ? 248 : 266
                        AppCenterScreenshotThumbnailView(
                            screenshot: screenshot,
                            store: store,
                            width: thumbWidth,
                            height: thumbHeight,
                            cornerRadius: 12,
                            maxPixelSize: AppCenterScreenshotThumbnailView.detailStripMaxPixelSize,
                            showShadow: true,
                            isHighlighted: false,
                            onTap: { onSelect(index) }
                        )
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 10)
                .padding(.horizontal, 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }
}

/// Asynchronous screenshot thumbnail backed by off-main-thread CDN download and ImageIO
/// downsampling (`maxPixelSize: 960` for Retina gallery cards), with stale-URL guard and calm placeholder.
struct AppCenterScreenshotThumbnailView: View {
    private struct LoadKey: Equatable, Sendable {
        let url: URL
        let maxPixelSize: Int
        let refreshID: Int
    }

    static let detailStripMaxPixelSize = 960

    let screenshot: AppGalleryScreenshot
    let store: MacmonyAppStore
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let maxPixelSize: Int
    let showShadow: Bool
    let isHighlighted: Bool
    let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var loadedURL: URL?
    @State private var isHovering = false

    private var displayedImage: NSImage? {
        if loadedURL == screenshot.url, let loadedImage {
            return loadedImage
        }
        return store.cachedAppCenterScreenshot(
            for: screenshot.url,
            maxPixelSize: maxPixelSize
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Button(action: onTap) {
            ZStack {
                if let image = displayedImage {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: width, height: height)
                        .clipped()
                        .transition(.opacity)
                } else {
                    shape
                        .fill(Color.primary.opacity(0.06))
                        .overlay {
                            Image(systemName: "photo")
                                .font(.system(size: min(width, height) >= 120 ? 28 : 12, weight: .regular))
                                .foregroundStyle(.tertiary)
                        }
                        .transition(.opacity)
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    isHighlighted
                        ? Color.accentColor
                        : (isHovering ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.12)),
                    lineWidth: isHighlighted ? 2 : 0.75
                )
            }
            .shadow(
                color: showShadow ? Color.black.opacity(0.08) : .clear,
                radius: showShadow ? 6 : 0,
                y: showShadow ? 2 : 0
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
        .help(L10n.tr("appCenter.inspector.screenshotPreview.help"))
        .task(
            id: LoadKey(
                url: screenshot.url,
                maxPixelSize: maxPixelSize,
                refreshID: store.appCenterIconRefreshID
            )
        ) {
            if let cached = store.cachedAppCenterScreenshot(
                for: screenshot.url,
                maxPixelSize: maxPixelSize
            ) {
                loadedURL = screenshot.url
                loadedImage = cached
                return
            }
            if loadedURL != screenshot.url {
                loadedURL = screenshot.url
                loadedImage = nil
            }
            let image = await store.loadAppCenterScreenshot(
                for: screenshot.url,
                maxPixelSize: maxPixelSize
            )
            guard !Task.isCancelled else { return }
            loadedURL = screenshot.url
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

/// Modal macOS screenshot preview sheet rendering full-resolution (`maxPixelSize: 1920`)
/// AppGallery screenshots with keyboard arrow navigation, counter, filmstrip, and Escape dismissal.
struct AppCenterScreenshotLightboxView: View {
    private struct FullLoadKey: Equatable, Sendable {
        let url: URL
        let refreshID: Int
    }

    static let fullMaxPixelSize = 1920

    let appTitle: String
    let screenshots: [AppGalleryScreenshot]
    let store: MacmonyAppStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentIndex: Int
    @State private var fullImage: NSImage?
    @State private var loadedURL: URL?
    @State private var isLoading = false

    init(
        appTitle: String,
        screenshots: [AppGalleryScreenshot],
        initialIndex: Int,
        store: MacmonyAppStore
    ) {
        self.appTitle = appTitle
        self.screenshots = screenshots
        self.store = store
        let clamped = screenshots.isEmpty ? 0 : min(max(0, initialIndex), screenshots.count - 1)
        self._currentIndex = State(initialValue: clamped)
    }

    private var safeIndex: Int {
        guard !screenshots.isEmpty else { return 0 }
        return min(max(0, currentIndex), screenshots.count - 1)
    }

    private var activeScreenshot: AppGalleryScreenshot? {
        guard !screenshots.isEmpty else { return nil }
        return screenshots[safeIndex]
    }

    private var displayedImage: NSImage? {
        guard let screenshot = activeScreenshot else { return nil }
        if loadedURL == screenshot.url, let fullImage {
            return fullImage
        }
        if let cachedFull = store.cachedAppCenterScreenshot(
            for: screenshot.url,
            maxPixelSize: Self.fullMaxPixelSize
        ) {
            return cachedFull
        }
        return store.cachedAppCenterScreenshot(
            for: screenshot.url,
            maxPixelSize: AppCenterScreenshotThumbnailView.detailStripMaxPixelSize
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()

            stageView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)

            if screenshots.count > 1 {
                Divider()
                navigationBar
            }
        }
        .frame(minWidth: 720, idealWidth: 880, minHeight: 500, idealHeight: 600)
        .task(id: activeScreenshot.map { FullLoadKey(url: $0.url, refreshID: store.appCenterIconRefreshID) }) {
            guard let screenshot = activeScreenshot else { return }
            if let cached = store.cachedAppCenterScreenshot(
                for: screenshot.url,
                maxPixelSize: Self.fullMaxPixelSize
            ) {
                loadedURL = screenshot.url
                fullImage = cached
                isLoading = false
                return
            }
            if loadedURL != screenshot.url {
                loadedURL = screenshot.url
                fullImage = nil
            }
            isLoading = true
            let image = await store.loadAppCenterScreenshot(
                for: screenshot.url,
                maxPixelSize: Self.fullMaxPixelSize
            )
            guard !Task.isCancelled else { return }
            loadedURL = screenshot.url
            isLoading = false
            if reduceMotion {
                fullImage = image
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    fullImage = image
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Text(appTitle)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            if !screenshots.isEmpty {
                Text(L10n.fmt("appCenter.inspector.screenshotCounter", safeIndex + 1, screenshots.count))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button(L10n.tr("common.close")) {
                dismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var stageView: some View {
        ZStack {
            if let image = displayedImage {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    }
                    .shadow(color: Color.black.opacity(0.14), radius: 14, y: 5)
                    .transition(.opacity)
            } else if isLoading {
                ProgressView()
                    .controlSize(.regular)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text(L10n.tr("appCenter.inspector.screenshotLoadFailed"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var navigationBar: some View {
        HStack(spacing: 12) {
            Button {
                navigatePrevious()
            } label: {
                Label(L10n.tr("appCenter.inspector.previousScreenshot"), systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(safeIndex <= 0)
            .keyboardShortcut(.leftArrow, modifiers: [])
            .help(L10n.tr("appCenter.inspector.previousScreenshot"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(screenshots.enumerated()), id: \.offset) { index, screenshot in
                        let w: CGFloat = screenshot.isLandscape ? 56 : 26
                        let h: CGFloat = screenshot.isLandscape ? 32 : 42
                        AppCenterScreenshotThumbnailView(
                            screenshot: screenshot,
                            store: store,
                            width: w,
                            height: h,
                            cornerRadius: 5,
                            maxPixelSize: AppCenterScreenshotThumbnailView.detailStripMaxPixelSize,
                            showShadow: false,
                            isHighlighted: index == safeIndex,
                            onTap: { currentIndex = index }
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)

            Button {
                navigateNext()
            } label: {
                Label(L10n.tr("appCenter.inspector.nextScreenshot"), systemImage: "chevron.right")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(safeIndex >= screenshots.count - 1)
            .keyboardShortcut(.rightArrow, modifiers: [])
            .help(L10n.tr("appCenter.inspector.nextScreenshot"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func navigatePrevious() {
        guard safeIndex > 0 else { return }
        currentIndex = safeIndex - 1
    }

    private func navigateNext() {
        guard safeIndex < screenshots.count - 1 else { return }
        currentIndex = safeIndex + 1
    }
}
