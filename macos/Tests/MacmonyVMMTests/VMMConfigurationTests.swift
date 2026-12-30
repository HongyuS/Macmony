import CoreWLAN
import Darwin
import Foundation
import IOKit.ps
import MacmonyDisplay
import Testing
import Virtualization
@testable import MacmonyVMM

@Suite("MacmonyVMM Configuration & Serial Capture Tests")
struct VMMConfigurationTests {
    @Test("Assembles full macOS 27 VZVirtualMachineConfiguration with all Virtio devices")
    func assemblesFullConfiguration() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-vmm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dummyKernel = tmpDir.appendingPathComponent("Image")
        try Data(repeating: 0, count: 4096).write(to: dummyKernel)

        let dummyInitrd = tmpDir.appendingPathComponent("initramfs.cpio.gz")
        try Data(repeating: 0, count: 1024).write(to: dummyInitrd)

        let sharedDir = tmpDir.appendingPathComponent("rootfs")
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let rawDisk = tmpDir.appendingPathComponent("data.img")
        try Data(repeating: 0, count: 1024 * 1024).write(to: rawDisk)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let gpuBridge = CustomVirtioGPUHostBridge()

        let options = MacmonyVMOptions(
            kernelURL: dummyKernel,
            initrdURL: dummyInitrd,
            commandLine: "console=hvc0",
            cpuCount: 2,
            memorySizeBytes: 1024 * 1024 * 1024,
            sharedDirectories: [SharedDirectoryMount(tag: "rootfs", hostURL: sharedDir, readOnly: false)],
            blockDevices: [BlockDeviceAttachment(imageURL: rawDisk, readOnly: true)],
            enableNATNetwork: true,
            enableAudio: true,
            enableInputDevices: true,
            enableCustomVirtioGPU: true,
            customVirtioGPUSharedMemoryBytes: 256 * 1024 * 1024,
            displayVsockPort: 5000
        )

        let config = try MacmonyVMConfigurationBuilder.assemble(
            options: options,
            consoleInputReadHandle: inPipe.fileHandleForReading,
            consoleOutputWriteHandle: outPipe.fileHandleForWriting,
            customVirtioGPUDelegate: gpuBridge
        )

