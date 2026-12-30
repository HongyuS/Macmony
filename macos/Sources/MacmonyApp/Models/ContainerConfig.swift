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

/// Status banner shown when installing or launching a dropped `.hap` package.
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
        name: String = "matebook-dev",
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
        width: Int = 1280,
        height: Int = 800,
        enableRetinaHiDPI: Bool = false,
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
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? d.name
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
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? d.width
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? d.height
        enableRetinaHiDPI = try c.decodeIfPresent(Bool.self, forKey: .enableRetinaHiDPI) ?? d.enableRetinaHiDPI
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

    /// Populates kernel, initrd, rootfs, sideload, and saved-state paths from a Macmony data folder.
    public mutating func applyDataDirectory(_ dirURL: URL) {
        let root = dirURL.standardizedFileURL
        dataDirectoryPath = root.path
        let kernelsDir = root.appendingPathComponent("kernels")
        let containerDir = root.appendingPathComponent("containers").appendingPathComponent(name)
        kernelPath = kernelsDir.appendingPathComponent("Image").path
        initrdPath = kernelsDir.appendingPathComponent("initramfs.cpio.gz").path
        rootfsDiskPath = containerDir.appendingPathComponent("rootfs.ext4").path
        sideloadDirPath = containerDir.appendingPathComponent("sideload").path
        saveStatePath = containerDir.appendingPathComponent("vm.vzsave").path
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
    /// (zero hardcoded usernames).
    public static func candidateDataDirectories(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            homeDirectory.appendingPathComponent("Data/MacmonyData"),
            homeDirectory.appendingPathComponent("Library/Application Support/Macmony"),
            homeDirectory.appendingPathComponent("Documents/MacmonyData"),
        ]
    }

    /// Resolves default container paths using priority:
    /// 1. Explicit environment variables (`MACMONY_DATA_DIR`, `MACMONY_KERNELS_DIR`, `MACMONY_CONTAINERS_DIR`)
    /// 2. Persisted `UserDefaults` profile
    /// 3. Auto-discovered standard data directories under `FileManager.default.homeDirectoryForCurrentUser`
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
            var profile = loadSaved(from: defaults) ?? ContainerProfile()
            if !envDataRoot.isEmpty {
                profile.applyDataDirectory(URL(fileURLWithPath: envDataRoot))
            }
            if !envKernels.isEmpty {
                profile.kernelPath = (envKernels as NSString).appendingPathComponent("Image")
                profile.initrdPath = (envKernels as NSString).appendingPathComponent("initramfs.cpio.gz")
            }
            if !envContainers.isEmpty {
                let containerBase = (envContainers as NSString).appendingPathComponent(profile.name)
                profile.rootfsDiskPath = (containerBase as NSString).appendingPathComponent("rootfs.ext4")
                profile.sideloadDirPath = (containerBase as NSString).appendingPathComponent("sideload")
                profile.saveStatePath = (containerBase as NSString).appendingPathComponent("vm.vzsave")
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
                saved.applyDataDirectory(discovered)
                return saved
            }
            return saved
        }

        // 3. Auto-discover from standard user-relative locations
        var profile = ContainerProfile()
        if backendEnv == "moltenvk" {
            profile.vulkanBackend = .moltenvk
        }
        if let discovered = discoverDataDirectory(homeDirectory: homeDirectory, fm: fm) {
            profile.applyDataDirectory(discovered)
        } else {
            let fallback = candidateDataDirectories(homeDirectory: homeDirectory).first
                ?? homeDirectory.appendingPathComponent("Data/MacmonyData")
            profile.applyDataDirectory(fallback)
        }
        return profile
    }

    private static func discoverDataDirectory(homeDirectory: URL, fm: FileManager) -> URL? {
        let candidates = candidateDataDirectories(homeDirectory: homeDirectory)
        for dir in candidates {
            let kernel = dir.appendingPathComponent("kernels/Image").path
            let rootfs = dir.appendingPathComponent("containers/matebook-dev/rootfs.ext4").path
            if fm.fileExists(atPath: kernel) && fm.fileExists(atPath: rootfs) {
                return dir
            }
        }
        for dir in candidates where fm.fileExists(atPath: dir.path) {
            return dir
        }
        return nil
    }

    public var kernelExists: Bool {
        !kernelPath.isEmpty && FileManager.default.fileExists(atPath: kernelPath)
    }

    public var initrdExists: Bool {
        !initrdPath.isEmpty && FileManager.default.fileExists(atPath: initrdPath)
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
