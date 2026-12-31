import Compression
import CryptoKit
import Darwin
import Foundation
import Testing
import Virtualization
@testable import MacmonyVMM

// MARK: - MaintenanceVMRunner Trim & Transactional Firmware Upgrade Tests

@Suite("MaintenanceVMRunner Trim & Transactional Upgrade Tests")
struct MaintenanceTrimAndUpgradeTests {
    @Test("Parses trim, upgrade-firmware, and enriched provision MACMONY_MAINT_RESULT lines with full backward compatibility")
    func parsesEnrichedMaintenanceResults() throws {
        // 1. Legacy provision result (without new optional fields) still decodes with nil optionals
        let legacy = try #require(MaintenanceVMRunner.parseResultLine(
            #"MACMONY_MAINT_RESULT {"ok":true,"op":"provision","runtime_version":"rev-1","error":""}"#
        ))
        #expect(legacy == MaintenanceResult(ok: true, op: "provision", runtimeVersion: "rev-1", error: ""))
        #expect(legacy.trimmedBytes == nil)
        #expect(legacy.firmwareVersion == nil)
        #expect(legacy.firmwareVersionCode == nil)
        #expect(legacy.model == nil)

        // 2. Trim result with > 4 GiB trimmed_bytes
        let trimLine = #"MACMONY_MAINT_RESULT {"ok":true,"op":"trim","trimmed_bytes":5368709120,"error":""}"#
        let trimRes = try #require(MaintenanceVMRunner.parseResultLine(trimLine))
        #expect(trimRes.ok == true)
        #expect(trimRes.op == "trim")
        #expect(trimRes.trimmedBytes == 5_368_709_120)
        #expect(trimRes.runtimeVersion == nil)
        #expect(trimRes.error == "")

        // 3. Trim result with 0 trimmed bytes preserves Optional(0), not nil
        let trimZero = try #require(MaintenanceVMRunner.parseResultLine(
            #"MACMONY_MAINT_RESULT {"ok":true,"op":"trim","trimmed_bytes":0,"error":""}"#
        ))
        #expect(trimZero.trimmedBytes == 0)

        // 4. Upgrade-firmware result with full firmware & model metadata
        let upgLine = #"[  42.100] MACMONY_MAINT_RESULT {"ok":true,"op":"upgrade-firmware","runtime_version":"8fbf0407ee835491","firmware_version":"7.0.0.130","firmware_version_code":"20700130","model":"HAD-W24","error":""}"#
        let upgRes = try #require(MaintenanceVMRunner.parseResultLine(upgLine))
        #expect(upgRes.ok == true)
        #expect(upgRes.op == "upgrade-firmware")
        #expect(upgRes.runtimeVersion == "8fbf0407ee835491")
        #expect(upgRes.firmwareVersion == "7.0.0.130")
        #expect(upgRes.firmwareVersionCode == "20700130")
        #expect(upgRes.model == "HAD-W24")
        #expect(upgRes.trimmedBytes == nil)
        #expect(upgRes.error == "")

        // 5. Blank metadata strings normalize cleanly to nil
        let blankFields = try #require(MaintenanceVMRunner.parseResultLine(
            #"MACMONY_MAINT_RESULT {"ok":false,"op":"upgrade-firmware","runtime_version":"  ","firmware_version":"","firmware_version_code":"","model":" ","error":"SHA-256 mismatch"}"#
        ))
        #expect(blankFields.ok == false)
        #expect(blankFields.runtimeVersion == nil)
        #expect(blankFields.firmwareVersion == nil)
        #expect(blankFields.firmwareVersionCode == nil)
        #expect(blankFields.model == nil)
        #expect(blankFields.error == "SHA-256 mismatch")
    }

    @Test("Assembles headless MaintenanceVM configurations for trim and upgrade-firmware operations")
    func assemblesTrimAndUpgradeFirmwareConfigurations() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-maint-v2-cfg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let kernel = tmpDir.appendingPathComponent("Image")
        let initrd = tmpDir.appendingPathComponent("initramfs.cpio.gz")
        let maintInitrd = tmpDir.appendingPathComponent("maintenance-initramfs.cpio.gz")
        let payload = tmpDir.appendingPathComponent("payload.tar.zst")
        let disk = tmpDir.appendingPathComponent("rootfs.ext4")
        let fwDir = tmpDir.appendingPathComponent("fw", isDirectory: true)
        let cfgDir = tmpDir.appendingPathComponent("cfg", isDirectory: true)

        try fm.createDirectory(at: fwDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 4096).write(to: kernel)
        try Data(repeating: 0, count: 1024).write(to: initrd)
        try Data(repeating: 0, count: 1024).write(to: maintInitrd)
        try Data(repeating: 0, count: 1024).write(to: payload)
        try Data(repeating: 0, count: 1024 * 1024).write(to: disk)

        let bundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: kernel,
            initramfsURL: initrd,
            maintenanceInitramfsURL: maintInitrd,
            payloadURL: payload,
            manifest: nil
        )

        // trim: no VirtioFS shares, single RW disk
        let trimCfg = try MaintenanceVMRunner.assembleConfiguration(
            operation: .trim,
            diskURL: disk,
            runtimeBundle: bundle,
            firmwareDirectoryURL: nil,
            payloadDirectoryURL: nil,
            configDirectoryURL: nil,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        let trimBoot = try #require(trimCfg.bootLoader as? VZLinuxBootLoader)
        #expect(trimBoot.commandLine == "console=hvc0 rdinit=/init macmony.maint=trim macmony.maint_disk=/dev/vda")
        #expect(trimCfg.storageDevices.count == 1)
        #expect(trimCfg.directorySharingDevices.isEmpty)

        // upgrade-firmware: firmware + payload + config RO VirtioFS shares
        let upgCfg = try MaintenanceVMRunner.assembleConfiguration(
            operation: .upgradeFirmware,
            diskURL: disk,
            runtimeBundle: bundle,
            firmwareDirectoryURL: fwDir,
            payloadDirectoryURL: tmpDir,
            configDirectoryURL: cfgDir,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        let upgBoot = try #require(upgCfg.bootLoader as? VZLinuxBootLoader)
        #expect(upgBoot.commandLine == "console=hvc0 rdinit=/init macmony.maint=upgrade-firmware macmony.maint_disk=/dev/vda")
        let tags = upgCfg.directorySharingDevices
            .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
            .map(\.tag)
        #expect(tags == ["firmware", "payload", "config"])

        // rebuild-base: no VirtioFS shares, single RW disk
        let rebuildCfg = try MaintenanceVMRunner.assembleConfiguration(
            operation: .rebuildBase,
            diskURL: disk,
            runtimeBundle: bundle,
            firmwareDirectoryURL: nil,
            payloadDirectoryURL: nil,
            configDirectoryURL: nil,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        let rebuildBoot = try #require(rebuildCfg.bootLoader as? VZLinuxBootLoader)
        #expect(rebuildBoot.commandLine == "console=hvc0 rdinit=/init macmony.maint=rebuild-base macmony.maint_disk=/dev/vda")
        #expect(rebuildCfg.storageDevices.count == 1)
        #expect(rebuildCfg.directorySharingDevices.isEmpty)
    }

    @Test("Tracks base snapshot sync state across inode, capacity, firmware version, and runtime version changes")
    func tracksBaseSnapshotSyncStateAccurately() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-base-state-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let rootfsURL = tmpDir.appendingPathComponent("rootfs.ext4")
        let baseURL = tmpDir.appendingPathComponent("rootfs.base.ext4")
        try Data(repeating: 0x11, count: 64 * 1024).write(to: rootfsURL)
        try Data(repeating: 0x11, count: 64 * 1024).write(to: baseURL)

        let fw1 = InstalledFirmwareInfo(model: "HAD-W24", version: "7.0.0.105", versionCode: "20700105", updatedAt: "2026-12-31T00:00:00Z")
        try FirmwareCatalog.saveInstalledFirmware(fw1, for: tmpDir)
        try GuestRuntimeLocator.saveInstalledRuntimeVersion("rt-1", for: tmpDir)

        // Legacy container without .base-snapshot-state.json must be treated as out-of-sync.
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == false)

        // Saving state marks it in-sync.
        try MaintenanceVMRunner.saveBaseSnapshotState(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == true)

        // Firmware upgrade invalidates sync state.
        let fw2 = InstalledFirmwareInfo(model: "HAD-W24", version: "7.0.0.130", versionCode: "20700130", updatedAt: "2026-12-31T01:00:00Z")
        try FirmwareCatalog.saveInstalledFirmware(fw2, for: tmpDir)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == false)
        try FirmwareCatalog.saveInstalledFirmware(fw1, for: tmpDir)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == true)

        // Runtime upgrade invalidates sync state.
        try GuestRuntimeLocator.saveInstalledRuntimeVersion("rt-2", for: tmpDir)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == false)
        try GuestRuntimeLocator.saveInstalledRuntimeVersion("rt-1", for: tmpDir)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == true)

        // Expanding rootfs.ext4 logical capacity invalidates sync state.
        #expect(Darwin.truncate(rootfsURL.path, off_t(128 * 1024)) == 0)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == false)

        // Re-syncing after rebuild updates logical capacity and passes again.
        #expect(Darwin.truncate(baseURL.path, off_t(128 * 1024)) == 0)
        try MaintenanceVMRunner.saveBaseSnapshotState(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir)
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == true)

        // Removing base snapshot cleans both file and state sidecar.
        MaintenanceVMRunner.removeBaseSnapshotAndState(baseURL: baseURL, containerDir: tmpDir)
        #expect(!fm.fileExists(atPath: baseURL.path))
        #expect(!fm.fileExists(atPath: MaintenanceVMRunner.baseSnapshotStateURL(for: tmpDir).path))
        #expect(MaintenanceVMRunner.isBaseSnapshotInSync(baseURL: baseURL, rootfsURL: rootfsURL, containerDir: tmpDir) == false)
    }

    @Test("upgradeFirmware rejects non-HAD-W24 phone firmware and cleans up CoW staging clone on failure")
    func upgradeFirmwareModelRejectionAndStagingCleanup() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-upg-fw-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let kernel = tmpDir.appendingPathComponent("Image")
        let initrd = tmpDir.appendingPathComponent("initramfs.cpio.gz")
        let maintInitrd = tmpDir.appendingPathComponent("maintenance-initramfs.cpio.gz")
        let payload = tmpDir.appendingPathComponent("payload.tar.zst")
        try Data(repeating: 0, count: 4096).write(to: kernel)
        try Data(repeating: 0, count: 1024).write(to: initrd)
        try Data(repeating: 0, count: 1024).write(to: maintInitrd)
        try Data(repeating: 0, count: 1024).write(to: payload)

        let bundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: kernel,
            initramfsURL: initrd,
            maintenanceInitramfsURL: maintInitrd,
            payloadURL: payload,
            manifest: nil
        )

        let containerDir = tmpDir.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        let rootfsURL = containerDir.appendingPathComponent("rootfs.ext4")
        let originalBytes = Data(repeating: 0x5A, count: 256 * 1024)
        try originalBytes.write(to: rootfsURL)
        let originalInode = try fileInode(at: rootfsURL)

        // 1. Phone firmware zip (ALN-AL00) must be rejected BEFORE touching disk or creating staging file
        let phoneZipURL = tmpDir.appendingPathComponent("phone_update.zip")
        try makeSyntheticHOTAZip(model: "ALN-AL00", versionCode: "20700130").write(to: phoneZipURL)

        do {
            _ = try await MaintenanceVMRunner.upgradeFirmware(
                zipURL: phoneZipURL,
                rootfsURL: rootfsURL,
                containerDir: containerDir,
                runtimeBundle: bundle,
                onProgress: { _ in }
            )
            Issue.record("Expected FirmwareError.invalidArchive for non-HAD-W24 phone firmware")
        } catch let err as FirmwareError {
            if case .invalidArchive(let detail) = err {
                #expect(detail.contains("Unsupported firmware model"))
                #expect(detail.contains("ALN-AL00"))
            } else {
                Issue.record("Unexpected FirmwareError: \(err)")
            }
        }
        let stagingURL = MaintenanceVMRunner.upgradeStagingURL(for: rootfsURL)
        #expect(!fm.fileExists(atPath: stagingURL.path))

        // 2. Direct APFS CoW staging clone test: replaces stale staging file and isolates mutations from rootfs.ext4
        try Data("stale-staging".utf8).write(to: stagingURL)
        try MaintenanceVMRunner.createUpgradeStagingClone(from: rootfsURL, to: stagingURL)
        #expect(fm.fileExists(atPath: stagingURL.path))
        #expect(try Data(contentsOf: stagingURL) == originalBytes)
        #expect(try fileInode(at: stagingURL) != originalInode)

        // Mutating staging must NOT alter original rootfs.ext4
        let stagingHandle = try FileHandle(forUpdating: stagingURL)
        try stagingHandle.seek(toOffset: 0)
        try stagingHandle.write(contentsOf: Data(repeating: 0xEE, count: 4096))
        try stagingHandle.close()
        #expect(try Data(contentsOf: rootfsURL) == originalBytes)

        // 3. Full upgradeFirmware with valid HAD-W24 zip fails at unentitled config.validate():
        //    stale staging file MUST be removed on defer, original rootfs & zip remain untouched,
        //    and firmware-version.json is NOT written on failure.
        let pcZipURL = tmpDir.appendingPathComponent("matebook_update.zip")
        try makeSyntheticHOTAZip(model: "HAD-W24", versionCode: "20700130").write(to: pcZipURL)

        do {
            _ = try await MaintenanceVMRunner.upgradeFirmware(
                zipURL: pcZipURL,
                rootfsURL: rootfsURL,
                containerDir: containerDir,
                runtimeBundle: bundle,
                includeLLM: false,
                deleteZipAfter: true,
                onProgress: { _ in }
            )
            Issue.record("Expected vmStartFailed under unentitled swift test runner")
        } catch let err as MaintenanceError {
            if case .vmStartFailed = err {
                // Expected
            } else {
                Issue.record("Unexpected MaintenanceError: \(err)")
            }
        }

        #expect(!fm.fileExists(atPath: stagingURL.path))
        #expect(try fileInode(at: rootfsURL) == originalInode)
        #expect(try Data(contentsOf: rootfsURL) == originalBytes)
        #expect(fm.fileExists(atPath: pcZipURL.path))
        #expect(FirmwareCatalog.installedFirmware(for: containerDir) == nil)
    }

    @Test("trimDisk and DiskImageManager.reclaimUnusedSpace enforce runtime, file existence, and exclusive lock guards")
    func trimAndReclaimSpaceGuards() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-trim-guard-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let kernel = tmpDir.appendingPathComponent("Image")
        let initrd = tmpDir.appendingPathComponent("initramfs.cpio.gz")
        let maintInitrd = tmpDir.appendingPathComponent("maintenance-initramfs.cpio.gz")
        let disk = tmpDir.appendingPathComponent("rootfs.ext4")
        try Data(repeating: 0, count: 4096).write(to: kernel)
        try Data(repeating: 0, count: 1024).write(to: initrd)
        try Data(repeating: 0, count: 1024).write(to: maintInitrd)
        try Data(repeating: 0x11, count: 64 * 1024).write(to: disk)

        let bootOnlyBundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: kernel,
            initramfsURL: initrd,
            maintenanceInitramfsURL: nil,
            payloadURL: nil,
            manifest: nil
        )
        let maintBundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: kernel,
            initramfsURL: initrd,
            maintenanceInitramfsURL: maintInitrd,
            payloadURL: nil,
            manifest: nil
        )

        // 1. Missing maintenance initramfs throws immediately without firing stage callbacks
        let stages = RecordedStagesBox()
        do {
            _ = try await DiskImageManager.reclaimUnusedSpace(
                at: disk,
                runtimeBundle: bootOnlyBundle,
                onProgressStage: { stages.append($0) }
            )
            Issue.record("Expected runtimeMissingProvisioningSupport")
        } catch let err as MaintenanceError {
            #expect(err == .runtimeMissingProvisioningSupport)
        }
        #expect(stages.get().isEmpty)

        // 2. Missing disk throws fileNotFound
        do {
            _ = try await DiskImageManager.reclaimUnusedSpace(
                at: tmpDir.appendingPathComponent("missing.ext4"),
                runtimeBundle: maintBundle
            )
            Issue.record("Expected DiskImageError.fileNotFound")
        } catch let err as DiskImageError {
            if case .fileNotFound = err {
                // Expected
            } else {
                Issue.record("Unexpected DiskImageError: \(err)")
            }
        }

        // 3. Exclusive lock held -> diskBusy
        try await DiskImageManager.withExclusiveDiskLock(for: disk) {
            do {
                _ = try await MaintenanceVMRunner.trimDisk(
                    diskURL: disk,
                    runtimeBundle: maintBundle,
                    onProgress: { _ in }
                )
                Issue.record("Expected DiskImageError.diskBusy")
            } catch let err as DiskImageError {
                #expect(err == .diskBusy(disk.path))
            }
        }

        // 4. DiskTrimResult equality and reclaimedBytes calculation invariants
        let usage = DiskUsageInfo(logicalBytes: 64_000_000_000, allocatedBytes: 11_000_000_000)
        let trimResult = DiskTrimResult(
            beforeAllocatedBytes: 14_500_000_000,
            afterAllocatedBytes: 11_000_000_000,
            reclaimedBytes: 3_500_000_000,
            guestTrimmedBytes: 3_800_000_000,
            updatedUsage: usage
        )
        #expect(trimResult.reclaimedBytes == 3_500_000_000)
        #expect(trimResult.updatedUsage == usage)
        #expect(DiskProgressStage.trimming == .trimming)
    }
}

