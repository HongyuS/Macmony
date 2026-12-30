import Foundation
import MacmonyDisplay
import MacmonyVMM

// ============================================================================
// OOBEBridge.swift
//
// Thin adapter delegating MacmonyApp's runtime discovery, firmware catalog &
// downloading, maintenance microVM operations, opaque data directory
// management, disk space reclamation, live boot phase tracking, and structured
// lifecycle classification directly to `MacmonyVMM`, paired with localized
// `en` / `zh-Hans` presentation helpers.
// ============================================================================

// MARK: - Direct MacmonyVMM Type Aliases

public typealias OOBEGuestRuntimeManifest = GuestRuntimeManifest
public typealias OOBEGuestRuntimeBundle = GuestRuntimeBundle
public typealias OOBERuntimeUpgradeStatus = RuntimeUpgradeStatus
public typealias OOBEFirmwareOffer = FirmwareOffer
public typealias OOBEInspectedFirmwareZip = InspectedFirmwareZip
public typealias OOBEFirmwareDownloadProgress = FirmwareDownloadProgress
public typealias OOBEFirmwareError = FirmwareError
public typealias OOBEFirmwareDownloader = FirmwareDownloader
public typealias OOBEInstalledFirmwareInfo = InstalledFirmwareInfo
public typealias OOBEFirmwareCatalogEntry = FirmwareCatalogEntry
public typealias OOBEFirmwareUpdateCheckResult = FirmwareUpdateCheckResult
public typealias OOBEMaintenanceProgress = MaintenanceProgress
public typealias OOBEMaintenanceResult = MaintenanceResult
public typealias OOBEMaintenanceError = MaintenanceError
public typealias OOBEDiskProgressStage = DiskProgressStage
public typealias OOBEDiskTrimResult = DiskTrimResult
public typealias OOBEDataDirectorySummary = DataDirectorySummary
public typealias OOBEDataMigrationProgress = DataMigrationProgress
public typealias OOBEDataDirectoryError = DataDirectoryError
public typealias OOBEVMBootPhase = VMBootPhase
public typealias OOBEBootFailureKind = BootFailureKind
public typealias OOBEDetailedGuestStopOutcome = DetailedGuestStopOutcome
public typealias OOBEVMPerformanceSnapshot = VMPerformanceSnapshot
public typealias OOBEPerformanceSampler = HostPerformanceSampler
public typealias OOBEDiagnosticsExportInput = DiagnosticsExportInput

/// Value wrapper around `FirmwareCatalog.inspectUpgradeCandidate` for SwiftUI confirmation state.
public struct OOBEFirmwareUpgradeCandidate: Equatable, Sendable {
    public let inspected: InspectedFirmwareZip
    public let isDowngrade: Bool
    public let isSameVersion: Bool

    public init(inspected: InspectedFirmwareZip, isDowngrade: Bool, isSameVersion: Bool) {
        self.inspected = inspected
        self.isDowngrade = isDowngrade
        self.isSameVersion = isSameVersion
    }
}

// MARK: - Localized Presentation Extensions

public extension DiskProgressStage {
    var localizedDescription: String {
        switch self {
        case .checking:
            return L10n.tr("store.disk.stage.checking")
        case .growing(let targetGB):
            return L10n.fmt("store.disk.stage.growing", targetGB)
        case .resizing:
            return L10n.tr("store.disk.stage.resizing")
        case .verifying:
            return L10n.tr("store.disk.stage.verifying")
        case .repairing:
            return L10n.tr("store.disk.stage.repairing")
        case .trimming:
            return L10n.tr("store.disk.stage.trimming")
        case .cloningFactory:
            return L10n.tr("store.disk.cloningFactory")
        }
    }
}

// MARK: - Boot Phase Subscription Handle

/// Lightweight cancellation token clearing `MacmonyVirtualMachine.onBootPhaseChanged` on cleanup.
public final class OOBEBootPhaseSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private weak var vm: MacmonyVirtualMachine?

    init(vm: MacmonyVirtualMachine) {
        self.vm = vm
    }

    public func invalidate() {
        lock.lock()
        let activeVM = vm
        vm = nil
        lock.unlock()
        activeVM?.onBootPhaseChanged = nil
    }
}

