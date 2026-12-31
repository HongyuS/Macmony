import AppKit
import AVFoundation
import CoreLocation
import Foundation
import ImageIO
import MacmonyDisplay
import MacmonyGPU
import MacmonySideload
import MacmonyVMM
import MacmonyVideo
import Metal
import Observation
import UniformTypeIdentifiers

/// Reason for prompting the user before shutting down an active VM.
public enum ShutdownConfirmationReason: Sendable {
    case closeWindow
    case quitApp
}

/// Initial scene presented on application launch so Macmony never flashes or mutates window sizes.
public enum LaunchWindowTarget: Equatable, Sendable {
    case setup
    case control
    case display
}

/// Reason why App Center online installation or app launch is currently unavailable.
public enum AppCenterInstallUnavailableReason: Equatable, Sendable {
    case sideloadDisabled
    case vmStopped
    case vmPaused
    case vmStarting
    case guestInOOBE
}

/// Matched local official `update_full_preload_*.zip` archive attached for zero-network app extraction.
public struct PreloadLocalArchiveMatch: Identifiable, Equatable, Sendable {
    public var id: Int { packageIndex }
    public let packageIndex: Int
    public let url: URL
    public let archiveFilename: String
    public let matchedAppCount: Int

    public init(
        packageIndex: Int,
        url: URL,
        archiveFilename: String,
        matchedAppCount: Int
    ) {
        self.packageIndex = packageIndex
        self.url = url
        self.archiveFilename = archiveFilename
        self.matchedAppCount = matchedAppCount
    }
}

/// Main-actor observable store driving the `MacmonyApp` VM lifecycle, calm first-run setup,
/// automatic runtime upgrades, transactional firmware updates, opaque data directory migration,
/// disk space reclamation (TRIM), full-bleed display presentation, low-latency evdev input
/// dispatch, clipboard synchronization, and `.hap` sideloading.
@MainActor
@Observable
public final class MacmonyAppStore {
    public var profile: ContainerProfile {
        didSet {
            profile.save()
            attachedMetalView?.preferredFramesPerSecond = max(60, profile.refreshHz)
            attachedMetalView?.autoResizeGuestDisplay = true
            attachedMetalView?.rememberWindowState = profile.rememberWindowState
            attachedMetalView?.enableRetinaHiDPI = profile.enableRetinaHiDPI
            attachedMetalView?.enableEDR = profile.enableEDR
            if let view = attachedMetalView {
                OOBEBridge.configureMacEditShortcuts(on: view, enabled: profile.mapMacEditShortcuts)
            }
            if oldValue.rememberWindowState && !profile.rememberWindowState {
                DisplayWindowFrameStore.clear()
            }
            if oldValue.networkMode != profile.networkMode {
                let connected = (profile.networkMode == .nat)
                if systemMonitorHub == nil {
                    previewNetworkMonitor.setVMNetworkAllowed(connected)
                }
                if runState.isActive, vm?.setNetworkConnected(connected) == true {
                    systemMonitorHub?.setVMNetworkAllowed(connected)
                    lastStatusMessage = connected
                        ? L10n.tr("store.status.networkConnected")
                        : L10n.tr("store.status.networkDisconnected")
                }
            }
            if oldValue.systemSyncPolicy != profile.systemSyncPolicy {
                systemMonitorHub?.updatePolicy(profile.systemSyncPolicy)
                locationMonitor.setUserEnabled(profile.syncLocation)
                if !oldValue.syncLocation && profile.syncLocation {
                    requestLocationPermission()
                }
            }
            if oldValue.enableCamera != profile.enableCamera {
                vm?.setCameraEnabled(profile.enableCamera)
                if profile.enableCamera {
                    requestCameraPermission()
                } else {
                    cameraCapturing = false
                }
            }
            if !oldValue.enableMicrophone && profile.enableMicrophone {
                requestMicrophonePermission()
            }
            if !runState.isActive {
                currentResolution = "\(profile.effectiveBootWidth) × \(profile.effectiveBootHeight)"
            }
            if oldValue.rootfsDiskPath != profile.rootfsDiskPath
                || oldValue.dataDirectoryPath != profile.dataDirectoryPath
                || oldValue.sideloadDirPath != profile.sideloadDirPath
            {
                refreshDiskUsage()
                refreshInstalledFirmware()
                reloadPreloadManagerIfNeeded()
            }
        }
    }

    // Independent scene launch & transition routing
    public let initialLaunchTarget: LaunchWindowTarget
    public var isAutoStartingOnLaunch: Bool = false
    public var isTransitioningWindows: Bool = false
    public var isTerminating: Bool = false
    public var displayClosedByUser: Bool = false
    public var hasConfirmedCurrentShutdown: Bool = false

    // VM lifecycle
    public var runState: VMRunState = .stopped
    public var isRebooting: Bool = false
    public var isDisplayFullScreen: Bool = false
    public var sideloadBanner: SideloadBanner?

    // Boot phase & automatic runtime upgrade state
    public var bootPhase: OOBEVMBootPhase = .startingVM
    public var bootWaitingPhaseEnteredAt: Date?
    public private(set) var hasRenderedFirstFrame: Bool = false
    public var isUpgradingRuntime: Bool = false
    public var runtimeUpgradeProgress: Double = 0.0
    public var runtimeUpgradeDetail: String = ""

    // Actionable error recovery diagnostics
    public var lastBootFailureKind: OOBEBootFailureKind?
    public var lastErrorIsGPURelated: Bool = false
    public var lastErrorIsDiskRelated: Bool = false
    public var displayMetalError: String?

    // One-click diagnostics export state
    public var isExportingDiagnostics: Bool = false
    public var diagnosticsExportMessage: String?
    public var diagnosticsExportError: String?

    // Installed HarmonyOS firmware & transactional upgrade state
    public var installedFirmware: OOBEInstalledFirmwareInfo?
    public var isCheckingFirmwareUpdates: Bool = false
    public var firmwareUpdateCheckResult: OOBEFirmwareUpdateCheckResult?
    public var pendingLocalUpgradeCandidate: OOBEFirmwareUpgradeCandidate?
    public var isUpgradingFirmware: Bool = false
    public var firmwareUpgradeProgress: Double = 0.0
    public var firmwareUpgradeStatus: String = ""
    public var firmwareUpgradeSuccessMessage: String?
    public var firmwareUpdateError: String?

    // Opaque data directory migration & switch state
    public var isMigratingData: Bool = false
    public var dataMigrationProgress: OOBEDataMigrationProgress?
    public var dataDirectoryStatusMessage: String?
    public var dataDirectoryError: String?

    // Storage management state (TRIM, expand, repair, reset)
    public var diskUsage: DiskUsageInfo?
    public var hasFactoryBaseImage: Bool = false
    public var diskOperationInProgress: Bool = false
    public var diskOperationStatus: String = ""
    public var diskSuccessMessage: String?
    public var diskOperationError: String?
    public var diskOperationErrorIsFilesystemCheck: Bool = false
    public var lastDiskOperationWasTrim: Bool = false

    // Live telemetry (published at 2 Hz only when values change)
    public var liveFPS: Double = 0.0
    public var cpuUsagePercent: Double = 0.0
    public var memoryFootprintBytes: UInt64 = 0
    public var memoryUsageFraction: Double = 0.0
    public var zeroCopyFrameCount: Int = 0
    public var vsockCopyFrameCount: Int = 0
    public var gpuCommandsProcessed: UInt64 = 0
    public var videoFramesDecoded: UInt64 = 0
    public var currentResolution: String = "1440 × 900"
    public var activeDPI: Int = 320
    public var hostDisplayCapabilities: DisplayCapabilities = DisplayCapabilities()
    public var activeEDRGain: Float = 1.0
    public var activeColorSpace: DisplayColorSpace = .sRGB
    public var clipboardConnected: Bool = false
    public var inputConnected: Bool = false
    public var sideloadConnected: Bool = false
    public var systemSyncConnected: Bool = false
    public var cameraCapturing: Bool = false
    public var lastStatusMessage: String = L10n.tr("store.status.ready")

    // Live macOS TCC permission & detected host network state
    public var cameraAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    public var microphoneAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    public var locationAuthStatus: CLAuthorizationStatus = .notDetermined
    public var currentNetworkSnapshot: NetworkSnapshot = .offline

    // macOS 27 Native USB Passthrough state
    public var usbPassthroughEntitled: Bool = false
    public var usbPassthroughBundleID: String = "org.macmony.app"
    public var usbAccessories: [USBAccessoryItem] = []
    public var usbBusyAccessoryIDs: Set<UInt64> = []
    public var usbPassthroughError: String?

    // Standalone App Center & preload install queue state
    public private(set) var preloadManager: PreloadInstallManager
    public var isRefreshingAppCenter: Bool = false
    public var appCenterNotice: String?
    public var appCenterError: String?
    public var appCenterCatalogSource: PreloadCatalogRefreshResult.Source = .bundled
    public private(set) var attachedLocalPreloadArchives: [PreloadLocalArchiveMatch] = []
    public private(set) var busyAppCenterBundles: Set<String> = []
    public private(set) var appCenterIconRefreshID: Int = 0

    /// Pluggable `.hap` drop handler (overrides default `SideloadCoordinator` flow if set).
    public var onInstallDroppedHAP: ((URL) -> Void)?

    /// Scene routing closures registered when any primary scene mounts.
    public var onRequestOpenDisplayWindow: (() -> Void)?
    public var onRequestOpenControlWindow: (() -> Void)?
    public var onRequestOpenSetupWindow: (() -> Void)?
    public var onRequestOpenAppCenterWindow: (() -> Void)?
    public var onRequestDismissControlWindow: (() -> Void)?
    public var onRequestDismissSetupWindow: (() -> Void)?

    private var vm: MacmonyVirtualMachine?
    private let inputBridge = ActiveVMInputBridge()
    @ObservationIgnored private let displayBridge = OffMainThreadDisplayBridge()
    private var virglBackend: VirglRendererBackend?
    private var sideloadCoordinator: SideloadCoordinator?
    private var pasteboardSync: HostPasteboardSynchronizer?
    private var systemMonitorHub: HostSystemMonitorHub?
    private let locationMonitor = HostLocationMonitor()
    private let previewNetworkMonitor = HostNetworkMonitor()
    private let usbManager = USBPassthroughManager()
    @ObservationIgnored private var bootPhaseSubscription: OOBEBootPhaseSubscription?
    @ObservationIgnored private var upgradeTask: Task<Void, Never>?
    @ObservationIgnored private var firmwareUpgradeTask: Task<Void, Never>?
    @ObservationIgnored private var activeFirmwareDownloader: OOBEFirmwareDownloader?
    @ObservationIgnored private var dataMigrationTask: Task<Void, Never>?
    @ObservationIgnored private var windowTransitionResetTask: Task<Void, Never>?
    @ObservationIgnored private var hasCompletedInitialLaunchRouting: Bool = false
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?
    private var telemetryTimer: Timer?
    private weak var attachedMetalView: DisplayMetalView?
    @ObservationIgnored private var bootGeometry: DisplayGeometry?
    @ObservationIgnored private var vmStartTime: Date?
    @ObservationIgnored private var userRequestedStop: Bool = false
    @ObservationIgnored private var isShowingShutdownConfirmation: Bool = false
    @ObservationIgnored private var pendingStopCompletions: [@MainActor @Sendable () -> Void] = []
    @ObservationIgnored private let performanceSampler = OOBEBridge.makePerformanceSampler()
    @ObservationIgnored private let performanceSamplerQueue = DispatchQueue(label: "org.macmony.app.perf-sampler", qos: .utility)
    @ObservationIgnored private var isStatusPopoverVisible: Bool = false
    @ObservationIgnored private var telemetryTickCounter: Int = 0
    @ObservationIgnored private var attachedLocalPreloadURLs: [URL] = []
    @ObservationIgnored private var hasPerformedInitialAppCenterRefresh: Bool = false
    @ObservationIgnored private var appCenterRefreshTask: Task<Void, Never>?
    private struct AppCenterDetailCacheKey: Hashable, Sendable {
        let bundleName: String
        let locale: String
    }

    private struct AppCenterScreenshotCacheKey: Hashable, Sendable {
        let urlString: String
        let maxPixelSize: Int
    }

    @ObservationIgnored private let appCenterIconClient: AppGalleryIconClient
    @ObservationIgnored private let appCenterIconMemoryCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var inFlightAppCenterIconLoads: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var appCenterDetailMemoryCache: [AppCenterDetailCacheKey: AppGalleryAppDetail] = [:]
    @ObservationIgnored private var inFlightAppCenterDetailLoads: [AppCenterDetailCacheKey: Task<AppGalleryAppDetail?, Never>] = [:]
    @ObservationIgnored private let appCenterScreenshotMemoryCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var inFlightAppCenterScreenshotLoads: [AppCenterScreenshotCacheKey: Task<NSImage?, Never>] = [:]
    private let defaultMetalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()

