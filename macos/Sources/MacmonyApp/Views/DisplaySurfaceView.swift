import AppKit
import MacmonyDisplay
import SwiftUI

/// SwiftUI bridge hosting the aspect-fit ProMotion/EDR `DisplayMetalView` with graceful
/// non-crashing fallback when Metal initialization fails.
struct DisplaySurfaceView: NSViewRepresentable {
    let store: MacmonyAppStore
    var onMetalFailure: ((String) -> Void)?

    final class Coordinator {
        var metalView: DisplayMetalView?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let geometry = DisplayGeometry(
            width: UInt32(store.profile.effectiveBootWidth),
            height: UInt32(store.profile.effectiveBootHeight),
            refreshHz: UInt32(store.profile.refreshHz),
            dpi: UInt32(store.profile.effectiveDPI)
        )
        let rect = NSRect(x: 0, y: 0, width: store.profile.width, height: store.profile.height)
        do {
            let view = try DisplayMetalView(frameRect: rect, geometry: geometry)
            context.coordinator.metalView = view
            store.attachMetalView(view)
            return view
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in
                onMetalFailure?(message)
            }
            let fallback = NSView(frame: rect)
            fallback.wantsLayer = true
            fallback.layer?.backgroundColor = NSColor.black.cgColor
            return fallback
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let metalView = context.coordinator.metalView else { return }
        metalView.preferredFramesPerSecond = max(60, store.profile.refreshHz)
        metalView.autoResizeGuestDisplay = true
        metalView.rememberWindowState = store.profile.rememberWindowState
        metalView.enableRetinaHiDPI = store.profile.enableRetinaHiDPI
        metalView.enableEDR = store.profile.enableEDR
        OOBEBridge.configureMacEditShortcuts(on: metalView, enabled: store.profile.mapMacEditShortcuts)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.metalView?.stopDisplayLink()
        coordinator.metalView = nil
    }
}
