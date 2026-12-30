import Darwin
import Foundation
import MacmonyDisplay
import MacmonyGPU
import MacmonySideload
import MacmonyVideo
import Virtualization

/// Stop outcome of a `MacmonyVirtualMachine` lifecycle.
public enum VMStopReason: Sendable {
    case guestStoppedCleanly
    case stoppedWithError(String)
}

/// Cumulative diagnostic counters for guest AF_VSOCK display, input, and clipboard connections.
public struct DisplayTransportStats: Sendable, Equatable {
    public var connectCount: Int = 0
    public var helloCount: Int = 0
    public var showCount: Int = 0
    public var zeroCopyShowCount: Int = 0
    public var vsockCopyShowCount: Int = 0
    public var doneCount: Int = 0
    public var vsyncCount: Int = 0
    public var resizeCount: Int = 0
    public var cursorUpdateCount: Int = 0
    public var disconnectCount: Int = 0
    public var lastDisconnectError: String = ""
    public var inputConnectCount: Int = 0
    public var inputPacketsSent: Int = 0
    public var clipboardConnectCount: Int = 0
    public var clipboardHostToGuestCount: Int = 0
    public var clipboardGuestToHostCount: Int = 0
    public var sideloadConnectCount: Int = 0
    public var sysdConnectCount: Int = 0
    public var sysdMessagesSent: Int = 0

    public init() {}
}

/// Manages a macOS 27 `VZVirtualMachine` instance, serial console capture, AF_VSOCK display/input/clipboard/sysd
/// listeners, pause/resume/save/restore lifecycle, USB passthrough, and optional `VirtioGPUDeviceHost`.
public final class MacmonyVirtualMachine: NSObject, VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate, VZUSBController.Delegate, @unchecked Sendable {
    public let options: MacmonyVMOptions
    public private(set) var displayGeometry: DisplayGeometry
    public let customVirtioGPUBridge: CustomVirtioGPUHostBridge?
    public let virtioGPUHost: VirtioGPUDeviceHost?
    public let machineIdentifier: VZGenericMachineIdentifier
    public let saveRestoreSupported: Bool
    public let saveRestoreValidationError: String
    public let videoService = VideoSocketService()
    public let cameraService: CameraSocketService

    private let vmQueue: DispatchQueue
    private let consoleInputPipe = Pipe()
    private let consoleOutputPipe = Pipe()
    private let bootProgressTracker: BootProgressTracker
    private let serialCapture: SerialConsoleCapture
    private let vm: VZVirtualMachine
    private let displaySocketListener = VZVirtioSocketListener()
    private let inputSocketListener = VZVirtioSocketListener()
    private let clipboardSocketListener = VZVirtioSocketListener()
    private let videoSocketListener = VZVirtioSocketListener()
    private let sideloadSocketListener = VZVirtioSocketListener()
    private let sysdSocketListener = VZVirtioSocketListener()
    private let cameraSocketListener = VZVirtioSocketListener()
    private let sysdTxQueue = DispatchQueue(label: "org.macmony.vmm.sysd.tx", qos: .utility)
    private var customSocketListeners: [UInt32: VZVirtioSocketListener] = [:]

    private let lock = NSLock()
    private var exclusiveDiskLockFDs: [Int32] = []
    private var activeDisplaySessions: [ObjectIdentifier: DisplaySession] = [:]
    private var activeInputSessions: [ObjectIdentifier: InputSession] = [:]
    private var activeClipboardSessions: [ObjectIdentifier: ClipboardSession] = [:]
    private var activeSideloadSessions: [ObjectIdentifier: SideloadSession] = [:]
    private var activeSystemSyncSessions: [ObjectIdentifier: SystemSyncSession] = [:]
    private var latestSideloadSession: SideloadSession?
    private var transportStats = DisplayTransportStats()
    private var stopReason: VMStopReason?
    private let stopSemaphore = DispatchSemaphore(value: 0)
    private var stopSignaled = false
    private let enableVsyncTimer: Bool
    private var externalVsyncEnabled = false
    private var displayCapabilities: DisplayCapabilities?

    public var onDisplayClientConnected: (@Sendable (UInt32) -> Void)?
    public var onDisplayHandshake: (@Sendable (DisplayGeometry) -> Void)?
    public var onDisplayClientDisconnected: (@Sendable (Error?) -> Void)?
    public var onInputClientConnected: (@Sendable (UInt32) -> Void)?
    public var onInputClientDisconnected: (@Sendable () -> Void)?
    public var onClipboardClientConnected: (@Sendable (UInt32) -> Void)?
    public var onGuestClipboardText: (@Sendable (String) -> Void)?
    public var onHostClipboardRequested: (@Sendable () -> String?)?
    public var onGuestClipboardImage: (@Sendable (Data) -> Void)?
    public var onHostClipboardImageRequested: (@Sendable () -> Data?)?
    public var onGuestClipboardHTML: (@Sendable (ClipboardHTMLPayload) -> Void)?
    public var onHostClipboardHTMLRequested: (@Sendable () -> ClipboardHTMLPayload?)?
    public var onClipboardAck: (@Sendable (UInt32) -> Void)?
    public var onSideloadClientConnected: (@Sendable (UInt32) -> Void)?
    public var onSideloadClientReady: (@Sendable (SideloadDaemonInfo) -> Void)?
    public var onSideloadClientDisconnected: (@Sendable (Error?) -> Void)?
    public var onSystemSyncClientConnected: (@Sendable (UInt32) -> Void)?
    public var onSystemSyncHello: (@Sendable (Int) -> Void)?
    public var onSystemSyncLocationRequest: (@Sendable (Bool) -> Void)?
    public var onSystemSyncClientDisconnected: (@Sendable (Error?) -> Void)?
    public var onUSBPassthroughDeviceDisconnected: (@Sendable (VZUSBPassthroughDevice) -> Void)?
    public var onFrame: (@Sendable (DisplayFrame) -> Void)?
    public var onResourceFrame: (@Sendable (UInt64, DisplayResourceFrameHeader) -> Void)?
    /// Optional async zero-copy resource frame handler allowing non-blocking GPU snapshot blits
    /// while deferring `MDISP_DONE` until the completion closure runs.
    public var onResourceFrameAsync: (@Sendable (UInt64, DisplayResourceFrameHeader, @escaping @Sendable () -> Void) -> Void)?
    public var onVirtioGPUScanoutFrame: (@Sendable (DisplayFrame) -> Void)?
    public var onCursorUpdate: (@Sendable (DisplayCursorUpdate) -> Void)?
    public var onDisplayPowerChanged: (@Sendable (Bool) -> Void)?
    public var onVMStopped: (@Sendable (VMStopReason) -> Void)?
    public var onBootPhaseChanged: (@Sendable (VMBootPhase) -> Void)? {
        get { bootProgressTracker.onPhaseChanged }
        set { bootProgressTracker.onPhaseChanged = newValue }
    }
    public var currentBootPhase: VMBootPhase {
        bootProgressTracker.currentPhase
    }
    public var frameProfiler: FrameProfiler? {
        didSet {
            virtioGPUHost?.frameProfiler = frameProfiler
            lock.lock()
            let sessions = Array(activeInputSessions.values)
            lock.unlock()
            for session in sessions {
                session.frameProfiler = frameProfiler
            }
        }
    }

