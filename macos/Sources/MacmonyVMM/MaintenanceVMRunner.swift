import Darwin
import Foundation
import Virtualization

/// Structured progress update emitted by the headless Maintenance MicroVM (`MACMONY_MAINT_PROGRESS`).
public struct MaintenanceProgress: Equatable, Sendable {
    public let phase: String
    public let percent: Int
    public let detail: String

    public init(phase: String, percent: Int, detail: String) {
        self.phase = phase
        self.percent = percent
        self.detail = detail
    }
}

/// Terminal outcome emitted by the headless Maintenance MicroVM (`MACMONY_MAINT_RESULT`).
public struct MaintenanceResult: Equatable, Sendable {
    public let ok: Bool
    public let op: String
    public let runtimeVersion: String?
    public let error: String
    public let trimmedBytes: UInt64?
    public let firmwareVersion: String?
    public let firmwareVersionCode: String?
    public let model: String?

    public init(
        ok: Bool,
        op: String,
        runtimeVersion: String?,
        error: String,
        trimmedBytes: UInt64? = nil,
        firmwareVersion: String? = nil,
        firmwareVersionCode: String? = nil,
        model: String? = nil
    ) {
        self.ok = ok
        self.op = op
        self.runtimeVersion = runtimeVersion
        self.error = error
        self.trimmedBytes = trimmedBytes
        self.firmwareVersion = firmwareVersion
        self.firmwareVersionCode = firmwareVersionCode
        self.model = model
    }
}

/// Host-side and guest-side reclamation telemetry returned by `MaintenanceVMRunner.trimDisk`.
public struct DiskTrimResult: Equatable, Sendable {
    public let beforeAllocatedBytes: UInt64
    public let afterAllocatedBytes: UInt64
    public let reclaimedBytes: UInt64
    public let guestTrimmedBytes: UInt64
    public let updatedUsage: DiskUsageInfo

    public init(
        beforeAllocatedBytes: UInt64,
        afterAllocatedBytes: UInt64,
        reclaimedBytes: UInt64,
        guestTrimmedBytes: UInt64,
        updatedUsage: DiskUsageInfo
    ) {
        self.beforeAllocatedBytes = beforeAllocatedBytes
        self.afterAllocatedBytes = afterAllocatedBytes
        self.reclaimedBytes = reclaimedBytes
        self.guestTrimmedBytes = guestTrimmedBytes
        self.updatedUsage = updatedUsage
    }
}

/// Errors produced while configuring, running, or interpreting the Maintenance MicroVM.
public enum MaintenanceError: Error, LocalizedError, Equatable, Sendable {
    case runtimeMissingProvisioningSupport
    case missingFile(String)
    case vmStartFailed(String)
    case vmStoppedWithError(String)
    case operationFailed(op: String, detail: String)
    case missingResultMarker(op: String, serialTail: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .runtimeMissingProvisioningSupport:
            return "Bundled GuestRuntime does not include maintenance-initramfs.cpio.gz and payload.tar.zst."
        case .missingFile(let path):
            return "Required file not found: \(path)"
        case .vmStartFailed(let detail):
            return "Failed to start Maintenance MicroVM: \(detail)"
        case .vmStoppedWithError(let detail):
            return "Maintenance MicroVM stopped with error: \(detail)"
        case .operationFailed(let op, let detail):
            return "Maintenance operation '\(op)' failed: \(detail)"
        case .missingResultMarker(let op, let tail):
            if tail.isEmpty {
                return "Maintenance operation '\(op)' exited without reporting a completion result."
            }
            return "Maintenance operation '\(op)' exited without reporting a completion result. Last output: \(tail)"
        case .cancelled:
            return "Maintenance operation was cancelled."
        }
    }

    /// Returns `true` when this error indicates an ext4 filesystem check or corruption failure
    /// that can be recovered via offline `e2fsck` repair.
    public var isFilesystemCheckFailure: Bool {
        switch self {
        case .operationFailed(_, let detail),
             .vmStoppedWithError(let detail),
             .missingResultMarker(_, let detail):
            return DiskImageError.matchesFilesystemCheckFailure(detail)
        case .runtimeMissingProvisioningSupport,
             .missingFile,
             .vmStartFailed,
             .cancelled:
            return false
        }
    }
}