// MARK: - FirmwareCatalog Tests

@Suite("FirmwareCatalog Version Comparison, Metadata & Update Check Tests")
struct FirmwareCatalogTests {
    @Test("Built-in catalog matches MateBook Pro official HOTA offer and compares version codes accurately")
    func builtInCatalogAndVersionComparisons() throws {
        let builtIn = try #require(FirmwareCatalog.builtInEntries.first)
        #expect(builtIn.id == FirmwareOffer.matebookProDefault.id)
        #expect(builtIn.model == "HAD-W24")
        #expect(builtIn.version == "7.0.0.105 SP10")
        #expect(builtIn.versionCode == "20700105")
        #expect(builtIn.expectedBytes == FirmwareOffer.matebookProDefault.expectedBytes)
        #expect(try FirmwareDownloader.validateHOTAURL(builtIn.url) == FirmwareOffer.matebookProDefault.url)
        #expect(FirmwareCatalog.defaultCatalogURL.absoluteString == "https://raw.githubusercontent.com/HongyuS/Macmony/main/docs/firmware-catalog.json")

        // Numeric 8-digit Huawei versionCode comparisons
        #expect(FirmwareCatalog.compareVersionCodes("20700105", "20700130") == .orderedAscending)
        #expect(FirmwareCatalog.compareVersionCodes("20700130", "20700105") == .orderedDescending)
        #expect(FirmwareCatalog.compareVersionCodes("20700105", "20700105") == .orderedSame)
        #expect(FirmwareCatalog.compareVersionCodes("20700105", "20800001") == .orderedAscending)

        // Dotted version fallback comparisons (numeric segment order, not lexicographic)
        #expect(FirmwareCatalog.compareVersionCodes("7.0.0.99", "7.0.0.105") == .orderedAscending)
        #expect(FirmwareCatalog.compareVersionCodes("7.0.0.105", "7.0.0.130") == .orderedAscending)
        #expect(FirmwareCatalog.compareVersionCodes("7.0.0.105", "7.0.0.105 SP10") == .orderedSame)
        #expect(FirmwareCatalog.compareVersionCodes("7.0.0.105 SP10", "7.0.0.105 SP12") == .orderedAscending)
        #expect(FirmwareCatalog.compareVersionCodes("7.0.0.105(SP10)", "7.0.0.105(SP12)") == .orderedAscending)
        #expect(FirmwareCatalog.compareVersionCodes("7.0", "7.0.0.0") == .orderedSame)

        // Mixed 8-digit Huawei code vs dotted version string
        #expect(FirmwareCatalog.compareVersionCodes("20700105", "7.0.0.105") == .orderedSame)
        #expect(FirmwareCatalog.compareVersionCodes("20700105", "7.0.0.130") == .orderedAscending)
        #expect(FirmwareCatalog.compareVersionCodes("", "20700105") == .orderedAscending)
    }

