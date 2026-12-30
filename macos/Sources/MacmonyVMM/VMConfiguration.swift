import Foundation
import MacmonyDisplay
import MacmonyGPU
import Virtualization

/// A host directory exposed to the Linux guest via Virtio-FS (`virtiofs`).
public struct SharedDirectoryMount: Sendable, Equatable {
    public var tag: String
    public var hostURL: URL
    public var readOnly: Bool

    public init(tag: String, hostURL: URL, readOnly: Bool = false) {
        self.tag = tag
        self.hostURL = hostURL
        self.readOnly = readOnly
    }
}

/// A raw disk image attached to the guest as a Virtio block device (`/dev/vd*`).
public struct BlockDeviceAttachment: Sendable, Equatable {
    public var imageURL: URL
    public var readOnly: Bool

    public init(imageURL: URL, readOnly: Bool = false) {
        self.imageURL = imageURL
        self.readOnly = readOnly
    }
}

/// Sidecar metadata persisted alongside `.vzsave` files so restored VMs recreate the exact
/// `VZGenericMachineIdentifier` and `VZMACAddress` required by `Virtualization.framework`.
public struct VMSavedStateMetadata: Codable, Sendable, Equatable {
    public var machineIdentifierBase64: String
    public var macAddress: String
    public var cpuCount: Int
    public var memorySizeBytes: UInt64

    public init(machineIdentifier: VZGenericMachineIdentifier, macAddress: String, cpuCount: Int, memorySizeBytes: UInt64) {
        self.machineIdentifierBase64 = machineIdentifier.dataRepresentation.base64EncodedString()
        self.macAddress = macAddress
        self.cpuCount = cpuCount
        self.memorySizeBytes = memorySizeBytes
    }

    public static func sidecarURL(for saveURL: URL) -> URL {
        saveURL.appendingPathExtension("meta.json")
    }

    public func makeMachineIdentifier() -> VZGenericMachineIdentifier? {
        guard let data = Data(base64Encoded: machineIdentifierBase64) else { return nil }
        return VZGenericMachineIdentifier(dataRepresentation: data)
    }
}

/// Declarative configuration for a Macmony ARM64 Linux microVM on macOS 27+.
public struct MacmonyVMOptions: Sendable, Equatable {
    public static let defaultMACAddress = "52:54:00:4d:43:01"
    public static let defaultSideloadTag = "sideload"

    public var kernelURL: URL
    public var initrdURL: URL?
    public var commandLine: String
    public var cpuCount: Int
    public var memorySizeBytes: UInt64
    public var sharedDirectories: [SharedDirectoryMount]
    public var blockDevices: [BlockDeviceAttachment]
    public var sideloadDirectoryURL: URL?
    public var enableNATNetwork: Bool
    /// When `true` and `enableNATNetwork` is `false`, still attaches `VZVirtioNetworkDeviceConfiguration`
    /// with `attachment = nil` (unplugged link) so the host can hot-plug NAT live via `setNetworkConnected(_:)`.
    public var attachDisconnectedNetworkDevice: Bool
    public var macAddress: String
    public var machineIdentifierData: Data?
    public var enableAudio: Bool
    public var enableMicrophone: Bool
    public var enableCamera: Bool
    public var useTestCamera: Bool
    public var enableClipboard: Bool
    public var enableVideoToolbox: Bool
    public var enableSideload: Bool
    public var enableSystemSync: Bool
    public var enableUSBController: Bool
    public var enableInputDevices: Bool
    public var enableCustomVirtioGPU: Bool
    public var customVirtioGPUSharedMemoryBytes: UInt64
    public var displayVsockPort: UInt32
    public var inputVsockPort: UInt32
    public var clipboardVsockPort: UInt32
    public var videoVsockPort: UInt32
    public var sideloadVsockPort: UInt32
    public var systemSyncVsockPort: UInt32
    public var cameraVsockPort: UInt32