/// Orchestrates headless macOS 27 `VZVirtualMachine` runs of `maintenance-initramfs.cpio.gz`
/// for zero-Docker firmware provisioning, runtime upgrades, ext4 expansion, and fsck repair.
public enum MaintenanceVMRunner {
    internal enum Operation: String, Sendable {
        case provision = "provision"
        case upgradeRuntime = "upgrade-runtime"
        case upgradeFirmware = "upgrade-firmware"
        case expand = "expand"
        case fsck = "fsck"
        case trim = "trim"
    }

    internal struct MaintConfig: Codable, Equatable, Sendable {
        let zip_filename: String
        let serial: String
        let zone: String
        let include_llm: Bool
        let label: String
    }

    private struct RawProgressPayload: Decodable {
        let phase: String
        let percent: Int
        let detail: String?
    }

    private struct RawResultPayload: Decodable {
        let ok: Bool
        let op: String
        let runtime_version: String?
        let error: String?
        let trimmed_bytes: UInt64?
        let firmware_version: String?
        let firmware_version_code: String?
        let model: String?
    }

    private static let progressPrefix = "MACMONY_MAINT_PROGRESS"
    private static let resultPrefix = "MACMONY_MAINT_RESULT"
    private static let maintenanceMemoryBytes: UInt64 = 2 * 1024 * 1024 * 1024
    private static let maxMaintenanceCPUs = 4

    // MARK: - Protocol Line Parsing

    /// Parses a `MACMONY_MAINT_PROGRESS {...}` serial line into a `MaintenanceProgress` value.
    public static func parseProgressLine(_ line: String) -> MaintenanceProgress? {
        guard let jsonData = extractJSONPayload(from: line, marker: progressPrefix),
              let raw = try? JSONDecoder().decode(RawProgressPayload.self, from: jsonData)
        else {
            return nil
        }
        let clampedPercent = min(100, max(0, raw.percent))
        return MaintenanceProgress(
            phase: raw.phase,
            percent: clampedPercent,
            detail: raw.detail ?? ""
        )
    }

    /// Parses a `MACMONY_MAINT_RESULT {...}` serial line into a `MaintenanceResult` value.
    public static func parseResultLine(_ line: String) -> MaintenanceResult? {
        guard let jsonData = extractJSONPayload(from: line, marker: resultPrefix),
              let raw = try? JSONDecoder().decode(RawResultPayload.self, from: jsonData)
        else {
            return nil
        }
        return MaintenanceResult(
            ok: raw.ok,
            op: raw.op,
            runtimeVersion: nonEmptyTrimmed(raw.runtime_version),
            error: raw.error ?? "",
            trimmedBytes: raw.trimmed_bytes,
            firmwareVersion: nonEmptyTrimmed(raw.firmware_version),
            firmwareVersionCode: nonEmptyTrimmed(raw.firmware_version_code),
            model: nonEmptyTrimmed(raw.model)
        )
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    // MARK: - High-Level Operations

    /// Provisions a brand-new sparse ext4 rootfs image from an official HOTA `.zip` inside a
    /// headless Maintenance MicroVM (zero Docker, zero host e2fsprogs required).
    public static func provisionRootfs(
        zipURL: URL,
        containerDir: URL,
        runtimeBundle: GuestRuntimeBundle,
        logicalSizeGB: Int = 64,
        includeLLM: Bool = false,
        deleteZipAfter: Bool = false,
        timezone: String = TimeZone.current.identifier,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> MaintenanceResult {
        guard runtimeBundle.supportsProvisioning,
              let payloadURL = runtimeBundle.payloadURL
        else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        guard logicalSizeGB > 0 && logicalSizeGB <= 512 else {
            throw DiskImageError.invalidTargetSize(requestedGB: logicalSizeGB, currentGB: 0)
        }

        let fm = FileManager.default
        let resolvedZipURL = zipURL.standardizedFileURL.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: resolvedZipURL.path) else {
            throw MaintenanceError.missingFile(zipURL.path)
        }
        let inspectedZip = try? FirmwareDownloader.inspectLocalZip(at: resolvedZipURL)

        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        let rootfsURL = containerDir.appendingPathComponent("rootfs.ext4")
        let serialLogURL = containerDir.appendingPathComponent("last-maint-serial.log")

        return try await DiskImageManager.withExclusiveDiskLock(for: rootfsURL) {
            let stagingDiskURL = containerDir.appendingPathComponent(".rootfs-provision-\(UUID().uuidString.prefix(8)).ext4")
            var promoted = false
            defer {
                if !promoted {
                    try? fm.removeItem(at: stagingDiskURL)
                }
            }

            let targetBytes = DiskImageManager.alignedDecimalBytes(forGB: logicalSizeGB)
            try createSparseDiskImage(at: stagingDiskURL, sizeBytes: targetBytes)

            let resolvedZone = timezone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "UTC" : timezone
            let maintConfig = MaintConfig(
                zip_filename: resolvedZipURL.lastPathComponent,
                serial: "",
                zone: resolvedZone,
                include_llm: includeLLM,
                label: "macmony-rootfs"
            )

            let result = try await runMaintenanceVM(
                operation: .provision,
                diskURL: stagingDiskURL,
                runtimeBundle: runtimeBundle,
                firmwareDirectoryURL: resolvedZipURL.deletingLastPathComponent(),
                payloadDirectoryURL: payloadURL.deletingLastPathComponent(),
                maintConfig: maintConfig,
                serialLogURL: serialLogURL,
                onProgress: onProgress
            )

            guard result.ok else {
                throw MaintenanceError.operationFailed(
                    op: Operation.provision.rawValue,
                    detail: result.error.isEmpty ? "Unknown provisioning failure" : result.error
                )
            }

            if Darwin.rename(stagingDiskURL.path, rootfsURL.path) != 0 {
                let err = errno
                throw DiskImageError.operationFailed("Atomic rename of provisioned rootfs failed: \(String(cString: strerror(err)))")
            }
            promoted = true

            // Create an APFS CoW factory base snapshot (`rootfs.base.ext4`) so factory reset works out-of-the-box.
            createFactoryBaseSnapshotIfPossible(from: rootfsURL)

            if let firmwareInfo = InstalledFirmwareInfo.from(inspected: inspectedZip, result: result) {
                try FirmwareCatalog.saveInstalledFirmware(firmwareInfo, for: containerDir)
            }

            if let version = result.runtimeVersion ?? runtimeBundle.manifest?.runtimeVersion,
               !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                try GuestRuntimeLocator.saveInstalledRuntimeVersion(version, for: containerDir)
            }

            if deleteZipAfter {
                try? fm.removeItem(at: zipURL)
            }

            return result
        }
    }