// MARK: - Unified OOBE Bridge Delegating Directly to MacmonyVMM

public enum OOBEBridge {
    // MARK: GuestRuntime Discovery

    public static func discoverBundledRuntime(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> GuestRuntimeBundle? {
        GuestRuntimeLocator.discoverBundled(bundle: bundle, environment: environment)
    }

    public static func installedRuntimeVersion(for containerDir: URL) -> String? {
        GuestRuntimeLocator.installedRuntimeVersion(for: containerDir)
    }

    public static func saveInstalledRuntimeVersion(_ version: String, for containerDir: URL) throws {
        try GuestRuntimeLocator.saveInstalledRuntimeVersion(version, for: containerDir)
    }

    public static func needsRuntimeUpgrade(
        containerDir: URL,
        bundled: GuestRuntimeBundle
    ) -> Bool {
        GuestRuntimeLocator.needsRuntimeUpgrade(containerDir: containerDir, bundled: bundled)
    }

    // MARK: Firmware Catalog, Validation, Inspection & Download

    public static var builtInFirmwareEntries: [FirmwareCatalogEntry] {
        FirmwareCatalog.builtInEntries
    }

    public static func installedFirmware(for containerDir: URL) -> InstalledFirmwareInfo? {
        FirmwareCatalog.installedFirmware(for: containerDir)
    }

    public static func saveInstalledFirmware(
        _ info: InstalledFirmwareInfo,
        for containerDir: URL
    ) throws {
        try FirmwareCatalog.saveInstalledFirmware(info, for: containerDir)
    }

    public static func compareVersionCodes(_ lhs: String, _ rhs: String) -> ComparisonResult {
        FirmwareCatalog.compareVersionCodes(lhs, rhs)
    }

    public static func checkForFirmwareUpdates(
        containerDir: URL
    ) async -> FirmwareUpdateCheckResult {
        await FirmwareCatalog.checkForUpdates(
            containerDir: containerDir,
            catalogURL: FirmwareCatalog.defaultCatalogURL,
            cacheDir: containerDir
        )
    }

    public static func inspectUpgradeCandidate(
        zipURL: URL,
        installed: InstalledFirmwareInfo?
    ) throws -> OOBEFirmwareUpgradeCandidate {
        let candidate = try FirmwareCatalog.inspectUpgradeCandidate(zipURL: zipURL, installed: installed)
        return OOBEFirmwareUpgradeCandidate(
            inspected: candidate.inspected,
            isDowngrade: candidate.isDowngrade,
            isSameVersion: candidate.isSameVersion
        )
    }

    public static func validateHOTAURL(_ raw: String) throws -> URL {
        try FirmwareDownloader.validateHOTAURL(raw)
    }

    public static func availableDiskSpaceBytes(at url: URL) -> Int64 {
        FirmwareDownloader.availableDiskSpaceBytes(at: url)
    }

    public static func makeFirmwareDownloader() -> FirmwareDownloader {
        FirmwareDownloader()
    }

    public static func inspectLocalFirmwareZip(at url: URL) throws -> InspectedFirmwareZip {
        try FirmwareCatalog.inspectUpgradeCandidate(zipURL: url, installed: nil).inspected
    }

    // MARK: Opaque Data Directory Inspection & Migration

    public static func inspectExistingDataDirectory(_ dirURL: URL) throws -> DataDirectorySummary {
        try DataDirectoryManager.inspectExistingDataDirectory(dirURL)
    }

    public static func migrateDataDirectory(
        from sourceRoot: URL,
        to destinationRoot: URL,
        onProgress: @escaping @Sendable (DataMigrationProgress) -> Void
    ) async throws -> URL {
        try await DataDirectoryManager.migrateDataDirectory(
            from: sourceRoot,
            to: destinationRoot,
            onProgress: onProgress
        )
    }

    // MARK: Maintenance MicroVM Operations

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
        try await MaintenanceVMRunner.provisionRootfs(
            zipURL: zipURL,
            containerDir: containerDir,
            runtimeBundle: runtimeBundle,
            logicalSizeGB: logicalSizeGB,
            includeLLM: includeLLM,
            deleteZipAfter: deleteZipAfter,
            timezone: timezone,
            onProgress: onProgress
        )
    }