    public init(profile: ContainerProfile = .resolvedDefault()) {
        self.profile = profile
        let createdPreload = Self.makePreloadManager(for: profile, firmwareVersion: nil)
        self.preloadManager = createdPreload.manager
        self.appCenterCatalogSource = createdPreload.source
        let fallbackCacheBase = profile.resolvedDataDirectoryURL
            .appendingPathComponent("cache", isDirectory: true)
        let iconCacheDir = AppGalleryIconClient.defaultCacheDirectory()
            ?? fallbackCacheBase.appendingPathComponent("app-gallery-icons", isDirectory: true)
        let detailCacheDir = AppGalleryIconClient.defaultDetailCacheDirectory()
            ?? fallbackCacheBase.appendingPathComponent("app-gallery-details", isDirectory: true)
        let screenshotCacheDir = AppGalleryIconClient.defaultScreenshotCacheDirectory()
            ?? fallbackCacheBase.appendingPathComponent("app-gallery-screenshots", isDirectory: true)
        self.appCenterIconClient = AppGalleryIconClient(
            cacheDirectory: iconCacheDir,
            detailCacheDirectory: detailCacheDir,
            screenshotCacheDirectory: screenshotCacheDir
        )
        if !profile.isReadyToBoot {
            self.initialLaunchTarget = .setup
            self.isAutoStartingOnLaunch = false
        } else if profile.autoStartOnLaunch {
            self.initialLaunchTarget = .display
            self.isAutoStartingOnLaunch = true
        } else {
            self.initialLaunchTarget = .control
            self.isAutoStartingOnLaunch = false
        }

        self.currentResolution = "\(profile.effectiveBootWidth) × \(profile.effectiveBootHeight)"
        self.activeDPI = profile.effectiveDPI
        self.usbPassthroughEntitled = usbManager.isEntitled
        self.usbPassthroughBundleID = usbManager.bundleIdentifier

        if profile.isReadyToBoot {
            profile.ensureDefaultSharedFolderIfNeeded()
        } else if let missing = profile.missingPathsSummary {
            self.lastStatusMessage = missing
        }

        displayBridge.onFirstFrame = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let snap = self.displayBridge.telemetrySnapshot()
                self.zeroCopyFrameCount = snap.zeroCopyFrames
                self.vsockCopyFrameCount = snap.vsockCopyFrames
                if !self.hasRenderedFirstFrame {
                    self.hasRenderedFirstFrame = true
                }
                self.bootPhase = .ready
                self.bootPhaseSubscription?.invalidate()
                self.bootPhaseSubscription = nil
            }
        }

        usbManager.onDevicesChanged = { [weak self] items in
            Task { @MainActor [weak self] in
                self?.usbAccessories = items
            }
        }
        usbManager.onAccessoryConnected = { [weak self] item in
            Task { @MainActor [weak self] in
                guard let self, self.runState == .running, self.profile.autoAttachUSB, !item.isAttached else {
                    return
                }
                self.attachUSBAccessory(item)
            }
        }
        usbManager.onStatusError = { [weak self] err in
            Task { @MainActor [weak self] in
                self?.usbPassthroughError = err
            }
        }
        if usbManager.isEntitled {
            usbManager.startMonitoring()
        }
        self.locationAuthStatus = locationMonitor.authorizationStatus
        self.currentNetworkSnapshot = previewNetworkMonitor.currentSnapshot
        locationMonitor.onAuthorizationChanged = { [weak self] status in
            guard let self else { return }
            self.locationAuthStatus = status
            if self.systemMonitorHub == nil {
                self.previewNetworkMonitor.refreshNow(force: true)
            } else {
                self.systemMonitorHub?.refreshNetworkNow(force: true)
            }
        }
        startPreviewNetworkMonitor()
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemPermissions()
            }
        }
        refreshDiskUsage()
        refreshInstalledFirmware()
    }

    // MARK: - Scene Routing & Launch Helpers

    public var isAnyMaintenanceBusy: Bool {
        diskOperationInProgress || isMigratingData || isUpgradingFirmware
    }

    public func consumePendingAutoStartOnLaunch() -> Bool {
        hasCompletedInitialLaunchRouting = true
        guard isAutoStartingOnLaunch else { return false }
        isAutoStartingOnLaunch = false
        return profile.isReadyToBoot && !runState.isActive && !isUpgradingRuntime && !isAnyMaintenanceBusy
    }

    /// One-shot launch-routing guard: if macOS restored a different scene than `initialLaunchTarget`
    /// on launch (for example restoring `control` when no system is installed yet), returns the
    /// intended target scene so the appearing view can transition immediately.
    public func consumeInitialLaunchRedirect(from appearingScene: LaunchWindowTarget) -> LaunchWindowTarget? {
        guard !hasCompletedInitialLaunchRouting else { return nil }
        hasCompletedInitialLaunchRouting = true
        guard appearingScene != initialLaunchTarget else { return nil }
        switch initialLaunchTarget {
        case .setup:
            return !profile.isReadyToBoot ? .setup : nil
        case .display:
            return (profile.isReadyToBoot && isAutoStartingOnLaunch) ? .display : nil
        case .control:
            return profile.isReadyToBoot ? .control : nil
        }
    }

    /// Briefly suppresses `applicationShouldTerminateAfterLastWindowClosed` while swapping
    /// between independent fixed-size scenes (`setup`, `control`, `display`).
    public func beginWindowTransition() {
        isTransitioningWindows = true
        windowTransitionResetTask?.cancel()
        windowTransitionResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.isTransitioningWindows = false
        }
    }

    /// Opens the appropriate primary scene when the user clicks the Dock icon with no visible windows.
    public func reopenPrimaryWindow() {
        if runState.isActive || isUpgradingRuntime {
            onRequestOpenDisplayWindow?()
        } else if profile.isReadyToBoot {
            onRequestOpenControlWindow?()
        } else {
            onRequestOpenSetupWindow?()
        }
    }

    // MARK: - Installed Firmware & Quiet Display Summaries

    public func refreshInstalledFirmware() {
        guard profile.rootfsExists else {
            installedFirmware = nil
            preloadManager.updateFirmwareVersion(nil)
            return
        }
        installedFirmware = OOBEBridge.installedFirmware(for: profile.containerDirectoryURL)
        preloadManager.updateFirmwareVersion(installedFirmware?.version)
    }

    public var installedFirmwareShortLabel: String {
        if let fw = installedFirmware, !fw.version.isEmpty {
            return "HarmonyOS \(fw.version)"
        }
        return L10n.tr("window.display.title")
    }

    public var installedFirmwareDetailLabel: String {
        if let fw = installedFirmware, !fw.version.isEmpty {
            if !fw.model.isEmpty {
                return "HarmonyOS \(fw.version) (\(fw.model))"
            }
            return "HarmonyOS \(fw.version)"
        }
        if profile.rootfsExists {
            return L10n.tr("settings.system.installedUnknownVersion")
        }
        return L10n.tr("settings.system.notInstalled")
    }

    /// Single quiet human subtitle shown on the compact Control Window.
    public var controlWindowSubtitle: String {
        guard profile.isReadyToBoot else {
            return L10n.tr("control.subtitle.notConfigured")
        }
        let versionPart = installedFirmwareShortLabel
        if isUpgradingRuntime && runState != .stopping {
            return L10n.fmt("control.subtitle.stateAndVersion", L10n.tr("overlay.upgrading.shortTitle"), versionPart)
        }
        if runState.isActive || runState == .stopping {
            return L10n.fmt("control.subtitle.stateAndVersion", runState.label, versionPart)
        }
        if let usage = diskUsage {
            return L10n.fmt("control.subtitle.versionAndDisk", versionPart, usage.formattedAllocated)
        }
        return versionPart
    }

    // MARK: - Onboarding & Recovery Convenience

    public var bootSerialLogURL: URL {
        profile.bootSerialLogURL
    }

    public var bootSerialLogExists: Bool {
        FileManager.default.fileExists(atPath: bootSerialLogURL.path)
    }

    public var canRetryWithMoltenVK: Bool {
        profile.enableHardwareGPU && profile.vulkanBackend == .kosmickrisp && lastErrorIsGPURelated
    }

    public var canRepairSystemDisk: Bool {
        profile.rootfsExists && !runState.isActive && !isAnyMaintenanceBusy && lastErrorIsDiskRelated
    }

    public var canRepairAndRetryTrim: Bool {
        diskOperationErrorIsFilesystemCheck
            && lastDiskOperationWasTrim
            && profile.rootfsExists
            && !runState.isActive
            && !isAnyMaintenanceBusy
    }

    /// Computes realistic, monotonically paced boot progress for `DisplayWindowView`.
    public func currentPacedBootProgress(at date: Date = Date()) -> Double {
        if isUpgradingRuntime {
            return max(0.04, min(0.95, runtimeUpgradeProgress))
        }
        let elapsed = bootWaitingPhaseEnteredAt.map { max(0.0, date.timeIntervalSince($0)) } ?? 0.0
        return OOBEBridge.pacedBootProgress(
            phase: bootPhase,
            secondsInWaitingPhase: elapsed,
            hasReceivedFirstFrame: hasRenderedFirstFrame
        )
    }

    /// Prompts before shutting down an active MateBook Pro VM when `confirmBeforeShutdown` is on.
    /// Returns `true` to proceed with closing/quitting, or `false` to abort with zero interruption.
    public func confirmShutdownIfNeeded(reason: ShutdownConfirmationReason) -> Bool {
        guard runState.isActive else { return true }
        guard profile.confirmBeforeShutdown else { return true }
        if hasConfirmedCurrentShutdown { return true }
        guard !isShowingShutdownConfirmation else { return false }

        isShowingShutdownConfirmation = true
        defer { isShowingShutdownConfirmation = false }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("confirm.shutdown.title")
        alert.informativeText = reason == .quitApp
            ? L10n.tr("confirm.shutdown.quitMessage")
            : L10n.tr("confirm.shutdown.closeMessage")
        alert.addButton(withTitle: L10n.tr("confirm.shutdown.confirm"))
        let cancelButton = alert.addButton(withTitle: L10n.tr("common.cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L10n.tr("confirm.shutdown.dontAskAgain")
        if let appIcon = NSApplication.shared.applicationIconImage, appIcon.isValid {
            alert.icon = appIcon
        }

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if alert.suppressionButton?.state == .on {
                profile.confirmBeforeShutdown = false
            }
            hasConfirmedCurrentShutdown = true
            return true
        }
        return false
    }

    /// Opens an `NSSavePanel` and exports a PII-sanitized diagnostics `.zip` off-main-thread,
    /// revealing the resulting archive in Finder on completion.
    public func exportDiagnosticsReport() {
        guard !isExportingDiagnostics else { return }
        let panel = NSSavePanel()
        panel.title = L10n.tr("diagnostics.panel.title")
        panel.nameFieldStringValue = OOBEBridge.defaultDiagnosticsFilename()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        isExportingDiagnostics = true
        diagnosticsExportMessage = nil
        diagnosticsExportError = nil

        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.3.0"
        let lastError: String?
        if let metalErr = displayMetalError {
            lastError = metalErr
        } else if case .error(let errText) = runState {
            lastError = errText
        } else if let diskErr = diskOperationError {
            lastError = diskErr
        } else if let fwErr = firmwareUpdateError {
            lastError = fwErr
        } else {
            lastError = nil
        }

        let profileSummary: [String: String] = [
            "containerName": profile.name,
            "cpuCount": "\(profile.cpuCount)",
            "memoryMB": "\(profile.memoryMB)",
            "hardwareGPU": profile.enableHardwareGPU ? "true" : "false",
            "vulkanBackend": profile.vulkanBackend.rawValue,
            "gpuSharedMemoryMB": "\(profile.gpuSharedMemoryMB)",
            "videoToolbox": profile.enableVideoToolbox ? "true" : "false",
            "resolution": "\(profile.width)x\(profile.height)",
            "effectiveBootResolution": "\(profile.effectiveBootWidth)x\(profile.effectiveBootHeight)",
            "retinaHiDPI": profile.enableRetinaHiDPI ? "true" : "false",
            "dpi": "\(profile.effectiveDPI)",
            "refreshHz": "\(profile.refreshHz)",
            "edrEnabled": profile.enableEDR ? "true" : "false",
            "networkMode": profile.networkMode.rawValue,
            "audio": profile.enableAudio ? "true" : "false",
            "clipboard": profile.enableClipboard ? "true" : "false",
            "sideload": profile.enableSideload ? "true" : "false",
            "dataDirectory": profile.resolvedDataDirectoryURL.path,
            "containerDirectory": profile.containerDirectoryURL.path,
        ]

        let input = OOBEDiagnosticsExportInput(
            appVersion: appVersion,
            containerDirectoryURL: profile.containerDirectoryURL,
            dataDirectoryURL: profile.resolvedDataDirectoryURL,
            rootfsDiskURL: profile.rootfsDiskPath.isEmpty ? nil : URL(fileURLWithPath: profile.rootfsDiskPath),
            serialLogURL: bootSerialLogExists ? bootSerialLogURL : nil,
            profileSummary: profileSummary,
            runtimeManifest: OOBEBridge.discoverBundledRuntime()?.manifest,
            installedFirmware: installedFirmware,
            lastError: lastError,
            runStateLabel: runState.label
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                Result { try OOBEBridge.exportDiagnostics(input: input, to: destinationURL) }
            }.value
            self.isExportingDiagnostics = false
            switch result {
            case .success(let savedURL):
                self.diagnosticsExportMessage = L10n.fmt("diagnostics.export.succeeded", savedURL.lastPathComponent)
                NSWorkspace.shared.activateFileViewerSelecting([savedURL])
            case .failure(let error):
                self.diagnosticsExportError = L10n.fmt("diagnostics.export.failed", error.localizedDescription)
            }
        }
    }

    public func revealBootLogInFinder() {
        let logURL = bootSerialLogURL
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([logURL])
        } else {
            let dir = profile.containerDirectoryURL
            if FileManager.default.fileExists(atPath: dir.path) {
                NSWorkspace.shared.open(dir)
            }
        }
    }

    public func revealDataDirectoryInFinder() {
        let url = profile.resolvedDataDirectoryURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            }
        }
    }

    public func openSharedFolderInFinder() {
        guard !profile.sharedFolderPath.isEmpty else { return }
        let url = URL(fileURLWithPath: profile.sharedFolderPath)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    public func retryWithMoltenVK() {
        guard !runState.isActive else { return }
        profile.vulkanBackend = .moltenvk
        clearErrorDiagnostics()
        startVM()
    }

    public func handleMetalSurfaceFailure(_ message: String) {
        displayMetalError = message
        lastErrorIsGPURelated = true
    }

    public func clearErrorDiagnostics() {
        lastBootFailureKind = nil
        lastErrorIsGPURelated = false
        lastErrorIsDiskRelated = false
        displayMetalError = nil
        if case .error = runState {
            runState = .stopped
        }
    }

    // MARK: - macOS Privacy Permissions & Host Network Telemetry

    public var isLocationAuthorized: Bool {
        HostLocationMonitor.isAuthorizedStatus(locationAuthStatus)
    }

    public var consumerNetworkSummary: String {
        guard profile.networkMode == .nat else {
            return L10n.tr("network.summary.offline")
        }
        guard profile.syncNetwork else {
            return L10n.tr("status.network.sharedConnected")
        }
        let snap = currentNetworkSnapshot
        guard snap.connected != 0 else {
            return L10n.tr("network.summary.offline")
        }
        switch snap.kind {
        case .wifi:
            if snap.hasRealSSID {
                return snap.speed > 0
                    ? L10n.fmt("status.network.wifiNamedSpeed", snap.ssid, snap.speed)
                    : snap.ssid
            }
            return snap.speed > 0
                ? L10n.fmt("status.network.wifiGenericSpeed", snap.speed)
                : L10n.tr("status.network.wifiGeneric")
        case .ethernet:
            return snap.speed > 0
                ? L10n.fmt("network.summary.ethernet", max(100, snap.speed))
                : L10n.tr("status.network.ethernetGeneric")
        case .offline:
            return L10n.tr("network.summary.offline")
        }
    }

    public var networkStatusSummary: String {
        guard profile.networkMode == .nat else {
            return L10n.tr("network.summary.offline")
        }
        let snap = currentNetworkSnapshot
        guard snap.connected != 0 else {
            return L10n.tr("network.summary.offline")
        }
        switch snap.kind {
        case .wifi:
            if snap.hasRealSSID {
                return L10n.fmt("network.summary.wifi", snap.ssid, snap.rssi, snap.bandLabel, snap.speed)
            }
            return L10n.fmt("network.summary.wifiNeedLocation", snap.ssid, snap.rssi, snap.bandLabel, snap.speed)
        case .ethernet:
            return L10n.fmt("network.summary.ethernet", max(100, snap.speed))
        case .offline:
            return L10n.tr("network.summary.offline")
        }
    }

    public func refreshSystemPermissions() {
        cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
        microphoneAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        locationAuthStatus = locationMonitor.refreshAuthorizationStatus()
        if systemMonitorHub == nil {
            previewNetworkMonitor.setVMNetworkAllowed(profile.networkMode == .nat)
            previewNetworkMonitor.refreshNow(force: true)
        } else {
            systemMonitorHub?.refreshNetworkNow(force: true)
        }
    }

    public func requestCameraPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraAuthStatus = status
        guard status == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
                if self.profile.enableCamera {
                    self.vm?.setCameraEnabled(true)
                }
            }
        }
    }

    public func requestMicrophonePermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        microphoneAuthStatus = status
        guard status == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.microphoneAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            }
        }
    }

    public func requestLocationPermission() {
        locationAuthStatus = locationMonitor.refreshAuthorizationStatus()
        guard HostLocationMonitor.locationServicesEnabled else {
            openLocationPrivacySettings()
            return
        }
        if locationAuthStatus == .notDetermined {
            locationMonitor.requestAuthorizationIfNeeded()
        } else if isLocationAuthorized {
            if systemMonitorHub == nil {
                previewNetworkMonitor.refreshNow(force: true)
            } else {
                systemMonitorHub?.refreshNetworkNow(force: true)
            }
        } else {
            openLocationPrivacySettings()
        }
    }

    public func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openLocationPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - USB Passthrough Controls

    public func attachUSBAccessory(_ item: USBAccessoryItem) {
        guard let instance = vm, runState == .running, !usbBusyAccessoryIDs.contains(item.id) else { return }
        usbPassthroughError = nil
        usbBusyAccessoryIDs.insert(item.id)
        let regID = item.id
        usbManager.attach(registryID: regID, to: instance) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.usbBusyAccessoryIDs.remove(regID)
                if case .failure(let error) = result {
                    self.usbPassthroughError = error.localizedDescription
                }
            }
        }
    }

    public func toggleUSBAccessoryAttachment(_ item: USBAccessoryItem) {
        guard let instance = vm, runState == .running, !usbBusyAccessoryIDs.contains(item.id) else { return }
        usbPassthroughError = nil
        if item.isAttached {
            usbBusyAccessoryIDs.insert(item.id)
            let regID = item.id
            usbManager.detach(registryID: regID, from: instance) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.usbBusyAccessoryIDs.remove(regID)
                    if case .failure(let error) = result {
                        self.usbPassthroughError = error.localizedDescription
                    }
                }
            }
        } else {
            attachUSBAccessory(item)
        }
    }

    // MARK: - Firmware Update Check & Transactional Upgrade

    public func checkForFirmwareUpdates() {
        guard !isCheckingFirmwareUpdates && !isUpgradingFirmware else { return }
        isCheckingFirmwareUpdates = true
        firmwareUpdateError = nil
        firmwareUpgradeSuccessMessage = nil
        let containerDir = profile.containerDirectoryURL
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await OOBEBridge.checkForFirmwareUpdates(containerDir: containerDir)
            self.isCheckingFirmwareUpdates = false
            self.firmwareUpdateCheckResult = result
            self.refreshInstalledFirmware()
        }
    }

    public func chooseLocalFirmwareForUpgrade() {
        guard !runState.isActive && !isAnyMaintenanceBusy else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.tr("settings.system.chooseLocalPackage.title")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        firmwareUpdateError = nil
        firmwareUpgradeSuccessMessage = nil
        let currentInstalled = installedFirmware
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result: Result<OOBEFirmwareUpgradeCandidate, Error> = await Task.detached(priority: .userInitiated) {
                Result { try OOBEBridge.inspectUpgradeCandidate(zipURL: url, installed: currentInstalled) }
            }.value
            switch result {
            case .success(let candidate):
                self.pendingLocalUpgradeCandidate = candidate
            case .failure(let error):
                self.pendingLocalUpgradeCandidate = nil
                self.firmwareUpdateError = OOBEBridge.localizedFirmwareError(error)
            }
        }
    }

    public func startLocalFirmwareUpgrade(_ candidate: OOBEFirmwareUpgradeCandidate) {
        pendingLocalUpgradeCandidate = nil
        runFirmwareUpgrade(
            localZipURL: candidate.inspected.url,
            onlineEntry: nil,
            targetVersionFallback: candidate.inspected.version,
            targetVersionCodeFallback: candidate.inspected.versionCode,
            targetModelFallback: candidate.inspected.model
        )
    }

    public func startOnlineFirmwareUpgrade(_ entry: OOBEFirmwareCatalogEntry) {
        runFirmwareUpgrade(
            localZipURL: nil,
            onlineEntry: entry,
            targetVersionFallback: entry.version,
            targetVersionCodeFallback: entry.versionCode,
            targetModelFallback: entry.model
        )
    }

    public func cancelFirmwareUpgrade() {
        activeFirmwareDownloader?.cancel()
        activeFirmwareDownloader = nil
        firmwareUpgradeTask?.cancel()
        firmwareUpgradeTask = nil
        isUpgradingFirmware = false
        firmwareUpgradeProgress = 0.0
        firmwareUpgradeStatus = ""
    }

    private func runFirmwareUpgrade(
        localZipURL: URL?,
        onlineEntry: OOBEFirmwareCatalogEntry?,
        targetVersionFallback: String,
        targetVersionCodeFallback: String,
        targetModelFallback: String
    ) {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        guard profile.rootfsExists else {
            firmwareUpdateError = OOBEBridge.localizedDiskError(DiskImageError.fileNotFound(profile.rootfsDiskPath))
            return
        }
        guard let runtime = OOBEBridge.discoverBundledRuntime(), runtime.supportsProvisioning else {
            firmwareUpdateError = OOBEBridge.localizedMaintenanceError(MaintenanceError.runtimeMissingProvisioningSupport)
            return
        }

        isUpgradingFirmware = true
        firmwareUpgradeProgress = 0.0
        firmwareUpdateError = nil
        firmwareUpgradeSuccessMessage = nil
        firmwareUpgradeStatus = L10n.tr("settings.system.upgrade.preparing")

        let rootfsURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let containerDir = profile.containerDirectoryURL
        let dataRoot = profile.resolvedDataDirectoryURL

        firmwareUpgradeTask?.cancel()
        firmwareUpgradeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let zipURL: URL
                let deleteZipAfter: Bool
                if let entry = onlineEntry {
                    let remoteURL = try OOBEBridge.validateHOTAURL(entry.url)
                    let firmwareDir = dataRoot.appendingPathComponent("firmware").appendingPathComponent(entry.id)
                    let destURL = firmwareDir.appendingPathComponent("update_full_base.zip")
                    let downloader = OOBEBridge.makeFirmwareDownloader()
                    self.activeFirmwareDownloader = downloader
                    self.firmwareUpgradeStatus = L10n.tr("settings.system.upgrade.downloading")
                    zipURL = try await downloader.download(
                        url: remoteURL,
                        expectedBytes: entry.expectedBytes > 0 ? entry.expectedBytes : nil,
                        destinationURL: destURL
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.isUpgradingFirmware else { return }
                            self.firmwareUpgradeProgress = progress.fractionCompleted * 0.5
                            self.firmwareUpgradeStatus = L10n.fmt(
                                "settings.system.upgrade.downloadingProgress",
                                OOBEFormatters.byteCount(progress.bytesDownloaded),
                                OOBEFormatters.byteCount(max(progress.totalBytes, entry.expectedBytes)),
                                OOBEFormatters.speed(progress.bytesPerSecond)
                            )
                        }
                    }
                    self.activeFirmwareDownloader = nil
                    deleteZipAfter = true
                } else if let localZipURL {
                    zipURL = localZipURL
                    deleteZipAfter = false
                } else {
                    throw FirmwareError.invalidArchive(L10n.tr("error.firmware.fileNotFound"))
                }

                let baseProgress = onlineEntry != nil ? 0.5 : 0.05
                let span = 1.0 - baseProgress
                self.firmwareUpgradeStatus = L10n.tr("settings.system.upgrade.installing")

                let result = try await OOBEBridge.upgradeFirmware(
                    zipURL: zipURL,
                    rootfsURL: rootfsURL,
                    containerDir: containerDir,
                    runtimeBundle: runtime,
                    includeLLM: false,
                    deleteZipAfter: deleteZipAfter
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.isUpgradingFirmware else { return }
                        let frac = Double(max(0, min(100, progress.percent))) / 100.0
                        self.firmwareUpgradeProgress = min(0.99, baseProgress + frac * span)
                        if !progress.detail.isEmpty {
                            self.firmwareUpgradeStatus = progress.detail
                        }
                    }
                }

                guard result.ok else {
                    throw MaintenanceError.operationFailed(
                        op: "upgrade-firmware",
                        detail: result.error.isEmpty ? L10n.tr("settings.system.upgrade.failed") : result.error
                    )
                }

                if let rtVer = result.runtimeVersion ?? runtime.manifest?.runtimeVersion, !rtVer.isEmpty {
                    try? OOBEBridge.saveInstalledRuntimeVersion(rtVer, for: containerDir)
                }

                if OOBEBridge.installedFirmware(for: containerDir) == nil, !targetVersionFallback.isEmpty {
                    let iso = ISO8601DateFormatter().string(from: Date())
                    let info = OOBEInstalledFirmwareInfo(
                        model: targetModelFallback.isEmpty ? "HAD-W24" : targetModelFallback,
                        version: targetVersionFallback,
                        versionCode: targetVersionCodeFallback,
                        updatedAt: iso
                    )
                    try? OOBEBridge.saveInstalledFirmware(info, for: containerDir)
                }

                self.refreshInstalledFirmware()
                self.refreshDiskUsage()
                self.firmwareUpgradeProgress = 1.0
                self.isUpgradingFirmware = false
                self.firmwareUpgradeTask = nil
                self.firmwareUpdateCheckResult = .upToDate(installed: self.installedFirmware)
                self.firmwareUpgradeSuccessMessage = L10n.fmt(
                    "settings.system.upgrade.succeeded",
                    self.installedFirmwareShortLabel
                )
            } catch is CancellationError {
                self.activeFirmwareDownloader = nil
                self.firmwareUpgradeTask = nil
                self.isUpgradingFirmware = false
                self.firmwareUpgradeStatus = ""
            } catch let fwErr as FirmwareError where fwErr == .cancelled {
                self.activeFirmwareDownloader = nil
                self.firmwareUpgradeTask = nil
                self.isUpgradingFirmware = false
                self.firmwareUpgradeStatus = ""
            } catch let maintErr as MaintenanceError where maintErr == .cancelled {
                self.activeFirmwareDownloader = nil
                self.firmwareUpgradeTask = nil
                self.isUpgradingFirmware = false
                self.firmwareUpgradeStatus = ""
            } catch {
                self.activeFirmwareDownloader = nil
                self.firmwareUpgradeTask = nil
                self.isUpgradingFirmware = false
                self.firmwareUpgradeStatus = ""
                self.firmwareUpdateError = OOBEBridge.localizedFirmwareError(error)
            }
        }
    }

    // MARK: - Opaque Data Directory Switch & Migration

    @discardableResult
    public func chooseExistingDataDirectory() -> Bool {
        guard !runState.isActive && !isAnyMaintenanceBusy else { return false }
        let panel = NSOpenPanel()
        panel.title = L10n.tr("panel.dataFolder.title")
        panel.message = L10n.tr("panel.dataFolder.message")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !profile.dataDirectoryPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: profile.dataDirectoryPath).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return switchExistingDataDirectory(to: url)
    }

    @discardableResult
    public func switchExistingDataDirectory(to url: URL) -> Bool {
        dataDirectoryError = nil
        dataDirectoryStatusMessage = nil
        do {
            let summary = try OOBEBridge.inspectExistingDataDirectory(url)
            var updated = profile
            updated.applyDataDirectory(summary.rootURL, preferredContainerName: summary.containerName)
            profile = updated
            clearErrorDiagnostics()
            refreshDiskUsage()
            refreshInstalledFirmware()
            dataDirectoryStatusMessage = L10n.fmt("store.status.loadedDataFolder", summary.rootURL.lastPathComponent)
            lastStatusMessage = dataDirectoryStatusMessage ?? L10n.tr("store.status.ready")
            return profile.isReadyToBoot
        } catch {
            let localized = OOBEBridge.localizedDataDirectoryError(error)
            dataDirectoryError = localized
            return false
        }
    }

    public func chooseDestinationAndMigrateDataDirectory() {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.tr("settings.storage.migrate.panelTitle")
        panel.message = L10n.tr("settings.storage.migrate.panelMessage")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = profile.resolvedDataDirectoryURL.deletingLastPathComponent()
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        migrateDataDirectory(to: destination)
    }

    public func migrateDataDirectory(to destinationURL: URL) {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        let sourceURL = profile.resolvedDataDirectoryURL
        let currentContainerName = profile.name

        isMigratingData = true
        dataMigrationProgress = OOBEDataMigrationProgress(phase: "preparing", fractionCompleted: 0, bytesCopied: 0, totalBytes: 0)
        dataDirectoryError = nil
        dataDirectoryStatusMessage = nil

        dataMigrationTask?.cancel()
        dataMigrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let movedRoot = try await OOBEBridge.migrateDataDirectory(
                    from: sourceURL,
                    to: destinationURL
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.dataMigrationProgress = progress
                    }
                }
                var updated = self.profile
                updated.applyDataDirectory(movedRoot, preferredContainerName: currentContainerName)
                self.profile = updated
                self.isMigratingData = false
                self.dataMigrationProgress = nil
                self.dataMigrationTask = nil
                self.dataDirectoryStatusMessage = L10n.tr("settings.storage.migrate.succeeded")
                self.refreshDiskUsage()
                self.refreshInstalledFirmware()
            } catch is CancellationError {
                self.isMigratingData = false
                self.dataMigrationProgress = nil
                self.dataMigrationTask = nil
            } catch {
                self.isMigratingData = false
                self.dataMigrationProgress = nil
                self.dataMigrationTask = nil
                self.dataDirectoryError = OOBEBridge.localizedDataDirectoryError(error)
            }
        }
    }

    public func cancelDataMigration() {
        dataMigrationTask?.cancel()
        dataMigrationTask = nil
        isMigratingData = false
        dataMigrationProgress = nil
    }

    // MARK: - Storage Inspection, TRIM, Expand, Repair, Reset & Reinstall

    public func refreshDiskUsage() {
        guard !profile.rootfsDiskPath.isEmpty else {
            diskUsage = nil
            hasFactoryBaseImage = false
            return
        }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        diskUsage = try? DiskImageManager.inspect(at: diskURL)
        let baseURL = DiskImageManager.factoryBaseURL(for: diskURL)
        hasFactoryBaseImage = FileManager.default.fileExists(atPath: baseURL.path)
            && baseURL.standardizedFileURL.path != diskURL.standardizedFileURL.path
    }

    public func reclaimUnusedDiskSpace() {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        guard profile.rootfsExists else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let runtimeBundle = OOBEBridge.discoverBundledRuntime()
        diskOperationInProgress = true
        diskOperationError = nil
        diskOperationErrorIsFilesystemCheck = false
        lastDiskOperationWasTrim = true
        diskSuccessMessage = nil
        diskOperationStatus = L10n.tr("store.disk.stage.trimming")

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await OOBEBridge.reclaimUnusedSpace(
                    diskURL: diskURL,
                    runtimeBundle: runtimeBundle
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.diskOperationStatus = stage.localizedDescription
                    }
                }
                self.diskUsage = result.updatedUsage
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationErrorIsFilesystemCheck = false
                if result.reclaimedBytes >= 1_000_000 {
                    self.diskSuccessMessage = L10n.fmt(
                        "store.disk.trimReclaimed",
                        OOBEFormatters.byteCount(result.reclaimedBytes)
                    )
                } else {
                    self.diskSuccessMessage = L10n.tr("store.disk.trimAlreadyCompact")
                }
                self.lastStatusMessage = self.diskSuccessMessage ?? L10n.tr("store.status.ready")
            } catch {
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationError = OOBEBridge.localizedDiskError(error)
                self.diskOperationErrorIsFilesystemCheck = OOBEBridge.isFilesystemCheckFailure(error)
            }
        }
    }

    /// Self-healing recovery: runs offline ext4 disk repair and immediately retries space reclamation.
    public func repairAndRetryReclaimSpace() {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        guard profile.rootfsExists else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let runtimeBundle = OOBEBridge.discoverBundledRuntime()
        diskOperationInProgress = true
        diskOperationError = nil
        diskOperationErrorIsFilesystemCheck = false
        lastDiskOperationWasTrim = true
        diskSuccessMessage = nil
        diskOperationStatus = OOBEDiskProgressStage.repairing.localizedDescription

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let repaired = try await OOBEBridge.repairDisk(
                    diskURL: diskURL,
                    runtimeBundle: runtimeBundle
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.diskOperationStatus = stage.localizedDescription
                    }
                }
                self.diskUsage = repaired
                self.diskOperationStatus = L10n.tr("store.disk.stage.trimming")

                let result = try await OOBEBridge.reclaimUnusedSpace(
                    diskURL: diskURL,
                    runtimeBundle: runtimeBundle
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.diskOperationStatus = stage.localizedDescription
                    }
                }
                self.diskUsage = result.updatedUsage
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationErrorIsFilesystemCheck = false
                if result.reclaimedBytes >= 1_000_000 {
                    self.diskSuccessMessage = L10n.fmt(
                        "store.disk.repairAndTrimReclaimed",
                        OOBEFormatters.byteCount(result.reclaimedBytes)
                    )
                } else {
                    self.diskSuccessMessage = L10n.tr("store.disk.repairAndTrimCompact")
                }
                self.lastStatusMessage = self.diskSuccessMessage ?? L10n.tr("store.status.ready")
            } catch {
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationError = OOBEBridge.localizedDiskError(error)
                self.diskOperationErrorIsFilesystemCheck = OOBEBridge.isFilesystemCheckFailure(error)
            }
        }
    }

    public func expandRootfsDisk(toGB targetGB: Int) {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let runtimeBundle = OOBEBridge.discoverBundledRuntime()
        diskOperationInProgress = true
        diskOperationError = nil
        diskOperationErrorIsFilesystemCheck = false
        lastDiskOperationWasTrim = false
        diskSuccessMessage = nil
        diskOperationStatus = L10n.fmt("store.disk.preparingExpand", targetGB)

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await OOBEBridge.expandDisk(
                    diskURL: diskURL,
                    toGB: targetGB,
                    runtimeBundle: runtimeBundle
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.diskOperationStatus = stage.localizedDescription
                    }
                }
                self.diskUsage = updated
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskSuccessMessage = L10n.fmt("store.disk.expandedTo", updated.formattedLogical)
                self.lastStatusMessage = self.diskSuccessMessage ?? L10n.tr("store.status.ready")
            } catch {
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationError = OOBEBridge.localizedDiskError(error)
            }
        }
    }

    public func repairRootfsDisk(
        autoStartOnSuccess: Bool = false,
        onAutoStarted: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        guard profile.rootfsExists else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let runtimeBundle = OOBEBridge.discoverBundledRuntime()
        diskOperationInProgress = true
        diskOperationError = nil
        diskOperationErrorIsFilesystemCheck = false
        lastDiskOperationWasTrim = false
        diskSuccessMessage = nil
        diskOperationStatus = OOBEDiskProgressStage.repairing.localizedDescription

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await OOBEBridge.repairDisk(
                    diskURL: diskURL,
                    runtimeBundle: runtimeBundle
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.diskOperationStatus = stage.localizedDescription
                    }
                }
                self.diskUsage = updated
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskSuccessMessage = L10n.tr("store.disk.repairDone")
                self.lastStatusMessage = self.diskSuccessMessage ?? L10n.tr("store.status.ready")
                self.lastErrorIsDiskRelated = false
                self.lastBootFailureKind = nil
                if case .error = self.runState {
                    self.runState = .stopped
                }
                if autoStartOnSuccess {
                    self.clearErrorDiagnostics()
                    self.startVM()
                    if self.runState.isActive || self.isUpgradingRuntime {
                        onAutoStarted?()
                    }
                }
            } catch {
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationError = OOBEBridge.localizedDiskError(error)
            }
        }
    }

    public func resetRootfsToFactoryBase() {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let saveURL = profile.saveStatePath.isEmpty ? nil : URL(fileURLWithPath: profile.saveStatePath)
        diskOperationInProgress = true
        diskOperationError = nil
        diskOperationErrorIsFilesystemCheck = false
        lastDiskOperationWasTrim = false
        diskSuccessMessage = nil
        diskOperationStatus = OOBEDiskProgressStage.cloningFactory.localizedDescription

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let updated = try DiskImageManager.resetToFactoryBase(diskURL: diskURL, saveStateURL: saveURL)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.appCenterRefreshTask?.cancel()
                    self.appCenterRefreshTask = nil
                    self.isRefreshingAppCenter = false
                    self.preloadManager.clearForFactoryReset()
                    self.appCenterNotice = nil
                    self.appCenterError = nil
                    self.diskUsage = updated
                    self.diskOperationInProgress = false
                    self.diskOperationStatus = ""
                    self.diskSuccessMessage = L10n.tr("store.disk.resetFactoryDone")
                    self.lastStatusMessage = self.diskSuccessMessage ?? L10n.tr("store.status.ready")
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.diskOperationInProgress = false
                    self.diskOperationStatus = ""
                    self.diskOperationError = OOBEBridge.localizedDiskError(error)
                }
            }
        }
    }

    /// Erases the installed HarmonyOS container images cleanly under the exclusive disk lock
    /// (preserving `Shared/`) and routes directly back to the independent Setup Window.
    public func eraseAndReinstall() {
        guard !runState.isActive && runState != .stopping && !isAnyMaintenanceBusy else { return }
        let fm = FileManager.default
        let containerDir = profile.containerDirectoryURL
        let rootfsURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let baseURL = DiskImageManager.factoryBaseURL(for: rootfsURL)

        appCenterRefreshTask?.cancel()
        appCenterRefreshTask = nil
        isRefreshingAppCenter = false
        preloadManager.clearForFactoryReset()
        appCenterNotice = nil
        appCenterError = nil

        diskOperationError = nil
        diskOperationErrorIsFilesystemCheck = false
        lastDiskOperationWasTrim = false
        diskSuccessMessage = nil

        do {
            try DiskImageManager.withExclusiveDiskLock(for: rootfsURL) {
                let filesToRemove: [URL] = [
                    rootfsURL,
                    baseURL,
                    containerDir.appendingPathComponent("vm.vzsave"),
                    containerDir.appendingPathComponent("firmware-version.json"),
                    containerDir.appendingPathComponent("runtime-version.json"),
                    containerDir.appendingPathComponent("container.json"),
                ]
                for file in filesToRemove where fm.fileExists(atPath: file.path) {
                    try fm.removeItem(at: file)
                }
                if !profile.saveStatePath.isEmpty {
                    let saveURL = URL(fileURLWithPath: profile.saveStatePath)
                    if fm.fileExists(atPath: saveURL.path) {
                        try fm.removeItem(at: saveURL)
                    }
                    let sidecar = VMSavedStateMetadata.sidecarURL(for: saveURL)
                    if fm.fileExists(atPath: sidecar.path) {
                        try fm.removeItem(at: sidecar)
                    }
                }
            }
        } catch {
            diskOperationError = OOBEBridge.localizedDiskError(error)
            return
        }

        clearErrorDiagnostics()
        firmwareUpdateCheckResult = nil
        firmwareUpgradeSuccessMessage = nil
        firmwareUpdateError = nil
        refreshDiskUsage()
        refreshInstalledFirmware()

        beginWindowTransition()
        onRequestOpenSetupWindow?()
        onRequestDismissControlWindow?()
    }

    public func attachMetalView(_ view: DisplayMetalView) {
        attachedMetalView = view
        displayMetalError = nil
        displayClosedByUser = false
        view.preferredFramesPerSecond = max(60, profile.refreshHz)
        view.autoResizeGuestDisplay = true
        view.rememberWindowState = profile.rememberWindowState
        view.enableRetinaHiDPI = profile.enableRetinaHiDPI
        view.enableEDR = profile.enableEDR
        OOBEBridge.configureMacEditShortcuts(on: view, enabled: profile.mapMacEditShortcuts)
        OOBEBridge.attachWindowCloseGuard(to: view) { [weak self] in
            guard let self else { return true }
            if self.isTerminating || self.isRebooting || self.isTransitioningWindows {
                return true
            }
            return self.confirmShutdownIfNeeded(reason: .closeWindow)
        }

        let bridge = inputBridge
        view.onInputPackets = { packets in
            bridge.sendInputPacketsAsync(packets)
        }
        view.onCommitText = { text in
            bridge.commitIMETextAsync(text)
        }
        view.onDisplayLinkVsync = { tsNs in
            bridge.emitExternalVsync(timestampNs: tsNs)
        }
        view.onDisplayResizeRequested = { [weak self] newGeometry in
            Task { @MainActor [weak self] in
                self?.handleDynamicResize(newGeometry)
            }
        }
        view.onDisplayCapabilitiesChanged = { [weak self] caps in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hostDisplayCapabilities = caps
                self.inputBridge.updateDisplayCapabilitiesAsync(caps)
            }
        }
        view.onFullScreenStateChanged = { [weak self] fullScreen in
            self?.isDisplayFullScreen = fullScreen
        }
        view.onWindowFramePersistRequested = { [weak self] frame in
            guard let self, self.profile.rememberWindowState else { return }
            DisplayWindowFrameStore.save(frame)
        }
        let initialCaps = view.refreshHostDisplayCapabilities()
        self.hostDisplayCapabilities = initialCaps
        self.inputBridge.updateDisplayCapabilitiesAsync(initialCaps)
        view.onWindowWillClose = { [weak self] in
            guard let self else { return }
            self.isDisplayFullScreen = false
            self.displayBridge.detachView()
            self.vm?.setExternalVsyncEnabled(false)
            if self.runState.isActive || self.isUpgradingRuntime {
                self.displayClosedByUser = true
                self.stopVM()
            }
        }
        let fallbackSize = NSSize(width: profile.width, height: profile.height)
        if profile.rememberWindowState, let savedFrame = DisplayWindowFrameStore.load() {
            view.configureRestoredWindowFrame(savedFrame, fallbackLogicalSize: fallbackSize)
        } else {
            view.configureInitialWindowContentSize(fallbackSize)
        }

        if let bootGeo = bootGeometry {
            view.setBootGeometry(bootGeo)
        }
        displayBridge.attachView(view)
        vm?.setExternalVsyncEnabled(true)
        view.claimResponderFocus()
    }

    public func toggleDisplayFullScreen() {
        attachedMetalView?.toggleFullScreen()
    }

    // MARK: - Path Pickers & MAC Address

    public func randomizeMACAddress() {
        profile.macAddress = ContainerProfile.randomLocallyAdministeredMAC()
    }

    public func browseDirectory(title: String, initialPath: String, assign: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: initialPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
    }

    public func chooseHAPPackageToSideload() {
        guard profile.enableSideload else {
            sideloadBanner = SideloadBanner(
                title: L10n.tr("sideload.disabled.title"),
                detail: L10n.tr("sideload.disabled.detailRestart"),
                isError: true
            )
            return
        }
        let panel = NSOpenPanel()
        panel.title = L10n.tr("panel.installApp.title")
        panel.message = L10n.tr("panel.installApp.message")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            _ = installLocalPackages(panel.urls)
        }
    }

    // MARK: - Standalone App Center & Preload Queue

    public var guestBootCompleted: Bool {
        runState == .running && preloadManager.isVMConnected && preloadManager.bootCompleted
    }

    public var guestBMSReady: Bool {
        runState == .running && preloadManager.isVMConnected && preloadManager.bmsReady
    }

    public var guestOOBECompleted: Bool {
        runState == .running
            && preloadManager.isVMConnected
            && preloadManager.bootCompleted
            && (preloadManager.oobeCompleted ?? true)
    }

    public var isGuestInOOBE: Bool {
        runState == .running && preloadManager.isWaitingForGuestOOBE
    }

    public var isGuestDesktopReady: Bool {
        runState == .running && preloadManager.isDesktopReady
    }

    public var guestAPIVersion: Int? {
        preloadManager.guestAPIVersion
    }

    public var canInstallAppCenterApps: Bool {
        isGuestDesktopReady && profile.enableSideload
    }

    /// Returns `nil` when `canInstallAppCenterApps` is true, or the exact blocking condition
    /// so UI surfaces can render accurate disabled tooltips without duplicating VM state logic.
    public var appCenterInstallUnavailableReason: AppCenterInstallUnavailableReason? {
        if !profile.enableSideload {
            return .sideloadDisabled
        }
        if isGuestDesktopReady {
            return nil
        }
        if isGuestInOOBE {
            return .guestInOOBE
        }
        if runState == .paused {
            return .vmPaused
        }
        if runState == .starting || isUpgradingRuntime || runState == .running {
            return .vmStarting
        }
        return .vmStopped
    }

    /// Returns `nil` when `canOpenInstalledApps` is true, or the exact blocking condition preventing launch.
    public var appCenterOpenUnavailableReason: AppCenterInstallUnavailableReason? {
        if canOpenInstalledApps {
            return nil
        }
        if !profile.enableSideload {
            return .sideloadDisabled
        }
        if isGuestInOOBE {
            return .guestInOOBE
        }
        if runState == .paused {
            return .vmPaused
        }
        if runState == .starting || isUpgradingRuntime || runState == .running {
            return .vmStarting
        }
        return .vmStopped
    }

    public var hasActivePreloadQueue: Bool {
        preloadManager.isWorking
            || !preloadManager.queuedBundles.isEmpty
            || !preloadManager.failedBundles.isEmpty
    }

    public var appCenterToolbarBadgeCount: Int {
        preloadManager.queuedBundles.count
            + preloadManager.failedBundles.count
            + preloadManager.updateAvailableCount
    }

    public var canOpenInstalledApps: Bool {
        profile.enableSideload && runState == .running && sideloadConnected && guestOOBECompleted
    }

    public var canUninstallInstalledApps: Bool {
        profile.enableSideload && runState == .running && sideloadConnected && guestBootCompleted
    }

    public var canInstallLocalPackagesNow: Bool {
        profile.enableSideload && runState == .running
    }

    public func openAppCenter() {
        onRequestOpenAppCenterWindow?()
    }

    public func handleAppCenterWindowAppeared() {
        if !hasPerformedInitialAppCenterRefresh {
            hasPerformedInitialAppCenterRefresh = true
            appCenterRefreshTask?.cancel()
            appCenterRefreshTask = Task { @MainActor [weak self] in
                await self?.refreshAppCenterInternal(userInitiated: false)
            }
        } else if guestBootCompleted {
            Task { @MainActor [weak self] in
                await self?.preloadManager.refreshInstalledVersions()
            }
        }
    }

    public func focusDisplayWindow() {
        guard runState.isActive || isUpgradingRuntime else { return }
        onRequestOpenDisplayWindow?()
    }

    public func startVMAndShowDisplay() {
        if runState.isActive || isUpgradingRuntime {
            onRequestOpenDisplayWindow?()
            return
        }
        guard !isAnyMaintenanceBusy && profile.isReadyToBoot else { return }
        startVM()
        if runState.isActive || isUpgradingRuntime {
            beginWindowTransition()
            onRequestOpenDisplayWindow?()
            onRequestDismissControlWindow?()
        }
    }

    /// Resumes a paused VM without toggling an already-running VM back to paused, and focuses the Display window.
    public func resumeVMAndShowDisplay() {
        guard runState == .paused else {
            if runState.isActive || isUpgradingRuntime {
                onRequestOpenDisplayWindow?()
            }
            return
        }
        guard let instance = vm else { return }
        do {
            try instance.resume()
            runState = .running
            lastStatusMessage = L10n.tr("store.status.resumed")
            appCenterError = nil
            onRequestOpenDisplayWindow?()
            attachedMetalView?.claimResponderFocus()
        } catch {
            lastStatusMessage = error.localizedDescription
            appCenterError = error.localizedDescription
        }
    }

    public func refreshAppCenter() async {
        hasPerformedInitialAppCenterRefresh = true
        await appCenterIconClient.clearNegativeCache()
        appCenterIconRefreshID &+= 1
        await refreshAppCenterInternal(userInitiated: true)
    }

    /// Synchronously returns an already-decoded App Center app icon from the non-observable
    /// memory cache without triggering whole-grid SwiftUI invalidations.
    public func cachedAppCenterIcon(for bundleName: String) -> NSImage? {
        appCenterIconMemoryCache.object(forKey: bundleName as NSString)
    }

    /// Asynchronously fetches (via `AppGalleryIconClient`) and decodes (off-main-thread via `ImageIO`
    /// downsampled to 256 px max) the official AppGallery icon for `bundleName`.
    ///
    /// Coalesces concurrent requests per bundle and self-heals corrupt disk cache entries without
    /// ever blocking the main thread or causing whole-grid re-renders.
    public func loadAppCenterIcon(for bundleName: String) async -> NSImage? {
        if let cached = cachedAppCenterIcon(for: bundleName) {
            return cached
        }
        if let existing = inFlightAppCenterIconLoads[bundleName] {
            return await existing.value
        }

        let client = appCenterIconClient
        let task = Task<NSImage?, Never> { @MainActor [weak self] in
            let cgImage: CGImage? = await Task.detached(priority: .utility) {
                guard let payload = await client.fetchIconData(for: bundleName) else {
                    return nil
                }
                if let decoded = Self.decodeIconCGImage(from: payload.data, maxPixelSize: 256) {
                    return decoded
                }
                if payload.fromDiskCache {
                    // Evict corrupt disk cache file and attempt one fresh remote fetch.
                    await client.invalidateCachedIcon(for: bundleName)
                    if let fresh = await client.fetchIconData(for: bundleName),
                       let decodedFresh = Self.decodeIconCGImage(from: fresh.data, maxPixelSize: 256)
                    {
                        return decodedFresh
                    }
                }
                await client.recordDecodeFailure(for: bundleName)
                return nil
            }.value

            guard let self else { return nil }
            self.inFlightAppCenterIconLoads.removeValue(forKey: bundleName)
            guard let cgImage else { return nil }

            let image = NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
            let cost = max(1, cgImage.bytesPerRow * cgImage.height)
            self.appCenterIconMemoryCache.setObject(image, forKey: bundleName as NSString, cost: cost)
            return image
        }

        inFlightAppCenterIconLoads[bundleName] = task
        return await task.value
    }

    /// Active Huawei AppGallery locale tag (`"zh_CN"` or `"en_US"`) matching App Center display localization.
    public static var activeAppGalleryLocale: String {
        let preferred = Bundle.preferredLocalizations(
            from: ["en", "zh-Hans"],
            forPreferences: Locale.preferredLanguages
        )
        return AppGalleryIconClient.normalizedLocaleIdentifier(preferred.first ?? "en")
    }

    /// Synchronously returns an already-cached AppGallery detail record from the non-observable
    /// memory cache without triggering disk I/O or whole-grid SwiftUI invalidations.
    public func cachedAppCenterDetail(for bundleName: String) -> AppGalleryAppDetail? {
        let key = AppCenterDetailCacheKey(bundleName: bundleName, locale: Self.activeAppGalleryLocale)
        return appCenterDetailMemoryCache[key]
    }

    /// Asynchronously fetches (via `AppGalleryIconClient` off the main thread) the rich AppGallery
    /// metadata and official screenshot descriptors for `bundleName`, coalescing concurrent callers.
    public func loadAppCenterDetail(for bundleName: String) async -> AppGalleryAppDetail? {
        let locale = Self.activeAppGalleryLocale
        let key = AppCenterDetailCacheKey(bundleName: bundleName, locale: locale)
        if let cached = appCenterDetailMemoryCache[key] {
            return cached
        }
        if let existing = inFlightAppCenterDetailLoads[key] {
            return await existing.value
        }

        let client = appCenterIconClient
        let task = Task<AppGalleryAppDetail?, Never> { @MainActor [weak self] in
            let detail = await client.appDetail(for: bundleName, localeIdentifier: locale)
            guard let self else { return nil }
            self.inFlightAppCenterDetailLoads.removeValue(forKey: key)
            if let detail {
                if self.appCenterDetailMemoryCache.count >= 64 {
                    self.appCenterDetailMemoryCache.removeAll(keepingCapacity: true)
                }
                self.appCenterDetailMemoryCache[key] = detail
            }
            return detail
        }

        inFlightAppCenterDetailLoads[key] = task
        return await task.value
    }

    /// Synchronously returns an already-decoded downsampled AppGallery screenshot from the
    /// non-observable memory cache without triggering disk I/O or main-thread decoding.
    public func cachedAppCenterScreenshot(for url: URL, maxPixelSize: Int) -> NSImage? {
        let clampedPx = max(64, min(4096, maxPixelSize))
        let cacheKey = "\(clampedPx)|\(url.absoluteString)" as NSString
        return appCenterScreenshotMemoryCache.object(forKey: cacheKey)
    }

    /// Asynchronously fetches (via `AppGalleryIconClient`) and decodes (off-main-thread via `ImageIO`
    /// downsampled to `maxPixelSize`) an official AppGallery screenshot, coalescing concurrent loads
    /// and evicting corrupt disk-cache files with a single fresh network retry.
    public func loadAppCenterScreenshot(for url: URL, maxPixelSize: Int) async -> NSImage? {
        let clampedPx = max(64, min(4096, maxPixelSize))
        if let cached = cachedAppCenterScreenshot(for: url, maxPixelSize: clampedPx) {
            return cached
        }

        let key = AppCenterScreenshotCacheKey(urlString: url.absoluteString, maxPixelSize: clampedPx)
        if let existing = inFlightAppCenterScreenshotLoads[key] {
            return await existing.value
        }

        let client = appCenterIconClient
        let task = Task<NSImage?, Never> { @MainActor [weak self] in
            let cgImage: CGImage? = await Task.detached(priority: .utility) {
                guard let payload = await client.fetchScreenshotPayload(for: url) else {
                    return nil
                }
                if let decoded = Self.decodeIconCGImage(from: payload.data, maxPixelSize: clampedPx) {
                    return decoded
                }
                if payload.fromDiskCache {
                    await client.invalidateCachedScreenshot(for: url)
                    if let fresh = await client.fetchScreenshotPayload(for: url),
                       let decodedFresh = Self.decodeIconCGImage(from: fresh.data, maxPixelSize: clampedPx)
                    {
                        return decodedFresh
                    }
                }
                await client.recordScreenshotDecodeFailure(for: url)
                return nil
            }.value

            guard let self else { return nil }
            self.inFlightAppCenterScreenshotLoads.removeValue(forKey: key)
            guard let cgImage else { return nil }

            let image = NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
            let cost = max(1, cgImage.bytesPerRow * cgImage.height)
            let memKey = "\(clampedPx)|\(url.absoluteString)" as NSString
            self.appCenterScreenshotMemoryCache.setObject(image, forKey: memKey, cost: cost)
            return image
        }

        inFlightAppCenterScreenshotLoads[key] = task
        return await task.value
    }

    private nonisolated static func decodeIconCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              cgImage.width > 0,
              cgImage.height > 0
        else {
            return nil
        }
        return cgImage
    }

    private func refreshAppCenterInternal(userInitiated: Bool) async {
        guard !isRefreshingAppCenter else { return }
        let targetManager = preloadManager
        isRefreshingAppCenter = true
        if userInitiated {
            appCenterError = nil
        }
        defer {
            if self.preloadManager === targetManager {
                isRefreshingAppCenter = false
            }
        }

        let result = await targetManager.refreshCatalog()
        guard !Task.isCancelled, self.preloadManager === targetManager else { return }

        if let result {
            appCenterCatalogSource = result.source
            reapplyAttachedLocalPreloadArchives()
            if userInitiated, let err = result.errorDescription, !err.isEmpty {
                appCenterError = err
            }
        } else if userInitiated, let err = targetManager.lastCatalogRefreshError, !err.isEmpty {
            appCenterError = err
        }

        if runState == .running && profile.enableSideload {
            if !targetManager.isVMConnected {
                attachActiveSideloadSessionToPreloadManager()
            }
            if let status = await targetManager.pollGuestStatusNow() {
                guard !Task.isCancelled, self.preloadManager === targetManager else { return }
                if status.isBootReady {
                    await targetManager.refreshInstalledVersions()
                }
            } else if guestBootCompleted {
                guard !Task.isCancelled, self.preloadManager === targetManager else { return }
                await targetManager.refreshInstalledVersions()
            }
        }
    }

    public func installPreloadApp(_ bundle: String) {
        guard canInstallAppCenterApps else { return }
        appCenterError = nil
        preloadManager.enqueue(bundle: bundle)
    }

    public func installPreloadApps(_ bundles: [String]) {
        guard canInstallAppCenterApps, !bundles.isEmpty else { return }
        appCenterError = nil
        preloadManager.enqueue(bundles: bundles)
    }

    public func cancelPreloadApp(_ bundle: String) {
        preloadManager.cancel(bundle: bundle)
    }

    public func retryPreloadApp(_ bundle: String) {
        guard canInstallAppCenterApps else { return }
        appCenterError = nil
        preloadManager.retry(bundle: bundle)
    }

    public func retryAllFailedPreloadApps() {
        guard canInstallAppCenterApps else { return }
        appCenterError = nil
        preloadManager.retryAllFailed()
    }

    public func clearFailedPreloadApps() {
        preloadManager.clearFailed()
    }

    public func hasLocalPreloadArchive(for app: PreloadAppDescriptor) -> Bool {
        preloadManager.localPackageURLs[app.packageIndex] != nil
    }

    public func localPreloadArchiveURL(for app: PreloadAppDescriptor) -> URL? {
        preloadManager.localPackageURLs[app.packageIndex]
    }

    public func chooseLocalPreloadArchive() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("appCenter.panel.localZip.title")
        panel.message = L10n.tr("appCenter.panel.localZip.message")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        for url in panel.urls {
            _ = attachLocalPreloadArchive(url: url)
        }
    }

    @discardableResult
    public func attachLocalPreloadArchive(url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        guard let packageIndex = PreloadCatalog.matchLocalPackage(at: standardized, in: preloadManager.catalogDocument) else {
            appCenterError = L10n.tr("appCenter.localZip.unmatchedError")
            return false
        }

        let currentMap = preloadManager.localPackageURLs
        let existingURLForSamePackage = currentMap[packageIndex]?.standardizedFileURL
        attachedLocalPreloadURLs.removeAll {
            $0.standardizedFileURL == standardized
                || (existingURLForSamePackage != nil && $0.standardizedFileURL == existingURLForSamePackage)
        }
        attachedLocalPreloadURLs.append(standardized)
        reapplyAttachedLocalPreloadArchives()

        let matchedCount = preloadManager.availableApps.filter { $0.packageIndex == packageIndex }.count
        appCenterError = nil
        appCenterNotice = L10n.fmt(
            "appCenter.localZip.matchedBanner",
            standardized.lastPathComponent,
            matchedCount
        )
        return true
    }

    public func detachLocalPreloadArchive(url: URL) {
        let standardized = url.standardizedFileURL
        attachedLocalPreloadURLs.removeAll { $0.standardizedFileURL == standardized }
        reapplyAttachedLocalPreloadArchives()
        if attachedLocalPreloadArchives.isEmpty {
            appCenterNotice = nil
        }
    }

    @discardableResult
    public func installLocalPackages(_ urls: [URL]) -> Bool {
        handleDroppedFileURLs(urls, mirrorToAppCenter: true)
    }

    @discardableResult
    public func handleAppCenterDroppedURLs(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        let zipURLs = urls.filter { $0.pathExtension.lowercased() == "zip" }
        let packageURLs = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == "hap" || ext == "hsp" || ext == "app"
        }

        var handled = false
        if !zipURLs.isEmpty {
            for zipURL in zipURLs {
                if attachLocalPreloadArchive(url: zipURL) {
                    handled = true
                }
            }
        }
        if !packageURLs.isEmpty {
            if handleDroppedFileURLs(packageURLs, mirrorToAppCenter: true) {
                handled = true
            }
        }
        if zipURLs.isEmpty && packageURLs.isEmpty {
            appCenterError = L10n.tr("sideload.unsupported.detail")
            return false
        }
        return handled
    }

    public func openInstalledApp(_ bundle: String) {
        guard canOpenInstalledApps,
              let session = vm?.activeSideloadSession,
              !busyAppCenterBundles.contains(bundle)
        else {
            return
        }
        let targetManager = preloadManager
        let displayName = targetManager.descriptor(for: bundle)?.displayName(for: Self.activeAppCenterLocale) ?? bundle
        appCenterError = nil
        busyAppCenterBundles.insert(bundle)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.busyAppCenterBundles.remove(bundle) }
            let result: Result<SideloadLaunchResult, Error> = await Task.detached(priority: .userInitiated) {
                Result { try session.launch(bundleName: bundle, abilityName: nil, timeoutSeconds: 30.0) }
            }.value
            guard self.preloadManager === targetManager else { return }
            switch result {
            case .success(let launchResult) where launchResult.ok:
                self.focusDisplayWindow()
            case .success(let launchResult):
                let detail = launchResult.error.isEmpty ? launchResult.aaOutput : launchResult.error
                self.appCenterError = L10n.fmt("appCenter.error.launchFailed", displayName, detail)
            case .failure(let error):
                self.appCenterError = L10n.fmt("appCenter.error.launchFailed", displayName, error.localizedDescription)
            }
        }
    }

    public func uninstallInstalledApp(_ bundle: String) {
        guard canUninstallInstalledApps,
              let session = vm?.activeSideloadSession,
              !busyAppCenterBundles.contains(bundle)
        else {
            return
        }
        let targetManager = preloadManager
        let displayName = targetManager.descriptor(for: bundle)?.displayName(for: Self.activeAppCenterLocale) ?? bundle
        appCenterError = nil
        appCenterNotice = nil
        busyAppCenterBundles.insert(bundle)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.busyAppCenterBundles.remove(bundle) }
            let result: Result<SideloadUninstallResult, Error> = await Task.detached(priority: .userInitiated) {
                Result { try session.uninstall(bundleName: bundle, timeoutSeconds: 60.0) }
            }.value
            guard self.preloadManager === targetManager else { return }
            switch result {
            case .success(let uninstallResult) where uninstallResult.ok:
                await targetManager.refreshInstalledVersions()
                guard self.preloadManager === targetManager else { return }
                self.appCenterNotice = L10n.fmt("appCenter.notice.uninstalled", displayName)
            case .success(let uninstallResult):
                let detail = uninstallResult.error.isEmpty ? uninstallResult.bmOutput : uninstallResult.error
                self.appCenterError = L10n.fmt("appCenter.error.uninstallFailed", displayName, detail)
            case .failure(let error):
                self.appCenterError = L10n.fmt("appCenter.error.uninstallFailed", displayName, error.localizedDescription)
            }
        }
    }

    private func reloadPreloadManagerIfNeeded() {
        let targetContainer = profile.containerDirectoryURL.standardizedFileURL
        let targetSideload = Self.resolvedSideloadDirectoryURL(for: profile).standardizedFileURL
        guard preloadManager.containerDirectory.standardizedFileURL != targetContainer
            || preloadManager.sideloadDirectory.standardizedFileURL != targetSideload
        else {
            preloadManager.updateFirmwareVersion(installedFirmware?.version)
            return
        }

        appCenterRefreshTask?.cancel()
        appCenterRefreshTask = nil
        isRefreshingAppCenter = false

        preloadManager.detachSession()

        let created = Self.makePreloadManager(for: profile, firmwareVersion: installedFirmware?.version)
        preloadManager = created.manager
        appCenterCatalogSource = created.source
        hasPerformedInitialAppCenterRefresh = false
        appCenterNotice = nil
        appCenterError = nil
        busyAppCenterBundles.removeAll()

        reapplyAttachedLocalPreloadArchives()

        if runState.isActive && profile.enableSideload {
            attachActiveSideloadSessionToPreloadManager()
        }
    }

    private static var activeAppCenterLocale: Locale {
        let preferred = Bundle.preferredLocalizations(
            from: ["en", "zh-Hans"],
            forPreferences: Locale.preferredLanguages
        )
        return Locale(identifier: preferred.first ?? "en")
    }

    private func reapplyAttachedLocalPreloadArchives() {
        let matched = preloadManager.setLocalPackageURLs(attachedLocalPreloadURLs)
        var items: [PreloadLocalArchiveMatch] = []
        items.reserveCapacity(matched.count)
        for index in matched.keys.sorted() {
            guard let url = matched[index] else { continue }
            let count = preloadManager.availableApps.filter { $0.packageIndex == index }.count
            items.append(
                PreloadLocalArchiveMatch(
                    packageIndex: index,
                    url: url,
                    archiveFilename: url.lastPathComponent,
                    matchedAppCount: count
                )
            )
        }
        attachedLocalPreloadArchives = items
    }

    private func attachActiveSideloadSessionToPreloadManager() {
        guard (runState == .running || runState == .paused),
              profile.enableSideload,
              let session = vm?.activeSideloadSession,
              let coordinator = sideloadCoordinator
        else {
            return
        }
        sideloadConnected = true
        preloadManager.attachSideloadSession(coordinator: coordinator, session: session)
    }

    private func handleSideloadClientDisconnected() {
        if let replacement = vm?.activeSideloadSession,
           replacement.isReady,
           let coordinator = sideloadCoordinator,
           runState.isActive
        {
            sideloadConnected = true
            preloadManager.attachSideloadSession(coordinator: coordinator, session: replacement)
        } else {
            sideloadConnected = false
            preloadManager.detachSession()
        }
    }

    private func confirmManualSideloadDuringOOBEIfNeeded() -> Bool {
        guard isGuestInOOBE else { return true }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.tr("appCenter.oobeManualWarning.title")
        alert.informativeText = L10n.tr("appCenter.oobeManualWarning.message")
        alert.addButton(withTitle: L10n.tr("appCenter.oobeManualWarning.installNow"))
        let cancelButton = alert.addButton(withTitle: L10n.tr("common.cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        if let appIcon = NSApplication.shared.applicationIconImage, appIcon.isValid {
            alert.icon = appIcon
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func resolvedSideloadDirectoryURL(for profile: ContainerProfile) -> URL {
        if !profile.sideloadDirPath.isEmpty {
            return URL(fileURLWithPath: profile.sideloadDirPath)
        }
        return profile.containerDirectoryURL.appendingPathComponent("sideload", isDirectory: true)
    }

    private static func makePreloadManager(
        for profile: ContainerProfile,
        firmwareVersion: String?
    ) -> (manager: PreloadInstallManager, source: PreloadCatalogRefreshResult.Source) {
        let containerDir = profile.containerDirectoryURL
        let sideloadDir = resolvedSideloadDirectoryURL(for: profile)
        let cacheDir = containerDir

        if let loaded = try? PreloadCatalog.loadNewestAvailable(cacheDir: cacheDir),
           let manager = try? PreloadInstallManager(
               containerDirectory: containerDir,
               sideloadDirectory: sideloadDir,
               catalogCacheDirectory: cacheDir,
               firmwareVersion: firmwareVersion,
               catalogDocument: loaded.document
           )
        {
            return (manager, loaded.source)
        }

        let emptyDoc = PreloadCatalogDocument(
            format: PreloadCatalog.supportedFormatVersion,
            made: 0,
            packages: [],
            apps: []
        )
        let fallback = try! PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogCacheDirectory: cacheDir,
            firmwareVersion: firmwareVersion,
            catalogDocument: emptyDoc
        )
        return (fallback, .bundled)
    }

    // MARK: - VM Lifecycle

    public func startVM() {
        guard !runState.isActive && !isUpgradingRuntime && !isAnyMaintenanceBusy else { return }
        guard profile.isReadyToBoot else {
            let msg = profile.missingPathsSummary ?? L10n.tr("store.status.selectValidPaths")
            runState = .error(msg)
            lastStatusMessage = msg
            return
        }

        clearErrorDiagnostics()
        displayClosedByUser = false
        profile.ensureDefaultSharedFolderIfNeeded()

        // Transparently auto-upgrade bundled guest runtime if this container tracks an older
        // version (never touches `.unknownLegacy` developer images automatically).
        if let bundled = OOBEBridge.discoverBundledRuntime(),
           bundled.supportsProvisioning,
           OOBEBridge.needsRuntimeUpgrade(containerDir: profile.containerDirectoryURL, bundled: bundled)
        {
            runAutomaticRuntimeUpgradeAndBoot(bundled: bundled)
            return
        }

        bootVirtualMachineNow()
    }

    private func runAutomaticRuntimeUpgradeAndBoot(bundled: OOBEGuestRuntimeBundle) {
        isUpgradingRuntime = true
        runtimeUpgradeProgress = 0.0
        runtimeUpgradeDetail = L10n.tr("overlay.upgrading.caption")
        runState = .starting
        lastStatusMessage = L10n.tr("overlay.upgrading.caption")

        let rootfsURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let containerDir = profile.containerDirectoryURL
        upgradeTask?.cancel()
        upgradeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await OOBEBridge.upgradeRuntime(
                    rootfsURL: rootfsURL,
                    containerDir: containerDir,
                    runtimeBundle: bundled
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.isUpgradingRuntime else { return }
                        self.runtimeUpgradeProgress = Double(max(0, min(100, progress.percent))) / 100.0
                        if !progress.detail.isEmpty {
                            self.runtimeUpgradeDetail = progress.detail
                        }
                    }
                }
                self.upgradeTask = nil
                if Task.isCancelled || self.runState == .stopping {
                    self.isUpgradingRuntime = false
                    self.runState = .stopped
                    self.lastStatusMessage = L10n.tr("store.status.stoppedCleanly")
                    self.drainStopCompletions()
                    return
                }
                guard result.ok else {
                    throw MaintenanceError.operationFailed(
                        op: "upgrade-runtime",
                        detail: result.error.isEmpty ? L10n.tr("overlay.upgrading.failed") : result.error
                    )
                }
                if let version = result.runtimeVersion ?? bundled.manifest?.runtimeVersion, !version.isEmpty {
                    try? OOBEBridge.saveInstalledRuntimeVersion(version, for: containerDir)
                }
                self.isUpgradingRuntime = false
                self.bootVirtualMachineNow()
            } catch is CancellationError {
                self.upgradeTask = nil
                self.isUpgradingRuntime = false
                self.runState = .stopped
                self.lastStatusMessage = L10n.tr("store.status.stoppedCleanly")
                self.drainStopCompletions()
            } catch let maintErr as MaintenanceError where maintErr == .cancelled {
                self.upgradeTask = nil
                self.isUpgradingRuntime = false
                self.runState = .stopped
                self.lastStatusMessage = L10n.tr("store.status.stoppedCleanly")
                self.drainStopCompletions()
            } catch {
                self.upgradeTask = nil
                self.isUpgradingRuntime = false
                if Task.isCancelled || self.runState == .stopping {
                    self.runState = .stopped
                    self.lastStatusMessage = L10n.tr("store.status.stoppedCleanly")
                    self.drainStopCompletions()
                    return
                }
                let msg = OOBEBridge.localizedMaintenanceError(error)
                self.runState = .error(msg)
                self.lastStatusMessage = msg
                self.classifyErrorForRecovery(message: msg)
                self.drainStopCompletions()
            }
        }
    }

    private func bootVirtualMachineNow() {
        cleanupResources(restartPreviewNetwork: false)

        let bootW = profile.effectiveBootWidth
        let bootH = profile.effectiveBootHeight
        let bootDPI = profile.effectiveDPI

        runState = .starting
        bootPhase = .startingVM
        bootWaitingPhaseEnteredAt = nil
        hasRenderedFirstFrame = false
        hasConfirmedCurrentShutdown = false
        vmStartTime = Date()
        userRequestedStop = false
        lastStatusMessage = L10n.tr("store.status.starting")
        displayBridge.resetCounters(width: bootW, height: bootH)
        performanceSampler.reset()
        telemetryTickCounter = 0
        cpuUsagePercent = 0.0
        memoryFootprintBytes = 0
        memoryUsageFraction = 0.0
        zeroCopyFrameCount = 0
        vsockCopyFrameCount = 0
        videoFramesDecoded = 0
        liveFPS = 0.0
        currentResolution = "\(bootW) × \(bootH)"
        activeDPI = bootDPI

        do {
            let macAddr = profile.macAddress

            let backend: VirglRendererBackend?
            if profile.enableHardwareGPU {
                do {
                    backend = try VirglRendererBackend(
                        vulkanBackend: profile.vulkanBackend.rawValue,
                        enableValidation: profile.enableVulkanValidation
                    )
                } catch {
                    lastErrorIsGPURelated = true
                    throw error
                }
            } else {
                backend = nil
            }
            self.virglBackend = backend

            let vkCmd = profile.enableHardwareGPU
                ? "macmony.vk_icd=/vendor/lib64/passthrough/libvulkan_virtio.so"
                : "macmony.vk_icd=/vendor/lib64/passthrough/libvulkan_lvp.so"
            let sharedRoCmd = (profile.sharedFolderExists && profile.sharedFolderReadOnly) ? " macmony.shared_ro=1" : ""
            let cmdline = "console=hvc0 rdinit=/init macmony.root=/dev/vda macmony.auto_trim=1 virtio_snd.pcm_buffer_ms=320 macmony.display_size=\(bootW)x\(bootH) macmony.dpi=\(bootDPI)\(sharedRoCmd) \(vkCmd)"

            let sideloadDirURL: URL?
            if profile.enableSideload && !profile.sideloadDirPath.isEmpty {
                let dirURL = URL(fileURLWithPath: profile.sideloadDirPath)
                let coordinator = SideloadCoordinator(sideloadDirectory: dirURL)
                try coordinator.prepareTrustBeforeBoot()
                self.sideloadCoordinator = coordinator
                sideloadDirURL = dirURL
            } else {
                self.sideloadCoordinator = nil
                sideloadDirURL = nil
            }

            var extraShares: [SharedDirectoryMount] = []
            if profile.sharedFolderExists {
                extraShares.append(
                    SharedDirectoryMount(
                        tag: "shared",
                        hostURL: URL(fileURLWithPath: profile.sharedFolderPath),
                        readOnly: profile.sharedFolderReadOnly
                    )
                )
            }

            let resolvedKernel = profile.resolvedKernelPath
            let resolvedInitrd = profile.resolvedInitrdPath

            let vmOptions = MacmonyVMOptions(
                kernelURL: URL(fileURLWithPath: resolvedKernel),
                initrdURL: resolvedInitrd.isEmpty ? nil : URL(fileURLWithPath: resolvedInitrd),
                commandLine: cmdline,
                cpuCount: profile.cpuCount,
                memorySizeBytes: UInt64(profile.memoryMB) * 1024 * 1024,
                sharedDirectories: extraShares,
                blockDevices: [BlockDeviceAttachment(imageURL: URL(fileURLWithPath: profile.rootfsDiskPath), readOnly: false)],
                sideloadDirectoryURL: sideloadDirURL,
                enableNATNetwork: profile.networkMode == .nat,
                attachDisconnectedNetworkDevice: true,
                macAddress: macAddr,
                machineIdentifierData: nil,
                enableAudio: profile.enableAudio,
                enableMicrophone: profile.enableMicrophone,
                enableCamera: profile.enableCamera,
                enableClipboard: profile.enableClipboard,
                enableVideoToolbox: profile.enableVideoToolbox,
                enableSideload: profile.enableSideload,
                enableSystemSync: true,
                enableUSBController: true,
                enableCustomVirtioGPU: profile.enableHardwareGPU,
                customVirtioGPUSharedMemoryBytes: UInt64(profile.gpuSharedMemoryMB) * 1024 * 1024
            )

            let geometry = DisplayGeometry(
                width: UInt32(bootW),
                height: UInt32(bootH),
                refreshHz: UInt32(profile.refreshHz),
                dpi: UInt32(bootDPI)
            )

            let serialLogURL = profile.bootSerialLogURL

            let initialCaps = attachedMetalView?.refreshHostDisplayCapabilities()
                ?? DisplayCapabilities.capture(from: NSScreen.main, enableEDR: profile.enableEDR)
            self.hostDisplayCapabilities = initialCaps

            let instance = try MacmonyVirtualMachine(
                options: vmOptions,
                displayGeometry: geometry,
                displayCapabilities: initialCaps,
                virtioGPUBackend: backend,
                serialLogURL: serialLogURL,
                echoSerialToStdout: false
            )
            self.vm = instance
            self.inputBridge.setVM(instance)

            self.bootPhaseSubscription = OOBEBridge.attachBootPhaseTracker(
                to: instance,
                serialLogURL: serialLogURL
            ) { [weak self] newPhase in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if newPhase > self.bootPhase {
                        self.bootPhase = newPhase
                    }
                    if newPhase >= .startingHarmonyOS && self.bootWaitingPhaseEnteredAt == nil {
                        self.bootWaitingPhaseEnteredAt = Date()
                    }
                }
            }

            let metalDevice = attachedMetalView?.device ?? defaultMetalDevice
            let dispBridge = displayBridge
            if attachedMetalView != nil {
                instance.setExternalVsyncEnabled(true)
            }

            instance.onDisplayHandshake = { [weak self] geo in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.bootGeometry == nil {
                        self.bootGeometry = geo
                        self.activeDPI = Int(geo.dpi)
                        self.attachedMetalView?.setBootGeometry(geo)
                    }
                    if self.bootPhase < .waitingFirstFrame {
                        self.bootPhase = .waitingFirstFrame
                    }
                    if self.bootWaitingPhaseEnteredAt == nil {
                        self.bootWaitingPhaseEnteredAt = Date()
                    }
                }
            }
            instance.onFrame = { frame in
                dispBridge.submitCPUFrame(frame)
            }
            instance.onResourceFrameAsync = { [weak instance] seq, resource, done in
                guard let gpuHost = instance?.virtioGPUHost else {
                    done()
                    return
                }
                let submittedAtNs = FrameProfiler.nowNs()
                let opaque = resource.format.isOpaqueFormat
                    || (resource.flags & DisplayWireProtocol.frameFlagOpaque) != 0
                if let texture = gpuHost.exportZeroCopyTexture(for: resource, device: metalDevice) {
                    dispBridge.submitTexture(
                        texture,
                        width: Int(resource.logicalWidth),
                        height: Int(resource.logicalHeight),
                        forceOpaqueAlpha: opaque,
                        edrGain: resource.edrGain,
                        colorSpace: resource.colorSpace,
                        submittedAtNs: submittedAtNs,
                        onSnapshotCompleted: done
                    )
                } else if let frame = gpuHost.captureZeroCopyFrame(for: resource, seq: seq) {
                    dispBridge.submitCPUFrame(frame, submittedAtNs: submittedAtNs)
                    done()
                } else {
                    done()
                }
            }
            instance.onCursorUpdate = { update in
                dispBridge.submitCursor(update)
            }
            instance.onInputClientConnected = { [weak self] _ in
                Task { @MainActor [weak self] in self?.inputConnected = true }
            }
            instance.onInputClientDisconnected = { [weak self] in
                Task { @MainActor [weak self] in self?.inputConnected = false }
            }
            if profile.enableClipboard {
                instance.onClipboardClientConnected = { [weak self] _ in
                    Task { @MainActor [weak self] in self?.clipboardConnected = true }
                }
                instance.onGuestClipboardText = { [weak self] text in
                    Task { @MainActor [weak self] in
                        self?.pasteboardSync?.applyGuestText(text)
                    }
                }
                instance.onHostClipboardRequested = {
                    NSPasteboard.general.string(forType: .string)
                }
                instance.onGuestClipboardImage = { [weak self] pngData in
                    Task { @MainActor [weak self] in
                        self?.pasteboardSync?.applyGuestImagePNG(pngData)
                    }
                }
                instance.onHostClipboardImageRequested = {
                    DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            HostPasteboardSynchronizer.readPasteboardPNG(from: .general)
                        }
                    }
                }
                instance.onGuestClipboardHTML = { [weak self] htmlPayload in
                    Task { @MainActor [weak self] in
                        self?.pasteboardSync?.applyGuestHTML(htmlPayload)
                    }
                }
                instance.onHostClipboardHTMLRequested = {
                    DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            HostPasteboardSynchronizer.readPasteboardHTML(from: .general)
                        }
                    }
                }
                let bridge = inputBridge
                let sync = HostPasteboardSynchronizer { content in
                    bridge.sendClipboardContentAsync(content)
                }
                sync.start()
                self.pasteboardSync = sync
            }
            instance.cameraService.onCaptureStateChanged = { [weak self] active in
                Task { @MainActor [weak self] in self?.cameraCapturing = active }
            }
            if profile.enableSideload {
                instance.onSideloadClientConnected = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.sideloadConnected = true
                        if self.vm?.activeSideloadSession?.isReady == true {
                            self.attachActiveSideloadSessionToPreloadManager()
                        }
                    }
                }
                instance.onSideloadClientReady = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.attachActiveSideloadSessionToPreloadManager()
                    }
                }
                instance.onSideloadClientDisconnected = { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.handleSideloadClientDisconnected()
                    }
                }
            }
            instance.onSystemSyncClientConnected = { [weak self] _ in
                Task { @MainActor [weak self] in self?.systemSyncConnected = true }
            }
            instance.onSystemSyncClientDisconnected = { [weak self] _ in
                Task { @MainActor [weak self] in self?.systemSyncConnected = false }
            }
            let hub = HostSystemMonitorHub(
                policy: profile.systemSyncPolicy,
                useCoreLocation: true,
                sharedLocationMonitor: locationMonitor
            )
            hub.onNetworkSnapshotChanged = { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.currentNetworkSnapshot != snap {
                        self.currentNetworkSnapshot = snap
                    }
                }
            }
            previewNetworkMonitor.stop()
            hub.attach(to: instance, vmNetworkAllowed: profile.networkMode == .nat)
            self.systemMonitorHub = hub

            let usbMgr = self.usbManager
            instance.onUSBPassthroughDeviceDisconnected = { device in
                usbMgr.handlePassthroughDeviceDisconnected(device)
            }
            instance.onVMStopped = { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.handleVMStopped(reason)
                }
            }

            try instance.start()

            runState = .running
            if bootPhase < .bootingKernel {
                bootPhase = .bootingKernel
            }
            lastStatusMessage = L10n.tr("store.status.running")
            if isStatusPopoverVisible {
                startTelemetryTimer()
            }
        } catch {
            cleanupResources()
            let msg = error.localizedDescription
            classifyErrorForRecovery(message: msg)
            runState = .error(msg)
            lastStatusMessage = msg
        }
    }

    public func stopVM(completion: (@MainActor @Sendable () -> Void)? = nil) {
        if let completion {
            pendingStopCompletions.append(completion)
        }

        if let activeUpgrade = upgradeTask, vm == nil {
            if runState != .stopping {
                userRequestedStop = true
                runState = .stopping
                lastStatusMessage = L10n.tr("store.status.shuttingDown")
                activeUpgrade.cancel()
            }
            return
        }

        guard let instance = vm else {
            runState = .stopped
            drainStopCompletions()
            return
        }
        guard runState != .stopping else { return }
        userRequestedStop = true
        runState = .stopping
        lastStatusMessage = L10n.tr("store.status.shuttingDown")
        attachedMetalView?.releaseAllPressedKeys()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            instance.stopGracefully(graceSeconds: 10.0)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.runState == .stopping {
                    self.handleVMStopped(.guestStoppedCleanly)
                }
            }
        }
    }

    public func togglePauseResume() {
        guard let instance = vm else { return }
        do {
            if runState == .running {
                attachedMetalView?.releaseAllPressedKeys()
                try instance.pause()
                runState = .paused
                lastStatusMessage = L10n.tr("store.status.paused")
            } else if runState == .paused {
                try instance.resume()
                runState = .running
                lastStatusMessage = L10n.tr("store.status.resumed")
                attachedMetalView?.claimResponderFocus()
            }
        } catch {
            lastStatusMessage = error.localizedDescription
        }
    }

    // MARK: - Sideloading & Finder Open-With

    public func handleExternalOpenURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let accepted = handleDroppedFileURLs(urls)
        if accepted && runState == .running {
            onRequestOpenDisplayWindow?()
        }
    }

    public func handleDroppedFileURLs(_ urls: [URL]) -> Bool {
        handleDroppedFileURLs(urls, mirrorToAppCenter: false)
    }

    private func publishSideloadBanner(_ banner: SideloadBanner, mirrorToAppCenter: Bool) {
        sideloadBanner = banner
        guard mirrorToAppCenter else { return }
        let combined: String
        if banner.detail.isEmpty {
            combined = banner.title
        } else {
            combined = "\(banner.title) — \(banner.detail)"
        }
        if banner.isError {
            appCenterNotice = nil
            appCenterError = combined
        } else {
            appCenterError = nil
            appCenterNotice = combined
        }
    }

    private func handleDroppedFileURLs(_ urls: [URL], mirrorToAppCenter: Bool) -> Bool {
        let supported = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == "hap" || ext == "hsp" || ext == "app"
        }
        guard let first = supported.first else {
            publishSideloadBanner(
                SideloadBanner(
                    title: L10n.tr("sideload.unsupported.title"),
                    detail: L10n.tr("sideload.unsupported.detail"),
                    isError: true
                ),
                mirrorToAppCenter: mirrorToAppCenter
            )
            return false
        }
        guard profile.enableSideload else {
            publishSideloadBanner(
                SideloadBanner(
                    title: L10n.tr("sideload.disabled.title"),
                    detail: L10n.tr("sideload.disabled.detail"),
                    isError: true
                ),
                mirrorToAppCenter: mirrorToAppCenter
            )
            return false
        }
        if let handler = onInstallDroppedHAP {
            handler(first)
        } else if runState == .running, let session = vm?.activeSideloadSession, let coordinator = sideloadCoordinator {
            let needsOOBEConfirmation = isGuestInOOBE
            Task { @MainActor [weak self] in
                guard let self else { return }
                if needsOOBEConfirmation && !self.confirmManualSideloadDuringOOBEIfNeeded() {
                    return
                }
                self.publishSideloadBanner(
                    SideloadBanner(
                        title: L10n.fmt("sideload.installing.title", first.lastPathComponent),
                        detail: L10n.tr("sideload.installing.preparing")
                    ),
                    mirrorToAppCenter: mirrorToAppCenter
                )
                do {
                    let result = try await coordinator.installPackagesAsync(
                        urls: supported,
                        session: session,
                        autoLaunch: true
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.publishSideloadBanner(
                                SideloadBanner(
                                    title: L10n.fmt("sideload.installing.title", first.lastPathComponent),
                                    detail: progress.detail
                                ),
                                mirrorToAppCenter: mirrorToAppCenter
                            )
                        }
                    }
                    if result.ok {
                        self.publishSideloadBanner(
                            SideloadBanner(
                                title: L10n.fmt("sideload.installed.title", result.bundleName),
                                detail: result.launched
                                    ? L10n.fmt("sideload.installed.launched", result.abilityName)
                                    : L10n.tr("sideload.installed.verified")
                            ),
                            mirrorToAppCenter: mirrorToAppCenter
                        )
                        await self.preloadManager.refreshInstalledVersions()
                    } else {
                        self.publishSideloadBanner(
                            SideloadBanner(
                                title: L10n.fmt("sideload.failed.title", first.lastPathComponent),
                                detail: result.error.isEmpty ? result.bmOutput : result.error,
                                isError: true
                            ),
                            mirrorToAppCenter: mirrorToAppCenter
                        )
                    }
                } catch {
                    self.publishSideloadBanner(
                        SideloadBanner(
                            title: L10n.fmt("sideload.failed.title", first.lastPathComponent),
                            detail: error.localizedDescription,
                            isError: true
                        ),
                        mirrorToAppCenter: mirrorToAppCenter
                    )
                }
            }
        } else {
            do {
                let targetBase: URL
                if !profile.sideloadDirPath.isEmpty {
                    targetBase = URL(fileURLWithPath: profile.sideloadDirPath)
                } else {
                    targetBase = profile.containerDirectoryURL.appendingPathComponent("sideload")
                }
                let stagedDir = targetBase.appendingPathComponent("staged")
                try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)
                for pkgURL in supported {
                    let dest = stagedDir.appendingPathComponent(pkgURL.lastPathComponent)
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: pkgURL, to: dest)
                }
                publishSideloadBanner(
                    SideloadBanner(
                        title: L10n.fmt("sideload.staged.title", first.lastPathComponent),
                        detail: L10n.tr("sideload.staged.detail")
                    ),
                    mirrorToAppCenter: mirrorToAppCenter
                )
            } catch {
                publishSideloadBanner(
                    SideloadBanner(
                        title: L10n.tr("sideload.stagingFailed.title"),
                        detail: error.localizedDescription,
                        isError: true
                    ),
                    mirrorToAppCenter: mirrorToAppCenter
                )
            }
        }
        return true
    }

    // MARK: - Private Presentation & Telemetry

    private func classifyErrorForRecovery(message: String, kind: OOBEBootFailureKind? = nil) {
        if let kind {
            lastBootFailureKind = kind
        }
        let hints = GuestLifecycleClassifier.classifyRecoveryHints(message: message, kind: kind)
        if hints.isGPURelated {
            lastErrorIsGPURelated = true
        }
        if hints.isDiskRelated {
            lastErrorIsDiskRelated = true
        }
    }

    private func handleDynamicResize(_ geometry: DisplayGeometry) {
        guard geometry.width >= geometry.height, geometry.width >= 960, geometry.height >= 600 else {
            return
        }
        let targetDPI = UInt32(profile.effectiveDPI)
        let effective = DisplayGeometry(
            width: geometry.width,
            height: geometry.height,
            refreshHz: geometry.refreshHz,
            dpi: targetDPI
        )
        currentResolution = "\(effective.width) × \(effective.height)"
        activeDPI = Int(effective.dpi)
        guard runState == .running else { return }
        _ = vm?.sendDisplayResize(effective)
    }

    /// Controls on-demand telemetry polling so `DisplayWindowView` and `HostPerformanceSampler`
    /// consume zero main-thread or `libproc` CPU while the Live Status popover is closed.
    public func setStatusPopoverVisible(_ visible: Bool) {
        isStatusPopoverVisible = visible
        if visible && runState.isActive {
            refreshTelemetry()
            refreshLivePerformanceNow()
            startTelemetryTimer()
        } else {
            telemetryTimer?.invalidate()
            telemetryTimer = nil
        }
    }

    /// Samples live CPU & memory performance asynchronously off the main thread.
    public func refreshLivePerformanceNow() {
        let sampler = performanceSampler
        let allocBytes = UInt64(max(1, profile.memoryMB)) * 1024 * 1024
        let vcpus = max(1, profile.cpuCount)
        performanceSamplerQueue.async { [weak self] in
            let perf = sampler.sample(allocatedMemoryBytes: allocBytes, vcpuCount: vcpus)
            Task { @MainActor [weak self] in
                guard let self, self.runState.isActive else { return }
                if abs(self.cpuUsagePercent - perf.cpuUsagePercent) >= 0.5
                    || (self.cpuUsagePercent == 0 && perf.cpuUsagePercent > 0)
                {
                    self.cpuUsagePercent = perf.cpuUsagePercent
                }
                if self.memoryFootprintBytes != perf.memoryFootprintBytes {
                    self.memoryFootprintBytes = perf.memoryFootprintBytes
                }
                if abs(self.memoryUsageFraction - perf.memoryFraction) >= 0.005 {
                    self.memoryUsageFraction = perf.memoryFraction
                }
            }
        }
    }

    private func startTelemetryTimer() {
        telemetryTimer?.invalidate()
        guard isStatusPopoverVisible && runState.isActive else { return }
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTelemetry()
            }
        }
    }

    private func refreshTelemetry() {
        let snap = displayBridge.telemetrySnapshot()
        if liveFPS != snap.fps { liveFPS = snap.fps }
        if zeroCopyFrameCount != snap.zeroCopyFrames { zeroCopyFrameCount = snap.zeroCopyFrames }
        if vsockCopyFrameCount != snap.vsockCopyFrames { vsockCopyFrameCount = snap.vsockCopyFrames }
        if (snap.zeroCopyFrames + snap.vsockCopyFrames) > 0 {
            if !hasRenderedFirstFrame { hasRenderedFirstFrame = true }
            if bootPhase != .ready { bootPhase = .ready }
        }
        let resText = "\(snap.width) × \(snap.height)"
        if currentResolution != resText { currentResolution = resText }
        if abs(activeEDRGain - snap.edrGain) > 0.01 { activeEDRGain = snap.edrGain }
        if activeColorSpace != snap.colorSpace { activeColorSpace = snap.colorSpace }
        let cmds = vm?.virtioGPUHost?.stats.commandsProcessed ?? 0
        if gpuCommandsProcessed != cmds { gpuCommandsProcessed = cmds }
        let vFrames = vm?.videoDecoderStats.framesDecoded ?? 0
        if videoFramesDecoded != vFrames { videoFramesDecoded = vFrames }

        telemetryTickCounter += 1
        if telemetryTickCounter == 1 || telemetryTickCounter % 2 == 0 {
            refreshLivePerformanceNow()
        }
    }

    private func handleVMStopped(_ reason: VMStopReason) {
        let serial = vm?.serialLogText ?? ""
        let wasUserStop = userRequestedStop
        let elapsed = vmStartTime.map { Date().timeIntervalSince($0) } ?? 999.0
        let snap = displayBridge.telemetrySnapshot()
        let totalFrames = snap.zeroCopyFrames + snap.vsockCopyFrames
        cleanupResources()
        refreshDiskUsage()
        refreshInstalledFirmware()

        switch reason {
        case .guestStoppedCleanly:
            let outcome = OOBEBridge.classifyDetailedStop(
                serialLog: serial,
                elapsedSeconds: elapsed,
                userRequestedStop: wasUserStop,
                framesRendered: totalFrames
            )
            switch outcome {
            case .cleanStop:
                isRebooting = false
                runState = .stopped
                lastStatusMessage = L10n.tr("store.status.stoppedCleanly")
            case .guestPoweroff:
                isRebooting = false
                runState = .stopped
                lastStatusMessage = L10n.tr("store.status.poweredOffCleanly")
            case .guestReboot:
                isRebooting = true
                runState = .stopped
                lastStatusMessage = L10n.tr("store.status.rebooting")
                drainStopCompletions()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.isRebooting else { return }
                    self.isRebooting = false
                    self.startVM()
                }
                return
            case .bootFailure(let kind, let detail):
                isRebooting = false
                let localizedMsg = OOBEBridge.localizedBootFailure(kind: kind, detail: detail)
                classifyErrorForRecovery(message: detail + "\n" + serial, kind: kind)
                runState = .error(localizedMsg)
                lastStatusMessage = localizedMsg
            }
        case .stoppedWithError(let err):
            isRebooting = false
            classifyErrorForRecovery(message: err + "\n" + serial)
            runState = .error(err)
            lastStatusMessage = err
        }
        drainStopCompletions()
    }

    private func startPreviewNetworkMonitor() {
        previewNetworkMonitor.start(vmNetworkAllowed: profile.networkMode == .nat) { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self, self.systemMonitorHub == nil else { return }
                if self.currentNetworkSnapshot != snap {
                    self.currentNetworkSnapshot = snap
                }
            }
        }
    }

    private func drainStopCompletions() {
        let callbacks = pendingStopCompletions
        pendingStopCompletions.removeAll()
        for cb in callbacks {
            cb()
        }
    }

    private func cleanupResources(restartPreviewNetwork: Bool = true) {
        preloadManager.detachSession()
        busyAppCenterBundles.removeAll()
        bootPhaseSubscription?.invalidate()
        bootPhaseSubscription = nil
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        pasteboardSync?.stop()
        pasteboardSync = nil
        systemMonitorHub?.stop()
        systemMonitorHub = nil
        if restartPreviewNetwork {
            startPreviewNetworkMonitor()
        }
        usbManager.markAllDetached()
        usbBusyAccessoryIDs.removeAll()
        inputBridge.setVM(nil)
        vm?.setExternalVsyncEnabled(false)
        vm = nil
        virglBackend?.shutdown()
        virglBackend = nil
        bootGeometry = nil
        bootWaitingPhaseEnteredAt = nil
        hasRenderedFirstFrame = false
        hasConfirmedCurrentShutdown = false
        displayBridge.clearPendingMedia()
        performanceSampler.reset()
        telemetryTickCounter = 0
        cpuUsagePercent = 0.0
        memoryFootprintBytes = 0
        memoryUsageFraction = 0.0
        inputConnected = false
        clipboardConnected = false
        sideloadConnected = false
        systemSyncConnected = false
        cameraCapturing = false
        videoFramesDecoded = 0
        liveFPS = 0.0
    }
}