    /// Transactionally upgrades HarmonyOS firmware inside an existing container using a zero-extra-cost
    /// APFS CoW staging clone (`rootfs.upgrade-staging.ext4`). The original `rootfs.ext4` is never
    /// modified while upgrading and is atomically replaced via `rename(2)` ONLY after the maintenance
    /// microVM succeeds (`result.ok == true`), preserving user data and guaranteeing zero-loss rollback.
    public static func upgradeFirmware(
        zipURL: URL,
        rootfsURL: URL,
        containerDir: URL,
        runtimeBundle: GuestRuntimeBundle,
        includeLLM: Bool = false,
        deleteZipAfter: Bool = false,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> MaintenanceResult {
        guard runtimeBundle.supportsProvisioning,
              let payloadURL = runtimeBundle.payloadURL
        else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }

        let fm = FileManager.default
        let resolvedZipURL = zipURL.standardizedFileURL.resolvingSymlinksInPath()
        let inspected = try FirmwareDownloader.inspectLocalZip(at: resolvedZipURL)
        try FirmwareCatalog.validateCompatibleModel(inspected.model)

        guard fm.fileExists(atPath: rootfsURL.path) else {
            throw DiskImageError.fileNotFound(rootfsURL.path)
        }
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)

        let serialLogURL = containerDir.appendingPathComponent("last-maint-serial.log")
        let resolvedZone = TimeZone.current.identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "UTC"
            : TimeZone.current.identifier
        let maintConfig = MaintConfig(
            zip_filename: resolvedZipURL.lastPathComponent,
            serial: "",
            zone: resolvedZone,
            include_llm: includeLLM,
            label: "macmony-rootfs"
        )