    public static func upgradeRuntime(
        rootfsURL: URL,
        containerDir: URL,
        runtimeBundle: GuestRuntimeBundle,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> MaintenanceResult {
        try await MaintenanceVMRunner.upgradeRuntime(
            rootfsURL: rootfsURL,
            containerDir: containerDir,
            runtimeBundle: runtimeBundle,
            onProgress: onProgress
        )
    }

    public static func upgradeFirmware(
        zipURL: URL,
        rootfsURL: URL,
        containerDir: URL,
        runtimeBundle: GuestRuntimeBundle,
        includeLLM: Bool = false,
        deleteZipAfter: Bool = false,
        onProgress: @escaping @Sendable (MaintenanceProgress) -> Void
    ) async throws -> MaintenanceResult {
        try await MaintenanceVMRunner.upgradeFirmware(
            zipURL: zipURL,
            rootfsURL: rootfsURL,
            containerDir: containerDir,
            runtimeBundle: runtimeBundle,
            includeLLM: includeLLM,
            deleteZipAfter: deleteZipAfter,
            onProgress: onProgress
        )
    }

    // MARK: Disk Expansion, Repair & Space Reclamation (TRIM)

    public static func expandDisk(
        diskURL: URL,
        toGB targetGB: Int,
        runtimeBundle: GuestRuntimeBundle?,
        onProgressStage: @escaping @Sendable (DiskProgressStage) -> Void
    ) async throws -> DiskUsageInfo {
        try await DiskImageManager.expandExt4Disk(
            at: diskURL,
            toGB: targetGB,
            runtimeBundle: runtimeBundle,
            onProgressStage: onProgressStage
        )
    }

    public static func repairDisk(
        diskURL: URL,
        runtimeBundle: GuestRuntimeBundle?,
        onProgressStage: @escaping @Sendable (DiskProgressStage) -> Void
    ) async throws -> DiskUsageInfo {
        try await DiskImageManager.repairExt4Disk(
            at: diskURL,
            runtimeBundle: runtimeBundle,
            onProgressStage: onProgressStage
        )
    }

    public static func reclaimUnusedSpace(
        diskURL: URL,
        runtimeBundle: GuestRuntimeBundle?,
        onProgressStage: @escaping @Sendable (DiskProgressStage) -> Void
    ) async throws -> DiskTrimResult {
        guard let runtimeBundle, runtimeBundle.supportsProvisioning else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        return try await DiskImageManager.reclaimUnusedSpace(
            at: diskURL,
            runtimeBundle: runtimeBundle,
            onProgressStage: onProgressStage
        )
    }

    // MARK: Boot Phase, Performance, Diagnostics & Display Bridge Hooks

    public static func pacedBootProgress(
        phase: VMBootPhase,
        secondsInWaitingPhase: TimeInterval,
        hasReceivedFirstFrame: Bool
    ) -> Double {
        VMBootPhase.pacedBootProgress(
            phase: phase,
            secondsInWaitingPhase: secondsInWaitingPhase,
            hasReceivedFirstFrame: hasReceivedFirstFrame
        )
    }

    public static func isFilesystemCheckFailure(_ error: Error) -> Bool {
        if let maintErr = error as? MaintenanceError {
            return maintErr.isFilesystemCheckFailure
        }
        if let diskErr = error as? DiskImageError {
            return diskErr.isFilesystemCheckFailure
        }
        return false
    }

    public static func makePerformanceSampler() -> HostPerformanceSampler {
        HostPerformanceSampler()
    }

    public static func defaultDiagnosticsFilename(date: Date = Date()) -> String {
        DiagnosticsExporter.defaultArchiveFilename(date: date)
    }

    public static func exportDiagnostics(
        input: DiagnosticsExportInput,
        to destinationZipURL: URL
    ) throws -> URL {
        try DiagnosticsExporter.exportArchive(input: input, to: destinationZipURL)
    }

    @MainActor
    public static func configureMacEditShortcuts(on view: DisplayMetalView, enabled: Bool) {
        view.mapMacEditShortcuts = enabled
    }

    @MainActor
    public static func attachWindowCloseGuard(
        to view: DisplayMetalView,
        shouldClose: @escaping @MainActor () -> Bool
    ) {
        view.onWindowShouldClose = shouldClose
    }

    public static func attachBootPhaseTracker(
        to vm: MacmonyVirtualMachine,
        serialLogURL: URL,
        onPhaseChanged: @escaping @Sendable (VMBootPhase) -> Void
    ) -> OOBEBootPhaseSubscription {
        _ = serialLogURL
        vm.onBootPhaseChanged = onPhaseChanged
        let current = vm.currentBootPhase
        if current > .startingVM {
            onPhaseChanged(current)
        }
        return OOBEBootPhaseSubscription(vm: vm)
    }

    public static func classifyDetailedStop(
        serialLog: String,
        elapsedSeconds: TimeInterval,
        userRequestedStop: Bool,
        framesRendered: Int
    ) -> DetailedGuestStopOutcome {
        GuestLifecycleClassifier.classifyDetailed(
            serialLog: serialLog,
            elapsedSeconds: elapsedSeconds,
            userRequestedStop: userRequestedStop,
            framesRendered: framesRendered
        )
    }

    // MARK: Localized Error Formatters

    public static func localizedBootFailure(kind: BootFailureKind, detail: String) -> String {
        switch kind {
        case .ext4Errors:
            return L10n.tr("error.boot.ext4Corrupt")
        case .bootScriptFailed(let exitCode):
            return L10n.fmt("error.boot.scriptFailed", exitCode)
        case .exitedBeforeFirstFrame(let elapsedSeconds):
            return L10n.fmt("error.boot.exitedEarly", elapsedSeconds)
        }
    }

    public static func localizedFirmwareError(_ error: Error) -> String {
        if let fwErr = error as? FirmwareError {
            switch fwErr {
            case .invalidURL:
                return L10n.tr("error.firmware.invalidURL")
            case .disallowedHost(let host):
                return L10n.fmt("error.firmware.disallowedHost", host)
            case .insufficientDiskSpace(let available, let required):
                return L10n.fmt(
                    "error.firmware.insufficientSpace",
                    OOBEFormatters.byteCount(available),
                    OOBEFormatters.byteCount(required)
                )
            case .httpError(let code):
                return L10n.fmt("error.firmware.httpError", code)
            case .sizeMismatch(let expected, let actual):
                return L10n.fmt(
                    "error.firmware.sizeMismatch",
                    OOBEFormatters.byteCount(expected),
                    OOBEFormatters.byteCount(actual)
                )
            case .invalidArchive(let detail):
                return L10n.fmt("error.firmware.invalidArchive", detail)
            case .cancelled:
                return L10n.tr("error.firmware.cancelled")
            case .networkError(let detail):
                return L10n.fmt("error.firmware.networkError", detail)
            }
        }
        if error is DataDirectoryError {
            return localizedDataDirectoryError(error)
        }
        return localizedMaintenanceError(error)
    }

    public static func localizedMaintenanceError(_ error: Error) -> String {
        if let maintErr = error as? MaintenanceError {
            switch maintErr {
            case .runtimeMissingProvisioningSupport:
                return L10n.tr("error.maintenance.runtimeUnavailable")
            case .missingFile(let path):
                return L10n.fmt("error.maintenance.missingFile", (path as NSString).lastPathComponent)
            case .vmStartFailed(let detail):
                return L10n.fmt("error.maintenance.vmStartFailed", detail)
            case .vmStoppedWithError(let detail):
                return L10n.fmt("error.maintenance.vmStoppedWithError", detail)
            case .operationFailed(let op, let detail):
                return L10n.fmt("error.maintenance.operationFailed", op, detail)
            case .missingResultMarker(let op, _):
                return L10n.fmt("error.maintenance.missingResult", op)
            case .cancelled:
                return L10n.tr("error.maintenance.cancelled")
            }
        }
        if error is DiskImageError {
            return localizedDiskError(error)
        }
        if error is DataDirectoryError {
            return localizedDataDirectoryError(error)
        }
        return error.localizedDescription
    }

    public static func localizedDiskError(_ error: Error) -> String {
        if let diskErr = error as? DiskImageError {
            switch diskErr {
            case .fileNotFound(let path):
                return L10n.fmt("error.disk.notFound", (path as NSString).lastPathComponent)
            case .diskBusy:
                return L10n.tr("error.disk.busy")
            case .invalidTargetSize(let req, let cur):
                return L10n.fmt("error.disk.invalidSize", req, cur)
            case .ext4ToolsUnavailable:
                return L10n.tr("error.disk.toolsUnavailable")
            case .commandFailed(let tool, let code, let detail):
                return L10n.fmt("error.disk.commandFailed", tool, Int(code), detail)
            case .baseImageMissing:
                return L10n.tr("error.disk.baseImageMissing")
            case .operationFailed(let detail):
                return detail
            }
        }
        if error is MaintenanceError {
            return localizedMaintenanceError(error)
        }
        return error.localizedDescription
    }

    public static func localizedDataDirectoryError(_ error: Error) -> String {
        if let dirErr = error as? DataDirectoryError {
            switch dirErr {
            case .destinationInsideSource:
                return L10n.tr("error.dataDir.destinationInsideSource")
            case .sourceInsideDestination:
                return L10n.tr("error.dataDir.sourceInsideDestination")
            case .sameDirectory:
                return L10n.tr("error.dataDir.sameDirectory")
            case .destinationNotEmpty(let name):
                return L10n.fmt("error.dataDir.destinationNotEmpty", (name as NSString).lastPathComponent)
            case .destinationInsideGitRepo:
                return L10n.tr("error.dataDir.destinationInsideGitRepo")
            case .invalidDataDirectory(let name):
                return L10n.fmt("error.dataDir.invalid", name)
            case .insufficientSpace(let available, let required):
                return L10n.fmt(
                    "error.firmware.insufficientSpace",
                    OOBEFormatters.byteCount(available),
                    OOBEFormatters.byteCount(required)
                )
            case .migrationFailed(let detail):
                return L10n.fmt("error.dataDir.migrationFailed", detail)
            case .diskBusy:
                return L10n.tr("error.disk.busy")
            }
        }
        return localizedDiskError(error)
    }

    public static func localizedMigrationPhase(_ phase: String) -> String {
        switch phase {
        case "scanning", "preparing":
            return L10n.tr("settings.storage.migrate.phase.preparing")
        case "moving":
            return L10n.tr("settings.storage.migrate.phase.moving")
        case "copying":
            return L10n.tr("settings.storage.migrate.phase.copying")
        case "verifying":
            return L10n.tr("settings.storage.migrate.phase.verifying")
        case "cleaning", "finalizing", "done":
            return L10n.tr("settings.storage.migrate.phase.finalizing")
        default:
            return L10n.tr("settings.storage.migrate.phase.copying")
        }
    }
}

// MARK: - Formatting Helpers

public enum OOBEFormatters {
    public static func byteCount(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        fmt.allowedUnits = [.useGB, .useMB, .useKB]
        fmt.isAdaptive = true
        return fmt.string(fromByteCount: max(0, bytes))
    }

    public static func byteCount(_ bytes: UInt64) -> String {
        byteCount(Int64(min(bytes, UInt64(Int64.max))))
    }

    public static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "—" }
        let mbps = bytesPerSecond / 1_000_000.0
        if mbps >= 1.0 {
            return String(format: "%.1f MB/s", mbps)
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1_000.0)
    }

    public static func eta(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 1 else { return "—" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return L10n.fmt("setup.eta.hoursMinutes", h, m)
        }
        if m > 0 {
            return L10n.fmt("setup.eta.minutesSeconds", m, s)
        }
        return L10n.fmt("setup.eta.seconds", s)
    }
}
