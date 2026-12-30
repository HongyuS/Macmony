import AppKit
import AVFoundation
import CoreLocation
import Foundation
import MacmonyDisplay
import MacmonyGPU
import MacmonySideload
import MacmonyVMM
import MacmonyVideo
import Metal
import Observation
import UniformTypeIdentifiers

/// Main-actor observable store driving the `MacmonyApp` VM lifecycle, OOBE onboarding flow,
/// automatic runtime upgrades, full-bleed display presentation, low-latency evdev input dispatch,
/// clipboard synchronization, and `.hap` sideloading.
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
            if oldValue.rememberWindowState && !profile.rememberWindowState {
                DisplayWindowFrameStore.clear()
            }
            if oldValue.networkMode != profile.networkMode {
                let connected = (profile.networkMode == .nat)
                previewNetworkMonitor.setVMNetworkAllowed(connected)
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
            if oldValue.rootfsDiskPath != profile.rootfsDiskPath {
                refreshDiskUsage()
            }
        }
    }

    public var runState: VMRunState = .stopped
    public var isRebooting: Bool = false
    public var isDisplayFullScreen: Bool = false
    public var sideloadBanner: SideloadBanner?

    // Onboarding & automatic runtime upgrade state
    public var showingOnboardingWizard: Bool = false
    public var bootPhase: OOBEVMBootPhase = .startingVM
    public var isUpgradingRuntime: Bool = false
    public var runtimeUpgradeProgress: Double = 0.0
    public var runtimeUpgradeDetail: String = ""

    // Actionable error recovery diagnostics
    public var lastBootFailureKind: OOBEBootFailureKind?
    public var lastErrorIsGPURelated: Bool = false
    public var lastErrorIsDiskRelated: Bool = false
    public var displayMetalError: String?

    // Storage management state
    public var diskUsage: DiskUsageInfo?
    public var hasFactoryBaseImage: Bool = false
    public var diskOperationInProgress: Bool = false
    public var diskOperationStatus: String = ""
    public var diskOperationError: String?

    // Live telemetry (published at 2 Hz only when values change)
    public var liveFPS: Double = 0.0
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

    /// Pluggable `.hap` drop handler (overrides default `SideloadCoordinator` flow if set).
    public var onInstallDroppedHAP: ((URL) -> Void)?

    /// Optional callback invoked when the store wants the Display window opened (e.g. from Finder `.hap` open).
    public var onRequestOpenDisplayWindow: (() -> Void)?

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
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?
    private var telemetryTimer: Timer?
    private weak var attachedMetalView: DisplayMetalView?
    @ObservationIgnored private var bootGeometry: DisplayGeometry?
    @ObservationIgnored private var vmStartTime: Date?
    @ObservationIgnored private var userRequestedStop: Bool = false
    @ObservationIgnored private var pendingStopCompletions: [@MainActor @Sendable () -> Void] = []
    private let defaultMetalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()

    public init(profile: ContainerProfile = .resolvedDefault()) {
        self.profile = profile
        self.showingOnboardingWizard = !profile.isReadyToBoot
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
            self.previewNetworkMonitor.refreshNow(force: true)
            self.systemMonitorHub?.refreshNetworkNow(force: true)
        }
        previewNetworkMonitor.start(vmNetworkAllowed: profile.networkMode == .nat) { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.currentNetworkSnapshot != snap {
                    self.currentNetworkSnapshot = snap
                }
            }
        }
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
    }

    // MARK: - Onboarding & Recovery Convenience

    public var hasRenderedFirstFrame: Bool {
        (zeroCopyFrameCount + vsockCopyFrameCount) > 0
    }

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
        profile.rootfsExists && !runState.isActive && !diskOperationInProgress && lastErrorIsDiskRelated
    }

    public func openOnboardingWizard() {
        guard !runState.isActive else { return }
        showingOnboardingWizard = true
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
        previewNetworkMonitor.setVMNetworkAllowed(profile.networkMode == .nat)
        previewNetworkMonitor.refreshNow(force: true)
        systemMonitorHub?.refreshNetworkNow(force: true)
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
            previewNetworkMonitor.refreshNow(force: true)
            systemMonitorHub?.refreshNetworkNow(force: true)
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

    // MARK: - Storage Inspection & Management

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

    public func expandRootfsDisk(toGB targetGB: Int) {
        guard !runState.isActive && runState != .stopping && !diskOperationInProgress else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let runtimeBundle = OOBEBridge.discoverBundledRuntime()
        diskOperationInProgress = true
        diskOperationError = nil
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
                self.diskOperationStatus = L10n.fmt("store.disk.expandedTo", updated.formattedLogical)
                self.lastStatusMessage = self.diskOperationStatus
            } catch {
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationError = OOBEBridge.localizedDiskError(error)
            }
        }
    }

    public func repairRootfsDisk() {
        guard !runState.isActive && runState != .stopping && !diskOperationInProgress else { return }
        guard profile.rootfsExists else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let runtimeBundle = OOBEBridge.discoverBundledRuntime()
        diskOperationInProgress = true
        diskOperationError = nil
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
                self.diskOperationStatus = L10n.tr("store.disk.repairDone")
                self.lastStatusMessage = self.diskOperationStatus
                self.lastErrorIsDiskRelated = false
                self.lastBootFailureKind = nil
                if case .error = self.runState {
                    self.runState = .stopped
                }
            } catch {
                self.diskOperationInProgress = false
                self.diskOperationStatus = ""
                self.diskOperationError = OOBEBridge.localizedDiskError(error)
            }
        }
    }

    public func resetRootfsToFactoryBase() {
        guard !runState.isActive && runState != .stopping && !diskOperationInProgress else { return }
        let diskURL = URL(fileURLWithPath: profile.rootfsDiskPath)
        let saveURL = profile.saveStatePath.isEmpty ? nil : URL(fileURLWithPath: profile.saveStatePath)
        diskOperationInProgress = true
        diskOperationError = nil
        diskOperationStatus = OOBEDiskProgressStage.cloningFactory.localizedDescription

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let updated = try DiskImageManager.resetToFactoryBase(diskURL: diskURL, saveStateURL: saveURL)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.diskUsage = updated
                    self.diskOperationInProgress = false
                    self.diskOperationStatus = L10n.tr("store.disk.resetFactoryDone")
                    self.lastStatusMessage = self.diskOperationStatus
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

    public func attachMetalView(_ view: DisplayMetalView) {
        attachedMetalView = view
        displayMetalError = nil
        view.preferredFramesPerSecond = max(60, profile.refreshHz)
        view.autoResizeGuestDisplay = true
        view.rememberWindowState = profile.rememberWindowState
        view.enableRetinaHiDPI = profile.enableRetinaHiDPI
        view.enableEDR = profile.enableEDR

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
            guard self.runState.isActive else { return }
            self.stopVM()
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

    // MARK: - Path Pickers & Discovery

    public func autoDetectDataDirectory() {
        var fresh = ContainerProfile.resolvedDefault(
            defaults: UserDefaults(suiteName: "org.macmony.app.autodetect.empty") ?? .standard
        )
        fresh.cpuCount = profile.cpuCount
        fresh.memoryMB = profile.memoryMB
        fresh.refreshHz = profile.refreshHz
        fresh.width = profile.width
        fresh.height = profile.height
        fresh.enableRetinaHiDPI = profile.enableRetinaHiDPI
        fresh.dpiScaleMode = profile.dpiScaleMode
        fresh.enableEDR = profile.enableEDR
        fresh.enableHardwareGPU = profile.enableHardwareGPU
        fresh.vulkanBackend = profile.vulkanBackend
        fresh.gpuSharedMemoryMB = profile.gpuSharedMemoryMB
        fresh.enableVideoToolbox = profile.enableVideoToolbox
        fresh.enableVulkanValidation = profile.enableVulkanValidation
        fresh.autoResizeDisplay = true
        fresh.rememberWindowState = profile.rememberWindowState
        fresh.networkMode = profile.networkMode
        fresh.macAddress = profile.macAddress
        fresh.enableAudio = profile.enableAudio
        fresh.enableMicrophone = profile.enableMicrophone
        fresh.enableCamera = profile.enableCamera
        fresh.enableClipboard = profile.enableClipboard
        fresh.enableSideload = profile.enableSideload
        fresh.autoAttachUSB = profile.autoAttachUSB
        fresh.syncBattery = profile.syncBattery
        fresh.syncNetwork = profile.syncNetwork
        fresh.syncTimezoneAndAppearance = profile.syncTimezoneAndAppearance
        fresh.syncLocation = profile.syncLocation
        if !profile.sharedFolderPath.isEmpty {
            fresh.sharedFolderPath = profile.sharedFolderPath
        }
        fresh.sharedFolderReadOnly = profile.sharedFolderReadOnly
        profile = fresh
        if profile.isReadyToBoot {
            showingOnboardingWizard = false
        }
        lastStatusMessage = profile.isReadyToBoot
            ? L10n.tr("store.status.autoDetected")
            : (profile.missingPathsSummary ?? L10n.tr("store.status.filesNotFound"))
    }

    public func randomizeMACAddress() {
        profile.macAddress = ContainerProfile.randomLocallyAdministeredMAC()
    }

    @discardableResult
    public func chooseDataFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("panel.dataFolder.title")
        panel.message = L10n.tr("panel.dataFolder.message")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !profile.dataDirectoryPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: profile.dataDirectoryPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            var updated = profile
            updated.applyDataDirectory(url)
            profile = updated
            if profile.isReadyToBoot {
                showingOnboardingWizard = false
                clearErrorDiagnostics()
            }
            lastStatusMessage = profile.isReadyToBoot
                ? L10n.fmt("store.status.loadedDataFolder", url.lastPathComponent)
                : (profile.missingPathsSummary ?? L10n.tr("store.status.selectedFolder"))
            return profile.isReadyToBoot
        }
        return false
    }

    public func browseFile(title: String, initialPath: String, assign: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: initialPath).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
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
            _ = handleDroppedFileURLs(panel.urls)
        }
    }

    // MARK: - VM Lifecycle

    public func startVM() {
        guard !runState.isActive && !isUpgradingRuntime && !diskOperationInProgress else { return }
        guard profile.isReadyToBoot else {
            let msg = profile.missingPathsSummary ?? L10n.tr("store.status.selectValidPaths")
            runState = .error(msg)
            lastStatusMessage = msg
            return
        }

        clearErrorDiagnostics()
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
        runtimeUpgradeDetail = L10n.tr("overlay.upgrading.subtitle")
        runState = .starting
        lastStatusMessage = L10n.tr("overlay.upgrading.title")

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
                self.runState = .stopped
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
        // Ensure any prior VM / renderer resources are fully released before re-initializing.
        cleanupResources()

        let bootW = profile.effectiveBootWidth
        let bootH = profile.effectiveBootHeight
        let bootDPI = profile.effectiveDPI

        runState = .starting
        bootPhase = .startingVM
        vmStartTime = Date()
        userRequestedStop = false
        lastStatusMessage = L10n.tr("store.status.starting")
        displayBridge.resetCounters(width: bootW, height: bootH)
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
            let cmdline = "console=hvc0 rdinit=/init macmony.root=/dev/vda virtio_snd.pcm_buffer_ms=320 macmony.display_size=\(bootW)x\(bootH) macmony.dpi=\(bootDPI)\(sharedRoCmd) \(vkCmd)"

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
                }
            }
            // Off-main-thread frame submission directly to CAMetalDisplayLink renderer (zero main-thread hops).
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
                    Task { @MainActor [weak self] in self?.sideloadConnected = true }
                }
                instance.onSideloadClientDisconnected = { [weak self] _ in
                    Task { @MainActor [weak self] in self?.sideloadConnected = false }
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
            startTelemetryTimer()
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

        // Wait for an in-flight maintenance upgrade microVM to stop cleanly and release its
        // ext4 disk lock before draining stop/termination completions.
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
            instance.stopGracefully(graceSeconds: 8.0)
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
        let supported = urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == "hap" || ext == "hsp" || ext == "app"
        }
        guard let first = supported.first else {
            sideloadBanner = SideloadBanner(
                title: L10n.tr("sideload.unsupported.title"),
                detail: L10n.tr("sideload.unsupported.detail"),
                isError: true
            )
            return false
        }
        guard profile.enableSideload else {
            sideloadBanner = SideloadBanner(
                title: L10n.tr("sideload.disabled.title"),
                detail: L10n.tr("sideload.disabled.detail"),
                isError: true
            )
            return false
        }
        if let handler = onInstallDroppedHAP {
            handler(first)
        } else if runState == .running, let session = vm?.activeSideloadSession, let coordinator = sideloadCoordinator {
            sideloadBanner = SideloadBanner(
                title: L10n.fmt("sideload.installing.title", first.lastPathComponent),
                detail: L10n.tr("sideload.installing.preparing")
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let result = try await coordinator.installPackagesAsync(
                        urls: supported,
                        session: session,
                        autoLaunch: true
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.sideloadBanner = SideloadBanner(
                                title: L10n.fmt("sideload.installing.title", first.lastPathComponent),
                                detail: progress.detail
                            )
                        }
                    }
                    if result.ok {
                        self.sideloadBanner = SideloadBanner(
                            title: L10n.fmt("sideload.installed.title", result.bundleName),
                            detail: result.launched
                                ? L10n.fmt("sideload.installed.launched", result.abilityName)
                                : L10n.tr("sideload.installed.verified")
                        )
                    } else {
                        self.sideloadBanner = SideloadBanner(
                            title: L10n.fmt("sideload.failed.title", first.lastPathComponent),
                            detail: result.error.isEmpty ? result.bmOutput : result.error,
                            isError: true
                        )
                    }
                } catch {
                    self.sideloadBanner = SideloadBanner(
                        title: L10n.fmt("sideload.failed.title", first.lastPathComponent),
                        detail: error.localizedDescription,
                        isError: true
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
                sideloadBanner = SideloadBanner(
                    title: L10n.fmt("sideload.staged.title", first.lastPathComponent),
                    detail: L10n.tr("sideload.staged.detail")
                )
            } catch {
                sideloadBanner = SideloadBanner(
                    title: L10n.tr("sideload.stagingFailed.title"),
                    detail: error.localizedDescription,
                    isError: true
                )
            }
        }
        return true
    }

    // MARK: - Private Presentation & Telemetry

    private func classifyErrorForRecovery(message: String, kind: OOBEBootFailureKind? = nil) {
        if let kind {
            lastBootFailureKind = kind
            if case .ext4Errors = kind {
                lastErrorIsDiskRelated = true
            }
        }
        let lower = message.lowercased()
        if lower.contains("vulkan") || lower.contains("kosmickrisp") || lower.contains("virgl")
            || lower.contains("icd") || lower.contains("metal") || lower.contains("gpu")
        {
            lastErrorIsGPURelated = true
        }
        if lower.contains("ext4") || lower.contains("filesystem") || lower.contains("fsck")
            || lower.contains("rootfs") || lower.contains("corrupt")
        {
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

    private func startTelemetryTimer() {
        telemetryTimer?.invalidate()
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
        if (snap.zeroCopyFrames + snap.vsockCopyFrames) > 0 && bootPhase != .ready {
            bootPhase = .ready
        }
        let resText = "\(snap.width) × \(snap.height)"
        if currentResolution != resText { currentResolution = resText }
        if abs(activeEDRGain - snap.edrGain) > 0.01 { activeEDRGain = snap.edrGain }
        if activeColorSpace != snap.colorSpace { activeColorSpace = snap.colorSpace }
        let cmds = vm?.virtioGPUHost?.stats.commandsProcessed ?? 0
        if gpuCommandsProcessed != cmds { gpuCommandsProcessed = cmds }
        let vFrames = vm?.videoDecoderStats.framesDecoded ?? 0
        if videoFramesDecoded != vFrames { videoFramesDecoded = vFrames }
    }

    private func handleVMStopped(_ reason: VMStopReason) {
        let serial = vm?.serialLogText ?? ""
        let wasUserStop = userRequestedStop
        let elapsed = vmStartTime.map { Date().timeIntervalSince($0) } ?? 999.0
        let snap = displayBridge.telemetrySnapshot()
        let totalFrames = snap.zeroCopyFrames + snap.vsockCopyFrames
        cleanupResources()
        refreshDiskUsage()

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

    private func drainStopCompletions() {
        let callbacks = pendingStopCompletions
        pendingStopCompletions.removeAll()
        for cb in callbacks {
            cb()
        }
    }

    private func cleanupResources() {
        bootPhaseSubscription?.invalidate()
        bootPhaseSubscription = nil
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        pasteboardSync?.stop()
        pasteboardSync = nil
        systemMonitorHub?.stop()
        systemMonitorHub = nil
        usbManager.markAllDetached()
        usbBusyAccessoryIDs.removeAll()
        inputBridge.setVM(nil)
        vm?.setExternalVsyncEnabled(false)
        vm = nil
        virglBackend?.shutdown()
        virglBackend = nil
        bootGeometry = nil
        displayBridge.clearPendingMedia()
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