        return try await DiskImageManager.withExclusiveDiskLock(for: rootfsURL) {
            guard fm.fileExists(atPath: rootfsURL.path) else {
                throw DiskImageError.fileNotFound(rootfsURL.path)
            }

            let stagingURL = upgradeStagingURL(for: rootfsURL)
            var promoted = false
            defer {
                if !promoted {
                    try? fm.removeItem(at: stagingURL)
                }
            }

            try createUpgradeStagingClone(from: rootfsURL, to: stagingURL)

            let result = try await runMaintenanceVM(
                operation: .upgradeFirmware,
                diskURL: stagingURL,
                runtimeBundle: runtimeBundle,
                firmwareDirectoryURL: resolvedZipURL.deletingLastPathComponent(),
                payloadDirectoryURL: payloadURL.deletingLastPathComponent(),
                maintConfig: maintConfig,
                serialLogURL: serialLogURL,
                onProgress: onProgress
            )

            guard result.ok else {
                throw MaintenanceError.operationFailed(
                    op: Operation.upgradeFirmware.rawValue,
                    detail: result.error.isEmpty ? "Firmware upgrade failed" : result.error
                )
            }

            if Darwin.rename(stagingURL.path, rootfsURL.path) != 0 {
                let err = errno
                throw DiskImageError.operationFailed(
                    "Atomic rename of upgraded rootfs failed: \(String(cString: strerror(err)))"
                )
            }
            promoted = true

            if let firmwareInfo = InstalledFirmwareInfo.from(inspected: inspected, result: result) {
                try FirmwareCatalog.saveInstalledFirmware(firmwareInfo, for: containerDir)
            }

            if let version = result.runtimeVersion ?? runtimeBundle.manifest?.runtimeVersion,
               !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                try GuestRuntimeLocator.saveInstalledRuntimeVersion(version, for: containerDir)
            }

            if deleteZipAfter {
                try? fm.removeItem(at: zipURL)
            }