    @Test("Reads firmware-version.json with fallback to container.json and classifies local upgrade candidates")
    func installedFirmwarePersistenceAndCandidateInspection() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-fwcat-meta-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let containerDir = tmpDir.appendingPathComponent("harmonyos-pc", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)

        // Empty container -> nil
        #expect(FirmwareCatalog.installedFirmware(for: containerDir) == nil)

        // Fallback to container.json (snake_case fields written by provision.py / maint_core)
        let containerJSON = """
        {
          "model": "HAD-W24",
          "version": "7.0.0.105",
          "version_code": "20700105",
          "provisioned_at": "2026-12-30T10:00:00Z"
        }
        """
        try Data(containerJSON.utf8).write(to: containerDir.appendingPathComponent("container.json"))

        let fromContainer = try #require(FirmwareCatalog.installedFirmware(for: containerDir))
        #expect(fromContainer.model == "HAD-W24")
        #expect(fromContainer.version == "7.0.0.105")
        #expect(fromContainer.versionCode == "20700105")
        #expect(fromContainer.updatedAt == "2026-12-30T10:00:00Z")

        // Corrupt firmware-version.json falls back cleanly to container.json
        try Data("{corrupt".utf8).write(to: containerDir.appendingPathComponent("firmware-version.json"))
        #expect(FirmwareCatalog.installedFirmware(for: containerDir) == fromContainer)