    public var inputSessionStats: (coalescedMoves: UInt64, batchesWritten: UInt64) {
        lock.lock()
        let sessions = Array(activeInputSessions.values)
        lock.unlock()
        var coalesced: UInt64 = 0
        var written: UInt64 = 0
        for s in sessions {
            coalesced += s.coalescedMoveCount
            written += s.batchesWritten
        }
        return (coalesced, written)
    }

    public init(
        options: MacmonyVMOptions,
        displayGeometry: DisplayGeometry = DisplayGeometry(),
        displayCapabilities: DisplayCapabilities? = nil,
        virtioGPUBackend: VirtioGPURendererBackend? = nil,
        serialLogURL: URL? = nil,
        hilogLogURL: URL? = nil,
        echoSerialToStdout: Bool = true,
        enableVsyncTimer: Bool = true,
        onSerialOutput: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.options = options
        self.displayGeometry = displayGeometry
        self.displayCapabilities = displayCapabilities
        self.enableVsyncTimer = enableVsyncTimer
        self.cameraService = CameraSocketService(
            isEnabled: options.enableCamera || options.useTestCamera,
            useSyntheticTestCamera: options.useTestCamera
        )

        // Acquire non-blocking exclusive BSD locks on sibling `<disk>.lock` files (never on the disk
        // image itself, which Virtualization.framework's XPC helper opens exclusively) so two Macmony
        // processes can never mount the same RW ext4 rootfs image concurrently.
        var acquiredLockFDs: [Int32] = []
        for disk in options.blockDevices where !disk.readOnly {
            let lockPath = disk.imageURL.path + ".lock"
            let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o644)
            if fd < 0 {
                let err = errno
                for prev in acquiredLockFDs { Darwin.close(prev) }
                if err == EWOULDBLOCK || err == EAGAIN {
                    throw MacmonyVMMError.diskImageBusy(path: disk.imageURL.path)
                }
                throw MacmonyVMMError.vmStartFailed("Failed to lock disk image \(disk.imageURL.path): errno=\(err)")
            } else {
                acquiredLockFDs.append(fd)
            }
        }
        self.exclusiveDiskLockFDs = acquiredLockFDs
        let releaseOnInitFailure: () -> Void = {
            for fd in acquiredLockFDs {
                Darwin.close(fd)
            }
        }

        if options.enableCustomVirtioGPU, let gpuBackend = virtioGPUBackend {
            self.virtioGPUHost = VirtioGPUDeviceHost(
                backend: gpuBackend,
                displayGeometry: displayGeometry,
                sharedMemoryBytes: options.customVirtioGPUSharedMemoryBytes
            )
            self.customVirtioGPUBridge = nil
        } else {
            self.virtioGPUHost = nil
            self.customVirtioGPUBridge = options.enableCustomVirtioGPU ? CustomVirtioGPUHostBridge() : nil
        }
        let tracker = BootProgressTracker()
        self.bootProgressTracker = tracker
        do {
            self.serialCapture = try SerialConsoleCapture(
                readHandle: consoleOutputPipe.fileHandleForReading,
                logFileURL: serialLogURL,
                hilogFileURL: hilogLogURL,
                echoToStdout: echoSerialToStdout,
                onOutput: onSerialOutput,
                onLine: { line in
                    tracker.processLine(line)
                }
            )

            var resolvedMachineID: VZGenericMachineIdentifier? = nil
            let config = try MacmonyVMConfigurationBuilder.build(
                options: options,
                consoleInputReadHandle: consoleInputPipe.fileHandleForReading,
                consoleOutputWriteHandle: consoleOutputPipe.fileHandleForWriting,
                customVirtioGPUDelegate: self.customVirtioGPUBridge,
                virtioGPUHost: self.virtioGPUHost,
                machineIdentifierOut: &resolvedMachineID
            )
            self.machineIdentifier = resolvedMachineID ?? VZGenericMachineIdentifier()

            var srOk = false
            var srErr = ""
            do {
                try config.validateSaveRestoreSupport()
                srOk = true
            } catch {
                let ns = error as NSError
                srErr = "\(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
            }
            self.saveRestoreSupported = srOk
            self.saveRestoreValidationError = srErr

            let queue = DispatchQueue(label: "org.macmony.vmm.vm")
            self.vmQueue = queue
            var createdVM: VZVirtualMachine?
            queue.sync {
                createdVM = VZVirtualMachine(configuration: config, queue: queue)
            }
            guard let instance = createdVM else {
                throw MacmonyVMMError.vmStartFailed("Failed to instantiate VZVirtualMachine")
            }
            self.vm = instance
        } catch {
            releaseOnInitFailure()
            throw error
        }

        super.init()

