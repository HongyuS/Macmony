import AppKit
import MacmonyDisplay
import SwiftUI

/// SwiftUI bridge hosting the aspect-fit ProMotion/EDR `DisplayMetalView`.
struct DisplaySurfaceView: NSViewRepresentable {
    let store: MacmonyAppStore

    func makeNSView(context: Context) -> DisplayMetalView {
        let geometry = DisplayGeometry(
            width: UInt32(store.profile.effectiveBootWidth),
            height: UInt32(store.profile.effectiveBootHeight),
            refreshHz: UInt32(store.profile.refreshHz),
            dpi: UInt32(store.profile.effectiveDPI)
        )
        let rect = NSRect(x: 0, y: 0, width: store.profile.width, height: store.profile.height)
        do {
            let view = try DisplayMetalView(frameRect: rect, geometry: geometry)
            store.attachMetalView(view)
            return view
        } catch {
            fatalError("Failed to create DisplayMetalView: \(error.localizedDescription)")
        }
    }

    func updateNSView(_ nsView: DisplayMetalView, context: Context) {
        nsView.preferredFramesPerSecond = max(60, store.profile.refreshHz)
        nsView.autoResizeGuestDisplay = true
        nsView.rememberWindowState = store.profile.rememberWindowState
        nsView.enableRetinaHiDPI = store.profile.enableRetinaHiDPI
        nsView.enableEDR = store.profile.enableEDR
    }

    static func dismantleNSView(_ nsView: DisplayMetalView, coordinator: ()) {
        nsView.stopDisplayLink()
    }
}
