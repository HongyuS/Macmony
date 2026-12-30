import Foundation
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
}