        if let gpuHost = self.virtioGPUHost {
            gpuHost.onScanoutFrame = { [weak self] frame in
                // Do not advance bootProgressTracker here: Linux virtio-gpu fbcon flushes a blank
                // console scanout ~0.3s into kernel boot long before HarmonyOS composes its first frame.
                self?.onVirtioGPUScanoutFrame?(frame)
            }
        }
        if let backend = virtioGPUBackend {
            self.videoService.directYUVBlitHandler = { [weak backend] yResID, uvResID, srcY, srcUV, width, height, is10Bit, swapUV in
                guard let backend else { return false }
                return backend.blitNV12MetalTextures(
                    yResourceID: yResID,
                    uvResourceID: uvResID,
                    srcYTexture: srcY,
                    srcUVTexture: srcUV,
                    width: width,
                    height: height,
                    is10Bit: is10Bit,
                    swapUV: swapUV
                )
            }
            self.videoService.directYUVBlitAsyncHandler = { [weak backend] yResID, uvResID, srcY, srcUV, width, height, is10Bit, swapUV, completion in
                guard let backend else { return false }
                return backend.blitNV12MetalTexturesAsync(
                    yResourceID: yResID,
                    uvResourceID: uvResID,
                    srcYTexture: srcY,
                    srcUVTexture: srcUV,
                    width: width,
                    height: height,
                    is10Bit: is10Bit,
                    swapUV: swapUV,
                    completion: completion
                )
            }
            self.videoService.directScanoutTextureProvider = { [weak backend] resID, width, height, colorFormat, device in
                guard let backend else { return nil }
                let virglFmt: UInt32
                switch colorFormat {
                case 20: virglFmt = 1          // B8G8R8A8_UNORM
                case 34: virglFmt = 0x30334241 // DRM_FORMAT_ABGR2101010 ("AB30")
                case 13: virglFmt = 134        // R8G8B8X8_UNORM
                default: virglFmt = 67         // R8G8B8A8_UNORM
                }
                backend.setScanoutInfo(
                    resourceID: resID,
                    width: width,
                    height: height,
                    format: virglFmt,
                    stride: width * 4,
                    offset: 0
                )
                return backend.exportScanoutTexture(resourceID: resID, device: device)
            }
        }

