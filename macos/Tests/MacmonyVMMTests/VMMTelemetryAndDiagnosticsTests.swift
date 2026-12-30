import Darwin
import Foundation
import Testing
@testable import MacmonyVMM

@Suite("Boot Pacing, Host Performance Telemetry, Diagnostics Export & Filesystem Detection Tests")
struct VMMTelemetryAndDiagnosticsTests {

    // MARK: - 1. Boot Progress Weighting & Paced Curve

    @Test("VMBootPhase.progressFraction matches recalibrated weights and is strictly monotonic")
    func bootPhaseRecalibratedWeights() {
        let expected: [(VMBootPhase, Double)] = [
            (.startingVM, 0.04),
            (.bootingKernel, 0.10),
            (.mountingRootfs, 0.16),
            (.startingRuntime, 0.22),
            (.startingHarmonyOS, 0.30),
            (.startingDisplay, 0.42),
            (.waitingFirstFrame, 0.52),
            (.ready, 1.0),
        ]

        #expect(VMBootPhase.allCases.count == expected.count)
        var previous = 0.0
        for (phase, fraction) in expected {
            #expect(abs(phase.progressFraction - fraction) < 1e-12)
            #expect(phase.progressFraction > previous)
            previous = phase.progressFraction
        }
    }

    @Test("pacedBootProgress enforces frame gate, ceiling, smooth asymptotic curve, and non-finite guards")
    func pacedBootProgressBehavior() {
        // 1. Receiving first frame ALWAYS returns 1.0 regardless of phase or elapsed seconds.
        for phase in VMBootPhase.allCases {
            #expect(VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: 0, hasReceivedFirstFrame: true) == 1.0)
            #expect(BootProgressTracker.pacedBootProgress(phase: phase, secondsInWaitingPhase: 12.0, hasReceivedFirstFrame: true) == 1.0)
        }

        // 2. `.ready` without a rendered frame NEVER claims 1.0; caps at 0.94.
        #expect(VMBootPhase.pacedBootProgress(phase: .ready, secondsInWaitingPhase: 0, hasReceivedFirstFrame: false) == 0.94)
        #expect(VMBootPhase.pacedBootProgress(phase: .ready, secondsInWaitingPhase: 60, hasReceivedFirstFrame: false) == 0.94)

        // 3. Pre-HarmonyOS kernel/runtime phases return their exact base fraction.
        let preHarmonyPhases: [VMBootPhase] = [
            .startingVM, .bootingKernel, .mountingRootfs, .startingRuntime,
        ]
        for phase in preHarmonyPhases {
            #expect(
                VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: 10.0, hasReceivedFirstFrame: false)
                    == phase.progressFraction
            )
        }

        // 4. `.startingHarmonyOS`, `.startingDisplay`, and `.waitingFirstFrame` ease smoothly
        //    from base toward 0.94 via exp(-t / 7.0) and never move backward on phase transitions.
        for phase in [VMBootPhase.startingHarmonyOS, VMBootPhase.startingDisplay, VMBootPhase.waitingFirstFrame] {
            let base = phase.progressFraction
            let atZero = VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: 0, hasReceivedFirstFrame: false)
            let atNeg = VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: -5.0, hasReceivedFirstFrame: false)
            let atNaN = VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: .nan, hasReceivedFirstFrame: false)
            let atNegInf = VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: -.infinity, hasReceivedFirstFrame: false)

            #expect(abs(atZero - base) < 1e-12)
            #expect(abs(atNeg - base) < 1e-12)
            #expect(abs(atNaN - base) < 1e-12)
            #expect(abs(atNegInf - base) < 1e-12)

            let sampleTimes: [TimeInterval] = [0.0, 1.0, 2.0, 6.5, 7.5, 11.5, 25.0, 120.0]
            var last = -1.0
            for t in sampleTimes {
                let p = VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: t, hasReceivedFirstFrame: false)
                let expected = min(0.94, max(base, base + (0.94 - base) * (1.0 - Foundation.exp(-t / 7.0))))
                #expect(p.isFinite)
                #expect(p >= base && p <= 0.94)
                #expect(abs(p - expected) < 1e-12)
                #expect(p >= last)
                last = p
            }

            let atInf = VMBootPhase.pacedBootProgress(phase: phase, secondsInWaitingPhase: .infinity, hasReceivedFirstFrame: false)
            #expect(abs(atInf - 0.94) < 1e-12)
        }

        // 5. Realistic timeline check: t=2.5s (~46%), t=7.0s (~69%), phase transition at t=8.0s
        //    strictly advances forward, t=14.0s stays below 1.0 until first frame arrives.
        let tEarly = VMBootPhase.pacedBootProgress(phase: .startingHarmonyOS, secondsInWaitingPhase: 2.0, hasReceivedFirstFrame: false)
        let tMid = VMBootPhase.pacedBootProgress(phase: .startingHarmonyOS, secondsInWaitingPhase: 6.5, hasReceivedFirstFrame: false)
        let tBeforeDisplay = VMBootPhase.pacedBootProgress(phase: .startingHarmonyOS, secondsInWaitingPhase: 7.5, hasReceivedFirstFrame: false)
        let tAtDisplay = VMBootPhase.pacedBootProgress(phase: .startingDisplay, secondsInWaitingPhase: 7.5, hasReceivedFirstFrame: false)
        let tAtHandshake = VMBootPhase.pacedBootProgress(phase: .waitingFirstFrame, secondsInWaitingPhase: 8.0, hasReceivedFirstFrame: false)
        let tLate = VMBootPhase.pacedBootProgress(phase: .waitingFirstFrame, secondsInWaitingPhase: 13.5, hasReceivedFirstFrame: false)
        #expect(tEarly >= 0.35 && tEarly <= 0.50)
        #expect(tMid >= 0.62 && tMid <= 0.76)
        #expect(tAtDisplay > tBeforeDisplay)
        #expect(tAtHandshake > tAtDisplay)
        #expect(tLate >= 0.85 && tLate <= 0.94)
    }

    @Test("GuestLifecycleClassifier.classifyRecoveryHints ignores kernel cmdline macmony.vk_icd on ext4 failures")
    func recoveryHintsDoNotFalseTriggerGPUOnExt4OrCmdline() {
        let ext4Serial = """
        [    0.000000] Kernel command line: console=hvc0 rdinit=/init macmony.root=/dev/vda macmony.vk_icd=/vendor/lib64/passthrough/libvulkan_virtio.so
        [    0.412000] EXT4-fs error (device vda): ext4_fill_super: bad geometry
        MACMONY_ROOT_MOUNT_FAIL
        MACMONY_BOOT_EXIT=1
        """
        let ext4Hints = GuestLifecycleClassifier.classifyRecoveryHints(
            message: "Boot failed (exit 1): rootfs.ext4 has filesystem errors.\n" + ext4Serial,
            kind: .ext4Errors(exitCode: 1)
        )
        #expect(ext4Hints.isDiskRelated == true)
        #expect(ext4Hints.isGPURelated == false)

        // Even without explicit ext4 kind, benign cmdline macmony.vk_icd must not trigger GPU fallback.
        let earlyExitSerial = """
        Command line: console=hvc0 macmony.root=/dev/vda macmony.vk_icd=/vendor/lib64/passthrough/libvulkan_virtio.so
        MACMONY_INIT_START
        """
        let earlyHints = GuestLifecycleClassifier.classifyRecoveryHints(
            message: "VM exited unexpectedly after 3s before displaying a frame.\n" + earlyExitSerial,
            kind: .exitedBeforeFirstFrame(elapsedSeconds: 3)
        )
        #expect(earlyHints.isGPURelated == false)

        // Genuine KosmicKrisp / VirglRenderer / Vulkan failure DOES trigger GPU recovery.
        let gpuHints = GuestLifecycleClassifier.classifyRecoveryHints(
            message: "VirglRenderer initialization failed: KosmicKrisp VK_ERROR_INITIALIZATION_FAILED",
            kind: nil
        )
        #expect(gpuHints.isGPURelated == true)
        #expect(gpuHints.isDiskRelated == false)
    }

    // MARK: - 2. HostPerformanceSampler & VMPerformanceSnapshot

    @Test("VMPerformanceSnapshot clamps memoryFraction and sanitizes non-finite CPU percentages")
    func performanceSnapshotInvariants() {
        let half = VMPerformanceSnapshot(
            cpuUsagePercent: 42.5,
            memoryFootprintBytes: 2 * 1024 * 1024 * 1024,
            allocatedMemoryBytes: 4 * 1024 * 1024 * 1024
        )
        #expect(abs(half.memoryFraction - 0.5) < 1e-9)
        #expect(half.cpuUsagePercent == 42.5)

        let overAllocated = VMPerformanceSnapshot(
            cpuUsagePercent: 180.0,
            memoryFootprintBytes: 8 * 1024 * 1024 * 1024,
            allocatedMemoryBytes: 4 * 1024 * 1024 * 1024
        )
        #expect(overAllocated.memoryFraction == 1.0)
        #expect(overAllocated.cpuUsagePercent == 100.0)

        let zeroAllocated = VMPerformanceSnapshot(
            cpuUsagePercent: .nan,
            memoryFootprintBytes: 0,
            allocatedMemoryBytes: 0
        )
        #expect(zeroAllocated.memoryFraction == 0.0)
        #expect(zeroAllocated.cpuUsagePercent == 0.0)

        let negAndInf = VMPerformanceSnapshot(
            cpuUsagePercent: -.infinity,
            memoryFootprintBytes: 1024,
            allocatedMemoryBytes: 0
        )
        #expect(negAndInf.cpuUsagePercent == 0.0)
        #expect(negAndInf.memoryFraction == 1.0)
    }

    @Test("HostPerformanceSampler CPU math and Mach tick conversion handle edge cases safely")
    func performanceSamplerMathGuards() {
        #expect(HostPerformanceSampler.computeCPUUsagePercent(cpuDeltaNanos: 0, wallDeltaNanos: 1_000_000, vcpuCount: 4) == 0.0)
        #expect(HostPerformanceSampler.computeCPUUsagePercent(cpuDeltaNanos: 1_000_000, wallDeltaNanos: 0, vcpuCount: 4) == 0.0)

        // 1 full core busy for 100ms across 4 vCPUs == 25.0%.
        let quarter = HostPerformanceSampler.computeCPUUsagePercent(
            cpuDeltaNanos: 100_000_000,
            wallDeltaNanos: 100_000_000,
            vcpuCount: 4
        )
        #expect(abs(quarter - 25.0) < 1e-9)

        // Saturation beyond vcpuCount caps cleanly at 100.0%.
        let capped = HostPerformanceSampler.computeCPUUsagePercent(
            cpuDeltaNanos: 900_000_000,
            wallDeltaNanos: 100_000_000,
            vcpuCount: 4
        )
        #expect(capped == 100.0)

        // Non-positive vcpuCount falls back to 1 core without NaN/Inf.
        let singleCoreFallback = HostPerformanceSampler.computeCPUUsagePercent(
            cpuDeltaNanos: 50_000_000,
            wallDeltaNanos: 100_000_000,
            vcpuCount: 0
        )
        #expect(abs(singleCoreFallback - 50.0) < 1e-9)

        // Apple Silicon 24 MHz timebase (125 / 3) conversion and overflow clamping.
        let nanos = HostPerformanceSampler.machTicksToNanoseconds(24_000_000, numer: 125, denom: 3)
        #expect(nanos == 1_000_000_000)
        let overflowed = HostPerformanceSampler.machTicksToNanoseconds(UInt64.max, numer: 125, denom: 3)
        #expect(overflowed == UInt64.max)
    }

    @Test("HostPerformanceSampler measures real host process memory and CPU delta safely")
    func performanceSamplerLiveSampling() {
        let sampler = HostPerformanceSampler()
        let allocated: UInt64 = 12 * 1024 * 1024 * 1024

        // First sample establishes baseline and reports 0.0% CPU with real non-zero memory footprint.
        let first = sampler.sample(allocatedMemoryBytes: allocated, vcpuCount: 4)
        #expect(first.cpuUsagePercent == 0.0)
        #expect(first.memoryFootprintBytes > 0)
        #expect(first.allocatedMemoryBytes == allocated)
        #expect(first.memoryFraction > 0.0 && first.memoryFraction <= 1.0)

        // Perform a short burst of genuine CPU work so the second sample registers > 0% CPU.
        var acc: UInt64 = 1
        let start = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - start < 40_000_000 {
            acc = acc &* 6364136223846793005 &+ 1442695040888963407
        }
        #expect(acc != 0)

        let second = sampler.sample(allocatedMemoryBytes: allocated, vcpuCount: 4)
        #expect(second.cpuUsagePercent.isFinite)
        #expect(second.cpuUsagePercent > 0.0 && second.cpuUsagePercent <= 100.0)
        #expect(second.memoryFootprintBytes > 0)
        #expect(second.memoryFraction > 0.0 && second.memoryFraction <= 1.0)

        // Reset restores 0.0% baseline behavior on the next sample.
        sampler.reset()
        let afterReset = sampler.sample(allocatedMemoryBytes: allocated, vcpuCount: 4)
        #expect(afterReset.cpuUsagePercent == 0.0)
    }

    @Test("HostPerformanceSampler is thread-safe under concurrent calls")
    func performanceSamplerConcurrentSafety() async {
        let sampler = HostPerformanceSampler()
        let allocated: UInt64 = 8 * 1024 * 1024 * 1024

        await withTaskGroup(of: VMPerformanceSnapshot.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var last = VMPerformanceSnapshot(cpuUsagePercent: 0, memoryFootprintBytes: 0, allocatedMemoryBytes: allocated)
                    for _ in 0..<10 {
                        last = sampler.sample(allocatedMemoryBytes: allocated, vcpuCount: 4)
                    }
                    return last
                }
            }
            for await snap in group {
                #expect(snap.cpuUsagePercent.isFinite)
                #expect(snap.cpuUsagePercent >= 0.0 && snap.cpuUsagePercent <= 100.0)
                #expect(snap.memoryFootprintBytes > 0)
            }
        }
    }

    // MARK: - 3. DiagnosticsExporter Sanitization & Real .zip Archive Export

    @Test("DiagnosticsExporter.sanitize scrubs paths, serials, Wi-Fi markers, and hardware MACs while preserving Virtio MACs")
    func diagnosticsSanitizeRules() {
        let usersDir = "/" + "Users"
        let fakeHome = URL(fileURLWithPath: "\(usersDir)/alice", isDirectory: true)
        let raw = """
        [boot] container=\(usersDir)/alice/Library/Application Support/Macmony/rootfs.ext4
        [alt] /private\(usersDir)/alice/Logs/boot.log /private\(usersDir)/bob/Logs/other.log file://\(usersDir)/bob/Desktop/debug.txt \(usersDir)/alice2/other
        [shared] \(usersDir)/Shared/public.log
        [cmdline] console=hvc0 oemSn=MCNY9876543210 ohos.boot.sn=OHOS-SN-0011223344
        [json] {"oemSn": "SECRET_SN_99", "ssid": "Alice's \"Home\" 5G", "bssid": "a4:83:e7:11:22:33"}
        [wifi] ssid=CorpPrivateWiFi bssid=AA:BB:CC:DD:EE:FF ssid="Guest Coffee Shop"
        [hotspot] ssid="Alice's iPhone" ssid='Bob "Home" WiFi' ssid="Escaped \"Quote\" Net"
        [net] host_mac=a4:83:e7:aa:bb:cc win_mac=AC-DE-48-11-22-33 vm_mac=52:54:00:4d:43:01 upper_vm=52:54:00:AA:BB:CC
        [time] 2026-12-31 12:34:56 MACMONY_BOOT_COMPLETED PAGESIZE=4096
        """

        let cleaned = DiagnosticsExporter.sanitize(raw, homeDirectory: fakeHome)

        // Home paths and other user directories scrubbed (including /private prefix), Shared preserved, no `~2` leak.
        #expect(!cleaned.contains("alice"))
        #expect(!cleaned.contains("\(usersDir)/bob"))
        #expect(!cleaned.contains("/private~"))
        #expect(!cleaned.contains("~2"))
        #expect(cleaned.contains("~/Library/Application Support/Macmony/rootfs.ext4"))
        #expect(cleaned.contains("~/Logs/boot.log"))
        #expect(cleaned.contains("~/Logs/other.log"))
        #expect(cleaned.contains("file://~/Desktop/debug.txt"))
        #expect(cleaned.contains("~/other"))
        #expect(cleaned.contains("\(usersDir)/Shared/public.log"))

        // Serials scrubbed.
        #expect(!cleaned.contains("MCNY9876543210"))
        #expect(!cleaned.contains("OHOS-SN-0011223344"))
        #expect(!cleaned.contains("SECRET_SN_99"))
        #expect(cleaned.contains("oemSn=<redacted>"))
        #expect(cleaned.contains("ohos.boot.sn=<redacted>"))
        #expect(cleaned.contains(#""oemSn": "<redacted>""#))

        // Wi-Fi SSID & BSSID scrubbed (including apostrophes, inner quotes, and escaped quotes).
        #expect(!cleaned.contains("Alice's"))
        #expect(!cleaned.contains("iPhone"))
        #expect(!cleaned.contains("Bob"))
        #expect(!cleaned.contains("Escaped"))
        #expect(!cleaned.contains("CorpPrivateWiFi"))
        #expect(!cleaned.contains("Guest Coffee Shop"))
        #expect(!cleaned.contains("a4:83:e7:11:22:33"))
        #expect(!cleaned.contains("AA:BB:CC:DD:EE:FF"))
        #expect(cleaned.contains("ssid=<redacted>"))
        #expect(cleaned.contains("bssid=<redacted>"))
        #expect(cleaned.contains(#"ssid="<redacted>""#))
        #expect(cleaned.contains(#"ssid='<redacted>'"#))
        #expect(cleaned.contains(#""ssid": "<redacted>""#))
        #expect(cleaned.contains(#""bssid": "<redacted>""#))

        // Hardware MACs scrubbed; locally administered Virtio-NET `52:54:00:*` preserved.
        #expect(!cleaned.contains("a4:83:e7:aa:bb:cc"))
        #expect(!cleaned.contains("AC-DE-48-11-22-33"))
        #expect(cleaned.contains("host_mac=<redacted>"))
        #expect(cleaned.contains("win_mac=<redacted>"))
        #expect(cleaned.contains("vm_mac=52:54:00:4d:43:01"))
        #expect(cleaned.contains("upper_vm=52:54:00:AA:BB:CC"))

        // Timestamps and markers preserved.
        #expect(cleaned.contains("2026-12-31 12:34:56"))
        #expect(cleaned.contains("MACMONY_BOOT_COMPLETED"))
        #expect(cleaned.contains("PAGESIZE=4096"))

        // Idempotent under repeated sanitization.
        #expect(DiagnosticsExporter.sanitize(cleaned, homeDirectory: fakeHome) == cleaned)
    }

    @Test("DiagnosticsExporter.sanitize handles custom non-/Users home directories")
    func diagnosticsSanitizeCustomHomeDirectory() {
        let customHome = URL(fileURLWithPath: "/var/tmp/custom+home(1)", isDirectory: true)
        let input = "path=/var/tmp/custom+home(1)/Macmony/rootfs.ext4"
        let output = DiagnosticsExporter.sanitize(input, homeDirectory: customHome)
        #expect(output == "path=~/Macmony/rootfs.ext4")
    }

    @Test("DiagnosticsExporter.defaultArchiveFilename formats Macmony-Diagnostics-YYYYMMDD-HHMMSS.zip")
    func diagnosticsDefaultFilenameFormat() {
        let name = DiagnosticsExporter.defaultArchiveFilename(date: Date(timeIntervalSince1970: 1_767_225_600))
        let regex = try? NSRegularExpression(pattern: #"^Macmony-Diagnostics-\d{8}-\d{6}\.zip$"#)
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        #expect(regex?.firstMatch(in: name, options: [], range: range) != nil)
    }

    @Test("DiagnosticsExporter.exportArchive produces valid sanitized .zip with 512 KiB serial tail")
    func diagnosticsExportArchiveEndToEnd() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("macmony-diag-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let containerDir = tmpRoot.appendingPathComponent("container", isDirectory: true)
        let dataDir = tmpRoot.appendingPathComponent("data", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)

        // Create a real sparse rootfs file (64 MB logical) + factory base sibling.
        let rootfsURL = containerDir.appendingPathComponent("rootfs.ext4")
        let baseURL = DiskImageManager.factoryBaseURL(for: rootfsURL)
        try Data(repeating: 0xAB, count: 65_536).write(to: rootfsURL)
        #expect(Darwin.truncate(rootfsURL.path, off_t(64 * 1024 * 1024)) == 0)
        try Data(repeating: 0xCD, count: 32_768).write(to: baseURL)

        // Build a > 512 KiB serial log with sensitive data near head & tail.
        let currentHome = fm.homeDirectoryForCurrentUser.path
        let serialURL = containerDir.appendingPathComponent("last-boot-serial.log")
        var serialText = "HEAD_SHOULD_BE_TRUNCATED \(currentHome)/secret.txt\n"
        let fillerLine = "MACMONY_BOOT_LINE kernel log filler payload 0123456789abcdef\n"
        let neededLines = (600 * 1024) / fillerLine.utf8.count
        serialText.reserveCapacity(650 * 1024)
        for _ in 0..<neededLines {
            serialText += fillerLine
        }
        serialText += "TAIL_MARKER path=\(currentHome)/Data/Macmony oemSn=SECRET_SERIAL_777 ohos.boot.sn=BOOT_SN_888 ssid=PrivateHomeWiFi bssid=12:34:56:78:9a:bc host=a4:83:e7:00:11:22 vm=52:54:00:4d:43:01\n"
        try Data(serialText.utf8).write(to: serialURL)

        let manifest = GuestRuntimeManifest(
            schemaVersion: 1,
            runtimeVersion: "0.9.3-test",
            payloadSha256: "abc123",
            payloadBytes: 123_456,
            kernelSha256: "def456",
            initramfsSha256: "ghi789",
            maintenanceInitramfsSha256: "jkl012",
            builtAt: "2026-12-31T00:00:00Z"
        )
        let firmware = InstalledFirmwareInfo(
            model: "HAD-W24",
            version: "7.0.0.105 SP10",
            versionCode: "20700105",
            updatedAt: "2026-12-31T00:00:00Z"
        )

        let input = DiagnosticsExportInput(
            appVersion: "1.0.0 (42)",
            containerDirectoryURL: containerDir,
            dataDirectoryURL: dataDir,
            rootfsDiskURL: rootfsURL,
            serialLogURL: serialURL,
            profileSummary: [
                "cpuCount": "4",
                "memoryGB": "12",
                "macAddress": "52:54:00:4d:43:01",
                "oemSn": "TOP_SECRET_PROFILE_SN",
                "wifiSSID": "MySecretNetwork",
                "customPath": "\(currentHome)/Documents/Shared",
            ],
            runtimeManifest: manifest,
            installedFirmware: firmware,
            lastError: "Boot failed at \(currentHome)/Data/rootfs.ext4 oemSn=ERR_SN_999",
            runStateLabel: "error"
        )

        let zipURL = tmpRoot.appendingPathComponent("Macmony-Diagnostics-20261231-120000.zip")
        // Pre-populate destination to verify atomic overwrite works cleanly.
        try Data("stale".utf8).write(to: zipURL)

        let exportedURL = try DiagnosticsExporter.exportArchive(input: input, to: zipURL)
        #expect(exportedURL == zipURL)
        #expect(fm.fileExists(atPath: zipURL.path))

        // Extract using `/usr/bin/ditto -x -k` and verify every bundled file and scrubbed field.
        let extractDir = tmpRoot.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        #expect(unzip.terminationStatus == 0)

        let bundleRoot = extractDir.appendingPathComponent("Macmony-Diagnostics-20261231-120000", isDirectory: true)
        let summaryURL = bundleRoot.appendingPathComponent("system-summary.json")
        let profileURL = bundleRoot.appendingPathComponent("profile-sanitized.json")
        let diskURL = bundleRoot.appendingPathComponent("disk-status.json")
        let extractedSerialURL = bundleRoot.appendingPathComponent("last-boot-serial.log")

        #expect(fm.fileExists(atPath: summaryURL.path))
        #expect(fm.fileExists(atPath: profileURL.path))
        #expect(fm.fileExists(atPath: diskURL.path))
        #expect(fm.fileExists(atPath: extractedSerialURL.path))

        // Verify system-summary.json contents.
        let summaryJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: summaryURL)) as? [String: Any]
        )
        #expect(summaryJSON["appVersion"] as? String == "1.0.0 (42)")
        #expect(summaryJSON["runtimeVersion"] as? String == "0.9.3-test")
        #expect(summaryJSON["runStateLabel"] as? String == "error")
        #expect((summaryJSON["hardwareModel"] as? String)?.isEmpty == false)
        #expect((summaryJSON["macOSVersion"] as? String)?.isEmpty == false)
        #expect((summaryJSON["logicalCPUCount"] as? Int ?? 0) > 0)
        #expect((summaryJSON["physicalMemoryBytes"] as? UInt64 ?? 0) > 0)
        #expect((summaryJSON["metalDeviceName"] as? String)?.isEmpty == false)

        let lastErrorText = try #require(summaryJSON["lastError"] as? String)
        #expect(!lastErrorText.contains(currentHome))
        #expect(!lastErrorText.contains("ERR_SN_999"))
        #expect(lastErrorText.contains("~/Data/rootfs.ext4"))
        #expect(lastErrorText.contains("oemSn=<redacted>"))

        // Verify profile-sanitized.json contents.
        let profileJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as? [String: String]
        )
        #expect(profileJSON["cpuCount"] == "4")
        #expect(profileJSON["macAddress"] == "52:54:00:4d:43:01")
        #expect(profileJSON["oemSn"] == "<redacted>")
        #expect(profileJSON["wifiSSID"] == "<redacted>")
        #expect(profileJSON["customPath"] == "~/Documents/Shared")

        // Verify disk-status.json contents.
        let diskJSON = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: diskURL)) as? [String: Any]
        )
        #expect(diskJSON["exists"] as? Bool == true)
        #expect(diskJSON["logicalBytes"] as? UInt64 == UInt64(64 * 1024 * 1024))
        #expect((diskJSON["allocatedBytes"] as? UInt64 ?? 0) > 0)
        #expect(diskJSON["factoryBaseExists"] as? Bool == true)

        // Verify last-boot-serial.log truncation and scrubbing.
        let extractedSerial = try String(contentsOf: extractedSerialURL, encoding: .utf8)
        #expect(extractedSerial.utf8.count <= Int(DiagnosticsExporter.maxSerialLogBytes) + 128)
        #expect(!extractedSerial.contains("HEAD_SHOULD_BE_TRUNCATED"))
        #expect(extractedSerial.contains("TAIL_MARKER"))
        #expect(!extractedSerial.contains(currentHome))
        #expect(!extractedSerial.contains("SECRET_SERIAL_777"))
        #expect(!extractedSerial.contains("BOOT_SN_888"))
        #expect(!extractedSerial.contains("PrivateHomeWiFi"))
        #expect(!extractedSerial.contains("12:34:56:78:9a:bc"))
        #expect(!extractedSerial.contains("a4:83:e7:00:11:22"))
        #expect(extractedSerial.contains("oemSn=<redacted>"))
        #expect(extractedSerial.contains("ohos.boot.sn=<redacted>"))
        #expect(extractedSerial.contains("ssid=<redacted>"))
        #expect(extractedSerial.contains("bssid=<redacted>"))
        #expect(extractedSerial.contains("vm=52:54:00:4d:43:01"))
    }

    @Test("DiagnosticsExporter.exportArchive succeeds cleanly when rootfs and serial log are absent")
    func diagnosticsExportArchiveOptionalInputsOmitted() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("macmony-diag-min-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let input = DiagnosticsExportInput(
            appVersion: "1.0.0",
            containerDirectoryURL: tmpRoot,
            dataDirectoryURL: tmpRoot,
            rootfsDiskURL: nil,
            serialLogURL: tmpRoot.appendingPathComponent("does-not-exist.log"),
            profileSummary: [:],
            runtimeManifest: nil,
            installedFirmware: nil,
            lastError: nil,
            runStateLabel: "stopped"
        )

        let zipURL = tmpRoot.appendingPathComponent("minimal.zip")
        try DiagnosticsExporter.exportArchive(input: input, to: zipURL)
        #expect(fm.fileExists(atPath: zipURL.path))

        let extractDir = tmpRoot.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        #expect(unzip.terminationStatus == 0)

        let bundleRoot = extractDir.appendingPathComponent("minimal", isDirectory: true)
        #expect(fm.fileExists(atPath: bundleRoot.appendingPathComponent("system-summary.json").path))
        #expect(fm.fileExists(atPath: bundleRoot.appendingPathComponent("profile-sanitized.json").path))
        #expect(fm.fileExists(atPath: bundleRoot.appendingPathComponent("disk-status.json").path))
        #expect(!fm.fileExists(atPath: bundleRoot.appendingPathComponent("last-boot-serial.log").path))
    }

    @Test("DiagnosticsExporter preserves tail of >512 KiB single-line UTF-8 logs without wiping content")
    func diagnosticsExportSingleLineLargeUTF8SerialLog() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("macmony-diag-utf8-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        // Multi-byte UTF-8 characters (3 bytes each) exceeding 512 KiB with only a final trailing newline.
        let serialURL = tmpRoot.appendingPathComponent("single-line.log")
        let payload = String(repeating: "鸿", count: 200_000) + "TAIL_END_TOKEN\n"
        try Data(payload.utf8).write(to: serialURL)

        let input = DiagnosticsExportInput(
            appVersion: "1.0.0",
            containerDirectoryURL: tmpRoot,
            dataDirectoryURL: tmpRoot,
            rootfsDiskURL: nil,
            serialLogURL: serialURL,
            profileSummary: [:],
            runtimeManifest: nil,
            installedFirmware: nil,
            lastError: nil,
            runStateLabel: "running"
        )

        let zipURL = tmpRoot.appendingPathComponent("utf8-tail.zip")
        try DiagnosticsExporter.exportArchive(input: input, to: zipURL)

        let extractDir = tmpRoot.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        #expect(unzip.terminationStatus == 0)

        let extractedSerial = try String(
            contentsOf: extractDir.appendingPathComponent("utf8-tail/last-boot-serial.log"),
            encoding: .utf8
        )
        #expect(extractedSerial.contains("TAIL_END_TOKEN"))
        #expect(extractedSerial.utf8.count > 500_000)
    }

    // MARK: - 4. Filesystem Self-Healing Error Detection

    @Test("MaintenanceError.isFilesystemCheckFailure detects ext4/fsck errors without false positives")
    func maintenanceErrorFilesystemDetection() {
        // Positive cases
        #expect(MaintenanceError.operationFailed(op: "trim", detail: "e2fsck -fn failed (rc=4): Inode 1024 has illegal block").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.operationFailed(op: "trim", detail: "fsck reported unresolved issues").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.operationFailed(op: "expand", detail: "Filesystem needs manual check").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.operationFailed(op: "trim", detail: "Orphan inode list invalid").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.operationFailed(op: "upgrade-firmware", detail: "Journal superblock corrupt").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.operationFailed(op: "expand", detail: "Tool returned exit 4").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.operationFailed(op: "expand", detail: "Tool returned exit 8").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.vmStoppedWithError("EXT4-fs error (device vda): ext4_lookup").isFilesystemCheckFailure == true)
        #expect(MaintenanceError.missingResultMarker(op: "trim", serialTail: "e2fsck -fn reported unresolved issues").isFilesystemCheckFailure == true)

        // Negative cases (including exit 42 / 43 reboot/poweroff codes that must NOT match exit 4!)
        #expect(MaintenanceError.runtimeMissingProvisioningSupport.isFilesystemCheckFailure == false)
        #expect(MaintenanceError.missingFile("/tmp/corrupt-e2fsck.zip").isFilesystemCheckFailure == false)
        #expect(MaintenanceError.vmStartFailed("VZErrorDomain (1): insufficient memory").isFilesystemCheckFailure == false)
        #expect(MaintenanceError.cancelled.isFilesystemCheckFailure == false)
        #expect(MaintenanceError.operationFailed(op: "trim", detail: "No space left on device").isFilesystemCheckFailure == false)
        #expect(MaintenanceError.operationFailed(op: "provision", detail: "Guest exited with exit 42").isFilesystemCheckFailure == false)
        #expect(MaintenanceError.operationFailed(op: "provision", detail: "Guest exited with exit 43").isFilesystemCheckFailure == false)
        #expect(MaintenanceError.operationFailed(op: "provision", detail: "HTTP status rc=404").isFilesystemCheckFailure == false)
        #expect(MaintenanceError.missingResultMarker(op: "trim", serialTail: "Power down.").isFilesystemCheckFailure == false)
    }

    @Test("DiskImageError.isFilesystemCheckFailure detects fsck/ext4 failures without false positives")
    func diskImageErrorFilesystemDetection() {
        // Positive cases
        #expect(DiskImageError.commandFailed(tool: "e2fsck -fn", exitCode: 4, detail: "").isFilesystemCheckFailure == true)
        #expect(DiskImageError.commandFailed(tool: "e2fsck -fy", exitCode: 8, detail: "operational error").isFilesystemCheckFailure == true)
        #expect(DiskImageError.commandFailed(tool: "e2fsck -fn", exitCode: 1, detail: "warnings").isFilesystemCheckFailure == true)
        #expect(DiskImageError.commandFailed(tool: "resize2fs", exitCode: 1, detail: "Please run 'e2fsck -f /dev/vda' first.").isFilesystemCheckFailure == true)
        #expect(DiskImageError.commandFailed(tool: "resize2fs", exitCode: 4, detail: "aborted").isFilesystemCheckFailure == true)
        #expect(DiskImageError.operationFailed("rootfs.ext4 filesystem is corrupt").isFilesystemCheckFailure == true)
        #expect(DiskImageError.operationFailed("Bad inode table detected").isFilesystemCheckFailure == true)
        #expect(DiskImageError.operationFailed("Failed with exit 8").isFilesystemCheckFailure == true)

        // Negative cases
        #expect(DiskImageError.fileNotFound("/tmp/corrupt.ext4").isFilesystemCheckFailure == false)
        #expect(DiskImageError.diskBusy("/tmp/rootfs.ext4").isFilesystemCheckFailure == false)
        #expect(DiskImageError.invalidTargetSize(requestedGB: 32, currentGB: 64).isFilesystemCheckFailure == false)
        #expect(DiskImageError.ext4ToolsUnavailable.isFilesystemCheckFailure == false)
        #expect(DiskImageError.baseImageMissing("/tmp/rootfs.base.ext4").isFilesystemCheckFailure == false)
        #expect(DiskImageError.commandFailed(tool: "resize2fs", exitCode: 1, detail: "Permission denied").isFilesystemCheckFailure == false)
        #expect(DiskImageError.operationFailed("Atomic rename failed: EACCES (exit 42)").isFilesystemCheckFailure == false)
    }
}