/// Lock-protected non-MainActor bridge forwarding interactive AppKit input and clipboard events
/// off the main thread immediately.
private final class ActiveVMInputBridge: @unchecked Sendable {
    private let lock = NSLock()
    private weak var vm: MacmonyVirtualMachine?
    private let clipboardQueue = DispatchQueue(label: "org.macmony.app.clipboard.tx", qos: .userInteractive)

    func setVM(_ vm: MacmonyVirtualMachine?) {
        lock.lock()
        self.vm = vm
        lock.unlock()
    }

    func sendInputPacketsAsync(_ packets: [InputPacket]) {
        lock.lock()
        let active = vm
        lock.unlock()
        active?.sendInputPacketsAsync(packets)
    }

    func commitIMETextAsync(_ text: String) {
        lock.lock()
        let active = vm
        lock.unlock()
        guard let active else { return }
        clipboardQueue.async {
            _ = active.commitIMEText(text)
        }
    }

    func sendClipboardTextAsync(_ text: String) {
        sendClipboardContentAsync(.text(text))
    }

    func sendClipboardContentAsync(_ content: ClipboardContent) {
        lock.lock()
        let active = vm
        lock.unlock()
        guard let active else { return }
        clipboardQueue.async {
            _ = active.sendClipboardContent(content)
        }
    }