        #expect(config.cpuCount == 2)
        #expect(config.memorySize == 1024 * 1024 * 1024)
        #expect(config.consoleDevices.count == 1)
        #expect(config.directorySharingDevices.count == 1)
        #expect(config.storageDevices.count == 1)
        #expect(config.socketDevices.count == 1)
        #expect(config.networkDevices.count == 1)
        #expect(config.audioDevices.count == 1)
        #expect(config.keyboards.count == 1)
        #expect(config.pointingDevices.count == 1)
        #expect(config.customVirtioDevices.count == 1)
        #expect(config.customVirtioDevices.first?.deviceSpecificConfiguration?.configurationData.count == 16)
        #expect(config.customVirtioDevices.first?.sharedMemoryRegions.first?.size == 256 * 1024 * 1024)
    }

    @Test("Rejects missing kernel and invalid VirtioFS tags")
    func rejectsInvalidConfigurations() throws {
        let missing = URL(fileURLWithPath: "/nonexistent/macmony-kernel-\(UUID().uuidString)")
        let opts = MacmonyVMOptions(kernelURL: missing)
        #expect(throws: MacmonyVMMError.self) {
            _ = try MacmonyVMConfigurationBuilder.build(
                options: opts,
                consoleInputReadHandle: nil,
                consoleOutputWriteHandle: nil
            )
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-vmm-tag-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let dummyKernel = tmpDir.appendingPathComponent("Image")
        try Data(repeating: 0, count: 4096).write(to: dummyKernel)

        let overlongTag = String(repeating: "a", count: 40)
        let badTagOpts = MacmonyVMOptions(
            kernelURL: dummyKernel,
            sharedDirectories: [SharedDirectoryMount(tag: overlongTag, hostURL: tmpDir)]
        )
        #expect(throws: MacmonyVMMError.self) {
            _ = try MacmonyVMConfigurationBuilder.build(
                options: badTagOpts,
                consoleInputReadHandle: nil,
                consoleOutputWriteHandle: nil
            )
        }
    }

    @Test("SerialConsoleCapture streams pipe bytes, persists log file, and tees hilog lines")
    func serialConsoleCaptureWorks() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-serial-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logURL = tmpDir.appendingPathComponent("serial.log")
        let hilogURL = tmpDir.appendingPathComponent("hilog.log")
        let pipe = Pipe()
        let markerSem = DispatchSemaphore(value: 0)

        let capture = try SerialConsoleCapture(
            readHandle: pipe.fileHandleForReading,
            logFileURL: logURL,
            hilogFileURL: hilogURL,
            echoToStdout: false,
            onOutput: { accumulated in
                if accumulated.contains("PAGESIZE=4096") {
                    markerSem.signal()
                }
            }
        )
        capture.start()

        try pipe.fileHandleForWriting.write(contentsOf: Data("booting...\nPAGE".utf8))
        try pipe.fileHandleForWriting.write(contentsOf: Data("SIZE=4096\n[HILOG] render_service ".utf8))
        try pipe.fileHandleForWriting.write(contentsOf: Data("started\n12-28 20:55:01.123  100  101 I C01400/OHOS::RS: first frame\nREADY\n".utf8))
        try pipe.fileHandleForWriting.close()

        #expect(markerSem.wait(timeout: .now() + 2.0) == .success)
        capture.waitForDrain(timeoutSeconds: 2.0)

        let expectedSerial = "booting...\nPAGESIZE=4096\n[HILOG] render_service started\n12-28 20:55:01.123  100  101 I C01400/OHOS::RS: first frame\nREADY\n"
        #expect(capture.capturedText == expectedSerial)
        let saved = try String(contentsOf: logURL, encoding: .utf8)
        #expect(saved == expectedSerial)
        let savedHilog = try String(contentsOf: hilogURL, encoding: .utf8)
        #expect(savedHilog == "[HILOG] render_service started\n12-28 20:55:01.123  100  101 I C01400/OHOS::RS: first frame\n")
    }

    @Test("Supports save/restore validation with custom Virtio-GPU and sideload VirtioFS share")
    func saveRestoreAndSideloadShareConfiguration() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-vmm-sr-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dummyKernel = tmpDir.appendingPathComponent("Image")
        try Data(repeating: 0, count: 4096).write(to: dummyKernel)
        let sideloadDir = tmpDir.appendingPathComponent("sideload")
        try FileManager.default.createDirectory(at: sideloadDir, withIntermediateDirectories: true)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let gpuBridge = CustomVirtioGPUHostBridge()
        let machineID = VZGenericMachineIdentifier()

        let options = MacmonyVMOptions(
            kernelURL: dummyKernel,
            commandLine: "console=hvc0",
            cpuCount: 2,
            memorySizeBytes: 512 * 1024 * 1024,
            sideloadDirectoryURL: sideloadDir,
            machineIdentifierData: machineID.dataRepresentation,
            enableCustomVirtioGPU: true,
            customVirtioGPUSharedMemoryBytes: 64 * 1024 * 1024
        )

        var resolvedID: VZGenericMachineIdentifier?
        let config = try MacmonyVMConfigurationBuilder.assemble(
            options: options,
            consoleInputReadHandle: inPipe.fileHandleForReading,
            consoleOutputWriteHandle: outPipe.fileHandleForWriting,
            customVirtioGPUDelegate: gpuBridge,
            machineIdentifierOut: &resolvedID
        )

        #expect(resolvedID?.dataRepresentation == machineID.dataRepresentation)
        #expect(config.directorySharingDevices.count == 1)
        let fsDev = config.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration
        #expect(fsDev?.tag == "sideload")
        #expect(config.customVirtioDevices.first?.supportsSaveRestore == true)
        #expect(config.networkDevices.first?.macAddress.string == MacmonyVMOptions.defaultMACAddress)

        let stateURL = tmpDir.appendingPathComponent("vm.vzstate")
        let meta = VMSavedStateMetadata(
            machineIdentifier: machineID,
            macAddress: options.macAddress,
            cpuCount: options.cpuCount,
            memorySizeBytes: options.memorySizeBytes
        )
        let encoded = try JSONEncoder().encode(meta)
        try encoded.write(to: VMSavedStateMetadata.sidecarURL(for: stateURL))
        let decoded = try JSONDecoder().decode(
            VMSavedStateMetadata.self,
            from: Data(contentsOf: VMSavedStateMetadata.sidecarURL(for: stateURL))
        )
        #expect(decoded.makeMachineIdentifier()?.dataRepresentation == machineID.dataRepresentation)
        #expect(decoded.macAddress == MacmonyVMOptions.defaultMACAddress)
    }

    @Test("Disabling network, audio, and sideload genuinely omits those devices from VZVirtualMachineConfiguration")
    func deviceToggleParity() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-vmm-toggles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dummyKernel = tmpDir.appendingPathComponent("Image")
        try Data(repeating: 0, count: 4096).write(to: dummyKernel)
        let sideloadDir = tmpDir.appendingPathComponent("sideload")
        let sharedDir = tmpDir.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: sideloadDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let offlineOptions = MacmonyVMOptions(
            kernelURL: dummyKernel,
            sharedDirectories: [SharedDirectoryMount(tag: "shared", hostURL: sharedDir, readOnly: true)],
            sideloadDirectoryURL: sideloadDir,
            enableNATNetwork: false,
            macAddress: "52:54:00:aa:bb:cc",
            enableAudio: false,
            enableClipboard: false,
            enableVideoToolbox: false,
            enableSideload: false,
            enableCustomVirtioGPU: true,
            customVirtioGPUSharedMemoryBytes: 2048 * 1024 * 1024
        )
        let offlineConfig = try MacmonyVMConfigurationBuilder.assemble(
            options: offlineOptions,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil,
            customVirtioGPUDelegate: CustomVirtioGPUHostBridge()
        )

        #expect(offlineConfig.networkDevices.isEmpty)
        #expect(offlineConfig.audioDevices.isEmpty)
        #expect(offlineConfig.directorySharingDevices.count == 1)
        let onlyShare = offlineConfig.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration
        #expect(onlyShare?.tag == "shared")
        #expect(offlineConfig.customVirtioDevices.first?.sharedMemoryRegions.first?.size == 2048 * 1024 * 1024)

        let customNetOptions = MacmonyVMOptions(
            kernelURL: dummyKernel,
            enableNATNetwork: true,
            macAddress: "52:54:00:12:34:56",
            enableAudio: true
        )
        let customNetConfig = try MacmonyVMConfigurationBuilder.assemble(
            options: customNetOptions,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        #expect(customNetConfig.networkDevices.count == 1)
        #expect(customNetConfig.networkDevices.first?.macAddress.string == "52:54:00:12:34:56")
        #expect(customNetConfig.audioDevices.count == 1)

        // Unplugged NIC mode attaches the device with NAT initially for Virtio-NET link negotiation
        // (MacmonyVirtualMachine.start() immediately disconnects the link to nil when enableNATNetwork=false).
        let unpluggedNetOptions = MacmonyVMOptions(
            kernelURL: dummyKernel,
            enableNATNetwork: false,
            attachDisconnectedNetworkDevice: true,
            macAddress: "52:54:00:de:ad:01"
        )
        let unpluggedNetConfig = try MacmonyVMConfigurationBuilder.assemble(
            options: unpluggedNetOptions,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        #expect(unpluggedNetConfig.networkDevices.count == 1)
        #expect(unpluggedNetConfig.networkDevices.first?.attachment != nil)
        #expect(unpluggedNetConfig.networkDevices.first?.macAddress.string == "52:54:00:de:ad:01")
    }

    @Test("GuestLifecycleClassifier distinguishes clean poweroff/reboot from real boot failures")
    func guestLifecycleClassifierCoversPowerActionsAndErrors() {
        #expect(
            GuestLifecycleClassifier.classify(
                serialLog: "MACMONY_GUEST_POWER_ACTION=poweroff\nMACMONY_BOOT_EXIT=0\n",
                elapsedSeconds: 45.0,
                userRequestedStop: false,
                framesRendered: 100
            ) == .guestPoweroff
        )
        #expect(
            GuestLifecycleClassifier.classify(
                serialLog: "MACMONY_GUEST_POWER_ACTION=reboot\nMACMONY_BOOT_EXIT=0\n",
                elapsedSeconds: 45.0,
                userRequestedStop: false,
                framesRendered: 100
            ) == .guestReboot
        )
        // Backwards compatibility with raw runtime exit codes 43 (poweroff) and 42 (reboot)
        #expect(
            GuestLifecycleClassifier.classify(
                serialLog: "MACMONY_BOOT_EXIT=43\n",
                elapsedSeconds: 45.0,
                userRequestedStop: false,
                framesRendered: 100
            ) == .guestPoweroff
        )
        #expect(
            GuestLifecycleClassifier.classify(
                serialLog: "MACMONY_BOOT_EXIT=42\n",
                elapsedSeconds: 45.0,
                userRequestedStop: false,
                framesRendered: 100
            ) == .guestReboot
        )
        // Genuine non-zero boot error surfaces a failure message
        if case .bootFailure(let msg) = GuestLifecycleClassifier.classify(
            serialLog: "EXT4-fs (vda): warning: mounting fs with errors\nMACMONY_BOOT_EXIT=2\n",
            elapsedSeconds: 4.0,
            userRequestedStop: false,
            framesRendered: 0
        ) {
            #expect(msg.contains("exit 2"))
            #expect(msg.contains("filesystem errors"))
        } else {
            Issue.record("Expected bootFailure for exit 2")
        }
        // User-requested stop is always clean
        #expect(
            GuestLifecycleClassifier.classify(
                serialLog: "MACMONY_BOOT_EXIT=2\n",
                elapsedSeconds: 2.0,
                userRequestedStop: true,
                framesRendered: 0
            ) == .cleanStop
        )
    }

    @Test("DiskImageManager inspects sparse size, enforces exclusive lock, and resets from factory base")
    func diskImageManagerLockInspectAndReset() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-disk-mgr-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let baseURL = tmpDir.appendingPathComponent("rootfs.base.ext4")
        let activeURL = tmpDir.appendingPathComponent("rootfs.ext4")
        let saveURL = tmpDir.appendingPathComponent("vm.vzsave")
        let metaURL = VMSavedStateMetadata.sidecarURL(for: saveURL)

        let basePayload = Data(repeating: 0xAB, count: 64 * 1024)
        let dirtyPayload = Data(repeating: 0xCD, count: 32 * 1024)
        try basePayload.write(to: baseURL)
        try dirtyPayload.write(to: activeURL)
        try Data("stale-state".utf8).write(to: saveURL)
        try Data("{}".utf8).write(to: metaURL)

        let usage = try DiskImageManager.inspect(at: activeURL)
        #expect(usage.logicalBytes == UInt64(dirtyPayload.count))
        #expect(usage.allocatedBytes > 0)

        // Holding exclusive lock must block a concurrent lock attempt with .diskBusy
        try DiskImageManager.withExclusiveDiskLock(for: activeURL) {
            #expect(throws: DiskImageError.self) {
                _ = try DiskImageManager.withExclusiveDiskLock(for: activeURL) {}
            }
        }

        // Factory reset atomically restores base contents and cleans stale saved state
        let resetUsage = try DiskImageManager.resetToFactoryBase(diskURL: activeURL, saveStateURL: saveURL)
        #expect(resetUsage.logicalBytes == UInt64(basePayload.count))
        #expect(try Data(contentsOf: activeURL) == basePayload)
        #expect(!FileManager.default.fileExists(atPath: saveURL.path))
        #expect(!FileManager.default.fileExists(atPath: metaURL.path))

        // Decimal GB alignment stays <= targetGB * 1e9 and 4 KiB-aligned so HarmonyOS reports exact tiers
        for tier in [32, 64, 128, 256, 512] {
            let bytes = DiskImageManager.alignedDecimalBytes(forGB: tier)
            #expect(bytes <= UInt64(tier) * 1_000_000_000)
            #expect(bytes > UInt64(tier) * 1_000_000_000 - 4096)
            #expect(bytes % 4096 == 0)
        }
        let info128 = DiskUsageInfo(logicalBytes: DiskImageManager.alignedDecimalBytes(forGB: 128), allocatedBytes: 12_000_000_000)
        #expect(info128.logicalGB == 128)
        #expect(info128.formattedLogical.contains("128"))
    }

    @Test("Virtio-BLK uses .cached + .fsync, XHCI controller is attached, and microphone is opt-in")
    func diskCachingFsyncXHCIAndMicrophoneConfiguration() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-vmm-p2-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dummyKernel = tmpDir.appendingPathComponent("Image")
        try Data(repeating: 0, count: 4096).write(to: dummyKernel)
        let rawDisk = tmpDir.appendingPathComponent("rootfs.ext4")
        try Data(repeating: 0, count: 1024 * 1024).write(to: rawDisk)

        // Default: microphone OFF, XHCI ON, disk .cached + .fsync
        let defaultOpts = MacmonyVMOptions(
            kernelURL: dummyKernel,
            blockDevices: [BlockDeviceAttachment(imageURL: rawDisk, readOnly: false)],
            enableAudio: true
        )
        #expect(defaultOpts.enableMicrophone == false)
        #expect(defaultOpts.enableUSBController == true)
        #expect(defaultOpts.enableSystemSync == true)
        #expect(defaultOpts.systemSyncVsockPort == 5005)

        let defaultCfg = try MacmonyVMConfigurationBuilder.assemble(
            options: defaultOpts,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        let blk = try #require(defaultCfg.storageDevices.first as? VZVirtioBlockDeviceConfiguration)
        let diskAtt = try #require(blk.attachment as? VZDiskImageStorageDeviceAttachment)
        #expect(diskAtt.cachingMode == .cached)
        #expect(diskAtt.synchronizationMode == .fsync)
        #expect(defaultCfg.usbControllers.count == 1)
        #expect(defaultCfg.usbControllers.first is VZXHCIControllerConfiguration)
        let sndDefault = try #require(defaultCfg.audioDevices.first as? VZVirtioSoundDeviceConfiguration)
        #expect(sndDefault.streams.count == 1)
        #expect(sndDefault.streams.first is VZVirtioSoundDeviceOutputStreamConfiguration)

        // Opt-in microphone ON adds VZVirtioSoundDeviceInputStreamConfiguration without removing output
        let micOpts = MacmonyVMOptions(
            kernelURL: dummyKernel,
            blockDevices: [BlockDeviceAttachment(imageURL: rawDisk, readOnly: false)],
            enableAudio: true,
            enableMicrophone: true
        )
        let micCfg = try MacmonyVMConfigurationBuilder.assemble(
            options: micOpts,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        let sndMic = try #require(micCfg.audioDevices.first as? VZVirtioSoundDeviceConfiguration)
        #expect(sndMic.streams.count == 2)
        #expect(sndMic.streams.contains { $0 is VZVirtioSoundDeviceOutputStreamConfiguration })
        #expect(sndMic.streams.contains { $0 is VZVirtioSoundDeviceInputStreamConfiguration })
    }

    @Test("SystemSync wire protocol encodes exact NDJSON schema and round-trips over a live socketpair")
    func systemSyncWireProtocolAndSocketPairRoundTrip() throws {
        // 1. Validate exact JSON wire format for all 5 host -> guest message types
        let batData = try SystemSyncWireProtocol.encodeLine(.battery(BatterySnapshot(
            present: 1, capacity: 85, status: .charging, ac: 1, temp: 300, voltage: 12400
        )))
        #expect(batData.last == 0x0A)
        let batJSON = try #require(try JSONSerialization.jsonObject(with: batData) as? [String: Any])
        #expect(batJSON["type"] as? String == "battery")
        #expect((batJSON["present"] as? NSNumber)?.intValue == 1)
        #expect((batJSON["capacity"] as? NSNumber)?.intValue == 85)
        #expect(batJSON["status"] as? String == "charging")
        #expect((batJSON["ac"] as? NSNumber)?.intValue == 1)
        #expect((batJSON["temp"] as? NSNumber)?.intValue == 300)
        #expect((batJSON["voltage"] as? NSNumber)?.intValue == 12400)

        let netData = try SystemSyncWireProtocol.encodeLine(.network(.wifi(
            ssid: "OfficeWiFi", bssid: "aa:bb:cc:dd:ee:ff", rssi: -52, freq: 5180, speed: 866, security: 2, standard: 6
        )))
        let netJSON = try #require(try JSONSerialization.jsonObject(with: netData) as? [String: Any])
        #expect(netJSON["type"] as? String == "network")
        #expect(netJSON["kind"] as? String == "wifi")
        #expect((netJSON["connected"] as? NSNumber)?.intValue == 1)
        #expect(netJSON["ssid"] as? String == "OfficeWiFi")
        #expect(netJSON["bssid"] as? String == "aa:bb:cc:dd:ee:ff")
        #expect((netJSON["freq"] as? NSNumber)?.intValue == 5180)
        #expect((netJSON["standard"] as? NSNumber)?.intValue == 6)

        // Fallback SSID when CoreWLAN redacts SSID without Location permission
        let redactedWiFi = NetworkSnapshot.wifi(ssid: nil, bssid: nil)
        #expect(redactedWiFi.ssid == "Mac Wi-Fi")
        #expect(redactedWiFi.bssid == "02:00:00:00:00:01")

        let locData = try SystemSyncWireProtocol.encodeLine(.location(LocationFix(
            lat: 31.23, lon: 121.47, alt: 12.0, acc: 15.0, speed: 0.5, bearing: 90.0, tsMs: 1735555200000
        )))
        let locJSON = try #require(try JSONSerialization.jsonObject(with: locData) as? [String: Any])
        #expect(locJSON["type"] as? String == "location")
        #expect((locJSON["ts_ms"] as? NSNumber)?.int64Value == 1735555200000)

        let shutdownData = try SystemSyncWireProtocol.encodeLine(.shutdown)
        #expect(shutdownData.last == 0x0A)
        let shutdownJSON = try #require(try JSONSerialization.jsonObject(with: shutdownData) as? [String: Any])
        #expect(shutdownJSON["type"] as? String == "shutdown")

        // 2. Live socketpair session round-trip (guest hello + location_req <-> host snapshots)
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        defer { Darwin.close(guestFD) }

        let helloSem = DispatchSemaphore(value: 0)
        let locOnSem = DispatchSemaphore(value: 0)
        let locOffSem = DispatchSemaphore(value: 0)

        let session = SystemSyncSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        session.onHello = { version in
            if version == 1 { helloSem.signal() }
        }
        session.onLocationRequest = { enable in
            if enable { locOnSem.signal() } else { locOffSem.signal() }
        }
        session.start()
        defer { session.stop() }

        let guestPayload = Data("{\"type\":\"hello\",\"version\":1}\n{\"type\":\"location_req\",\"enable\":1}\n{\"type\":\"location_req\",\"enable\":0}\n".utf8)
        let written = guestPayload.withUnsafeBytes { raw in
            Darwin.write(guestFD, raw.baseAddress!, guestPayload.count)
        }
        #expect(written == guestPayload.count)
        #expect(helloSem.wait(timeout: .now() + 2.0) == .success)
        #expect(locOnSem.wait(timeout: .now() + 2.0) == .success)
        #expect(locOffSem.wait(timeout: .now() + 2.0) == .success)

        try session.send(.timezone(TimezoneUpdate(tz: "Asia/Shanghai")))
        try session.send(.appearance(AppearanceUpdate(isDark: true)))

        var recvBuf = [UInt8](repeating: 0, count: 1024)
        let n = Darwin.read(guestFD, &recvBuf, recvBuf.count)
        #expect(n > 0)
        let text = String(decoding: recvBuf.prefix(n), as: UTF8.self)
        #expect(text.contains("\"type\":\"timezone\""))
        #expect(text.contains("\"tz\":\"Asia\\/Shanghai\"") || text.contains("\"tz\":\"Asia/Shanghai\""))
        #expect(text.contains("\"type\":\"appearance\""))
        #expect(text.contains("\"dark\":1"))
    }

    @Test("HostBatteryMonitor clamps MacBook critical battery to >=2% and falls back to AC-only on Desktop Macs")
    func hostBatteryMonitorClampingAndDesktopFallback() {
        // Desktop Mac (empty power sources)
        let desktop = HostBatteryMonitor.parsePowerSources([])
        #expect(desktop == .desktopAC)
        #expect(desktop.present == 0 && desktop.capacity == 100 && desktop.status == .full && desktop.ac == 1)

        // MacBook at 1% discharging -> clamped to 2% to prevent spurious HarmonyOS poweroff
        let critical = HostBatteryMonitor.parsePowerSources([[
            kIOPSTypeKey as String: kIOPSInternalBatteryType as String,
            kIOPSIsPresentKey as String: true,
            kIOPSCurrentCapacityKey as String: 1,
            kIOPSMaxCapacityKey as String: 100,
            kIOPSPowerSourceStateKey as String: kIOPSBatteryPowerValue as String,
            kIOPSIsChargingKey as String: false,
            kIOPSIsChargedKey as String: false,
        ]])
        #expect(critical.present == 1)
        #expect(critical.capacity == 2)
        #expect(critical.status == .discharging)
        #expect(critical.ac == 0)

        // MacBook charging on AC at 64%
        let charging = HostBatteryMonitor.parsePowerSources([[
            kIOPSTypeKey as String: kIOPSInternalBatteryType as String,
            kIOPSIsPresentKey as String: true,
            kIOPSCurrentCapacityKey as String: 64,
            kIOPSMaxCapacityKey as String: 100,
            kIOPSPowerSourceStateKey as String: kIOPSACPowerValue as String,
            kIOPSIsChargingKey as String: true,
            kIOPSIsChargedKey as String: false,
        ]])
        #expect(charging.present == 1 && charging.capacity == 64 && charging.status == .charging && charging.ac == 1)
    }

    @Test("USBAccessoryDescriptor parses 18-byte USB descriptors and entitlement probe never crashes")
    func usbDescriptorParsingAndEntitlementCheck() throws {
        // Standard 18-byte USB device descriptor: VID=0x12d1 (Huawei), PID=0x107e
        let rawDesc = Data([
            0x12, 0x01, 0x00, 0x02,
            0x00, 0x00, 0x00, 0x40,
            0xd1, 0x12, // idVendor = 0x12d1 (LE)
            0x7e, 0x10, // idProduct = 0x107e (LE)
            0x00, 0x01, 0x01, 0x02,
            0x03, 0x01,
        ])
        let parsed = try #require(USBAccessoryDescriptor.parse(from: rawDesc))
        #expect(parsed.vendorID == 0x12d1)
        #expect(parsed.productID == 0x107e)
        #expect(parsed.formattedID == "12d1:107e")
        #expect(USBAccessoryDescriptor.parse(from: Data([0x01, 0x02])) == nil)

        // Entitlement check runs safely under swift test (unentitled test runner -> false)
        #expect(USBPassthroughManager.hasUSBAccessoryEntitlement() == false)
    }

    @Test("English and Simplified Chinese localization tables maintain 100% key parity")
    func localizationKeyParity() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resources = packageRoot.appendingPathComponent("Sources/MacmonyApp/Resources")

        for table in ["Localizable.strings", "InfoPlist.strings"] {
            let enURL = resources.appendingPathComponent("en.lproj/\(table)")
            let zhURL = resources.appendingPathComponent("zh-Hans.lproj/\(table)")
            let enDict = try #require(NSDictionary(contentsOf: enURL) as? [String: String])
            let zhDict = try #require(NSDictionary(contentsOf: zhURL) as? [String: String])
            let enKeys = Set(enDict.keys)
            let zhKeys = Set(zhDict.keys)
            #expect(!enKeys.isEmpty)
            #expect(enKeys == zhKeys, "Mismatched keys in \(table): en-only=\(enKeys.subtracting(zhKeys)), zh-only=\(zhKeys.subtracting(enKeys))")
        }
    }

    @Test("MCAM camera protocol and CameraSession enforce strict lazy on-demand lifecycle and zero LED leak")
    func cameraWireProtocolAndLazySessionLifecycle() throws {
        // 1. Exact wire sizes and round-trips
        let dev = CameraDeviceInfo(
            id: 0,
            facing: .front,
            maxWidth: 1280,
            maxHeight: 720,
            maxFps: 30,
            rotationDeg: 0,
            flags: 1,
            name: "FaceTime HD Camera"
        )
        let devData = dev.encode()
        #expect(devData.count == CameraWireProtocol.deviceInfoSize)
        #expect(try CameraDeviceInfo.decode(from: devData) == dev)

        let openReq = CameraOpenRequest(camId: 0, width: 640, height: 480, fps: 30, pixelFormat: .nv12, flags: 0)
        #expect(openReq.encode().count == CameraWireProtocol.openRequestSize)
        #expect(try CameraOpenRequest.decode(from: openReq.encode()) == openReq)

        let shotResp = CameraShotResponseHeader(shotId: 7, status: 0, width: 640, height: 480, format: .jpeg, stride: 0)
        #expect(shotResp.encode().count == CameraWireProtocol.shotResponseHeaderSize)
        #expect(try CameraShotResponseHeader.decode(from: shotResp.encode()) == shotResp)

        // 2. Live socketpair lifecycle verifying lazy start/stop and instant teardown on EOF
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        var closedGuest = false
        defer { if !closedGuest { Darwin.close(guestFD) } }

        let backend = SyntheticTestCameraBackend()
        let enabledFlag = AtomicBoolBox(true)
        let session = CameraSession(
            fileDescriptor: hostFD,
            backend: backend,
            closeFileDescriptorOnStop: true,
            isEnabledProvider: { enabledFlag.get() }
        )
        session.start()
        defer { session.stop() }

        func sendGuest(_ type: CameraMessageType, payload: Data = Data()) throws {
            let hdr = CameraPacketHeader(type: type, payloadLength: UInt32(payload.count), flags: 0, seq: 1).encode()
            try DisplaySession.writeFully(fd: guestFD, data: hdr)
            if !payload.isEmpty {
                try DisplaySession.writeFully(fd: guestFD, data: payload)
            }
        }
        func recvHost() throws -> (CameraPacketHeader, Data) {
            let hdrData = try DisplaySession.readFully(fd: guestFD, count: CameraWireProtocol.headerSize)
            let hdr = try CameraPacketHeader.decode(from: hdrData)
            let body = hdr.payloadLength > 0
                ? try DisplaySession.readFully(fd: guestFD, count: Int(hdr.payloadLength))
                : Data()
            return (hdr, body)
        }

        // LIST_REQ must NOT start capture (LED stays OFF)
        try sendGuest(.listReq)
        let (listHdr, listBody) = try recvHost()
        #expect(listHdr.type == .listResp)
        #expect(listHdr.flags == 1)
        #expect(listBody.count == CameraWireProtocol.deviceInfoSize)
        #expect(backend.isRunning == false)
        #expect(backend.startCallCount == 0)

        // OPEN prepares stream without starting capture (LED STILL OFF)
        try sendGuest(.open, payload: openReq.encode())
        let (openHdr, openBody) = try recvHost()
        #expect(openHdr.type == .openResp)
        let openResp = try CameraOpenResponse.decode(from: openBody)
        #expect(openResp.status == 0 && openResp.width == 640 && openResp.height == 480 && openResp.stride == 640)
        #expect(backend.isRunning == false)
        #expect(backend.startCallCount == 0)

        // START activates capture and delivers valid tightly-packed NV12 frames
        try sendGuest(.start)
        var gotAck = false
        var gotFrame = false
        for _ in 0..<8 {
            let (h, b) = try recvHost()
            if h.type == .ack && h.flags == 0 { gotAck = true }
            if h.type == .frame {
                let fh = try CameraFrameHeader.decode(from: b.prefix(CameraWireProtocol.frameHeaderSize))
                #expect(fh.width == 640 && fh.height == 480 && fh.stride == 640 && fh.pixelFormat == .nv12)
                #expect(b.count == CameraWireProtocol.frameHeaderSize + 640 * 480 * 3 / 2)
                gotFrame = true
                break
            }
        }
        #expect(gotAck && gotFrame)
        #expect(backend.isRunning == true)

        // SHOT encodes latest NV12 frame into JPEG (SOI = FF D8)
        try sendGuest(.shot, payload: CameraShotRequest(shotId: 42, width: 640, height: 480, quality: 85).encode())
        var gotShot = false
        for _ in 0..<20 {
            let (h, b) = try recvHost()
            if h.type == .shotResp {
                let sh = try CameraShotResponseHeader.decode(from: b.prefix(CameraWireProtocol.shotResponseHeaderSize))
                #expect(sh.shotId == 42 && sh.status == 0 && sh.format == .jpeg && sh.stride == 0)
                let imgBytes = b.dropFirst(CameraWireProtocol.shotResponseHeaderSize)
                #expect(imgBytes.count > 100 && imgBytes.first == 0xFF && imgBytes.dropFirst().first == 0xD8)
                gotShot = true
                break
            }
        }
        #expect(gotShot)

        // STOP immediately turns capture OFF (LED OFF)
        try sendGuest(.stop)
        var gotStopAck = false
        for _ in 0..<20 {
            let (h, _) = try recvHost()
            if h.type == .ack && h.flags == 0 {
                gotStopAck = true
                break
            }
        }
        #expect(gotStopAck)
        #expect(backend.isRunning == false)
        #expect(backend.stopCallCount >= 1)

        // Disabling camera live hides devices on LIST_REQ without reboot
        enabledFlag.set(false)
        try sendGuest(.listReq)
        let (disabledListHdr, disabledListBody) = try recvHost()
        #expect(disabledListHdr.type == .listResp && disabledListHdr.flags == 0 && disabledListBody.isEmpty)

        // Re-enable, start capture again, then abruptly drop socket -> capture MUST stop cleanly
        enabledFlag.set(true)
        try sendGuest(.start)
        let deadline = Date().addingTimeInterval(2.0)
        while !backend.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(backend.isRunning == true)

        Darwin.close(guestFD)
        closedGuest = true
        let stopDeadline = Date().addingTimeInterval(2.0)
        while backend.isRunning && Date() < stopDeadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(backend.isRunning == false)
    }

    @Test("HostNetworkMonitor maps CoreWLAN security/PHY/frequency accurately and filters RF jitter")
    func hostNetworkMonitorCoreWLANMappingAndHysteresis() {
        #expect(HostNetworkMonitor.mapCWSecurity(.none) == 0)
        #expect(HostNetworkMonitor.mapCWSecurity(.WEP) == 1)
        #expect(HostNetworkMonitor.mapCWSecurity(.wpa2Personal) == 2)
        #expect(HostNetworkMonitor.mapCWSecurity(.wpa2Enterprise) == 3)
        #expect(HostNetworkMonitor.mapCWSecurity(.wpa3Personal) == 4)
        #expect(HostNetworkMonitor.mapCWSecurity(.wpa3Transition) == 4)
        #expect(HostNetworkMonitor.mapCWSecurity(.OWE) == 6)

        #expect(HostNetworkMonitor.mapCWPHYMode(.mode11n) == 4)
        #expect(HostNetworkMonitor.mapCWPHYMode(.mode11ac) == 5)
        #expect(HostNetworkMonitor.mapCWPHYMode(.mode11ax) == 6)
        #expect(HostNetworkMonitor.mapCWPHYMode(.mode11be) == 7)

        #expect(HostNetworkMonitor.channelToFrequencyMHz(channelNumber: 6, band: .band2GHz) == 2437)
        #expect(HostNetworkMonitor.channelToFrequencyMHz(channelNumber: 40, band: .band5GHz) == 5200)
        #expect(HostNetworkMonitor.channelToFrequencyMHz(channelNumber: 37, band: .band6GHz) == 6135)

        let base = NetworkSnapshot.wifi(
            ssid: "Studio_5G", bssid: "aa:bb:cc:dd:ee:01", rssi: -52, freq: 5200, speed: 1200, security: 4, standard: 6
        )
        #expect(base.hasRealSSID == true)
        #expect(base.bandLabel == "5 GHz")
        #expect(NetworkSnapshot.wifi(ssid: nil, freq: 2437).hasRealSSID == false)
        #expect(NetworkSnapshot.wifi(ssid: nil, freq: 2437).bandLabel == "2.4 GHz")
        #expect(NetworkSnapshot.wifi(ssid: "WiFi6E", freq: 6135).bandLabel == "6 GHz")

        // Minor 2 dBm RSSI / 20 Mbps noise stays quiet
        var minor = base
        minor.rssi = -54
        minor.speed = 1180
        #expect(NetworkSnapshot.shouldEmitUpdate(from: base, to: minor) == false)

        // >= 3 dBm RSSI shift triggers live signal bar update
        var rssiJump = base
        rssiJump.rssi = -55
        #expect(NetworkSnapshot.shouldEmitUpdate(from: base, to: rssiJump) == true)

        // SSID upgrade (fallback -> real SSID after Location TCC grant) triggers immediately
        let fallback = NetworkSnapshot.wifi(ssid: nil, bssid: nil, rssi: -52, freq: 5200, speed: 1200, security: 4, standard: 6)
        #expect(NetworkSnapshot.shouldEmitUpdate(from: fallback, to: base) == true)

        // Security / Wi-Fi standard change triggers immediately
        var wifi7 = base
        wifi7.standard = 7
        #expect(NetworkSnapshot.shouldEmitUpdate(from: base, to: wifi7) == true)
    }

    @Test("AVFoundationCameraBackend filters wireless Continuity Cameras and exposes local webcams as front-facing")
    func avFoundationCameraDiscoveryExcludesContinuityCamera() {
        let backend = AVFoundationCameraBackend()
        let devices = backend.listDevices()
        // Never leak a nearby iPhone Continuity Camera as a back camera
        for dev in devices {
            #expect(dev.facing == .front)
            #expect(!dev.name.localizedCaseInsensitiveContains("iPhone"))
        }
    }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var val: Bool
    init(_ initial: Bool) { self.val = initial }
    func set(_ v: Bool) { lock.lock(); val = v; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return val }
}
