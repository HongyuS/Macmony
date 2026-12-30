import AppKit
import Foundation
import MacmonyVMM
import Virtualization

/// Selectable host Vulkan ICD backend for Virtio-GPU Venus acceleration.
public enum VulkanBackendChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case kosmickrisp
    case moltenvk

    public var id: String { rawValue }

    /// Concise label suitable for pickers and badges without truncation.
    public var shortLabel: String {
        switch self {
        case .kosmickrisp: return "KosmicKrisp"
        case .moltenvk: return "MoltenVK"
        }
    }

    public var detailLabel: String {
        switch self {
        case .kosmickrisp: return L10n.tr("vulkan.kosmickrisp.detail")
        case .moltenvk: return L10n.tr("vulkan.moltenvk.detail")
        }
    }
}

/// Guest networking attachment mode.
public enum NetworkMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case nat
    case disabled

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .nat: return L10n.tr("network.nat.display")
        case .disabled: return L10n.tr("network.disabled.display")
        }
    }

    public var shortLabel: String {
        switch self {
        case .nat: return L10n.tr("network.nat.short")
        case .disabled: return L10n.tr("network.disabled.short")
        }
    }
}

/// Guest display DPI scaling mode.
public enum DPIScaleMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic
    case dpi160
    case dpi240
    case dpi320

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: return L10n.tr("dpi.automatic")
        case .dpi160: return L10n.tr("dpi.160")
        case .dpi240: return L10n.tr("dpi.240")
        case .dpi320: return L10n.tr("dpi.320")
        }
    }

    public func resolvedDPI(retinaHiDPI: Bool) -> Int {
        switch self {
        case .automatic: return retinaHiDPI ? 320 : 160
        case .dpi160: return 160
        case .dpi240: return 240
        case .dpi320: return 320
        }
    }
}

/// Lifecycle state of the HarmonyOS PC virtual machine.
public enum VMRunState: Equatable, Sendable {
    case stopped
    case starting
    case running
    case paused
    case stopping
    case error(String)

    public var label: String {
        switch self {
        case .stopped: return L10n.tr("state.stopped")
        case .starting: return L10n.tr("state.starting")
        case .running: return L10n.tr("state.running")
        case .paused: return L10n.tr("state.paused")
        case .stopping: return L10n.tr("state.stopping")
        case .error: return L10n.tr("state.error")
        }
    }

    public var isActive: Bool {
        switch self {
        case .running, .paused, .starting: return true
        default: return false
        }
    }
}

/// Status banner shown when installing or launching a dropped or Finder-opened `.hap` package.
public struct SideloadBanner: Equatable, Sendable {
    public var title: String
    public var detail: String
    public var isError: Bool

    public init(title: String, detail: String, isError: Bool = false) {
        self.title = title
        self.detail = detail
        self.isError = isError
    }
}

/// Preset landscape resolutions verified for HarmonyOS PC desktop display.
public struct DisplayResolutionPreset: Identifiable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let label: String

    public var id: String { "\(width)x\(height)" }

    public static let allPresets: [DisplayResolutionPreset] = [
        DisplayResolutionPreset(width: 1280, height: 800, label: "1280 × 800"),
        DisplayResolutionPreset(width: 1440, height: 900, label: "1440 × 900"),
        DisplayResolutionPreset(width: 1680, height: 1050, label: "1680 × 1050"),
        DisplayResolutionPreset(width: 1920, height: 1200, label: "1920 × 1200"),
        DisplayResolutionPreset(width: 2560, height: 1600, label: "2560 × 1600"),
    ]
}

/// Configurable container paths, display/Retina scaling, hardware/GPU options, and device toggles
/// for the HarmonyOS PC VM instance.
public struct ContainerProfile: Codable, Equatable, Sendable {
    public static let userDefaultsKey = "org.macmony.app.containerProfile.v1"
    public static let defaultContainerName = "harmonyos-pc"
    public static let legacyContainerName = "matebook-dev"