    func emitExternalVsync(timestampNs: UInt64) {
        lock.lock()
        let active = vm
        lock.unlock()
        active?.emitExternalVsync(timestampNs: timestampNs)
    }

    func updateDisplayCapabilitiesAsync(_ caps: DisplayCapabilities) {
        lock.lock()
        let active = vm
        lock.unlock()
        guard let active else { return }
        clipboardQueue.async {
            _ = active.updateDisplayCapabilities(caps)
        }
    }
}

/// Lock-protected off-main-thread display bridge submitting incoming guest textures and frames
/// straight to `DisplayMetalView`'s `CAMetalDisplayLink` renderer with zero main-thread hops.
private final class OffMainThreadDisplayBridge: @unchecked Sendable {
    struct TelemetrySnapshot: Sendable {
        let fps: Double
        let zeroCopyFrames: Int
        let vsockCopyFrames: Int
        let width: Int
        let height: Int
        let edrGain: Float
        let colorSpace: DisplayColorSpace
    }

    private let lock = NSLock()
    private weak var metalView: DisplayMetalView?
    private var lastTexture: MTLTexture?
    private var lastForceOpaqueAlpha: Bool = false
    private var lastEDRGain: Float = 1.0
    private var lastColorSpace: DisplayColorSpace = .sRGB
    private var lastCPUFrame: DisplayFrame?
    private var lastCursorPixelsUpdate: DisplayCursorUpdate?
    private var lastCursorStateUpdate: DisplayCursorUpdate?
    private var zeroCopyCount: Int = 0
    private var vsockCopyCount: Int = 0
    private var width: Int = 1280
    private var height: Int = 800
    private var recentTimestampsNs: [UInt64] = []
    private var notifiedFirstFrame: Bool = false
    var onFirstFrame: (@Sendable () -> Void)?