        vmQueue.sync {
            self.vm.delegate = self
            for usbController in self.vm.usbControllers {
                usbController.delegate = self
            }
            self.displaySocketListener.delegate = self
            self.inputSocketListener.delegate = self
            self.clipboardSocketListener.delegate = self
            self.videoSocketListener.delegate = self.videoService
            self.sideloadSocketListener.delegate = self
            self.sysdSocketListener.delegate = self
            self.cameraSocketListener.delegate = self.cameraService
            if let socketDevice = self.vm.socketDevices.first as? VZVirtioSocketDevice {
                socketDevice.setSocketListener(self.displaySocketListener, forPort: options.displayVsockPort)
                if options.inputVsockPort != options.displayVsockPort {
                    socketDevice.setSocketListener(self.inputSocketListener, forPort: options.inputVsockPort)
                }
                if options.enableClipboard
                    && options.clipboardVsockPort != options.displayVsockPort
                    && options.clipboardVsockPort != options.inputVsockPort
                {
                    socketDevice.setSocketListener(self.clipboardSocketListener, forPort: options.clipboardVsockPort)
                }
                if options.enableVideoToolbox
                    && options.videoVsockPort != options.displayVsockPort
                    && options.videoVsockPort != options.inputVsockPort
                    && options.videoVsockPort != options.clipboardVsockPort
                {
                    socketDevice.setSocketListener(self.videoSocketListener, forPort: options.videoVsockPort)
                }
                if options.enableSideload
                    && options.sideloadVsockPort != options.displayVsockPort
                    && options.sideloadVsockPort != options.inputVsockPort
                    && options.sideloadVsockPort != options.clipboardVsockPort
                    && options.sideloadVsockPort != options.videoVsockPort
                {
                    socketDevice.setSocketListener(self.sideloadSocketListener, forPort: options.sideloadVsockPort)
                }
                if options.enableSystemSync
                    && options.systemSyncVsockPort != options.displayVsockPort
                    && options.systemSyncVsockPort != options.inputVsockPort
                    && options.systemSyncVsockPort != options.clipboardVsockPort
                    && options.systemSyncVsockPort != options.videoVsockPort
                    && options.systemSyncVsockPort != options.sideloadVsockPort
                {
                    socketDevice.setSocketListener(self.sysdSocketListener, forPort: options.systemSyncVsockPort)
                }
                if options.cameraVsockPort != options.displayVsockPort
                    && options.cameraVsockPort != options.inputVsockPort
                    && options.cameraVsockPort != options.clipboardVsockPort
                    && options.cameraVsockPort != options.videoVsockPort
                    && options.cameraVsockPort != options.sideloadVsockPort
                    && options.cameraVsockPort != options.systemSyncVsockPort
                {
                    socketDevice.setSocketListener(self.cameraSocketListener, forPort: options.cameraVsockPort)
                }
            }
        }
    }

    /// Registers an external `VZVirtioSocketListener` (such as video decode port 5003 or sideload port 5004)
    /// on the VM's Virtio socket device.
    public func registerSocketListener(_ listener: VZVirtioSocketListener, forPort port: UInt32) {
        let box = ListenerRegistrationBox(listener: listener, port: port)
        vmQueue.sync {
            self.customSocketListeners[box.port] = box.listener
            if let socketDevice = self.vm.socketDevices.first as? VZVirtioSocketDevice {
                socketDevice.setSocketListener(box.listener, forPort: box.port)
            }
        }
    }

    /// Hot-plugs or unplugs the guest Virtio-NET NAT attachment live while the VM is running.
    @discardableResult
    public func setNetworkConnected(_ connected: Bool) -> Bool {
        vmQueue.sync {
            guard let netDev = self.vm.networkDevices.first else { return false }
            netDev.attachment = connected ? VZNATNetworkDeviceAttachment() : nil
            return true
        }
    }

    /// Snapshot of cumulative VideoToolbox decode telemetry.
    public var videoDecoderStats: VideoDecoderStats {
        videoService.stats
    }

    /// Snapshot of cumulative AF_VSOCK `MCAM` camera passthrough telemetry.
    public var cameraTransportStats: CameraTransportStats {
        cameraService.stats
    }

    /// Enables or disables on-demand host camera passthrough live (disabling immediately stops capture / turns LED off).
    public func setCameraEnabled(_ enabled: Bool) {
        cameraService.isEnabled = enabled
    }

    /// Snapshot of cumulative AF_VSOCK display, input, and clipboard transport counters.
    public var displayTransportStats: DisplayTransportStats {
        lock.lock(); defer { lock.unlock() }
        return transportStats
    }

    /// Returns `true` when at least one guest input daemon is connected on the input vsock port.
    public var hasConnectedInputClient: Bool {
        lock.lock(); defer { lock.unlock() }
        return !activeInputSessions.isEmpty
    }

    /// Returns the most recently connected guest `SideloadSession`, if any.
    public var activeSideloadSession: SideloadSession? {
        lock.lock(); defer { lock.unlock() }
        if let latest = latestSideloadSession, latest.isReady {
            return latest
        }
        return activeSideloadSessions.values.first(where: { $0.isReady }) ?? latestSideloadSession ?? activeSideloadSessions.values.first
    }

    /// Returns `true` when at least one guest clipboard daemon is connected on the clipboard vsock port.
    public var hasConnectedClipboardClient: Bool {
        lock.lock(); defer { lock.unlock() }
        return !activeClipboardSessions.isEmpty
    }

    /// Returns `true` when at least one guest `macmony_sysd` daemon is connected on port 5005.
    public var hasConnectedSystemSyncClient: Bool {
        lock.lock(); defer { lock.unlock() }
        return !activeSystemSyncSessions.isEmpty
    }

    /// Sends a `SystemSyncMessage` synchronously to all connected guest `macmony_sysd` sessions.
    @discardableResult
    public func sendSystemSyncMessage(_ message: SystemSyncMessage) -> Bool {
        lock.lock()
        let sessions = Array(activeSystemSyncSessions.values)
        lock.unlock()
        guard !sessions.isEmpty else { return false }

        var delivered = false
        for session in sessions {
            do {
                try session.send(message)
                delivered = true
            } catch {
                session.stop()
            }
        }
        if delivered {
            lock.lock()
            transportStats.sysdMessagesSent += 1
            lock.unlock()
        }
        return delivered
    }

    /// Asynchronously dispatches a `SystemSyncMessage` on the dedicated `sysdTxQueue` so callers
    /// on `@MainActor` or monitor callbacks never block on socket writes.
    public func sendSystemSyncMessageAsync(_ message: SystemSyncMessage) {
        sysdTxQueue.async { [weak self] in
            _ = self?.sendSystemSyncMessage(message)
        }
    }

    /// Attaches any macOS 27 `VZUSBDevice` (`VZUSBPassthroughDevice` or `VZUSBMassStorageDevice`)
    /// to the VM's XHCI controller on `vmQueue`.
    public func attachUSBDevice(
        _ device: any VZUSBDevice,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        let box = AnyUSBDeviceBox(device)
        vmQueue.async {
            guard let controller = self.vm.usbControllers.first else {
                completion(.failure(MacmonyVMMError.vmStateOperationFailed(
                    operation: "usb-attach",
                    detail: "No XHCI USB controller configured on VM"
                )))
                return
            }
            controller.attach(device: box.device) { error in
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    /// Detaches any macOS 27 `VZUSBDevice` from the VM's XHCI controller on `vmQueue`.
    public func detachUSBDevice(
        _ device: any VZUSBDevice,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        let box = AnyUSBDeviceBox(device)
        vmQueue.async {
            guard let controller = self.vm.usbControllers.first else {
                completion(.success(()))
                return
            }
            controller.detach(device: box.device) { error in
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    /// Attaches a macOS 27 `VZUSBPassthroughDevice` to the VM's XHCI controller on `vmQueue`.
    public func attachUSBPassthroughDevice(
        _ device: VZUSBPassthroughDevice,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        attachUSBDevice(device, completion: completion)
    }

    /// Detaches a macOS 27 `VZUSBPassthroughDevice` from the VM's XHCI controller on `vmQueue`.
    public func detachUSBPassthroughDevice(
        _ device: VZUSBPassthroughDevice,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        detachUSBDevice(device, completion: completion)
    }

    /// Synchronously hot-attaches a raw disk image as a `VZUSBMassStorageDevice` onto the live VM's
    /// XHCI controller, exercising the identical guest `xhci_hcd -> usb-storage -> /dev/sdX` path.
    public func attachUSBMassStorage(
        imageURL: URL,
        readOnly: Bool = false,
        timeoutSeconds: Double = 10.0
    ) throws -> VZUSBMassStorageDevice {
        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            throw MacmonyVMMError.missingFile(kind: "USB disk image", path: imageURL.path)
        }
        let attachment = try VZDiskImageStorageDeviceAttachment(
            url: imageURL,
            readOnly: readOnly,
            cachingMode: .cached,
            synchronizationMode: .fsync
        )
        let cfg = VZUSBMassStorageDeviceConfiguration(attachment: attachment)
        let device = VZUSBMassStorageDevice(configuration: cfg)
        let sem = DispatchSemaphore(value: 0)
        let errBox = ErrorBox()
        attachUSBDevice(device) { result in
            if case .failure(let err) = result {
                errBox.set(err)
            }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStateOperationFailed(operation: "usb-attach", detail: "timed out")
        }
        if let err = errBox.get() {
            throw err
        }
        return device
    }

    /// Synchronously hot-detaches a previously attached `VZUSBMassStorageDevice` from the live VM.
    public func detachUSBMassStorage(
        _ device: VZUSBMassStorageDevice,
        timeoutSeconds: Double = 10.0
    ) throws {
        let sem = DispatchSemaphore(value: 0)
        let errBox = ErrorBox()
        detachUSBDevice(device) { result in
            if case .failure(let err) = result {
                errBox.set(err)
            }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStateOperationFailed(operation: "usb-detach", detail: "timed out")
        }
        if let err = errBox.get() {
            throw err
        }
    }

    /// Enables or disables external `CAMetalDisplayLink`-driven vsync pacing for all display sessions.
    public func setExternalVsyncEnabled(_ enabled: Bool) {
        lock.lock()
        externalVsyncEnabled = enabled
        let sessions = Array(activeDisplaySessions.values)
        lock.unlock()
        for session in sessions {
            session.setExternalVsyncEnabled(enabled)
        }
    }

    /// Forwards a `CAMetalDisplayLink` vsync timestamp to connected guest display sessions.
    public func emitExternalVsync(timestampNs: UInt64) {
        lock.lock()
        guard externalVsyncEnabled else {
            lock.unlock()
            return
        }
        let sessions = Array(activeDisplaySessions.values)
        lock.unlock()
        for session in sessions {
            session.sendExternalVsync(timestampNs: timestampNs)
        }
    }

    /// Sends live host physical display & EDR/HDR capabilities (`MDISP_DISPLAY_CAPS`) to all connected display sessions.
    @discardableResult
    public func updateDisplayCapabilities(_ caps: DisplayCapabilities) -> Bool {
        lock.lock()
        let unchanged = (displayCapabilities == caps)
        displayCapabilities = caps
        let sessions = Array(activeDisplaySessions.values)
        lock.unlock()
        guard !unchanged else { return true }

        var sent = false
        for session in sessions {
            do {
                try session.sendDisplayCapabilities(caps)
                sent = true
            } catch {
                session.stop()
            }
        }
        return sent
    }

    /// Sends a dynamic geometry resize (`MDISP_RESIZE`) to all connected guest display sessions.
    @discardableResult
    public func sendDisplayResize(_ newGeometry: DisplayGeometry) -> Bool {
        lock.lock()
        displayGeometry = newGeometry
        let sessions = Array(activeDisplaySessions.values)
        lock.unlock()
        guard !sessions.isEmpty else { return false }

        var delivered = false
        for session in sessions {
            do {
                try session.sendResize(newGeometry)
                delivered = true
            } catch {
                session.stop()
            }
        }
        if delivered {
            lock.lock()
            transportStats.resizeCount += 1
            lock.unlock()
        }
        return delivered
    }

    /// Sends a batch of input packets to all connected guest input daemons synchronously.
    @discardableResult
    public func sendInputPackets(_ packets: [InputPacket]) -> Bool {
        guard !packets.isEmpty else { return false }
        lock.lock()
        let sessions = Array(activeInputSessions.values)
        lock.unlock()
        guard !sessions.isEmpty else { return false }

        var delivered = false
        for session in sessions {
            do {
                try session.send(packets)
                delivered = true
            } catch {
                session.stop()
            }
        }
        if delivered {
            lock.lock()
            transportStats.inputPacketsSent += packets.count
            lock.unlock()
        }
        return delivered
    }

    /// Dispatches input packets asynchronously onto each `InputSession`'s `.userInteractive` queue
    /// so interactive AppKit key/mouse handlers return immediately without blocking `@MainActor`.
    public func sendInputPacketsAsync(_ packets: [InputPacket]) {
        guard !packets.isEmpty else { return }
        lock.lock()
        let sessions = Array(activeInputSessions.values)
        if !sessions.isEmpty {
            transportStats.inputPacketsSent += packets.count
        }
        lock.unlock()
        for session in sessions {
            session.sendAsync(packets)
        }
    }

    /// Sends UTF-8 clipboard text to connected guest clipboard daemons (`MCLP_SET_TEXT`).
    @discardableResult
    public func sendClipboardText(_ text: String) -> Bool {
        sendClipboardMessage(.setText(text), countHostToGuest: true)
    }

    /// Sends a PNG clipboard image to connected guest clipboard daemons (`MCLP_SET_IMAGE`).
    @discardableResult
    public func sendClipboardImage(_ pngData: Data) -> Bool {
        sendClipboardMessage(.setImage(pngData), countHostToGuest: true)
    }

    /// Sends an atomic HTML + plain-text clipboard payload to connected guest daemons (`MCLP_SET_HTML`).
    @discardableResult
    public func sendClipboardHTML(_ payload: ClipboardHTMLPayload) -> Bool {
        sendClipboardMessage(.setHTML(payload), countHostToGuest: true)
    }

    /// Sends typed host clipboard content (`text`, `imagePNG`, or `html`) to connected guest daemons.
    @discardableResult
    public func sendClipboardContent(_ content: ClipboardContent) -> Bool {
        switch content {
        case .text(let s): return sendClipboardText(s)
        case .imagePNG(let png): return sendClipboardImage(png)
        case .html(let html): return sendClipboardHTML(html)
        }
    }

    /// Requests the current guest clipboard text (`MCLP_GET_TEXT`; response arrives via `onGuestClipboardText`).
    @discardableResult
    public func requestGuestClipboardText() -> Bool {
        sendClipboardMessage(.getText, countHostToGuest: false)
    }

    /// Requests the current guest clipboard PNG image (`MCLP_GET_IMAGE`; response arrives via `onGuestClipboardImage`).
    @discardableResult
    public func requestGuestClipboardImage() -> Bool {
        sendClipboardMessage(.getImage, countHostToGuest: false)
    }

    /// Requests the current guest clipboard HTML (`MCLP_GET_HTML`; response arrives via `onGuestClipboardHTML`).
    @discardableResult
    public func requestGuestClipboardHTML() -> Bool {
        sendClipboardMessage(.getHTML, countHostToGuest: false)
    }

    /// Commits UTF-8 / IME text into the focused guest input field (`MCLP_COMMIT_TEXT`).
    @discardableResult
    public func commitIMEText(_ text: String) -> Bool {
        sendClipboardMessage(.commitText(text), countHostToGuest: true)
    }

    private func sendClipboardMessage(_ message: ClipboardMessage, countHostToGuest: Bool) -> Bool {
        lock.lock()
        let sessions = Array(activeClipboardSessions.values)
        lock.unlock()
        guard !sessions.isEmpty else { return false }

        var delivered = false
        for session in sessions {
            do {
                try session.send(message)
                delivered = true
            } catch {
                session.stop()
            }
        }
        if delivered && countHostToGuest {
            lock.lock()
            transportStats.clipboardHostToGuestCount += 1
            lock.unlock()
        }
        return delivered
    }

    // MARK: - Lifecycle (Start / Pause / Resume / Save / Restore / Stop)

    /// Starts serial capture and boots the virtual machine synchronously (waits for `vm.start` completion).
    public func start(timeoutSeconds: Double = 15.0) throws {
        serialCapture.start()

        let startSem = DispatchSemaphore(value: 0)
        let errorBox = ErrorBox()

        vmQueue.async {
            self.vm.start { result in
                switch result {
                case .success:
                    if !self.options.enableNATNetwork && self.options.attachDisconnectedNetworkDevice {
                        self.vm.networkDevices.first?.attachment = nil
                    }
                case .failure(let error):
                    errorBox.set(error)
                }
                startSem.signal()
            }
        }

        guard startSem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStartFailed("Timed out waiting for VZVirtualMachine.start()")
        }
        if let err = errorBox.get() as NSError? {
            throw MacmonyVMMError.vmStartFailed("\(err.domain) (\(err.code)): \(err.localizedDescription)")
        }
    }

    /// Pauses a running virtual machine synchronously.
    public func pause(timeoutSeconds: Double = 15.0) throws {
        let sem = DispatchSemaphore(value: 0)
        let errorBox = ErrorBox()
        vmQueue.async {
            self.vm.pause { result in
                if case .failure(let err) = result {
                    errorBox.set(err)
                }
                sem.signal()
            }
        }
        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStateOperationFailed(operation: "pause", detail: "timed out")
        }
        if let err = errorBox.get() as NSError? {
            throw MacmonyVMMError.vmStateOperationFailed(
                operation: "pause",
                detail: "\(err.domain) (\(err.code)): \(err.localizedDescription)"
            )
        }
    }

    /// Resumes a paused virtual machine synchronously.
    public func resume(timeoutSeconds: Double = 15.0) throws {
        let sem = DispatchSemaphore(value: 0)
        let errorBox = ErrorBox()
        vmQueue.async {
            self.vm.resume { result in
                if case .failure(let err) = result {
                    errorBox.set(err)
                }
                sem.signal()
            }
        }
        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStateOperationFailed(operation: "resume", detail: "timed out")
        }
        if let err = errorBox.get() as NSError? {
            throw MacmonyVMMError.vmStateOperationFailed(
                operation: "resume",
                detail: "\(err.domain) (\(err.code)): \(err.localizedDescription)"
            )
        }
    }

    /// Saves a paused VM's state to `url` and writes matching `VMSavedStateMetadata` sidecar JSON.
    public func saveMachineState(to url: URL, timeoutSeconds: Double = 60.0) throws {
        guard saveRestoreSupported else {
            throw MacmonyVMMError.vmStateOperationFailed(
                operation: "save",
                detail: saveRestoreValidationError.isEmpty ? "configuration does not support save/restore" : saveRestoreValidationError
            )
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sem = DispatchSemaphore(value: 0)
        let errorBox = ErrorBox()
        vmQueue.async {
            self.vm.saveMachineStateTo(url: url) { err in
                if let err {
                    errorBox.set(err)
                }
                sem.signal()
            }
        }
        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStateOperationFailed(operation: "save", detail: "timed out")
        }
        if let err = errorBox.get() as NSError? {
            throw MacmonyVMMError.vmStateOperationFailed(
                operation: "save",
                detail: "\(err.domain) (\(err.code)): \(err.localizedDescription)"
            )
        }
        let meta = VMSavedStateMetadata(
            machineIdentifier: machineIdentifier,
            macAddress: options.macAddress,
            cpuCount: options.cpuCount,
            memorySizeBytes: options.memorySizeBytes
        )
        let metaData = try JSONEncoder().encode(meta)
        try metaData.write(to: VMSavedStateMetadata.sidecarURL(for: url))
    }

    /// Restores a stopped VM into the paused state from `url` and starts serial capture.
    public func restoreMachineState(from url: URL, timeoutSeconds: Double = 60.0) throws {
        serialCapture.start()
        let sem = DispatchSemaphore(value: 0)
        let errorBox = ErrorBox()
        vmQueue.async {
            self.vm.restoreMachineStateFrom(url: url) { err in
                if let err {
                    errorBox.set(err)
                }
                sem.signal()
            }
        }
        guard sem.wait(timeout: .now() + timeoutSeconds) == .success else {
            throw MacmonyVMMError.vmStateOperationFailed(operation: "restore", detail: "timed out")
        }
        if let err = errorBox.get() as NSError? {
            throw MacmonyVMMError.vmStateOperationFailed(
                operation: "restore",
                detail: "\(err.domain) (\(err.code)): \(err.localizedDescription)"
            )
        }
    }

    /// Requests a graceful guest shutdown.
    ///
    /// Prefers sending `{"type":"shutdown"}` over `macmony_sysd` (AF_VSOCK port 5005) so the guest
    /// tears down directly without injecting ACPI `KEY_POWER` into HarmonyOS `mmi_service` (which
    /// otherwise plays a lockscreen animation before powering off). Falls back to ACPI `requestStop()`
    /// when `macmony_sysd` is unavailable, and finally to `forceStop()` if the grace window elapses.
    public func stopGracefully(graceSeconds: Double = 5.0) {
        let isRunning = vmQueue.sync { vm.state == .running }
        if isRunning && hasConnectedSystemSyncClient && sendSystemSyncMessage(.shutdown) {
            if stopSemaphore.wait(timeout: .now() + graceSeconds) == .success {
                cleanupAfterStop()
                return
            }
        }

        let requested = vmQueue.sync { () -> Bool in
            guard vm.state == .running else { return false }
            if vm.canRequestStop {
                do {
                    try vm.requestStop()
                    return true
                } catch {
                    return false
                }
            }
            return false
        }

        if requested {
            let fallbackWait = hasConnectedSystemSyncClient ? min(2.0, graceSeconds) : graceSeconds
            if stopSemaphore.wait(timeout: .now() + fallbackWait) == .success {
                cleanupAfterStop()
                return
            }
        }
        forceStop()
    }

    /// Immediately stops the virtual machine and closes active display, input, and clipboard sessions.
    public func forceStop(timeoutSeconds: Double = 5.0) {
        let sem = DispatchSemaphore(value: 0)
        vmQueue.async {
            if self.vm.canStop {
                self.vm.stop { _ in sem.signal() }
            } else {
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + timeoutSeconds)
        signalStopped(.guestStoppedCleanly)
        cleanupAfterStop()
    }

    /// Blocks until the virtual machine stops or the timeout elapses.
    public func waitForStop(timeoutSeconds: Double) -> VMStopReason? {
        if stopSemaphore.wait(timeout: .now() + timeoutSeconds) == .success {
            cleanupAfterStop()
            lock.lock(); defer { lock.unlock() }
            return stopReason
        }
        return nil
    }

    /// Full UTF-8 decoded serial console log captured so far.
    public var serialLogText: String {
        serialCapture.capturedText
    }

    private func cleanupAfterStop() {
        lock.lock()
        let displaySessions = Array(activeDisplaySessions.values)
        activeDisplaySessions.removeAll()
        let inputSessions = Array(activeInputSessions.values)
        activeInputSessions.removeAll()
        let clipboardSessions = Array(activeClipboardSessions.values)
        activeClipboardSessions.removeAll()
        let sideloadSessions = Array(activeSideloadSessions.values)
        activeSideloadSessions.removeAll()
        let sysdSessions = Array(activeSystemSyncSessions.values)
        activeSystemSyncSessions.removeAll()
        latestSideloadSession = nil
        lock.unlock()

        for session in displaySessions { session.stop() }
        for session in inputSessions { session.stop() }
        for session in clipboardSessions { session.stop() }
        for session in sideloadSessions { session.stop() }
        for session in sysdSessions { session.stop() }
        videoService.directScanoutTextureProvider = nil
        videoService.directYUVBlitAsyncHandler = nil
        videoService.directYUVBlitHandler = nil
        videoService.directNV12BlitHandler = nil
        videoService.stopAll()
        cameraService.stopAll()

        try? consoleOutputPipe.fileHandleForWriting.close()
        try? consoleInputPipe.fileHandleForWriting.close()
        serialCapture.waitForDrain(timeoutSeconds: 2.0)
        releaseExclusiveDiskLocks()
    }

    private func releaseExclusiveDiskLocks() {
        lock.lock()
        let fds = exclusiveDiskLockFDs
        exclusiveDiskLockFDs.removeAll()
        lock.unlock()
        for fd in fds {
            Darwin.close(fd)
        }
    }

    deinit {
        releaseExclusiveDiskLocks()
    }

    private func signalStopped(_ reason: VMStopReason) {
        lock.lock()
        guard !stopSignaled else {
            lock.unlock()
            return
        }
        stopSignaled = true
        stopReason = reason
        let callback = onVMStopped
        lock.unlock()

        stopSemaphore.signal()
        callback?(reason)
    }

    // MARK: - VZVirtualMachineDelegate

    public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        signalStopped(.guestStoppedCleanly)
    }

    public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let nsErr = error as NSError
        signalStopped(.stoppedWithError("\(nsErr.domain) (\(nsErr.code)): \(nsErr.localizedDescription)"))
    }

    // MARK: - VZUSBController.Delegate

    public func usbController(
        _ usbController: VZUSBController,
        usbPassthroughDeviceDidDisconnect device: VZUSBPassthroughDevice
    ) {
        onUSBPassthroughDeviceDisconnected?(device)
    }

    // MARK: - VZVirtioSocketListenerDelegate

    public func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        if listener === inputSocketListener {
            return acceptInputConnection(connection)
        }
        if listener === clipboardSocketListener {
            return acceptClipboardConnection(connection)
        }
        if listener === sideloadSocketListener {
            return acceptSideloadConnection(connection)
        }
        if listener === sysdSocketListener {
            return acceptSystemSyncConnection(connection)
        }
        return acceptDisplayConnection(connection)
    }

    private func acceptDisplayConnection(_ connection: VZVirtioSocketConnection) -> Bool {
        let destPort = connection.destinationPort
        let connBox = SocketConnectionBox(connection)
        lock.lock()
        let geo = displayGeometry
        let caps = displayCapabilities
        let extVsync = externalVsyncEnabled
        lock.unlock()

        let session = DisplaySession(
            fileDescriptor: connection.fileDescriptor,
            geometry: geo,
            displayCapabilities: caps,
            ownerRetention: connBox,
            closeFileDescriptorOnStop: false,
            enableVsyncTimer: enableVsyncTimer
        )
        if extVsync {
            session.setExternalVsyncEnabled(true)
        }
        let sessionID = ObjectIdentifier(session)

        session.onHandshake = { [weak self] geo in
            guard let self else { return }
            self.bootProgressTracker.advance(to: .waitingFirstFrame)
            self.lock.lock()
            self.transportStats.helloCount += 1
            let cb = self.onDisplayHandshake
            self.lock.unlock()
            cb?(geo)
        }
        session.onFrame = { [weak self] frame in
            guard let self else { return }
            self.bootProgressTracker.advance(to: .ready)
            self.lock.lock()
            self.transportStats.showCount += 1
            self.transportStats.vsockCopyShowCount += 1
            let cb = self.onFrame
            self.lock.unlock()
            cb?(frame)
        }
        session.onResourceFrame = { [weak self] seq, resource in
            guard let self else { return }
            self.bootProgressTracker.advance(to: .ready)
            self.lock.lock()
            self.transportStats.showCount += 1
            self.transportStats.zeroCopyShowCount += 1
            let cb = self.onResourceFrame
            self.lock.unlock()
            cb?(seq, resource)
        }
        if self.onResourceFrameAsync != nil {
            session.onResourceFrameAsync = { [weak self] seq, resource, done in
                guard let self else {
                    done()
                    return
                }
                self.bootProgressTracker.advance(to: .ready)
                self.lock.lock()
                self.transportStats.showCount += 1
                self.transportStats.zeroCopyShowCount += 1
                let asyncCB = self.onResourceFrameAsync
                let syncCB = self.onResourceFrame
                self.lock.unlock()
                if let asyncCB {
                    asyncCB(seq, resource, done)
                } else {
                    syncCB?(seq, resource)
                    done()
                }
            }
        }
        session.onFrameDoneSent = { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.transportStats.doneCount += 1
            self.lock.unlock()
        }
        session.onVsyncSent = { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.transportStats.vsyncCount += 1
            self.lock.unlock()
        }
        session.onPowerStateChanged = { [weak self] isOn in
            self?.onDisplayPowerChanged?(isOn)
        }
        session.onCursorUpdate = { [weak self] update in
            guard let self else { return }
            self.lock.lock()
            self.transportStats.cursorUpdateCount += 1
            let cb = self.onCursorUpdate
            self.lock.unlock()
            cb?(update)
        }
        session.onDisconnect = { [weak self] err in
            guard let self else {
                connBox.closeOnQueue(DispatchQueue.global(qos: .utility))
                return
            }
            connBox.closeOnQueue(self.vmQueue)
            self.lock.lock()
            self.activeDisplaySessions.removeValue(forKey: sessionID)
            self.transportStats.disconnectCount += 1
            if let err {
                self.transportStats.lastDisconnectError = err.localizedDescription
            }
            let cb = self.onDisplayClientDisconnected
            self.lock.unlock()
            cb?(err)
        }

        lock.lock()
        activeDisplaySessions[sessionID] = session
        transportStats.connectCount += 1
        let useExternalVsync = externalVsyncEnabled
        let connectCB = onDisplayClientConnected
        lock.unlock()

        if useExternalVsync {
            session.setExternalVsyncEnabled(true)
        }
        connectCB?(destPort)
        session.start()
        return true
    }

    private func acceptInputConnection(_ connection: VZVirtioSocketConnection) -> Bool {
        let destPort = connection.destinationPort
        let connBox = SocketConnectionBox(connection)
        let session = InputSession(
            fileDescriptor: connection.fileDescriptor,
            ownerRetention: connBox,
            closeFileDescriptorOnStop: false
        )
        session.frameProfiler = frameProfiler
        let sessionID = ObjectIdentifier(session)

        session.onDisconnect = { [weak self] in
            guard let self else {
                connBox.closeOnQueue(DispatchQueue.global(qos: .utility))
                return
            }
            connBox.closeOnQueue(self.vmQueue)
            self.lock.lock()
            self.activeInputSessions.removeValue(forKey: sessionID)
            let cb = self.onInputClientDisconnected
            self.lock.unlock()
            cb?()
        }

        lock.lock()
        activeInputSessions[sessionID] = session
        transportStats.inputConnectCount += 1
        let cb = onInputClientConnected
        lock.unlock()

        cb?(destPort)
        session.startMonitoring()
        return true
    }

    private func acceptClipboardConnection(_ connection: VZVirtioSocketConnection) -> Bool {
        let destPort = connection.destinationPort
        let connBox = SocketConnectionBox(connection)
        let session = ClipboardSession(
            fileDescriptor: connection.fileDescriptor,
            ownerRetention: connBox,
            closeFileDescriptorOnStop: false
        )
        let sessionID = ObjectIdentifier(session)

        session.onGuestTextReceived = { [weak self] text in
            guard let self else { return }
            self.lock.lock()
            self.transportStats.clipboardGuestToHostCount += 1
            let cb = self.onGuestClipboardText
            self.lock.unlock()
            cb?(text)
        }
        session.onHostTextRequested = { [weak self] in
            self?.onHostClipboardRequested?()
        }
        session.onGuestImageReceived = { [weak self] pngData in
            guard let self else { return }
            self.lock.lock()
            self.transportStats.clipboardGuestToHostCount += 1
            let cb = self.onGuestClipboardImage
            self.lock.unlock()
            cb?(pngData)
        }
        session.onHostImageRequested = { [weak self] in
            self?.onHostClipboardImageRequested?()
        }
        session.onGuestHTMLReceived = { [weak self] htmlPayload in
            guard let self else { return }
            self.lock.lock()
            self.transportStats.clipboardGuestToHostCount += 1
            let cb = self.onGuestClipboardHTML
            self.lock.unlock()
            cb?(htmlPayload)
        }
        session.onHostHTMLRequested = { [weak self] in
            self?.onHostClipboardHTMLRequested?()
        }
        session.onAckReceived = { [weak self] flags in
            self?.onClipboardAck?(flags)
        }
        session.onDisconnect = { [weak self] _ in
            guard let self else {
                connBox.closeOnQueue(DispatchQueue.global(qos: .utility))
                return
            }
            connBox.closeOnQueue(self.vmQueue)
            self.lock.lock()
            self.activeClipboardSessions.removeValue(forKey: sessionID)
            self.lock.unlock()
        }

        lock.lock()
        activeClipboardSessions[sessionID] = session
        transportStats.clipboardConnectCount += 1
        let cb = onClipboardClientConnected
        lock.unlock()

        cb?(destPort)
        session.start()
        return true
    }

    private func acceptSideloadConnection(_ connection: VZVirtioSocketConnection) -> Bool {
        let destPort = connection.destinationPort
        let connBox = SocketConnectionBox(connection)
        let session = SideloadSession(
            fileDescriptor: connection.fileDescriptor,
            ownerRetention: connBox,
            closeFileDescriptorOnStop: false
        )
        let sessionID = ObjectIdentifier(session)

        session.onReady = { [weak self] info in
            self?.onSideloadClientReady?(info)
        }
        session.onDisconnect = { [weak self] err in
            guard let self else {
                connBox.closeOnQueue(DispatchQueue.global(qos: .utility))
                return
            }
            connBox.closeOnQueue(self.vmQueue)
            self.lock.lock()
            self.activeSideloadSessions.removeValue(forKey: sessionID)
            if self.latestSideloadSession === session {
                self.latestSideloadSession = self.activeSideloadSessions.values.first
            }
            let cb = self.onSideloadClientDisconnected
            self.lock.unlock()
            cb?(err)
        }

        lock.lock()
        activeSideloadSessions[sessionID] = session
        latestSideloadSession = session
        transportStats.sideloadConnectCount += 1
        let cb = onSideloadClientConnected
        lock.unlock()

        cb?(destPort)
        session.start()
        return true
    }

    private func acceptSystemSyncConnection(_ connection: VZVirtioSocketConnection) -> Bool {
        let destPort = connection.destinationPort
        let connBox = SocketConnectionBox(connection)
        let session = SystemSyncSession(
            fileDescriptor: connection.fileDescriptor,
            ownerRetention: connBox,
            closeFileDescriptorOnStop: false
        )
        let sessionID = ObjectIdentifier(session)

        session.onHello = { [weak self] version in
            self?.onSystemSyncHello?(version)
        }
        session.onLocationRequest = { [weak self] enable in
            self?.onSystemSyncLocationRequest?(enable)
        }
        session.onDisconnect = { [weak self] err in
            guard let self else {
                connBox.closeOnQueue(DispatchQueue.global(qos: .utility))
                return
            }
            connBox.closeOnQueue(self.vmQueue)
            self.lock.lock()
            self.activeSystemSyncSessions.removeValue(forKey: sessionID)
            let cb = self.onSystemSyncClientDisconnected
            self.lock.unlock()
            cb?(err)
        }

        lock.lock()
        activeSystemSyncSessions[sessionID] = session
        transportStats.sysdConnectCount += 1
        let cb = onSystemSyncClientConnected
        lock.unlock()

        cb?(destPort)
        session.start()
        return true
    }
}

private final class AnyUSBDeviceBox: @unchecked Sendable {
    let device: any VZUSBDevice
    init(_ device: any VZUSBDevice) {
        self.device = device
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?

    func set(_ error: Error) {
        lock.lock()
        self.error = error
        lock.unlock()
    }

    func get() -> Error? {
        lock.lock(); defer { lock.unlock() }
        return error
    }
}

private final class SocketConnectionBox: @unchecked Sendable {
    private let connection: VZVirtioSocketConnection

    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
    }

    func closeOnQueue(_ queue: DispatchQueue) {
        queue.async {
            self.connection.close()
        }
    }
}

private final class ListenerRegistrationBox: @unchecked Sendable {
    let listener: VZVirtioSocketListener
    let port: UInt32
    init(listener: VZVirtioSocketListener, port: UInt32) {
        self.listener = listener
        self.port = port
    }
}