    public var name: String
    public var dataDirectoryPath: String
    public var kernelPath: String
    public var initrdPath: String
    public var rootfsDiskPath: String
    public var sideloadDirPath: String
    public var saveStatePath: String
    public var sharedFolderPath: String
    public var sharedFolderReadOnly: Bool

    // Hardware & Graphics
    public var cpuCount: Int
    public var memoryMB: Int
    public var enableHardwareGPU: Bool
    public var vulkanBackend: VulkanBackendChoice
    public var gpuSharedMemoryMB: Int
    public var enableVideoToolbox: Bool
    public var enableVulkanValidation: Bool

    // Display & Retina
    public var width: Int
    public var height: Int
    public var enableRetinaHiDPI: Bool
    public var dpiScaleMode: DPIScaleMode
    public var autoResizeDisplay: Bool
    public var rememberWindowState: Bool
    public var refreshHz: Int
    public var enableEDR: Bool

    // Devices & Network
    public var networkMode: NetworkMode
    public var macAddress: String
    public var enableAudio: Bool
    public var enableMicrophone: Bool
    public var enableCamera: Bool
    public var enableClipboard: Bool
    public var enableSideload: Bool
    public var autoAttachUSB: Bool

    // Host System Sync
    public var syncBattery: Bool
    public var syncNetwork: Bool
    public var syncTimezoneAndAppearance: Bool
    public var syncLocation: Bool