    public init(
        kernelURL: URL,
        initrdURL: URL? = nil,
        commandLine: String = "console=hvc0",
        cpuCount: Int = min(6, VZVirtualMachineConfiguration.maximumAllowedCPUCount),
        memorySizeBytes: UInt64 = 6 * 1024 * 1024 * 1024,
        sharedDirectories: [SharedDirectoryMount] = [],
        blockDevices: [BlockDeviceAttachment] = [],
        sideloadDirectoryURL: URL? = nil,
        enableNATNetwork: Bool = true,
        attachDisconnectedNetworkDevice: Bool = false,
        macAddress: String = MacmonyVMOptions.defaultMACAddress,
        machineIdentifierData: Data? = nil,
        enableAudio: Bool = true,
        enableMicrophone: Bool = false,
        enableCamera: Bool = false,
        useTestCamera: Bool = false,
        enableClipboard: Bool = true,
        enableVideoToolbox: Bool = true,
        enableSideload: Bool = true,
        enableSystemSync: Bool = true,
        enableUSBController: Bool = true,
        enableInputDevices: Bool = true,
        enableCustomVirtioGPU: Bool = false,
        customVirtioGPUSharedMemoryBytes: UInt64 = VirtioGPUWire.defaultSharedMemoryBytes,
        displayVsockPort: UInt32 = DisplayWireProtocol.defaultVsockPort,
        inputVsockPort: UInt32 = InputWireProtocol.defaultVsockPort,
        clipboardVsockPort: UInt32 = ClipboardWireProtocol.defaultVsockPort,
        videoVsockPort: UInt32 = 5003,
        sideloadVsockPort: UInt32 = 5004,
        systemSyncVsockPort: UInt32 = SystemSyncWireProtocol.defaultVsockPort,
        cameraVsockPort: UInt32 = CameraWireProtocol.defaultVsockPort
    ) {
        self.kernelURL = kernelURL
        self.initrdURL = initrdURL
        self.commandLine = commandLine
        self.cpuCount = cpuCount
        self.memorySizeBytes = memorySizeBytes
        self.sharedDirectories = sharedDirectories
        self.blockDevices = blockDevices
        self.sideloadDirectoryURL = sideloadDirectoryURL
        self.enableNATNetwork = enableNATNetwork
        self.attachDisconnectedNetworkDevice = attachDisconnectedNetworkDevice
        self.macAddress = macAddress
        self.machineIdentifierData = machineIdentifierData
        self.enableAudio = enableAudio
        self.enableMicrophone = enableMicrophone
        self.enableCamera = enableCamera
        self.useTestCamera = useTestCamera
        self.enableClipboard = enableClipboard
        self.enableVideoToolbox = enableVideoToolbox
        self.enableSideload = enableSideload
        self.enableSystemSync = enableSystemSync
        self.enableUSBController = enableUSBController
        self.enableInputDevices = enableInputDevices
        self.enableCustomVirtioGPU = enableCustomVirtioGPU
        self.customVirtioGPUSharedMemoryBytes = customVirtioGPUSharedMemoryBytes
        self.displayVsockPort = displayVsockPort
        self.inputVsockPort = inputVsockPort
        self.clipboardVsockPort = clipboardVsockPort
        self.videoVsockPort = videoVsockPort
        self.sideloadVsockPort = sideloadVsockPort
        self.systemSyncVsockPort = systemSyncVsockPort
        self.cameraVsockPort = cameraVsockPort
    }
}

public enum MacmonyVMMError: Error, LocalizedError, Sendable {
    case missingFile(kind: String, path: String)
    case invalidVirtioFSTag(tag: String, reason: String)
    case missingDirectory(tag: String, path: String)
    case vmStartFailed(String)
    case vmStateOperationFailed(operation: String, detail: String)
    case diskImageBusy(path: String)
    case vmAlreadyRunning

    public var errorDescription: String? {
        switch self {
        case .missingFile(let kind, let path):
            return "\(kind) not found at \(path)"
        case .invalidVirtioFSTag(let tag, let reason):
            return "Invalid VirtioFS tag '\(tag)': \(reason)"
        case .missingDirectory(let tag, let path):
            return "VirtioFS host directory for tag '\(tag)' does not exist: \(path)"
        case .vmStartFailed(let detail):
            return "Failed to start virtual machine: \(detail)"
        case .vmStateOperationFailed(let op, let detail):
            return "Virtual machine \(op) failed: \(detail)"
        case .diskImageBusy(let path):
            return "Disk image is already in use by another running VM or process: \(path)"
        case .vmAlreadyRunning:
            return "Virtual machine is already running"
        }
    }
}

/// Optional stub delegate bridge for the macOS 27 `VZCustomVirtioDevice` (Virtio-GPU) when no renderer backend is attached.
public final class CustomVirtioGPUHostBridge: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate, @unchecked Sendable {
    public let deviceQueue = DispatchQueue(label: "org.macmony.vmm.virtio-gpu")
    private let lock = NSLock()
    private var _device: VZCustomVirtioDevice?

    public var device: VZCustomVirtioDevice? {
        lock.lock(); defer { lock.unlock() }
        return _device
    }

    public func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration,
        didCreateDevice device: VZCustomVirtioDevice
    ) {
        lock.lock()
        _device = device
        lock.unlock()
        device.delegate = self
    }

    public func customVirtioDeviceSaveState(forRestore device: VZCustomVirtioDevice) -> Data? {
        Data("MGPUSTUB".utf8)
    }

    public func customVirtioDeviceShouldRestore(_ device: VZCustomVirtioDevice, saveState: Data) -> Bool {
        saveState == Data("MGPUSTUB".utf8)
    }
}