        // Valid firmware-version.json overrides container.json
        let saved = InstalledFirmwareInfo(
            model: "HAD-W24",
            version: "7.0.0.130",
            versionCode: "20700130",
            updatedAt: "2026-12-31T02:00:00Z"
        )
        try FirmwareCatalog.saveInstalledFirmware(saved, for: containerDir)
        #expect(FirmwareCatalog.installedFirmware(for: containerDir) == saved)

        // inspectUpgradeCandidate: upgrade, same-version, downgrade, unknown installed, and phone rejection
        let zip105 = tmpDir.appendingPathComponent("fw-105.zip")
        let zip130 = tmpDir.appendingPathComponent("fw-130.zip")
        let zip150 = tmpDir.appendingPathComponent("fw-150.zip")
        let zipPhone = tmpDir.appendingPathComponent("fw-phone.zip")
        try makeSyntheticHOTAZip(model: "HAD-W24", versionCode: "20700105").write(to: zip105)
        try makeSyntheticHOTAZip(model: "HAD-W24", versionCode: "20700130").write(to: zip130)
        try makeSyntheticHOTAZip(model: "HAD-W24", versionCode: "20700150").write(to: zip150)
        try makeSyntheticHOTAZip(model: "NOH-AN00", versionCode: "20700150").write(to: zipPhone)

        let upg = try FirmwareCatalog.inspectUpgradeCandidate(zipURL: zip150, installed: saved)
        #expect(upg.inspected.versionCode == "20700150")
        #expect(upg.isDowngrade == false)
        #expect(upg.isSameVersion == false)

        let same = try FirmwareCatalog.inspectUpgradeCandidate(zipURL: zip130, installed: saved)
        #expect(same.isDowngrade == false)
        #expect(same.isSameVersion == true)

        let down = try FirmwareCatalog.inspectUpgradeCandidate(zipURL: zip105, installed: saved)
        #expect(down.isDowngrade == true)
        #expect(down.isSameVersion == false)

        let unknownInst = try FirmwareCatalog.inspectUpgradeCandidate(zipURL: zip105, installed: nil)
        #expect(unknownInst.isDowngrade == false)
        #expect(unknownInst.isSameVersion == false)

        #expect(throws: FirmwareError.self) {
            _ = try FirmwareCatalog.inspectUpgradeCandidate(zipURL: zipPhone, installed: saved)
        }
    }

    @Test("checkForUpdates supports remote ETag caching, strict HOTA URL filtering, and silent offline/404 fallback")
    func checkForUpdatesRemoteETagFilteringAndFallback() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-fwcat-net-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let containerDir = tmpDir.appendingPathComponent("container", isDirectory: true)
        let cacheDir = tmpDir.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)

        let installed105 = InstalledFirmwareInfo(
            model: "HAD-W24",
            version: "7.0.0.105",
            versionCode: "20700105",
            updatedAt: "2026-12-30T10:00:00Z"
        )
        try FirmwareCatalog.saveInstalledFirmware(installed105, for: containerDir)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockCatalogURLProtocol.self]

        // 1. Remote catalog mixes a valid newer HAD-W24 entry with malicious/phone entries;
        //    only the valid Huawei HOTA HAD-W24 entry must survive.
        let catalogURL = URL(string: "https://raw.githubusercontent.com/HongyuS/Macmony/main/test-\(UUID().uuidString)/firmware-catalog.json")!
        let remoteJSON = """
        {
          "schemaVersion": 1,
          "entries": [
            {
              "id": "evil-host",
              "name": "Evil",
              "model": "HAD-W24",
              "version": "9.9.9.999",
              "versionCode": "20999999",
              "url": "https://evil.example.com/update.zip",
              "expectedBytes": 12345
            },
            {
              "id": "insecure-http",
              "name": "Insecure",
              "model": "HAD-W24",
              "version": "9.9.9.998",
              "versionCode": "20999998",
              "url": "http://update.dbankcdn.com/update.zip",
              "expectedBytes": 12345
            },
            {
              "id": "phone-pkg",
              "name": "Phone",
              "model": "ALN-AL00",
              "version": "8.0.0.200",
              "versionCode": "20800200",
              "url": "https://update.dbankcdn.com/phone/update_full_base.zip",
              "expectedBytes": 12345
            },
            {
              "id": "matebook-7.0.0.130",
              "name": "MateBook Pro",
              "model": "HAD-W24",
              "version": "7.0.0.130 SP12",
              "versionCode": "20700130",
              "url": "https://update.dbankcdn.com/download/matebook-130/update_full_base.zip",
              "expectedBytes": 12100000000,
              "releaseNotes": "Stability improvements"
            }
          ]
        }
        """
        let route = MockCatalogRoute(statusCode: 200, body: Data(remoteJSON.utf8), etag: "\"v130-etag\"")
        MockCatalogURLProtocol.register(route, for: catalogURL)
        defer { MockCatalogURLProtocol.unregister(catalogURL) }

        let firstResult = await FirmwareCatalog.checkForUpdates(
            containerDir: containerDir,
            catalogURL: catalogURL,
            cacheDir: cacheDir,
            sessionConfiguration: sessionConfig
        )
        if case .updateAvailable(let inst, let avail) = firstResult {
            #expect(inst == installed105)
            #expect(avail.id == "matebook-7.0.0.130")
            #expect(avail.versionCode == "20700130")
        } else {
            Issue.record("Expected updateAvailable for 7.0.0.130, got \(firstResult)")
        }

        // 2. Second request sends If-None-Match ETag and handles HTTP 304 seamlessly from cache
        let route304 = MockCatalogRoute(statusCode: 304, body: Data(), etag: "\"v130-etag\"")
        MockCatalogURLProtocol.register(route304, for: catalogURL)
        let secondResult = await FirmwareCatalog.checkForUpdates(
            containerDir: containerDir,
            catalogURL: catalogURL,
            cacheDir: cacheDir,
            sessionConfiguration: sessionConfig
        )
        #expect(route304.lastIfNoneMatch == "\"v130-etag\"")
        if case .updateAvailable(_, let avail) = secondResult {
            #expect(avail.id == "matebook-7.0.0.130")
        } else {
            Issue.record("Expected cached updateAvailable on HTTP 304, got \(secondResult)")
        }

        // 3. Once installed is upgraded to 20700130, check returns .upToDate
        let installed130 = InstalledFirmwareInfo(
            model: "HAD-W24",
            version: "7.0.0.130",
            versionCode: "20700130",
            updatedAt: "2026-12-31T03:00:00Z"
        )
        try FirmwareCatalog.saveInstalledFirmware(installed130, for: containerDir)
        let upToDate = await FirmwareCatalog.checkForUpdates(
            containerDir: containerDir,
            catalogURL: catalogURL,
            cacheDir: cacheDir,
            sessionConfiguration: sessionConfig
        )
        #expect(upToDate == .upToDate(installed: installed130))

        // 4. HTTP 404 without cache falls back silently to builtInEntries
        let missingURL = URL(string: "https://raw.githubusercontent.com/HongyuS/Macmony/main/missing-\(UUID().uuidString).json")!
        MockCatalogURLProtocol.register(MockCatalogRoute(statusCode: 404, body: Data()), for: missingURL)
        defer { MockCatalogURLProtocol.unregister(missingURL) }

        let olderContainer = tmpDir.appendingPathComponent("older-container", isDirectory: true)
        let installed090 = InstalledFirmwareInfo(
            model: "HAD-W24",
            version: "7.0.0.90",
            versionCode: "20700090",
            updatedAt: "2026-10-01T00:00:00Z"
        )
        try FirmwareCatalog.saveInstalledFirmware(installed090, for: olderContainer)

        let fallbackUpdate = await FirmwareCatalog.checkForUpdates(
            containerDir: olderContainer,
            catalogURL: missingURL,
            cacheDir: nil,
            sessionConfiguration: sessionConfig
        )
        if case .updateAvailable(let inst, let avail) = fallbackUpdate {
            #expect(inst == installed090)
            #expect(avail.versionCode == "20700105")
        } else {
            Issue.record("Expected silent fallback to built-in 20700105, got \(fallbackUpdate)")
        }

        // 5. Offline / network error with installed 20700105 falls back silently to .upToDate
        let offlineURL = URL(string: "https://raw.githubusercontent.com/HongyuS/Macmony/main/offline-\(UUID().uuidString).json")!
        MockCatalogURLProtocol.register(MockCatalogRoute(statusCode: 0, body: Data(), networkError: URLError(.notConnectedToInternet)), for: offlineURL)
        defer { MockCatalogURLProtocol.unregister(offlineURL) }

        let currentContainer = tmpDir.appendingPathComponent("current-container", isDirectory: true)
        try FirmwareCatalog.saveInstalledFirmware(installed105, for: currentContainer)
        let offlineUpToDate = await FirmwareCatalog.checkForUpdates(
            containerDir: currentContainer,
            catalogURL: offlineURL,
            cacheDir: nil,
            sessionConfiguration: sessionConfig
        )
        #expect(offlineUpToDate == .upToDate(installed: installed105))
    }
}