            return result
        }
    }

    internal static func upgradeStagingURL(for rootfsURL: URL) -> URL {
        rootfsURL.deletingLastPathComponent().appendingPathComponent("rootfs.upgrade-staging.ext4")
    }

    internal static func createUpgradeStagingClone(from rootfsURL: URL, to stagingURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagingURL.path) {
            try fm.removeItem(at: stagingURL)
        }
        let cloneRC = rootfsURL.path.withCString { src in
            stagingURL.path.withCString { dst in
                Darwin.clonefile(src, dst, 0)
            }
        }
        if cloneRC != 0 {
            try? fm.removeItem(at: stagingURL)
            try fm.copyItem(at: rootfsURL, to: stagingURL)
        }
    }

    /// Reclaims unused ext4 blocks via `fstrim` inside the headless Maintenance MicroVM and
    /// measures the exact APFS on-disk space reclaimed before and after trimming.
    public static func trimDisk(
        diskURL: URL,
        runtimeBundle: GuestRuntimeBundle,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> DiskTrimResult {
        guard runtimeBundle.maintenanceInitramfsURL != nil else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        let serialLogURL = diskURL.deletingLastPathComponent().appendingPathComponent("last-maint-serial.log")

        return try await DiskImageManager.withExclusiveDiskLock(for: diskURL) {
            let beforeUsage = try DiskImageManager.inspect(at: diskURL)
            let result = try await runMaintenanceVM(
                operation: .trim,
                diskURL: diskURL,
                runtimeBundle: runtimeBundle,
                firmwareDirectoryURL: nil,
                payloadDirectoryURL: nil,
                maintConfig: nil,
                serialLogURL: serialLogURL,
                onProgress: onProgress
            )

            guard result.ok else {
                throw MaintenanceError.operationFailed(
                    op: Operation.trim.rawValue,
                    detail: result.error.isEmpty ? "Disk trim failed" : result.error
                )
            }

            let afterUsage = try DiskImageManager.inspect(at: diskURL)
            let reclaimed = beforeUsage.allocatedBytes > afterUsage.allocatedBytes
                ? (beforeUsage.allocatedBytes - afterUsage.allocatedBytes)
                : 0
            return DiskTrimResult(
                beforeAllocatedBytes: beforeUsage.allocatedBytes,
                afterAllocatedBytes: afterUsage.allocatedBytes,
                reclaimedBytes: reclaimed,
                guestTrimmedBytes: result.trimmedBytes ?? 0,
                updatedUsage: afterUsage
            )
        }
    }

    /// Re-stages Macmony guest runtime binaries, drivers, and Mesa stack inside an existing rootfs
    /// image while preserving HarmonyOS user data (`/root/data`), device identity, and `/dev/msh_tee`.
    public static func upgradeRuntime(
        rootfsURL: URL,
        containerDir: URL,
        runtimeBundle: GuestRuntimeBundle,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> MaintenanceResult {
        guard runtimeBundle.supportsProvisioning,
              let payloadURL = runtimeBundle.payloadURL
        else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        guard FileManager.default.fileExists(atPath: rootfsURL.path) else {
            throw DiskImageError.fileNotFound(rootfsURL.path)
        }

        let serialLogURL = containerDir.appendingPathComponent("last-maint-serial.log")
        let maintConfig = MaintConfig(
            zip_filename: "",
            serial: "",
            zone: TimeZone.current.identifier,
            include_llm: false,
            label: "macmony-rootfs"
        )

        return try await DiskImageManager.withExclusiveDiskLock(for: rootfsURL) {
            let result = try await runMaintenanceVM(
                operation: .upgradeRuntime,
                diskURL: rootfsURL,
                runtimeBundle: runtimeBundle,
                firmwareDirectoryURL: nil,
                payloadDirectoryURL: payloadURL.deletingLastPathComponent(),
                maintConfig: maintConfig,
                serialLogURL: serialLogURL,
                onProgress: onProgress
            )

            guard result.ok else {
                throw MaintenanceError.operationFailed(
                    op: Operation.upgradeRuntime.rawValue,
                    detail: result.error.isEmpty ? "Runtime upgrade failed" : result.error
                )
            }

            if let version = result.runtimeVersion ?? runtimeBundle.manifest?.runtimeVersion,
               !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                try GuestRuntimeLocator.saveInstalledRuntimeVersion(version, for: containerDir)
            }

            return result
        }
    }

    /// Expands an offline ext4 disk image to `targetGB` (decimal GB, 4 KiB-aligned) using the
    /// headless Maintenance MicroVM (`e2fsck` + `resize2fs` + `e2fsck -fn`).
    public static func expandDisk(
        diskURL: URL,
        toGB targetGB: Int,
        runtimeBundle: GuestRuntimeBundle,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> DiskUsageInfo {
        guard runtimeBundle.maintenanceInitramfsURL != nil else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }

        let serialLogURL = diskURL.deletingLastPathComponent().appendingPathComponent("last-maint-serial.log")

        return try await DiskImageManager.withExclusiveDiskLock(for: diskURL) {
            let current = try DiskImageManager.inspect(at: diskURL)
            let targetBytes = DiskImageManager.alignedDecimalBytes(forGB: targetGB)
            guard targetGB > 0 && targetGB <= 512 && targetBytes > current.logicalBytes else {
                throw DiskImageError.invalidTargetSize(requestedGB: targetGB, currentGB: current.logicalGB)
            }

            try Task.checkCancellation()

            let originalBytes = current.logicalBytes
            if Darwin.truncate(diskURL.path, off_t(targetBytes)) != 0 {
                let err = errno
                throw DiskImageError.operationFailed("truncate(\(diskURL.path), \(targetBytes)) failed: \(String(cString: strerror(err)))")
            }

            let resizeStarted = AtomicFlag()
            let result: MaintenanceResult
            do {
                result = try await runMaintenanceVM(
                    operation: .expand,
                    diskURL: diskURL,
                    runtimeBundle: runtimeBundle,
                    firmwareDirectoryURL: nil,
                    payloadDirectoryURL: nil,
                    maintConfig: nil,
                    serialLogURL: serialLogURL,
                    onProgress: { progress in
                        if progress.phase == "resize" || progress.phase == "post_fsck" || progress.phase == "done" {
                            resizeStarted.set()
                        }
                        onProgress(progress)
                    }
                )
            } catch let error as MaintenanceError {
                if Self.shouldRollbackExpandTruncate(error: error, resultOK: false, resizeStarted: resizeStarted.get()) {
                    _ = Darwin.truncate(diskURL.path, off_t(originalBytes))
                }
                throw error
            }

            guard result.ok else {
                if Self.shouldRollbackExpandTruncate(error: nil, resultOK: false, resizeStarted: resizeStarted.get()) {
                    _ = Darwin.truncate(diskURL.path, off_t(originalBytes))
                }
                throw MaintenanceError.operationFailed(
                    op: Operation.expand.rawValue,
                    detail: result.error.isEmpty ? "Disk expansion failed" : result.error
                )
            }

            return try DiskImageManager.inspect(at: diskURL)
        }
    }

    /// Only rolls back the pre-boot `truncate` when either the Maintenance VM never booted
    /// (`.vmStartFailed`) or the guest cleanly exited after serial EOF drain with `ok=false`
    /// prior to reaching the `resize` phase. Never shrinks on cancel, VM crash, or missing result.
    internal static func shouldRollbackExpandTruncate(
        error: MaintenanceError?,
        resultOK: Bool,
        resizeStarted: Bool
    ) -> Bool {
        if let error {
            if case .vmStartFailed = error {
                return true
            }
            return false
        }
        return !resultOK && !resizeStarted
    }

    /// Runs offline `e2fsck` repair and verification on an ext4 disk image inside the headless
    /// Maintenance MicroVM.
    public static func repairDisk(
        diskURL: URL,
        runtimeBundle: GuestRuntimeBundle,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> DiskUsageInfo {
        guard runtimeBundle.maintenanceInitramfsURL != nil else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        let serialLogURL = diskURL.deletingLastPathComponent().appendingPathComponent("last-maint-serial.log")

        return try await DiskImageManager.withExclusiveDiskLock(for: diskURL) {
            _ = try DiskImageManager.inspect(at: diskURL)
            let result = try await runMaintenanceVM(
                operation: .fsck,
                diskURL: diskURL,
                runtimeBundle: runtimeBundle,
                firmwareDirectoryURL: nil,
                payloadDirectoryURL: nil,
                maintConfig: nil,
                serialLogURL: serialLogURL,
                onProgress: onProgress
            )

            guard result.ok else {
                throw MaintenanceError.operationFailed(
                    op: Operation.fsck.rawValue,
                    detail: result.error.isEmpty ? "Filesystem repair failed" : result.error
                )
            }

            return try DiskImageManager.inspect(at: diskURL)
        }
    }

    // MARK: - Configuration Assembly & VM Execution

    internal static func encodeMaintConfig(_ config: MaintConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(config)
    }

    internal static func commandLine(for operation: Operation, diskDevice: String = "/dev/vda") -> String {
        "console=hvc0 rdinit=/init macmony.maint=\(operation.rawValue) macmony.maint_disk=\(diskDevice)"
    }

    internal static func assembleConfiguration(
        operation: Operation,
        diskURL: URL,
        runtimeBundle: GuestRuntimeBundle,
        firmwareDirectoryURL: URL?,
        payloadDirectoryURL: URL?,
        configDirectoryURL: URL?,
        consoleInputReadHandle: FileHandle?,
        consoleOutputWriteHandle: FileHandle?
    ) throws -> VZVirtualMachineConfiguration {
        let fm = FileManager.default
        guard fm.fileExists(atPath: runtimeBundle.kernelURL.path) else {
            throw MaintenanceError.missingFile(runtimeBundle.kernelURL.path)
        }
        guard let maintInitrd = runtimeBundle.maintenanceInitramfsURL,
              fm.fileExists(atPath: maintInitrd.path)
        else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        guard fm.fileExists(atPath: diskURL.path) else {
            throw DiskImageError.fileNotFound(diskURL.path)
        }

        let config = VZVirtualMachineConfiguration()
        config.cpuCount = max(
            VZVirtualMachineConfiguration.minimumAllowedCPUCount,
            min(maxMaintenanceCPUs, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        )
        config.memorySize = max(
            VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            min(maintenanceMemoryBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        )
        config.platform = VZGenericPlatformConfiguration()

        let bootLoader = VZLinuxBootLoader(kernelURL: runtimeBundle.kernelURL)
        bootLoader.initialRamdiskURL = maintInitrd
        bootLoader.commandLine = commandLine(for: operation)
        config.bootLoader = bootLoader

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

        let diskAttachment = try VZDiskImageStorageDeviceAttachment(
            url: diskURL,
            readOnly: false,
            cachingMode: .cached,
            synchronizationMode: .fsync
        )
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: diskAttachment)]

        var fsDevices: [VZDirectorySharingDeviceConfiguration] = []
        let taggedMounts: [(String, URL?)] = [
            ("firmware", firmwareDirectoryURL),
            ("payload", payloadDirectoryURL),
            ("config", configDirectoryURL),
        ]
        for (tag, hostDir) in taggedMounts {
            guard let hostDir else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: hostDir.path, isDirectory: &isDir), isDir.boolValue else {
                throw MaintenanceError.missingFile(hostDir.path)
            }
            let fsCfg = VZVirtioFileSystemDeviceConfiguration(tag: tag)
            fsCfg.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: hostDir, readOnly: true))
            fsDevices.append(fsCfg)
        }
        config.directorySharingDevices = fsDevices
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        return config
    }

    private static func runMaintenanceVM(
        operation: Operation,
        diskURL: URL,
        runtimeBundle: GuestRuntimeBundle,
        firmwareDirectoryURL: URL?,
        payloadDirectoryURL: URL?,
        maintConfig: MaintConfig?,
        serialLogURL: URL?,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> MaintenanceResult {
        try Task.checkCancellation()

        let fm = FileManager.default
        var tempConfigDir: URL?
        if let maintConfig {
            let dir = fm.temporaryDirectory.appendingPathComponent("macmony-maint-cfg-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encodeMaintConfig(maintConfig)
            try data.write(to: dir.appendingPathComponent("maint_config.json"), options: .atomic)
            tempConfigDir = dir
        }
        defer {
            if let tempConfigDir {
                try? fm.removeItem(at: tempConfigDir)
            }
        }

        let consoleInputPipe = Pipe()
        let consoleOutputPipe = Pipe()

        let config = try assembleConfiguration(
            operation: operation,
            diskURL: diskURL,
            runtimeBundle: runtimeBundle,
            firmwareDirectoryURL: firmwareDirectoryURL,
            payloadDirectoryURL: payloadDirectoryURL,
            configDirectoryURL: tempConfigDir,
            consoleInputReadHandle: consoleInputPipe.fileHandleForReading,
            consoleOutputWriteHandle: consoleOutputPipe.fileHandleForWriting
        )
        do {
            try config.validate()
        } catch {
            let ns = error as NSError
            throw MaintenanceError.vmStartFailed("\(ns.domain) (\(ns.code)): \(ns.localizedDescription)")
        }

        let resultBox = MaintenanceResultBox()
        let serialCapture = try SerialConsoleCapture(
            readHandle: consoleOutputPipe.fileHandleForReading,
            logFileURL: serialLogURL,
            hilogFileURL: nil,
            echoToStdout: false,
            onLine: { line in
                if let progress = parseProgressLine(line) {
                    onProgress(progress)
                } else if let result = parseResultLine(line) {
                    resultBox.set(result)
                }
            }
        )

        let vmQueue = DispatchQueue(label: "org.macmony.vmm.maintenance")
        var createdVM: VZVirtualMachine?
        vmQueue.sync {
            createdVM = VZVirtualMachine(configuration: config, queue: vmQueue)
        }
        guard let vm = createdVM else {
            throw MaintenanceError.vmStartFailed("Unable to allocate VZVirtualMachine")
        }

        let runner = MaintenanceVMRunSession(
            operation: operation,
            vm: vm,
            vmQueue: vmQueue,
            consoleInputPipe: consoleInputPipe,
            consoleOutputPipe: consoleOutputPipe,
            serialCapture: serialCapture,
            resultBox: resultBox
        )

        return try await withTaskCancellationHandler {
            try await runner.run()
        } onCancel: {
            runner.cancel()
        }
    }

    private static func createSparseDiskImage(at url: URL, sizeBytes: UInt64) throws {
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            let err = errno
            throw DiskImageError.operationFailed("Failed to create disk image \(url.path): \(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }
        guard Darwin.ftruncate(fd, off_t(sizeBytes)) == 0 else {
            let err = errno
            throw DiskImageError.operationFailed("Failed to size sparse disk image \(url.path): \(String(cString: strerror(err)))")
        }
    }

    private static func createFactoryBaseSnapshotIfPossible(from rootfsURL: URL) {
        let baseURL = DiskImageManager.factoryBaseURL(for: rootfsURL)
        let tmpBase = rootfsURL.deletingLastPathComponent()
            .appendingPathComponent(".base-\(UUID().uuidString.prefix(8)).ext4")
        defer { try? FileManager.default.removeItem(at: tmpBase) }
        let rc = rootfsURL.path.withCString { src in
            tmpBase.path.withCString { dst in
                Darwin.clonefile(src, dst, 0)
            }
        }
        if rc == 0 {
            _ = Darwin.rename(tmpBase.path, baseURL.path)
        }
    }

    private static func extractJSONPayload(from line: String, marker: String) -> Data? {
        guard let markerRange = line.range(of: marker) else { return nil }
        let afterMarker = line[markerRange.upperBound...]
        guard let startIdx = afterMarker.firstIndex(of: "{") else { return nil }

        var depth = 0
        var inString = false
        var escaped = false
        var idx = startIdx
        while idx < afterMarker.endIndex {
            let ch = afterMarker[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return Data(afterMarker[startIdx...idx].utf8)
                    }
                }
            }
            idx = afterMarker.index(after: idx)
        }
        return nil
    }
}