    public init(
        name: String = ContainerProfile.defaultContainerName,
        dataDirectoryPath: String = "",
        kernelPath: String = "",
        initrdPath: String = "",
        rootfsDiskPath: String = "",
        sideloadDirPath: String = "",
        saveStatePath: String = "",
        sharedFolderPath: String = "",
        sharedFolderReadOnly: Bool = false,
        cpuCount: Int = min(6, VZVirtualMachineConfiguration.maximumAllowedCPUCount),
        memoryMB: Int = 6144,
        enableHardwareGPU: Bool = true,
        vulkanBackend: VulkanBackendChoice = .kosmickrisp,
        gpuSharedMemoryMB: Int = 1024,
        enableVideoToolbox: Bool = true,
        enableVulkanValidation: Bool = false,
        width: Int = 1440,
        height: Int = 900,
        enableRetinaHiDPI: Bool = true,
        dpiScaleMode: DPIScaleMode = .automatic,
        autoResizeDisplay: Bool = true,
        rememberWindowState: Bool = false,
        refreshHz: Int = 120,
        enableEDR: Bool = true,
        networkMode: NetworkMode = .nat,
        macAddress: String = MacmonyVMOptions.defaultMACAddress,
        enableAudio: Bool = true,
        enableMicrophone: Bool = false,
        enableCamera: Bool = false,
        enableClipboard: Bool = true,
        enableSideload: Bool = true,
        autoAttachUSB: Bool = true,
        syncBattery: Bool = true,
        syncNetwork: Bool = true,
        syncTimezoneAndAppearance: Bool = true,
        syncLocation: Bool = false
    ) {
        self.name = name
        self.dataDirectoryPath = dataDirectoryPath
        self.kernelPath = kernelPath
        self.initrdPath = initrdPath
        self.rootfsDiskPath = rootfsDiskPath
        self.sideloadDirPath = sideloadDirPath
        self.saveStatePath = saveStatePath
        self.sharedFolderPath = sharedFolderPath
        self.sharedFolderReadOnly = sharedFolderReadOnly
        self.cpuCount = cpuCount
        self.memoryMB = memoryMB
        self.enableHardwareGPU = enableHardwareGPU
        self.vulkanBackend = vulkanBackend
        self.gpuSharedMemoryMB = gpuSharedMemoryMB
        self.enableVideoToolbox = enableVideoToolbox
        self.enableVulkanValidation = enableVulkanValidation
        self.width = width
        self.height = height
        self.enableRetinaHiDPI = enableRetinaHiDPI
        self.dpiScaleMode = dpiScaleMode
        self.autoResizeDisplay = autoResizeDisplay
        self.rememberWindowState = rememberWindowState
        self.refreshHz = refreshHz
        self.enableEDR = enableEDR
        self.networkMode = networkMode
        self.macAddress = macAddress
        self.enableAudio = enableAudio
        self.enableMicrophone = enableMicrophone
        self.enableCamera = enableCamera
        self.enableClipboard = enableClipboard
        self.enableSideload = enableSideload
        self.autoAttachUSB = autoAttachUSB
        self.syncBattery = syncBattery
        self.syncNetwork = syncNetwork
        self.syncTimezoneAndAppearance = syncTimezoneAndAppearance
        self.syncLocation = syncLocation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ContainerProfile()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? Self.legacyContainerName
        dataDirectoryPath = try c.decodeIfPresent(String.self, forKey: .dataDirectoryPath) ?? d.dataDirectoryPath
        kernelPath = try c.decodeIfPresent(String.self, forKey: .kernelPath) ?? d.kernelPath
        initrdPath = try c.decodeIfPresent(String.self, forKey: .initrdPath) ?? d.initrdPath
        rootfsDiskPath = try c.decodeIfPresent(String.self, forKey: .rootfsDiskPath) ?? d.rootfsDiskPath
        sideloadDirPath = try c.decodeIfPresent(String.self, forKey: .sideloadDirPath) ?? d.sideloadDirPath
        saveStatePath = try c.decodeIfPresent(String.self, forKey: .saveStatePath) ?? d.saveStatePath
        sharedFolderPath = try c.decodeIfPresent(String.self, forKey: .sharedFolderPath) ?? d.sharedFolderPath
        sharedFolderReadOnly = try c.decodeIfPresent(Bool.self, forKey: .sharedFolderReadOnly) ?? d.sharedFolderReadOnly
        cpuCount = try c.decodeIfPresent(Int.self, forKey: .cpuCount) ?? d.cpuCount
        memoryMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB) ?? d.memoryMB
        enableHardwareGPU = try c.decodeIfPresent(Bool.self, forKey: .enableHardwareGPU) ?? d.enableHardwareGPU
        vulkanBackend = try c.decodeIfPresent(VulkanBackendChoice.self, forKey: .vulkanBackend) ?? d.vulkanBackend
        gpuSharedMemoryMB = try c.decodeIfPresent(Int.self, forKey: .gpuSharedMemoryMB) ?? d.gpuSharedMemoryMB
        enableVideoToolbox = try c.decodeIfPresent(Bool.self, forKey: .enableVideoToolbox) ?? d.enableVideoToolbox
        enableVulkanValidation = try c.decodeIfPresent(Bool.self, forKey: .enableVulkanValidation) ?? d.enableVulkanValidation
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 1280
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 800
        enableRetinaHiDPI = try c.decodeIfPresent(Bool.self, forKey: .enableRetinaHiDPI) ?? false
        dpiScaleMode = try c.decodeIfPresent(DPIScaleMode.self, forKey: .dpiScaleMode) ?? d.dpiScaleMode
        // Live adaptive resolution is always enabled for seamless window & fullscreen resizing.
        autoResizeDisplay = true
        rememberWindowState = try c.decodeIfPresent(Bool.self, forKey: .rememberWindowState) ?? d.rememberWindowState
        refreshHz = try c.decodeIfPresent(Int.self, forKey: .refreshHz) ?? d.refreshHz
        enableEDR = try c.decodeIfPresent(Bool.self, forKey: .enableEDR) ?? d.enableEDR
        networkMode = try c.decodeIfPresent(NetworkMode.self, forKey: .networkMode) ?? d.networkMode
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? d.macAddress
        enableAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? d.enableAudio
        enableMicrophone = try c.decodeIfPresent(Bool.self, forKey: .enableMicrophone) ?? d.enableMicrophone
        enableCamera = try c.decodeIfPresent(Bool.self, forKey: .enableCamera) ?? d.enableCamera
        enableClipboard = try c.decodeIfPresent(Bool.self, forKey: .enableClipboard) ?? d.enableClipboard
        enableSideload = try c.decodeIfPresent(Bool.self, forKey: .enableSideload) ?? d.enableSideload
        autoAttachUSB = try c.decodeIfPresent(Bool.self, forKey: .autoAttachUSB) ?? d.autoAttachUSB
        syncBattery = try c.decodeIfPresent(Bool.self, forKey: .syncBattery) ?? d.syncBattery
        syncNetwork = try c.decodeIfPresent(Bool.self, forKey: .syncNetwork) ?? d.syncNetwork
        syncTimezoneAndAppearance = try c.decodeIfPresent(Bool.self, forKey: .syncTimezoneAndAppearance) ?? d.syncTimezoneAndAppearance
        syncLocation = try c.decodeIfPresent(Bool.self, forKey: .syncLocation) ?? d.syncLocation
    }

    // MARK: - Smart Hardware-Adaptive Defaults

    /// Computes hardware-adaptive defaults tailored to the current Mac's display scale,
    /// ProMotion refresh rate, physical RAM, and Apple Silicon CPU core count.
    @MainActor
    public static func recommendedDefaults(
        screen: NSScreen? = NSScreen.main ?? NSScreen.screens.first,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        processorCount: Int = ProcessInfo.processInfo.processorCount,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ContainerProfile {
        let scale = screen?.backingScaleFactor ?? 2.0
        let maxFPS = screen?.maximumFramesPerSecond ?? 60
        return recommendedDefaults(
            backingScaleFactor: scale,
            maxFramesPerSecond: maxFPS,
            physicalMemoryBytes: physicalMemoryBytes,
            processorCount: processorCount,
            homeDirectory: homeDirectory
        )
    }

    /// Non-isolated hardware-adaptive default calculation suitable for both runtime and tests.
    public static func recommendedDefaults(
        backingScaleFactor: CGFloat,
        maxFramesPerSecond: Int,
        physicalMemoryBytes: UInt64,
        processorCount: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ContainerProfile {
        let isRetina = backingScaleFactor >= 2.0
        let width = isRetina ? 1440 : 1280
        let height = isRetina ? 900 : 800
        let refreshHz = maxFramesPerSecond >= 100 ? 120 : 60

        let vzMaxCPU = max(2, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        let maxCPU = max(2, min(processorCount, vzMaxCPU))
        let ramGiB = Int(physicalMemoryBytes / (1024 * 1024 * 1024))

        let cpuCount: Int
        let memoryMB: Int
        let gpuSharedMemoryMB: Int
        if ramGiB <= 16 {
            cpuCount = min(maxCPU, min(6, max(4, maxCPU)))
            memoryMB = 6144
            gpuSharedMemoryMB = 1024
        } else if ramGiB <= 36 {
            cpuCount = min(6, maxCPU)
            memoryMB = 8192
            gpuSharedMemoryMB = 2048
        } else {
            cpuCount = min(8, maxCPU)
            memoryMB = 12288
            gpuSharedMemoryMB = 4096
        }

        let defaultDataDir = defaultApplicationSupportDataDirectory(homeDirectory: homeDirectory)
        let sharedDir = defaultDataDir.appendingPathComponent("Shared")

        var profile = ContainerProfile(
            name: Self.defaultContainerName,
            cpuCount: cpuCount,
            memoryMB: memoryMB,
            enableHardwareGPU: true,
            vulkanBackend: .kosmickrisp,
            gpuSharedMemoryMB: gpuSharedMemoryMB,
            enableVideoToolbox: true,
            enableVulkanValidation: false,
            width: width,
            height: height,
            enableRetinaHiDPI: isRetina,
            dpiScaleMode: .automatic,
            autoResizeDisplay: true,
            rememberWindowState: false,
            refreshHz: refreshHz,
            enableEDR: true,
            networkMode: .nat,
            macAddress: MacmonyVMOptions.defaultMACAddress,
            enableAudio: true,
            enableMicrophone: false,
            enableCamera: false,
            enableClipboard: true,
            enableSideload: true,
            autoAttachUSB: true,
            syncBattery: true,
            syncNetwork: true,
            syncTimezoneAndAppearance: true,
            syncLocation: false
        )
        profile.applyDataDirectory(defaultDataDir, preserveExplicitKernel: false)
        profile.sharedFolderPath = sharedDir.path
        return profile
    }

    public static func defaultApplicationSupportDataDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory.appendingPathComponent("Library/Application Support/Macmony")
    }

    /// Ensures the default `Shared/` folder exists on disk when configured inside the data directory.
    public func ensureDefaultSharedFolderIfNeeded(fm: FileManager = .default) {
        guard !sharedFolderPath.isEmpty else { return }
        if !fm.fileExists(atPath: sharedFolderPath) {
            try? fm.createDirectory(atPath: sharedFolderPath, withIntermediateDirectories: true)
        }
    }

    /// Snapshot of host system sync preferences passed to `HostSystemMonitorHub`.
    public var systemSyncPolicy: HostSystemSyncPolicy {
        HostSystemSyncPolicy(
            syncBattery: syncBattery,
            syncNetwork: syncNetwork,
            syncTimezoneAndAppearance: syncTimezoneAndAppearance,
            syncLocation: syncLocation
        )
    }

    /// Returns `true` when at least one host system sync signal is enabled.
    public var hasAnySystemSyncEnabled: Bool {
        syncBattery || syncNetwork || syncTimezoneAndAppearance || syncLocation
    }

    /// Resolution preset identifier matching `DisplayResolutionPreset.id`.
    public var resolutionPresetID: String {
        get { "\(width)x\(height)" }
        set {
            let parts = newValue.split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w >= 960, h >= 600 {
                width = w
                height = h
            }
        }
    }

    /// Effective framebuffer width in pixels passed to `MDISP_HELLO` and `macmony.display_size`.
    /// When `enableRetinaHiDPI` is enabled on 1× presets (e.g. `1440×900`), scales to 2× Retina
    /// pixels (`2880×1800`, clamped to `3072×1920`).
    public var effectiveBootWidth: Int {
        if enableRetinaHiDPI && width <= 1536 {
            return min(width * 2, 3072) & ~7
        }
        return width & ~7
    }

    /// Effective framebuffer height in pixels passed to `MDISP_HELLO` and `macmony.display_size`.
    public var effectiveBootHeight: Int {
        if enableRetinaHiDPI && width <= 1536 {
            return min(height * 2, 1920) & ~7
        }
        return height & ~7
    }

    /// Effective guest DPI passed to `MDISP_HELLO.dpi` and `macmony.dpi`.
    public var effectiveDPI: Int {
        dpiScaleMode.resolvedDPI(retinaHiDPI: enableRetinaHiDPI)
    }

    /// Generates a valid locally-administered unicast MAC address (`52:54:00:xx:xx:xx`).
    public static func randomLocallyAdministeredMAC() -> String {
        let b3 = UInt8.random(in: 0...255)
        let b4 = UInt8.random(in: 0...255)
        let b5 = UInt8.random(in: 0...255)
        return String(format: "52:54:00:%02x:%02x:%02x", b3, b4, b5)
    }

    /// Populates kernel, initrd, rootfs, sideload, saved-state, and default shared folder paths
    /// from a Macmony data folder while automatically recognizing both `harmonyos-pc` and legacy
    /// `matebook-dev` containers.
    public mutating func applyDataDirectory(
        _ dirURL: URL,
        preferredContainerName: String? = nil,
        preserveExplicitKernel: Bool = false
    ) {
        let fm = FileManager.default
        let previousDefaultShared = dataDirectoryPath.isEmpty
            ? ""
            : URL(fileURLWithPath: dataDirectoryPath).standardizedFileURL.appendingPathComponent("Shared").path
        let root = dirURL.standardizedFileURL
        dataDirectoryPath = root.path

        // Auto-resolve container name: prefer explicit request, then existing container on disk
        // (checking current name, `harmonyos-pc`, and legacy `matebook-dev`), else default.
        let containersRoot = root.appendingPathComponent("containers")
        if let preferred = preferredContainerName, !preferred.isEmpty {
            name = preferred
        } else {
            let currentRootfs = containersRoot.appendingPathComponent(name).appendingPathComponent("rootfs.ext4")
            if !fm.fileExists(atPath: currentRootfs.path) {
                let orderedNames = [Self.defaultContainerName, Self.legacyContainerName]
                if let found = orderedNames.first(where: {
                    fm.fileExists(atPath: containersRoot.appendingPathComponent($0).appendingPathComponent("rootfs.ext4").path)
                }) {
                    name = found
                } else if let entries = try? fm.contentsOfDirectory(
                    at: containersRoot,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ),
                    let detected = entries.first(where: {
                        fm.fileExists(atPath: $0.appendingPathComponent("rootfs.ext4").path)
                    })
                {
                    name = detected.lastPathComponent
                }
            }
        }

        let kernelsDir = root.appendingPathComponent("kernels")
        let localKernel = kernelsDir.appendingPathComponent("Image")
        let localInitrd = kernelsDir.appendingPathComponent("initramfs.cpio.gz")
        if !preserveExplicitKernel {
            if fm.fileExists(atPath: localKernel.path) {
                kernelPath = localKernel.path
            } else if OOBEBridge.discoverBundledRuntime() != nil {
                kernelPath = ""
            } else {
                kernelPath = localKernel.path
            }
            if fm.fileExists(atPath: localInitrd.path) {
                initrdPath = localInitrd.path
            } else if OOBEBridge.discoverBundledRuntime() != nil {
                initrdPath = ""
            } else {
                initrdPath = localInitrd.path
            }
        }

        let containerDir = containersRoot.appendingPathComponent(name)
        rootfsDiskPath = containerDir.appendingPathComponent("rootfs.ext4").path
        sideloadDirPath = containerDir.appendingPathComponent("sideload").path
        saveStatePath = containerDir.appendingPathComponent("vm.vzsave").path

        if sharedFolderPath.isEmpty || (!previousDefaultShared.isEmpty && sharedFolderPath == previousDefaultShared) {
            sharedFolderPath = root.appendingPathComponent("Shared").path
        }
    }

    /// Persists this profile to `UserDefaults`.
    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.userDefaultsKey)
        }
    }

    /// Loads a previously persisted profile from `UserDefaults`, if available.
    public static func loadSaved(from defaults: UserDefaults = .standard) -> ContainerProfile? {
        guard let data = defaults.data(forKey: Self.userDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(ContainerProfile.self, from: data)
    }

    /// Auto-discovers candidate data directories relative to the current user's home directory
    /// (zero hardcoded usernames), checking both standard macOS Application Support and legacy
    /// developer data directories.
    public static func candidateDataDirectories(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            defaultApplicationSupportDataDirectory(homeDirectory: homeDirectory),
            homeDirectory.appendingPathComponent("Data/MacmonyData"),
            homeDirectory.appendingPathComponent("Documents/MacmonyData"),
        ]
    }

    /// Resolves default container paths using priority:
    /// 1. Explicit environment variables (`MACMONY_DATA_DIR`, `MACMONY_KERNELS_DIR`, `MACMONY_CONTAINERS_DIR`)
    /// 2. Persisted `UserDefaults` profile (preserving existing user/developer setups untouched)
    /// 3. Auto-discovered ready containers across `~/Library/Application Support/Macmony` and `~/Data/MacmonyData`
    ///    supporting both `harmonyos-pc` and legacy `matebook-dev`
    /// 4. Hardware-adaptive fresh-install defaults under `~/Library/Application Support/Macmony`
    @MainActor
    public static func resolvedDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ContainerProfile {
        let fm = FileManager.default
        let backendEnv = (environment["MACMONY_VULKAN_BACKEND"] ?? "").lowercased()

        // 1. Explicit environment override
        let envDataRoot = environment["MACMONY_DATA_DIR"] ?? ""
        let envKernels = environment["MACMONY_KERNELS_DIR"] ?? ""
        let envContainers = environment["MACMONY_CONTAINERS_DIR"] ?? ""
        if !envDataRoot.isEmpty || !envKernels.isEmpty || !envContainers.isEmpty {
            var profile = loadSaved(from: defaults) ?? recommendedDefaults(homeDirectory: homeDirectory)
            if !envDataRoot.isEmpty {
                profile.applyDataDirectory(URL(fileURLWithPath: envDataRoot))
            }
            if !envKernels.isEmpty {
                profile.kernelPath = (envKernels as NSString).appendingPathComponent("Image")
                profile.initrdPath = (envKernels as NSString).appendingPathComponent("initramfs.cpio.gz")
            }
            if !envContainers.isEmpty {
                let containersURL = URL(fileURLWithPath: envContainers)
                let detectedName = discoverContainerName(in: containersURL, preferred: profile.name, fm: fm)
                    ?? profile.name
                profile.name = detectedName
                let containerBase = containersURL.appendingPathComponent(detectedName)
                profile.rootfsDiskPath = containerBase.appendingPathComponent("rootfs.ext4").path
                profile.sideloadDirPath = containerBase.appendingPathComponent("sideload").path
                profile.saveStatePath = containerBase.appendingPathComponent("vm.vzsave").path
            }
            if backendEnv == "moltenvk" {
                profile.vulkanBackend = .moltenvk
            } else if backendEnv == "kosmickrisp" {
                profile.vulkanBackend = .kosmickrisp
            }
            return profile
        }

        // 2. Persisted user preferences
        if var saved = loadSaved(from: defaults) {
            if backendEnv == "moltenvk" {
                saved.vulkanBackend = .moltenvk
            } else if backendEnv == "kosmickrisp" {
                saved.vulkanBackend = .kosmickrisp
            }
            if saved.isReadyToBoot {
                return saved
            }
            if let discovered = discoverDataDirectory(homeDirectory: homeDirectory, fm: fm) {
                saved.applyDataDirectory(discovered.directory, preferredContainerName: discovered.containerName)
                return saved
            }
            return saved
        }

        // 3. Hardware-adaptive defaults + auto-discovery of existing installations
        var profile = recommendedDefaults(homeDirectory: homeDirectory)
        if backendEnv == "moltenvk" {
            profile.vulkanBackend = .moltenvk
        } else if backendEnv == "kosmickrisp" {
            profile.vulkanBackend = .kosmickrisp
        }
        if let discovered = discoverDataDirectory(homeDirectory: homeDirectory, fm: fm) {
            profile.applyDataDirectory(discovered.directory, preferredContainerName: discovered.containerName)
        } else {
            let freshDir = defaultApplicationSupportDataDirectory(homeDirectory: homeDirectory)
            profile.name = Self.defaultContainerName
            profile.applyDataDirectory(freshDir, preferredContainerName: Self.defaultContainerName)
            profile.sharedFolderPath = freshDir.appendingPathComponent("Shared").path
        }
        return profile
    }

    private struct DiscoveredContainer {
        let directory: URL
        let containerName: String
    }

    private static func discoverContainerName(in containersURL: URL, preferred: String?, fm: FileManager) -> String? {
        var names: [String] = []
        if let preferred, !preferred.isEmpty {
            names.append(preferred)
        }
        for candidate in [Self.defaultContainerName, Self.legacyContainerName] where !names.contains(candidate) {
            names.append(candidate)
        }
        for name in names {
            let rootfs = containersURL.appendingPathComponent(name).appendingPathComponent("rootfs.ext4")
            if fm.fileExists(atPath: rootfs.path) {
                return name
            }
        }
        return nil
    }

    private static func discoverDataDirectory(homeDirectory: URL, fm: FileManager) -> DiscoveredContainer? {
        let candidates = candidateDataDirectories(homeDirectory: homeDirectory)
        let hasBundledRuntime = OOBEBridge.discoverBundledRuntime() != nil

        // Pass 1: Prefer a directory containing both a ready rootfs AND a kernel (local or bundled).
        for dir in candidates {
            let localKernel = dir.appendingPathComponent("kernels/Image").path
            let kernelAvailable = fm.fileExists(atPath: localKernel) || hasBundledRuntime
            guard kernelAvailable else { continue }
            let containersURL = dir.appendingPathComponent("containers")
            if let name = discoverContainerName(in: containersURL, preferred: nil, fm: fm) {
                return DiscoveredContainer(directory: dir, containerName: name)
            }
        }
        // Pass 2: Any candidate directory containing an existing rootfs (even if kernel isn't yet present).
        for dir in candidates {
            let containersURL = dir.appendingPathComponent("containers")
            if let name = discoverContainerName(in: containersURL, preferred: nil, fm: fm) {
                return DiscoveredContainer(directory: dir, containerName: name)
            }
        }
        return nil
    }

    // MARK: - Runtime & Path Resolution

    /// Effective kernel image path, preferring explicit existing override and falling back to
    /// bundled `GuestRuntime/Image` (from `Bundle.main` or `MACMONY_GUEST_RUNTIME_DIR`).
    public var resolvedKernelPath: String {
        let fm = FileManager.default
        if !kernelPath.isEmpty && fm.fileExists(atPath: kernelPath) {
            return kernelPath
        }
        if let bundled = OOBEBridge.discoverBundledRuntime() {
            return bundled.kernelURL.path
        }
        return kernelPath
    }

    /// Effective initramfs path, preferring explicit existing override and falling back to
    /// bundled `GuestRuntime/initramfs.cpio.gz`.
    public var resolvedInitrdPath: String {
        let fm = FileManager.default
        if !initrdPath.isEmpty && fm.fileExists(atPath: initrdPath) {
            return initrdPath
        }
        if let bundled = OOBEBridge.discoverBundledRuntime() {
            return bundled.initramfsURL.path
        }
        return initrdPath
    }

    /// Returns `true` when booting uses the kernel bundled inside `Macmony.app` / `GuestRuntime`.
    public var usingBundledKernel: Bool {
        let fm = FileManager.default
        if !kernelPath.isEmpty && fm.fileExists(atPath: kernelPath) {
            return false
        }
        return OOBEBridge.discoverBundledRuntime() != nil
    }

    /// Returns `true` when booting uses the initramfs bundled inside `Macmony.app` / `GuestRuntime`.
    public var usingBundledInitrd: Bool {
        let fm = FileManager.default
        if !initrdPath.isEmpty && fm.fileExists(atPath: initrdPath) {
            return false
        }
        return OOBEBridge.discoverBundledRuntime() != nil
    }

    public var containerDirectoryURL: URL {
        if !rootfsDiskPath.isEmpty {
            return URL(fileURLWithPath: rootfsDiskPath).deletingLastPathComponent()
        }
        let base = dataDirectoryPath.isEmpty
            ? Self.defaultApplicationSupportDataDirectory()
            : URL(fileURLWithPath: dataDirectoryPath)
        return base.appendingPathComponent("containers").appendingPathComponent(name)
    }

    public var bootSerialLogURL: URL {
        containerDirectoryURL.appendingPathComponent("last-boot-serial.log")
    }

    public var kernelExists: Bool {
        !resolvedKernelPath.isEmpty && FileManager.default.fileExists(atPath: resolvedKernelPath)
    }

    public var initrdExists: Bool {
        !resolvedInitrdPath.isEmpty && FileManager.default.fileExists(atPath: resolvedInitrdPath)
    }

    public var rootfsExists: Bool {
        !rootfsDiskPath.isEmpty && FileManager.default.fileExists(atPath: rootfsDiskPath)
    }

    public var sharedFolderExists: Bool {
        !sharedFolderPath.isEmpty && FileManager.default.fileExists(atPath: sharedFolderPath)
    }

    public var isReadyToBoot: Bool {
        kernelExists && rootfsExists
    }

    public var hasSavedState: Bool {
        !saveStatePath.isEmpty && FileManager.default.fileExists(atPath: saveStatePath)
    }

    public var missingPathsSummary: String? {
        var missing: [String] = []
        if !kernelExists { missing.append(L10n.tr("store.status.missingKernel")) }
        if !rootfsExists { missing.append(L10n.tr("store.status.missingRootfs")) }
        return missing.isEmpty ? nil : L10n.fmt("store.status.missingPrefix", missing.joined(separator: ", "))
    }
}