// MARK: - DataDirectoryManager Tests

@Suite("DataDirectoryManager Validation, Same-Volume Move & Sparse Cross-Volume Copy Tests")
struct DataDirectoryManagerTests {
    @Test("defaultRootURL points strictly to Application Support and inspectExistingDataDirectory validates layouts")
    func defaultRootAndExistingDirectoryInspection() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("macmony-fake-home-\(UUID().uuidString)", isDirectory: true)
        let defaultRoot = DataDirectoryManager.defaultRootURL(homeDirectory: fakeHome)
        #expect(defaultRoot.path == fakeHome.appendingPathComponent("Library/Application Support/Macmony").path)
        #expect(!defaultRoot.path.contains("MacmonyData"))

        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-datadir-insp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        // Missing dir -> invalidDataDirectory
        #expect(throws: DataDirectoryError.self) {
            _ = try DataDirectoryManager.inspectExistingDataDirectory(tmpDir.appendingPathComponent("nonexistent"))
        }

        // Directory without containers/ -> invalidDataDirectory
        let emptyDir = tmpDir.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        #expect(throws: DataDirectoryError.self) {
            _ = try DataDirectoryManager.inspectExistingDataDirectory(emptyDir)
        }

        // Valid matebook-dev layout with sparse rootfs + base + container.json
        let legacyRoot = tmpDir.appendingPathComponent("legacy-data", isDirectory: true)
        let legacyContainer = legacyRoot.appendingPathComponent("containers/matebook-dev", isDirectory: true)
        try fm.createDirectory(at: legacyContainer, withIntermediateDirectories: true)
        let legacyRootfs = legacyContainer.appendingPathComponent("rootfs.ext4")
        try createSparsePatternFile(at: legacyRootfs, logicalBytes: 32 * 1024 * 1024, extents: [
            (offset: 4 * 1024 * 1024, data: Data(repeating: 0xAB, count: 512 * 1024)),
        ])
        let legacyBase = legacyContainer.appendingPathComponent("rootfs.base.ext4")
        try Data(repeating: 0x11, count: 4096).write(to: legacyBase)
        let fwInfo = InstalledFirmwareInfo(model: "HAD-W24", version: "7.0.0.105", versionCode: "20700105", updatedAt: "2026-12-30T10:00:00Z")
        try FirmwareCatalog.saveInstalledFirmware(fwInfo, for: legacyContainer)

        let legacySummary = try DataDirectoryManager.inspectExistingDataDirectory(legacyRoot)
        #expect(legacySummary.containerName == "matebook-dev")
        #expect(legacySummary.hasFactoryBase == true)
        #expect(legacySummary.installedFirmware == fwInfo)
        #expect(legacySummary.totalAllocatedBytes > 0 && legacySummary.totalAllocatedBytes < 4 * 1024 * 1024)

        // Single custom container subdir is accepted
        let customRoot = tmpDir.appendingPathComponent("custom-data", isDirectory: true)
        let customContainer = customRoot.appendingPathComponent("containers/my-pc", isDirectory: true)
        try fm.createDirectory(at: customContainer, withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 4096).write(to: customContainer.appendingPathComponent("rootfs.ext4"))
        let customSummary = try DataDirectoryManager.inspectExistingDataDirectory(customRoot)
        #expect(customSummary.containerName == "my-pc")
        #expect(customSummary.hasFactoryBase == false)

        // Ambiguous multiple custom containers without harmonyos-pc/matebook-dev -> invalidDataDirectory
        let secondCustom = customRoot.appendingPathComponent("containers/my-pc-2", isDirectory: true)
        try fm.createDirectory(at: secondCustom, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 4096).write(to: secondCustom.appendingPathComponent("rootfs.ext4"))
        #expect(throws: DataDirectoryError.self) {
            _ = try DataDirectoryManager.inspectExistingDataDirectory(customRoot)
        }
    }

    @Test("Rejects same, nested, non-empty, Git repository, busy-disk, and insufficient-space destinations")
    func migrationValidationGuardrails() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-datadir-val-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let srcRoot = tmpDir.appendingPathComponent("src-data", isDirectory: true)
        let containerDir = srcRoot.appendingPathComponent("containers/harmonyos-pc", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        let rootfsURL = containerDir.appendingPathComponent("rootfs.ext4")
        try Data(repeating: 0x42, count: 64 * 1024).write(to: rootfsURL)

        // 1. Same directory (direct + via symlink alias)
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: srcRoot) { _ in }
            Issue.record("Expected sameDirectory")
        } catch let err as DataDirectoryError {
            #expect(err == .sameDirectory)
        }

        let aliasURL = tmpDir.appendingPathComponent("src-alias")
        try fm.createSymbolicLink(at: aliasURL, withDestinationURL: srcRoot)
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: aliasURL) { _ in }
            Issue.record("Expected sameDirectory via symlink")
        } catch let err as DataDirectoryError {
            #expect(err == .sameDirectory)
        }

        // 2. Destination inside source (non-existent nested path)
        let nestedInside = srcRoot.appendingPathComponent("sub/nested-dst", isDirectory: true)
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: nestedInside) { _ in }
            Issue.record("Expected destinationInsideSource")
        } catch let err as DataDirectoryError {
            #expect(err == .destinationInsideSource)
        }

        // 3. Source inside destination (parent directory)
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: tmpDir) { _ in }
            Issue.record("Expected sourceInsideDestination")
        } catch let err as DataDirectoryError {
            #expect(err == .sourceInsideDestination)
        }

        // 4. Non-empty destination (visible file and hidden non-.DS_Store file)
        let nonEmptyDst = tmpDir.appendingPathComponent("non-empty", isDirectory: true)
        try fm.createDirectory(at: nonEmptyDst, withIntermediateDirectories: true)
        try Data("occupied".utf8).write(to: nonEmptyDst.appendingPathComponent(".keep"))
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: nonEmptyDst) { _ in }
            Issue.record("Expected destinationNotEmpty")
        } catch let err as DataDirectoryError {
            if case .destinationNotEmpty = err {
                // Expected
            } else {
                Issue.record("Unexpected DataDirectoryError: \(err)")
            }
        }

        // 5. Destination inside a Git repository (both .git dir and worktree .git file)
        let gitRepo = tmpDir.appendingPathComponent("my-git-repo", isDirectory: true)
        try fm.createDirectory(at: gitRepo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        let dstInGit = gitRepo.appendingPathComponent("nested/macmony-data", isDirectory: true)
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: dstInGit) { _ in }
            Issue.record("Expected destinationInsideGitRepo")
        } catch let err as DataDirectoryError {
            if case .destinationInsideGitRepo = err {
                // Expected
            } else {
                Issue.record("Unexpected DataDirectoryError: \(err)")
            }
        }

        let worktreeRepo = tmpDir.appendingPathComponent("my-worktree", isDirectory: true)
        try fm.createDirectory(at: worktreeRepo, withIntermediateDirectories: true)
        try Data("gitdir: /tmp/fake\n".utf8).write(to: worktreeRepo.appendingPathComponent(".git"))
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(
                from: srcRoot,
                to: worktreeRepo.appendingPathComponent("data", isDirectory: true)
            ) { _ in }
            Issue.record("Expected destinationInsideGitRepo for git worktree")
        } catch let err as DataDirectoryError {
            if case .destinationInsideGitRepo = err {
                // Expected
            } else {
                Issue.record("Unexpected DataDirectoryError: \(err)")
            }
        }

        // 6. Active disk lock held -> diskBusy
        try await DiskImageManager.withExclusiveDiskLock(for: rootfsURL) {
            do {
                _ = try await DataDirectoryManager.migrateDataDirectory(
                    from: srcRoot,
                    to: tmpDir.appendingPathComponent("locked-dst", isDirectory: true)
                ) { _ in }
                Issue.record("Expected DataDirectoryError.diskBusy")
            } catch let err as DataDirectoryError {
                if case .diskBusy = err {
                    // Expected
                } else {
                    Issue.record("Unexpected DataDirectoryError: \(err)")
                }
            }
        }

        // 7. Insufficient space on cross-volume migration fails cleanly before modifying anything
        let spaceDst = tmpDir.appendingPathComponent("no-space-dst", isDirectory: true)
        do {
            _ = try await DataDirectoryManager.migrateDataDirectory(
                from: srcRoot,
                to: spaceDst,
                forceCrossVolumeCopy: true,
                requiredFreeSpaceMarginBytes: Int64.max / 2
            ) { _ in }
            Issue.record("Expected insufficientSpace")
        } catch let err as DataDirectoryError {
            if case .insufficientSpace = err {
                // Expected
            } else {
                Issue.record("Unexpected DataDirectoryError: \(err)")
            }
        }
        #expect(!fm.fileExists(atPath: spaceDst.path))
        #expect(fm.fileExists(atPath: rootfsURL.path))
    }

    @Test("Same-volume migration performs instantaneous atomic move preserving rootfs inode")
    func sameVolumeAtomicMove() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-samevol-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let srcRoot = tmpDir.appendingPathComponent("source-macmony", isDirectory: true)
        let containerDir = srcRoot.appendingPathComponent("containers/harmonyos-pc", isDirectory: true)
        let sharedDir = srcRoot.appendingPathComponent("Shared", isDirectory: true)
        let firmwareDir = srcRoot.appendingPathComponent("firmware", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: firmwareDir, withIntermediateDirectories: true)

        let rootfsURL = containerDir.appendingPathComponent("rootfs.ext4")
        let diskBytes = Data(repeating: 0x7E, count: 128 * 1024)
        try diskBytes.write(to: rootfsURL)
        try Data("hello shared".utf8).write(to: sharedDir.appendingPathComponent("note.txt"))
        try Data("fw-meta".utf8).write(to: firmwareDir.appendingPathComponent("marker.txt"))
        let originalInode = try fileInode(at: rootfsURL)

        // 1. Move to non-existent destination
        let dst1 = tmpDir.appendingPathComponent("relocated/macmony-1", isDirectory: true)
        let progress1 = RecordedMigrationProgressBox()
        let returned1 = try await DataDirectoryManager.migrateDataDirectory(from: srcRoot, to: dst1) { p in
            progress1.append(p)
        }

        #expect(!fm.fileExists(atPath: srcRoot.path))
        let movedRootfs1 = returned1.appendingPathComponent("containers/harmonyos-pc/rootfs.ext4")
        #expect(try fileInode(at: movedRootfs1) == originalInode)
        #expect(try Data(contentsOf: movedRootfs1) == diskBytes)
        #expect(try String(contentsOf: returned1.appendingPathComponent("Shared/note.txt"), encoding: .utf8) == "hello shared")
        #expect(progress1.get().last?.phase == "done")
        #expect(progress1.get().last?.fractionCompleted == 1.0)

        // 2. Move into an existing empty folder containing only Finder .DS_Store
        let dst2 = tmpDir.appendingPathComponent("existing-empty-dir", isDirectory: true)
        try fm.createDirectory(at: dst2, withIntermediateDirectories: true)
        try Data("finder".utf8).write(to: dst2.appendingPathComponent(".DS_Store"))

        let returned2 = try await DataDirectoryManager.migrateDataDirectory(from: returned1, to: dst2) { _ in }
        #expect(!fm.fileExists(atPath: returned1.path))
        let movedRootfs2 = returned2.appendingPathComponent("containers/harmonyos-pc/rootfs.ext4")
        #expect(try fileInode(at: movedRootfs2) == originalInode)
        #expect(try Data(contentsOf: movedRootfs2) == diskBytes)
    }

    @Test("Cross-volume sparse migration via SEEK_DATA/SEEK_HOLE preserves exact bytes AND APFS sparse holes")
    func crossVolumeSparseCopyPreservesBytesAndHoles() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-sparse-mig-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let srcRoot = tmpDir.appendingPathComponent("src-sparse", isDirectory: true)
        let containerDir = srcRoot.appendingPathComponent("containers/harmonyos-pc", isDirectory: true)
        let sharedDir = srcRoot.appendingPathComponent("Shared", isDirectory: true)
        let roDir = sharedDir.appendingPathComponent("readonly-sub", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: roDir, withIntermediateDirectories: true)

        // Build a 64 MiB sparse rootfs with leading hole, 2 aligned extents, 1 unaligned extent, and trailing hole
        let logical64MiB: UInt64 = 64 * 1024 * 1024
        var patternA = Data(count: 1024 * 1024)
        var patternB = Data(count: 1024 * 1024)
        var patternC = Data(count: 4096)
        for i in 0..<patternA.count { patternA[i] = UInt8((i * 17 + 3) & 0xFF) }
        for i in 0..<patternB.count { patternB[i] = UInt8((i * 29 + 11) & 0xFF) }
        for i in 0..<patternC.count { patternC[i] = UInt8((i * 7 + 91) & 0xFF) }

        let srcRootfs = containerDir.appendingPathComponent("rootfs.ext4")
        try createSparsePatternFile(at: srcRootfs, logicalBytes: logical64MiB, extents: [
            (offset: 8 * 1024 * 1024, data: patternA),
            (offset: 32 * 1024 * 1024, data: patternB),
            (offset: 63 * 1024 * 1024 + 17, data: patternC),
        ])

        // Also create an all-hole 16 MiB sparse base image (0 allocated blocks)
        let srcBase = containerDir.appendingPathComponent("rootfs.base.ext4")
        try createSparsePatternFile(at: srcBase, logicalBytes: 16 * 1024 * 1024, extents: [])

        // Add metadata, empty file, symlink, and read-only file inside read-only directory
        let fwInfo = InstalledFirmwareInfo(
            model: "HAD-W24",
            version: "7.0.0.105",
            versionCode: "20700105",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        try FirmwareCatalog.saveInstalledFirmware(fwInfo, for: containerDir)
        try Data().write(to: sharedDir.appendingPathComponent("empty.dat"))
        try fm.createSymbolicLink(atPath: sharedDir.appendingPathComponent("link-to-empty").path, withDestinationPath: "empty.dat")
        let roFile = roDir.appendingPathComponent("immutable.txt")
        try Data("read-only payload".utf8).write(to: roFile)
        _ = Darwin.chmod(roFile.path, 0o444)
        _ = Darwin.chmod(roDir.path, 0o555)
        // Restore permissions in defer in case test fails midway
        defer {
            _ = Darwin.chmod(roDir.path, 0o755)
            _ = Darwin.chmod(roFile.path, 0o644)
        }

        let srcUsage = try DiskImageManager.inspect(at: srcRootfs)
        #expect(srcUsage.logicalBytes == logical64MiB)
        #expect(srcUsage.allocatedBytes < 8 * 1024 * 1024)
        let expectedRootfsSHA256 = try sha256Hex(ofFileAt: srcRootfs)

        // Execute forced cross-volume sparse migration
        let dstRoot = tmpDir.appendingPathComponent("dst-sparse-vol", isDirectory: true)
        let recordedProgress = RecordedMigrationProgressBox()
        let migratedRoot = try await DataDirectoryManager.migrateDataDirectory(
            from: srcRoot,
            to: dstRoot,
            forceCrossVolumeCopy: true,
            requiredFreeSpaceMarginBytes: 1024 * 1024
        ) { p in
            recordedProgress.append(p)
        }

        // Source removed ONLY after full verification
        #expect(!fm.fileExists(atPath: srcRoot.path))

        // Verify sparse rootfs exact logical size, exact SHA-256 across all 64 MiB, AND preserved APFS holes!
        let dstRootfs = migratedRoot.appendingPathComponent("containers/harmonyos-pc/rootfs.ext4")
        let dstUsage = try DiskImageManager.inspect(at: dstRootfs)
        #expect(dstUsage.logicalBytes == logical64MiB)
        #expect(dstUsage.allocatedBytes < 8 * 1024 * 1024)
        #expect(abs(Int64(dstUsage.allocatedBytes) - Int64(srcUsage.allocatedBytes)) <= 1024 * 1024)
        #expect(try sha256Hex(ofFileAt: dstRootfs) == expectedRootfsSHA256)

        // Verify all-hole 16 MiB base image stayed 100% sparse (0 allocated blocks)
        let dstBase = migratedRoot.appendingPathComponent("containers/harmonyos-pc/rootfs.base.ext4")
        let dstBaseUsage = try DiskImageManager.inspect(at: dstBase)
        #expect(dstBaseUsage.logicalBytes == 16 * 1024 * 1024)
        #expect(dstBaseUsage.allocatedBytes == 0)

        // Verify metadata, symlink, empty file, and read-only file/dir preserved
        #expect(FirmwareCatalog.installedFirmware(for: migratedRoot.appendingPathComponent("containers/harmonyos-pc")) == fwInfo)
        #expect(try Data(contentsOf: migratedRoot.appendingPathComponent("Shared/empty.dat")).isEmpty)
        #expect(try fm.destinationOfSymbolicLink(atPath: migratedRoot.appendingPathComponent("Shared/link-to-empty").path) == "empty.dat")
        let dstRODir = migratedRoot.appendingPathComponent("Shared/readonly-sub")
        let dstROFile = dstRODir.appendingPathComponent("immutable.txt")
        defer {
            _ = Darwin.chmod(dstRODir.path, 0o755)
            _ = Darwin.chmod(dstROFile.path, 0o644)
        }
        #expect(try String(contentsOf: dstROFile, encoding: .utf8) == "read-only payload")

        // Verify progress phases & zero staging leftovers
        let phases = recordedProgress.get().map(\.phase)
        #expect(phases.contains("scanning"))
        #expect(phases.contains("copying"))
        #expect(phases.contains("verifying"))
        #expect(phases.last == "done")
        #expect(recordedProgress.get().last?.fractionCompleted == 1.0)
        let parentEntries = try fm.contentsOfDirectory(atPath: tmpDir.path)
        #expect(!parentEntries.contains { $0.hasPrefix(".macmony-migrate-") })
    }

    @Test("Cross-volume sparse migration cleans staging and leaves source intact on cancellation")
    func crossVolumeCancellationRollbackSafety() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-mig-cancel-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let srcRoot = tmpDir.appendingPathComponent("src-cancel", isDirectory: true)
        let containerDir = srcRoot.appendingPathComponent("containers/harmonyos-pc", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        let srcRootfs = containerDir.appendingPathComponent("rootfs.ext4")
        let payload = Data(repeating: 0xCC, count: 8 * 1024 * 1024)
        try payload.write(to: srcRootfs)

        let dstRoot = tmpDir.appendingPathComponent("dst-cancel", isDirectory: true)
        let task = Task {
            try await DataDirectoryManager.migrateDataDirectory(
                from: srcRoot,
                to: dstRoot,
                forceCrossVolumeCopy: true,
                requiredFreeSpaceMarginBytes: 1024 * 1024
            ) { _ in }
        }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError when task is cancelled")
        } catch is CancellationError {
            // Expected
        }

        // Source must be 100% intact and destination + staging must not exist
        #expect(fm.fileExists(atPath: srcRootfs.path))
        #expect(try Data(contentsOf: srcRootfs) == payload)
        #expect(!fm.fileExists(atPath: dstRoot.path))
        let parentEntries = try fm.contentsOfDirectory(atPath: tmpDir.path)
        #expect(!parentEntries.contains { $0.hasPrefix(".macmony-migrate-") })
    }
}

