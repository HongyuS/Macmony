import AppKit
import MacmonyDisplay
import SwiftUI

@MainActor
final class MacmonyAppDelegate: NSObject, NSApplicationDelegate {
    weak var store: MacmonyAppStore?
    private var pendingOpenURLs: [URL] = []

    func attachStore(_ store: MacmonyAppStore) {
        self.store = store
        if !pendingOpenURLs.isEmpty {
            let queued = pendingOpenURLs
            pendingOpenURLs.removeAll()
            store.handleExternalOpenURLs(queued)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let store {
            store.handleExternalOpenURLs(urls)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store, store.runState.isActive || store.runState == .stopping || store.isUpgradingRuntime else {
            return .terminateNow
        }
        store.stopVM {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct MacmonyApplication: App {
    @NSApplicationDelegateAdaptor(MacmonyAppDelegate.self) private var appDelegate
    @State private var store = MacmonyAppStore()

    var body: some Scene {
        WindowGroup(L10n.tr("window.control.title"), id: "control") {
            ControlWindowView(store: store)
                .onAppear {
                    appDelegate.attachStore(store)
                }
        }
        .windowResizability(.contentSize)
        .commands {
            AppLicenseCommands()
            VirtualMachineCommands(store: store)
        }

        WindowGroup(L10n.tr("window.display.title"), id: "display", for: String.self) { _ in
            DisplayWindowView(store: store)
                .frame(minWidth: 800, minHeight: 500)
                .windowFullScreenBehavior(.enabled)
                .onAppear {
                    appDelegate.attachStore(store)
                }
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            if store.profile.rememberWindowState, let saved = DisplayWindowFrameStore.load() {
                let clamped = DisplayWindowFrameStore.clampedFrame(
                    saved,
                    visibleScreens: NSScreen.screens.map(\.visibleFrame),
                    fallbackScreen: visible
                )
                return WindowPlacement(clamped.origin, size: clamped.size)
            }
            let toolbarChromeHeight: CGFloat = 52.0
            let requestedW = CGFloat(store.profile.width)
            let requestedH = CGFloat(store.profile.height)
            let availW = max(800.0, visible.width)
            let availH = max(500.0, visible.height - toolbarChromeHeight)
            let scale = min(1.0, min(availW / max(1.0, requestedW), availH / max(1.0, requestedH)))
            let canvasW = max(800.0, (requestedW * scale).rounded())
            let canvasH = max(500.0, (requestedH * scale).rounded())
            return WindowPlacement(size: CGSize(width: canvasW, height: canvasH + toolbarChromeHeight))
        }
        .restorationBehavior(.disabled)

        Window(L10n.tr("licenses.window.title"), id: "licenses") {
            LicensesView()
                .frame(minWidth: 700, minHeight: 460)
        }
        .defaultSize(width: 820, height: 580)

        Settings {
            ContainerSettingsView(store: store)
                .frame(width: 640, height: 650)
        }
    }
}

private struct AppLicenseCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Divider()
            Button(L10n.tr("menu.app.licenses")) {
                openWindow(id: "licenses")
            }
        }
    }
}

private struct VirtualMachineCommands: Commands {
    let store: MacmonyAppStore
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu(L10n.tr("menu.vm.title")) {
            Button(L10n.tr("menu.vm.start")) {
                store.startVM()
                if store.runState.isActive || store.isUpgradingRuntime {
                    openWindow(id: "display", value: "primary")
                }
            }
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(
                store.runState.isActive
                    || store.isUpgradingRuntime
                    || store.diskOperationInProgress
                    || !store.profile.isReadyToBoot
            )

            Button(L10n.tr("menu.vm.showDisplay")) {
                openWindow(id: "display", value: "primary")
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!store.runState.isActive && !store.isUpgradingRuntime)

            Divider()

            Button(store.runState == .paused ? L10n.tr("menu.vm.resume") : L10n.tr("menu.vm.pause")) {
                store.togglePauseResume()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(!(store.runState == .running || store.runState == .paused))

            Button(L10n.tr("menu.vm.stop")) {
                store.stopVM()
            }
            .keyboardShortcut(".", modifiers: [.command])
            .disabled(!store.runState.isActive && !store.isUpgradingRuntime)

            Divider()

            Button(L10n.tr("menu.vm.installApp")) {
                store.chooseHAPPackageToSideload()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(store.runState != .running || !store.profile.enableSideload)

            Divider()

            Button(L10n.tr("menu.vm.setupAssistant")) {
                store.openOnboardingWizard()
                openWindow(id: "control")
            }
            .disabled(store.runState.isActive || store.isUpgradingRuntime)
        }
    }
}
