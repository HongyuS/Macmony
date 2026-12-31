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

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.clearTransientWindowRestorationState()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Prevents AppKit persistent window state from hijacking launch routing (`setup` vs `control`
    /// vs `display`) or restoring stale window positions for fixed-size utility scenes.
    static func clearTransientWindowRestorationState() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        defaults.set(true, forKey: "ApplePersistenceIgnoreState")
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix("NSWindow Frame ")
                && (key.contains("control-AppWindow") || key.contains("setup-AppWindow"))
        {
            defaults.removeObject(forKey: key)
        }
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            let savedStateURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Saved Application State")
                .appendingPathComponent("\(bundleID).savedState")
            if FileManager.default.fileExists(atPath: savedStateURL.path) {
                try? FileManager.default.removeItem(at: savedStateURL)
            }
        }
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            store?.reopenPrimaryWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let store else { return true }
        if store.isTransitioningWindows {
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        if store.runState.isActive && !store.hasConfirmedCurrentShutdown {
            guard store.confirmShutdownIfNeeded(reason: .quitApp) else {
                return .terminateCancel
            }
        }
        store.isTerminating = true
        guard store.runState.isActive || store.runState == .stopping || store.isUpgradingRuntime else {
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

    init() {
        MacmonyAppDelegate.clearTransientWindowRestorationState()
    }

    var body: some Scene {
        // 1. Independent First-Run Setup Window (~560×450, fixed centered size).
        Window(L10n.tr("window.setup.title"), id: "setup") {
            SetupWindowView(store: store)
                .containerBackground(.thickMaterial, for: .window)
                .modifier(SceneRouterRegistrar(store: store, appDelegate: appDelegate))
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(store.initialLaunchTarget == .setup ? .presented : .suppressed)
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            return WindowPlacement(
                size: CGSize(
                    width: min(560.0, visible.width),
                    height: min(450.0, visible.height)
                )
            )
        }

        // 2. Independent Compact Control Window (~380×290, fixed centered size).
        Window(L10n.tr("window.control.title"), id: "control") {
            ControlWindowView(store: store)
                .containerBackground(.thickMaterial, for: .window)
                .modifier(SceneRouterRegistrar(store: store, appDelegate: appDelegate))
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(store.initialLaunchTarget == .control ? .presented : .suppressed)
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            return WindowPlacement(
                size: CGSize(
                    width: min(380.0, visible.width),
                    height: min(290.0, visible.height)
                )
            )
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            AppLicenseCommands()
            VirtualMachineCommands(store: store)
            HelpDiagnosticCommands(store: store)
        }

        // 3. Independent Full-Bleed VM Display Window (value-singleton WindowGroup).
        WindowGroup(L10n.tr("window.display.title"), id: "display", for: String.self) { _ in
            DisplayWindowView(store: store)
                .frame(minWidth: 800, minHeight: 500)
                .windowFullScreenBehavior(.enabled)
                .modifier(SceneRouterRegistrar(store: store, appDelegate: appDelegate))
        } defaultValue: {
            "primary"
        }
        .defaultLaunchBehavior(store.initialLaunchTarget == .display ? .presented : .suppressed)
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

        // 4. Independent Standalone Liquid Glass App Center Window (singleton).
        Window(L10n.tr("window.appCenter.title"), id: "app-center") {
            AppCenterWindowView(store: store)
                .frame(minWidth: 780, minHeight: 540)
                .modifier(SceneRouterRegistrar(store: store, appDelegate: appDelegate))
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            return WindowPlacement(
                size: CGSize(
                    width: min(960.0, max(780.0, visible.width - 60.0)),
                    height: min(660.0, max(540.0, visible.height - 60.0))
                )
            )
        }
        .windowIdealPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            return WindowPlacement(
                size: CGSize(
                    width: min(1180.0, max(780.0, visible.width - 80.0)),
                    height: min(820.0, max(540.0, visible.height - 80.0))
                )
            )
        }

        Window(L10n.tr("licenses.window.title"), id: "licenses") {
            LicensesView()
                .frame(minWidth: 700, minHeight: 460)
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 820, height: 580)

        Settings {
            ContainerSettingsView(store: store)
                .frame(width: 740, height: 630)
                .modifier(SceneRouterRegistrar(store: store, appDelegate: appDelegate))
        }
    }
}

/// Registers app-wide SwiftUI scene open/dismiss actions on `MacmonyAppStore` and attaches
/// the store to `MacmonyAppDelegate` regardless of which independent scene opens first.
private struct SceneRouterRegistrar: ViewModifier {
    let store: MacmonyAppStore
    let appDelegate: MacmonyAppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        content.onAppear {
            appDelegate.attachStore(store)
            store.onRequestOpenDisplayWindow = {
                openWindow(id: "display", value: "primary")
            }
            store.onRequestOpenControlWindow = {
                openWindow(id: "control")
            }
            store.onRequestOpenSetupWindow = {
                openWindow(id: "setup")
            }
            store.onRequestOpenAppCenterWindow = {
                openWindow(id: "app-center")
            }
            store.onRequestDismissControlWindow = {
                dismissWindow(id: "control")
            }
            store.onRequestDismissSetupWindow = {
                dismissWindow(id: "setup")
            }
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
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some Commands {
        CommandMenu(L10n.tr("menu.vm.title")) {
            Button(L10n.tr("menu.vm.start")) {
                store.startVM()
                if store.runState.isActive || store.isUpgradingRuntime {
                    store.beginWindowTransition()
                    openWindow(id: "display", value: "primary")
                    dismissWindow(id: "control")
                }
            }
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(
                store.runState.isActive
                    || store.isUpgradingRuntime
                    || store.isAnyMaintenanceBusy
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

            Button(L10n.tr("menu.vm.appCenter")) {
                openWindow(id: "app-center")
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(!store.profile.isReadyToBoot)

            Button(L10n.tr("menu.vm.refreshAppCenter")) {
                Task { await store.refreshAppCenter() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.isRefreshingAppCenter || !store.profile.isReadyToBoot)

            Button(L10n.tr("menu.vm.installApp")) {
                store.chooseHAPPackageToSideload()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(store.runState != .running || !store.profile.enableSideload)

            Button(L10n.tr("menu.vm.openSharedFolder")) {
                store.openSharedFolderInFinder()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(!store.runState.isActive || !store.profile.sharedFolderExists)
        }
    }
}

private struct HelpDiagnosticCommands: Commands {
    let store: MacmonyAppStore

    var body: some Commands {
        CommandGroup(after: .help) {
            Divider()
            Button(L10n.tr("menu.help.exportDiagnostics")) {
                store.exportDiagnosticsReport()
            }
            .disabled(store.isExportingDiagnostics)

            Button(L10n.tr("menu.help.showBootLog")) {
                store.revealBootLogInFinder()
            }
            .disabled(!store.bootSerialLogExists && !FileManager.default.fileExists(atPath: store.profile.containerDirectoryURL.path))
        }
    }
}