// MARK: - Local Test Helpers

private func fileInode(at url: URL) throws -> ino_t {
    var st = stat()
    guard Darwin.lstat(url.path, &st) == 0 else {
        throw DataDirectoryError.migrationFailed("lstat failed for \(url.path)")
    }
    return st.st_ino
}

private func createSparsePatternFile(
    at url: URL,
    logicalBytes: UInt64,
    extents: [(offset: UInt64, data: Data)]
) throws {
    let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_TRUNC | O_CLOEXEC, 0o644)
    guard fd >= 0 else {
        throw DataDirectoryError.migrationFailed("open failed: \(errno)")
    }
    defer { Darwin.close(fd) }
    for extent in extents {
        try extent.data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < extent.data.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), extent.data.count - written, off_t(extent.offset) + off_t(written))
                guard n > 0 else {
                    throw DataDirectoryError.migrationFailed("pwrite failed: \(errno)")
                }
                written += n
            }
        }
    }
    guard Darwin.ftruncate(fd, off_t(logicalBytes)) == 0 else {
        throw DataDirectoryError.migrationFailed("ftruncate failed: \(errno)")
    }
    if let firstOffset = extents.map(\.offset).min(), firstOffset >= 4096 {
        let alignedLeadLen = off_t(firstOffset) & ~off_t(4095)
        if alignedLeadLen > 0 {
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: 0, fp_length: alignedLeadLen)
            _ = Darwin.fcntl(fd, F_PUNCHHOLE, &hole)
        }
    }
    _ = Darwin.fsync(fd)
}