    func attachView(_ view: DisplayMetalView) {
        lock.lock()
        metalView = view
        let tex = lastTexture
        let lw = width
        let lh = height
        let opaque = lastForceOpaqueAlpha
        let gain = lastEDRGain
        let space = lastColorSpace
        let cpu = lastCPUFrame
        let cursorPix = lastCursorPixelsUpdate
        let cursorState = lastCursorStateUpdate
        lock.unlock()
        if let tex {
            view.submitTexture(tex, logicalWidth: lw, logicalHeight: lh, forceOpaqueAlpha: opaque, edrGain: gain, colorSpace: space)
        } else if let cpu {
            view.submitCPUFrame(cpu)
        }
        if let cursorPix {
            view.submitCursor(cursorPix)
        }
        if let cursorState, cursorState != cursorPix {
            view.submitCursor(cursorState)
        }
    }

    func detachView() {
        lock.lock()
        metalView = nil
        lock.unlock()
    }

    func resetCounters(width: Int, height: Int) {
        lock.lock()
        zeroCopyCount = 0
        vsockCopyCount = 0
        notifiedFirstFrame = false
        self.width = width
        self.height = height
        lastTexture = nil
        lastCPUFrame = nil
        lastCursorPixelsUpdate = nil
        lastCursorStateUpdate = nil
        recentTimestampsNs.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func clearPendingMedia() {
        lock.lock()
        lastTexture = nil
        lastCPUFrame = nil
        lastCursorPixelsUpdate = nil
        lastCursorStateUpdate = nil
        recentTimestampsNs.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func submitCursor(_ update: DisplayCursorUpdate) {
        lock.lock()
        if update.hasPixels {
            lastCursorPixelsUpdate = update
        }
        lastCursorStateUpdate = update
        let view = metalView
        lock.unlock()
        view?.submitCursor(update)
    }

    func submitTexture(
        _ texture: MTLTexture,
        width: Int,
        height: Int,
        forceOpaqueAlpha: Bool = false,
        edrGain: Float = 1.0,
        colorSpace: DisplayColorSpace = .sRGB,
        submittedAtNs: UInt64,
        onSnapshotCompleted: (@Sendable () -> Void)? = nil
    ) {
        lock.lock()
        zeroCopyCount += 1
        let fireFirst = !notifiedFirstFrame
        if fireFirst { notifiedFirstFrame = true }
        let firstCB = fireFirst ? onFirstFrame : nil
        self.width = width
        self.height = height
        lastTexture = texture
        lastForceOpaqueAlpha = forceOpaqueAlpha
        lastEDRGain = edrGain
        lastColorSpace = colorSpace
        lastCPUFrame = nil
        recordTimestampLocked(submittedAtNs)
        let view = metalView
        lock.unlock()
        firstCB?()
        if let view {
            view.submitTexture(
                texture,
                logicalWidth: width,
                logicalHeight: height,
                forceOpaqueAlpha: forceOpaqueAlpha,
                edrGain: edrGain,
                colorSpace: colorSpace,
                submittedAtNs: submittedAtNs,
                onSnapshotCompleted: onSnapshotCompleted
            )
        } else {
            onSnapshotCompleted?()
        }
    }

    func submitCPUFrame(_ frame: DisplayFrame, submittedAtNs: UInt64 = FrameProfiler.nowNs()) {
        lock.lock()
        vsockCopyCount += 1
        let fireFirst = !notifiedFirstFrame
        if fireFirst { notifiedFirstFrame = true }
        let firstCB = fireFirst ? onFirstFrame : nil
        self.width = frame.logicalWidth
        self.height = frame.logicalHeight
        lastCPUFrame = frame
        lastEDRGain = frame.edrGain
        lastColorSpace = frame.colorSpace
        recordTimestampLocked(submittedAtNs)
        let view = metalView
        lock.unlock()
        firstCB?()
        view?.submitCPUFrame(frame, submittedAtNs: submittedAtNs)
    }

    private func recordTimestampLocked(_ nowNs: UInt64) {
        recentTimestampsNs.append(nowNs)
        let cutoff = nowNs > 2_000_000_000 ? nowNs - 2_000_000_000 : 0
        if let firstValid = recentTimestampsNs.firstIndex(where: { $0 >= cutoff }), firstValid > 0 {
            recentTimestampsNs.removeFirst(firstValid)
        }
    }

    func telemetrySnapshot() -> TelemetrySnapshot {
        let nowNs = FrameProfiler.nowNs()
        let cutoff = nowNs > 2_000_000_000 ? nowNs - 2_000_000_000 : 0
        lock.lock()
        recentTimestampsNs.removeAll(where: { $0 < cutoff })
        let fps: Double
        if recentTimestampsNs.count >= 2,
           let first = recentTimestampsNs.first,
           let last = recentTimestampsNs.last,
           last > first
        {
            let dt = Double(last - first) / 1_000_000_000.0
            fps = dt > 0.05 ? round((Double(recentTimestampsNs.count - 1) / dt) * 10.0) / 10.0 : 0.0
        } else {
            fps = 0.0
        }
        let snap = TelemetrySnapshot(
            fps: fps,
            zeroCopyFrames: zeroCopyCount,
            vsockCopyFrames: vsockCopyCount,
            width: width,
            height: height,
            edrGain: lastEDRGain,
            colorSpace: lastColorSpace
        )
        lock.unlock()
        return snap
    }
}