private final class MaintenanceVMRunSession: NSObject, VZVirtualMachineDelegate, @unchecked Sendable {
    private let operation: MaintenanceVMRunner.Operation
    private let vm: VZVirtualMachine
    private let vmQueue: DispatchQueue
    private let consoleInputPipe: Pipe
    private let consoleOutputPipe: Pipe
    private let serialCapture: SerialConsoleCapture
    private let resultBox: MaintenanceResultBox

    private let lock = NSLock()
    private var continuation: CheckedContinuation<MaintenanceResult, Error>?
    private var finished = false
    private var cancelled = false
    private var started = false

    init(
        operation: MaintenanceVMRunner.Operation,
        vm: VZVirtualMachine,
        vmQueue: DispatchQueue,
        consoleInputPipe: Pipe,
        consoleOutputPipe: Pipe,
        serialCapture: SerialConsoleCapture,
        resultBox: MaintenanceResultBox
    ) {
        self.operation = operation
        self.vm = vm
        self.vmQueue = vmQueue
        self.consoleInputPipe = consoleInputPipe
        self.consoleOutputPipe = consoleOutputPipe
        self.serialCapture = serialCapture
        self.resultBox = resultBox
        super.init()
    }

    func run() async throws -> MaintenanceResult {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if cancelled {
                finished = true
                lock.unlock()
                cont.resume(throwing: MaintenanceError.cancelled)
                return
            }
            self.continuation = cont
            lock.unlock()

            serialCapture.start()
            vmQueue.async {
                self.vm.delegate = self
                self.vm.start { result in
                    switch result {
                    case .success:
                        self.lock.lock()
                        self.started = true
                        let shouldStop = self.cancelled
                        self.lock.unlock()
                        if shouldStop {
                            if self.vm.canStop {
                                self.vm.stop { _ in
                                    self.finishOffVMQueue(with: .failure(MaintenanceError.cancelled))
                                }
                            } else {
                                self.finishOffVMQueue(with: .failure(MaintenanceError.cancelled))
                            }
                        }
                    case .failure(let error):
                        self.lock.lock()
                        let wasCancelled = self.cancelled
                        self.lock.unlock()
                        if wasCancelled {
                            self.finishOffVMQueue(with: .failure(MaintenanceError.cancelled))
                        } else {
                            let ns = error as NSError
                            self.finishOffVMQueue(with: .failure(MaintenanceError.vmStartFailed("\(ns.domain) (\(ns.code)): \(ns.localizedDescription)")))
                        }
                    }
                }
            }
        }
    }

    func cancel() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        cancelled = true
        let wasStarted = started
        lock.unlock()

        if wasStarted {
            vmQueue.async {
                if self.vm.canStop {
                    self.vm.stop { _ in
                        self.finishOffVMQueue(with: .failure(MaintenanceError.cancelled))
                    }
                } else {
                    self.finishOffVMQueue(with: .failure(MaintenanceError.cancelled))
                }
            }
        }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        finishAfterStop(vmError: nil)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        let ns = error as NSError
        finishAfterStop(vmError: "\(ns.domain) (\(ns.code)): \(ns.localizedDescription)")
    }

    private func finishOffVMQueue(with outcome: Result<MaintenanceResult, Error>) {
        DispatchQueue.global(qos: .userInitiated).async {
            try? self.consoleOutputPipe.fileHandleForWriting.close()
            try? self.consoleInputPipe.fileHandleForWriting.close()
            self.serialCapture.waitForDrain(timeoutSeconds: 1.0)
            self.completeContinuation(with: outcome)
        }
    }

    private func finishAfterStop(vmError: String?) {
        // Drain console capture off vmQueue so pipe EOF & trailing lines flush before reading resultBox.
        DispatchQueue.global(qos: .userInitiated).async {
            try? self.consoleOutputPipe.fileHandleForWriting.close()
            try? self.consoleInputPipe.fileHandleForWriting.close()
            self.serialCapture.waitForDrain(timeoutSeconds: 3.0)

            self.lock.lock()
            let wasCancelled = self.cancelled
            self.lock.unlock()

            if wasCancelled {
                self.completeContinuation(with: .failure(MaintenanceError.cancelled))
                return
            }
            if let result = self.resultBox.get() {
                self.completeContinuation(with: .success(result))
                return
            }
            if let vmError {
                self.completeContinuation(with: .failure(MaintenanceError.vmStoppedWithError(vmError)))
                return
            }
            let tailLines = self.serialCapture.capturedText
                .split(whereSeparator: \.isNewline)
                .suffix(6)
                .joined(separator: " | ")
            self.completeContinuation(with: .failure(MaintenanceError.missingResultMarker(op: self.operation.rawValue, serialTail: tailLines)))
        }
    }

    private func completeContinuation(with outcome: Result<MaintenanceResult, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()

        switch outcome {
        case .success(let value):
            cont?.resume(returning: value)
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }
}

private final class MaintenanceResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: MaintenanceResult?

    func set(_ value: MaintenanceResult) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() -> MaintenanceResult? {
        lock.lock(); defer { lock.unlock() }
        return result
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