private func sha256Hex(ofFileAt url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        guard let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else {
            break
        }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func makeSyntheticHOTAZip(model: String, versionCode: String) throws -> Data {
    let packageInfo = """
    deviceModel=\(model)
    versionCode=\(versionCode)
    """
    let updatePayload = try deflateRaw(Data("synthetic-update-bin".utf8))
    return buildSimpleZip(entries: [
        (name: "package_info", method: 0, compressed: Data(packageInfo.utf8), uncompressedSize: UInt64(packageInfo.utf8.count)),
        (name: "update.bin", method: 8, compressed: updatePayload, uncompressedSize: 4096),
    ])
}

private func deflateRaw(_ input: Data) throws -> Data {
    let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
    defer { dummy.deallocate() }
    var stream = compression_stream(
        dst_ptr: dummy,
        dst_size: 0,
        src_ptr: UnsafePointer(dummy),
        src_size: 0,
        state: nil
    )
    guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
        throw FirmwareError.invalidArchive("DEFLATE init failed")
    }
    defer { compression_stream_destroy(&stream) }

    let cap = max(4096, input.count * 2)
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
    defer { buf.deallocate() }

    var out = Data()
    input.withUnsafeBytes { raw in
        stream.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummy)
        stream.src_size = input.count
        while true {
            stream.dst_ptr = buf
            stream.dst_size = cap
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = cap - stream.dst_size
            if produced > 0 {
                out.append(buf, count: produced)
            }
            if status == COMPRESSION_STATUS_END || status == COMPRESSION_STATUS_ERROR {
                break
            }
        }
    }
    return out
}