/// Builds and validates a `VZVirtualMachineConfiguration` from `MacmonyVMOptions`.
public enum MacmonyVMConfigurationBuilder {
    /// Assembles a `VZVirtualMachineConfiguration` and validates host paths and VirtioFS tags
    /// without invoking `VZVirtualMachineConfiguration.validate()` (which requires the
    /// `com.apple.security.virtualization` entitlement on the calling process).
    public static func assemble(
        options: MacmonyVMOptions,
        consoleInputReadHandle: FileHandle?,
        consoleOutputWriteHandle: FileHandle?,
        customVirtioGPUDelegate: CustomVirtioGPUHostBridge? = nil,
        virtioGPUHost: VirtioGPUDeviceHost? = nil,
        machineIdentifierOut: UnsafeMutablePointer<VZGenericMachineIdentifier?>? = nil
    ) throws -> VZVirtualMachineConfiguration {
        guard FileManager.default.fileExists(atPath: options.kernelURL.path) else {
            throw MacmonyVMMError.missingFile(kind: "Kernel image", path: options.kernelURL.path)
        }
        if let initrd = options.initrdURL, !FileManager.default.fileExists(atPath: initrd.path) {
            throw MacmonyVMMError.missingFile(kind: "Initramfs", path: initrd.path)
        }

        let config = VZVirtualMachineConfiguration()
        config.cpuCount = max(
            VZVirtualMachineConfiguration.minimumAllowedCPUCount,
            min(options.cpuCount, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        )
        config.memorySize = max(
            VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            min(options.memorySizeBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        )

        let platform = VZGenericPlatformConfiguration()
        if let idData = options.machineIdentifierData,
           let restoredID = VZGenericMachineIdentifier(dataRepresentation: idData)
        {
            platform.machineIdentifier = restoredID
        }
        machineIdentifierOut?.pointee = platform.machineIdentifier
        config.platform = platform

        let bootLoader = VZLinuxBootLoader(kernelURL: options.kernelURL)
        bootLoader.commandLine = options.commandLine
        bootLoader.initialRamdiskURL = options.initrdURL
        config.bootLoader = bootLoader

        // Virtio console (hvc0)
        if consoleInputReadHandle != nil || consoleOutputWriteHandle != nil {
            let consoleDevice = VZVirtioConsoleDeviceConfiguration()
            let port = VZVirtioConsolePortConfiguration()
            port.isConsole = true
            port.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: consoleInputReadHandle,
                fileHandleForWriting: consoleOutputWriteHandle
            )
            consoleDevice.ports[0] = port
            config.consoleDevices = [consoleDevice]
        }

        // Virtio-FS shared directories (+ optional sideload share when sideload is enabled)
        var effectiveShares = options.sharedDirectories
        if options.enableSideload, let sideloadDir = options.sideloadDirectoryURL {
            try FileManager.default.createDirectory(at: sideloadDir, withIntermediateDirectories: true)
            if !effectiveShares.contains(where: { $0.tag == MacmonyVMOptions.defaultSideloadTag }) {
                effectiveShares.append(
                    SharedDirectoryMount(
                        tag: MacmonyVMOptions.defaultSideloadTag,
                        hostURL: sideloadDir,
                        readOnly: false
                    )
                )
            }
        }
        if !effectiveShares.isEmpty {
            var fsDevices: [VZDirectorySharingDeviceConfiguration] = []
            for mount in effectiveShares {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: mount.hostURL.path, isDirectory: &isDir), isDir.boolValue else {
                    throw MacmonyVMMError.missingDirectory(tag: mount.tag, path: mount.hostURL.path)
                }
                do {
                    try VZVirtioFileSystemDeviceConfiguration.validateTag(mount.tag)
                } catch {
                    throw MacmonyVMMError.invalidVirtioFSTag(tag: mount.tag, reason: error.localizedDescription)
                }
                let fsCfg = VZVirtioFileSystemDeviceConfiguration(tag: mount.tag)
                let sharedDir = VZSharedDirectory(url: mount.hostURL, readOnly: mount.readOnly)
                fsCfg.share = VZSingleDirectoryShare(directory: sharedDir)
                fsDevices.append(fsCfg)
            }
            config.directorySharingDevices = fsDevices
        }

        // Virtio-BLK storage devices (.cached + .fsync eliminates F_FULLFSYNC NVMe flush stalls
        // while preserving POSIX fsync() and guest ext4 journal barrier=1 durability).
        if !options.blockDevices.isEmpty {
            var storageDevices: [VZStorageDeviceConfiguration] = []
            for disk in options.blockDevices {
                guard FileManager.default.fileExists(atPath: disk.imageURL.path) else {
                    throw MacmonyVMMError.missingFile(kind: "Disk image", path: disk.imageURL.path)
                }
                let attachment = try VZDiskImageStorageDeviceAttachment(
                    url: disk.imageURL,
                    readOnly: disk.readOnly,
                    cachingMode: .cached,
                    synchronizationMode: .fsync
                )
                storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
            }
            config.storageDevices = storageDevices
        }

        // Virtio-vsock & entropy
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // Virtio-net (NAT or live-toggleable unplugged mode) with stable MAC address.
        // macOS 27 Virtualization.framework requires a live VZNATNetworkDeviceAttachment at VM creation
        // for Virtio-NET link-status negotiation; when `attachDisconnectedNetworkDevice` is true with
        // `enableNATNetwork == false`, `MacmonyVirtualMachine.start()` disconnects the link immediately.
        if options.enableNATNetwork || options.attachDisconnectedNetworkDevice {
            let net = VZVirtioNetworkDeviceConfiguration()
            if let mac = VZMACAddress(string: options.macAddress) {
                net.macAddress = mac
            }
            net.attachment = VZNATNetworkDeviceAttachment()
            config.networkDevices = [net]
        }

        // Virtio-snd (CoreAudio output + optional opt-in microphone input)
        if options.enableAudio || options.enableMicrophone {
            let snd = VZVirtioSoundDeviceConfiguration()
            var streams: [VZVirtioSoundDeviceStreamConfiguration] = []
            if options.enableAudio {
                let outputStream = VZVirtioSoundDeviceOutputStreamConfiguration()
                outputStream.sink = VZHostAudioOutputStreamSink()
                streams.append(outputStream)
            }
            if options.enableMicrophone {
                let inputStream = VZVirtioSoundDeviceInputStreamConfiguration()
                inputStream.source = VZHostAudioInputStreamSource()
                streams.append(inputStream)
            }
            snd.streams = streams
            config.audioDevices = [snd]
        }

        // XHCI USB controller for macOS 27 native USB passthrough
        if options.enableUSBController {
            config.usbControllers = [VZXHCIControllerConfiguration()]
        }

        // USB keyboard + absolute screen-coordinate pointer
        if options.enableInputDevices {
            config.keyboards = [VZUSBKeyboardConfiguration()]
            config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }

        // Optional macOS 27 custom Virtio-GPU device
        if options.enableCustomVirtioGPU {
            if let gpuHost = virtioGPUHost {
                config.customVirtioDevices = [gpuHost.makeDeviceConfiguration()]
            } else if let gpuBridge = customVirtioGPUDelegate {
                let gpuCfg = VZCustomVirtioDeviceConfiguration()
                gpuCfg.deviceID = VirtioGPUWire.deviceID
                gpuCfg.pciClassID = VirtioGPUWire.pciClassID
                gpuCfg.pciSubclassID = VirtioGPUWire.pciSubclassID
                gpuCfg.virtioQueueCount = VirtioGPUWire.queueCount
                gpuCfg.supportsSaveRestore = true
                gpuCfg.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(
                    configurationData: Data(count: VirtioGPUWire.deviceConfigSize)
                )
                gpuCfg.sharedMemoryRegions = [
                    VZVirtioSharedMemoryRegionConfiguration(
                        regionID: VirtioGPUWire.shmRegionIDHostVisible,
                        size: options.customVirtioGPUSharedMemoryBytes
                    )
                ]
                gpuCfg.provider = VZCustomVirtioDeviceDelegateProvider(
                    deviceQueue: gpuBridge.deviceQueue,
                    delegate: gpuBridge
                )
                config.customVirtioDevices = [gpuCfg]
            }
        }

        return config
    }

    /// Assembles and runs `VZVirtualMachineConfiguration.validate()`.
    public static func build(
        options: MacmonyVMOptions,
        consoleInputReadHandle: FileHandle?,
        consoleOutputWriteHandle: FileHandle?,
        customVirtioGPUDelegate: CustomVirtioGPUHostBridge? = nil,
        virtioGPUHost: VirtioGPUDeviceHost? = nil,
        machineIdentifierOut: UnsafeMutablePointer<VZGenericMachineIdentifier?>? = nil
    ) throws -> VZVirtualMachineConfiguration {
        let config = try assemble(
            options: options,
            consoleInputReadHandle: consoleInputReadHandle,
            consoleOutputWriteHandle: consoleOutputWriteHandle,
            customVirtioGPUDelegate: customVirtioGPUDelegate,
            virtioGPUHost: virtioGPUHost,
            machineIdentifierOut: machineIdentifierOut
        )
        try config.validate()
        return config
    }
}