private func buildSimpleZip(entries: [(name: String, method: UInt16, compressed: Data, uncompressedSize: UInt64)]) -> Data {
    func putU16(_ v: UInt16, into d: inout Data) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
    }
    func putU32(_ v: UInt32, into d: inout Data) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 24) & 0xFF))
    }

    var out = Data()
    var cd = Data()
    for e in entries {
        let localOffset = UInt32(out.count)
        let nameBytes = Data(e.name.utf8)

        putU32(0x0403_4B50, into: &out)
        putU16(20, into: &out)
        putU16(0, into: &out)
        putU16(e.method, into: &out)
        putU16(0, into: &out)
        putU16(0, into: &out)
        putU32(0, into: &out)
        putU32(UInt32(e.compressed.count), into: &out)
        putU32(UInt32(e.uncompressedSize), into: &out)
        putU16(UInt16(nameBytes.count), into: &out)
        putU16(0, into: &out)
        out.append(nameBytes)
        out.append(e.compressed)

        putU32(0x0201_4B50, into: &cd)
        putU16(20, into: &cd)
        putU16(20, into: &cd)
        putU16(0, into: &cd)
        putU16(e.method, into: &cd)
        putU16(0, into: &cd)
        putU16(0, into: &cd)
        putU32(0, into: &cd)
        putU32(UInt32(e.compressed.count), into: &cd)
        putU32(UInt32(e.uncompressedSize), into: &cd)
        putU16(UInt16(nameBytes.count), into: &cd)
        putU16(0, into: &cd)
        putU16(0, into: &cd)
        putU16(0, into: &cd)
        putU16(0, into: &cd)
        putU32(0, into: &cd)
        putU32(localOffset, into: &cd)
        cd.append(nameBytes)
    }

    let cdOffset = UInt32(out.count)
    let cdSize = UInt32(cd.count)
    out.append(cd)

    putU32(0x0605_4B50, into: &out)
    putU16(0, into: &out)
    putU16(0, into: &out)
    putU16(UInt16(entries.count), into: &out)
    putU16(UInt16(entries.count), into: &out)
    putU32(cdSize, into: &out)
    putU32(cdOffset, into: &out)
    putU16(0, into: &out)
    return out
}

private final class MockCatalogRoute: @unchecked Sendable {
    let statusCode: Int
    let body: Data
    let etag: String?
    let networkError: Error?

    private let lock = NSLock()
    private var _lastIfNoneMatch: String?

    init(statusCode: Int, body: Data, etag: String? = nil, networkError: Error? = nil) {
        self.statusCode = statusCode
        self.body = body
        self.etag = etag
        self.networkError = networkError
    }

    var lastIfNoneMatch: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastIfNoneMatch
    }

    func record(ifNoneMatch: String?) {
        lock.lock()
        _lastIfNoneMatch = ifNoneMatch
        lock.unlock()
    }
}

private final class MockCatalogURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var routes: [URL: MockCatalogRoute] = [:]

    static func register(_ route: MockCatalogRoute, for url: URL) {
        lock.lock()
        routes[url] = route
        lock.unlock()
    }

    static func unregister(_ url: URL) {
        lock.lock()
        routes.removeValue(forKey: url)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock(); defer { lock.unlock() }
        return routes[url] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        let route = Self.routes[url]
        Self.lock.unlock()
        guard let route else { return }

        route.record(ifNoneMatch: request.value(forHTTPHeaderField: "If-None-Match"))

        if let networkError = route.networkError {
            client?.urlProtocol(self, didFailWithError: networkError)
            return
        }

        var headers: [String: String] = ["Content-Type": "application/json"]
        if let etag = route.etag {
            headers["ETag"] = etag
        }
        let resp = HTTPURLResponse(url: url, statusCode: route.statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if !route.body.isEmpty {
            client?.urlProtocol(self, didLoad: route.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RecordedStagesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DiskProgressStage] = []
    func append(_ s: DiskProgressStage) { lock.lock(); items.append(s); lock.unlock() }
    func get() -> [DiskProgressStage] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class RecordedMigrationProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DataMigrationProgress] = []
    func append(_ p: DataMigrationProgress) { lock.lock(); items.append(p); lock.unlock() }
    func get() -> [DataMigrationProgress] { lock.lock(); defer { lock.unlock() }; return items }
}
