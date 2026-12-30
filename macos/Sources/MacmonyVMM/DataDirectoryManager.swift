import Darwin
import Foundation

/// Summary of an existing opaque Macmony data directory validated on disk.
public struct DataDirectorySummary: Equatable, Sendable {
    public let rootURL: URL
    public let containerName: String
    public let rootfsURL: URL
    public let hasFactoryBase: Bool
    public let installedFirmware: InstalledFirmwareInfo?
    public let totalAllocatedBytes: UInt64

    public init(
        rootURL: URL,
        containerName: String,
        rootfsURL: URL,
        hasFactoryBase: Bool,
        installedFirmware: InstalledFirmwareInfo?,
        totalAllocatedBytes: UInt64
    ) {
        self.rootURL = rootURL
        self.containerName = containerName
        self.rootfsURL = rootfsURL
        self.hasFactoryBase = hasFactoryBase
        self.installedFirmware = installedFirmware
        self.totalAllocatedBytes = totalAllocatedBytes
    }
}

/// Live progress telemetry emitted during data directory migration.
public struct DataMigrationProgress: Equatable, Sendable {
    public let phase: String
    public let fractionCompleted: Double
    public let bytesCopied: UInt64
    public let totalBytes: UInt64

    public init(
        phase: String,
        fractionCompleted: Double,
        bytesCopied: UInt64,
        totalBytes: UInt64
    ) {
        self.phase = phase
        self.fractionCompleted = fractionCompleted
        self.bytesCopied = bytesCopied
        self.totalBytes = totalBytes
    }
}

/// Typed validation and runtime errors produced while inspecting or migrating a Macmony data directory.
public enum DataDirectoryError: Error, LocalizedError, Equatable, Sendable {
    case destinationInsideSource
    case sourceInsideDestination
    case sameDirectory
    case destinationNotEmpty(String)
    case destinationInsideGitRepo(String)
    case invalidDataDirectory(String)
    case insufficientSpace(availableBytes: Int64, requiredBytes: Int64)
    case migrationFailed(String)
    case diskBusy(String)

    public var errorDescription: String? {
        switch self {
        case .destinationInsideSource:
            return "Destination folder cannot be inside the current Macmony data directory."
        case .sourceInsideDestination:
            return "Destination folder cannot be an ancestor of the current Macmony data directory."
        case .sameDirectory:
            return "Destination folder is the same as the current Macmony data directory."
        case .destinationNotEmpty(let path):
            return "Destination folder is not empty: \(path)"
        case .destinationInsideGitRepo(let path):
            return "Destination folder cannot be inside a Git repository: \(path)"
        case .invalidDataDirectory(let detail):
            return detail
        case .insufficientSpace(let available, let required):
            let availGB = String(format: "%.1f", Double(available) / 1_000_000_000.0)
            let reqGB = String(format: "%.1f", Double(required) / 1_000_000_000.0)
            return "Insufficient free space at destination (\(availGB) GB available, \(reqGB) GB required)."
        case .migrationFailed(let detail):
            return "Data directory migration failed: \(detail)"
        case .diskBusy(let path):
            return "Cannot migrate while HarmonyOS disk is in use: \(path)"
        }
    }
}

/// Manages Macmony's opaque data directory (`~/Library/Application Support/Macmony`), including
/// existing-directory validation, atomic same-volume relocation, and sparse-preserving
/// (`SEEK_DATA`/`SEEK_HOLE`) cross-volume migration with rollback safety.
public enum DataDirectoryManager {
    private static let preferredContainerNames = ["harmonyos-pc", "matebook-dev"]
    internal static let crossVolumeFreeSpaceMarginBytes: Int64 = 2 * 1024 * 1024 * 1024
    private static let sparseCopyBufferSize = 1024 * 1024

    private struct InodeKey: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private struct StagedEntry {
        enum Kind {
            case directory(mode: mode_t)
            case regularFile(logicalSize: UInt64, allocatedBytes: UInt64, mode: mode_t, mtime: timespec)
            case symlink(target: String)
        }

        let relativePath: String
        let kind: Kind
    }

    private struct SourceInventory {
        let entries: [StagedEntry]
        let totalAllocatedBytes: UInt64
        let crossVolumeAllocatedBytes: UInt64
        let totalCopyProgressBytes: UInt64
        let regularFileCount: Int
        let symlinkCount: Int
    }

    /// Standard macOS Application Support root (`~/Library/Application Support/Macmony`).
    public static func defaultRootURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory.appendingPathComponent("Library/Application Support/Macmony", isDirectory: true)
    }

    /// Validates an existing Macmony data directory containing `containers/<name>/rootfs.ext4`
    /// (checking `harmonyos-pc`, `matebook-dev`, or a single custom container subdirectory).
    public static func inspectExistingDataDirectory(_ dirURL: URL) throws -> DataDirectorySummary {
        let fm = FileManager.default
        let canonicalRoot = resolveCanonicalURL(dirURL)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw DataDirectoryError.invalidDataDirectory(
                "Selected path does not exist or is not a directory: \(dirURL.path)"
            )
        }

        let containersDir = canonicalRoot.appendingPathComponent("containers", isDirectory: true)
        var containersIsDir: ObjCBool = false
        guard fm.fileExists(atPath: containersDir.path, isDirectory: &containersIsDir), containersIsDir.boolValue else {
            throw DataDirectoryError.invalidDataDirectory(
                "Selected folder does not contain a Macmony 'containers' directory."
            )
        }

        let resolvedContainer = try resolveActiveContainer(in: containersDir, fileManager: fm)
        let containerDir = resolvedContainer.containerDir
        let rootfsURL = resolvedContainer.rootfsURL
        let baseURL = DiskImageManager.factoryBaseURL(for: rootfsURL)
        let hasFactoryBase = isRegularFile(baseURL, fileManager: fm)
        let installedFirmware = FirmwareCatalog.installedFirmware(for: containerDir)
        let allocatedBytes = try computeTreeAllocatedBytes(at: canonicalRoot)

        return DataDirectorySummary(
            rootURL: canonicalRoot,
            containerName: resolvedContainer.name,
            rootfsURL: rootfsURL,
            hasFactoryBase: hasFactoryBase,
            installedFirmware: installedFirmware,
            totalAllocatedBytes: allocatedBytes
        )
    }

    /// Migrates a Macmony data directory from `sourceRoot` to `destinationRoot`:
    /// - Validates paths (non-equal, non-nested, not inside a Git repo, destination absent or empty).
    /// - Acquires exclusive disk lock(s) on active `rootfs.ext4` image(s).
    /// - Same volume (`st_dev` match): instantaneous atomic move.
    /// - Cross volume: verifies `availableBytes >= allocatedBytes + 2 GiB`, performs sparse-aware
    ///   `SEEK_DATA`/`SEEK_HOLE` copy into destination staging, verifies file count & exact sizes,
    ///   promotes cleanly, and deletes `sourceRoot` ONLY after full verification succeeds.
    public static func migrateDataDirectory(
        from sourceRoot: URL,
        to destinationRoot: URL,
        onProgress: @escaping @Sendable (DataMigrationProgress) -> Void
    ) async throws -> URL {
        try await migrateDataDirectory(
            from: sourceRoot,
            to: destinationRoot,
            forceCrossVolumeCopy: false,
            requiredFreeSpaceMarginBytes: crossVolumeFreeSpaceMarginBytes,
            onProgress: onProgress
        )
    }

    internal static func migrateDataDirectory(
        from sourceRoot: URL,
        to destinationRoot: URL,
        forceCrossVolumeCopy: Bool,
        requiredFreeSpaceMarginBytes: Int64 = crossVolumeFreeSpaceMarginBytes,
        onProgress: @escaping @Sendable (DataMigrationProgress) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let srcCanonical = resolveCanonicalURL(sourceRoot)
        let dstCanonical = resolveCanonicalURL(destinationRoot)

        try validateMigrationPaths(source: srcCanonical, destination: dstCanonical, fileManager: fm)
        let summary = try inspectExistingDataDirectory(srcCanonical)

        // Lock all container rootfs disks under sourceRoot in deterministic sorted order.
        let rootfsPaths = discoverAllRootfsURLs(in: srcCanonical, primary: summary.rootfsURL, fileManager: fm)

        return try await withExclusiveDiskLocks(for: rootfsPaths) {
            try Task.checkCancellation()

            let srcDev = try deviceID(ofExistingPath: srcCanonical.path)
            let dstAncestor = nearestExistingAncestor(of: dstCanonical, fileManager: fm)
            let dstDev = try deviceID(ofExistingPath: dstAncestor.path)

            if !forceCrossVolumeCopy && srcDev == dstDev {
                do {
                    return try performSameVolumeMove(
                        from: srcCanonical,
                        to: dstCanonical,
                        totalAllocatedBytes: summary.totalAllocatedBytes,
                        onProgress: onProgress
                    )
                } catch let err as SameVolumeExdevFallback {
                    _ = err
                    // Fall through cleanly to cross-volume sparse copy if kernel returned EXDEV.
                }
            }

            return try await performCrossVolumeSparseMigration(
                from: srcCanonical,
                to: dstCanonical,
                primaryRootfsRelativePath: relativePath(of: summary.rootfsURL, under: srcCanonical),
                requiredFreeSpaceMarginBytes: requiredFreeSpaceMarginBytes,
                onProgress: onProgress
            )
        }
    }

    // MARK: - Path Validation & Container Resolution

    private static func validateMigrationPaths(
        source: URL,
        destination: URL,
        fileManager fm: FileManager
    ) throws {
        var srcIsDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &srcIsDir), srcIsDir.boolValue else {
            throw DataDirectoryError.invalidDataDirectory(
                "Source data directory does not exist: \(source.path)"
            )
        }

        let srcPath = normalizedPathForPrefixComparison(source.path)
        let dstPath = normalizedPathForPrefixComparison(destination.path)

        if srcPath == dstPath {
            throw DataDirectoryError.sameDirectory
        }
        if isStrictDescendant(dstPath, of: srcPath) {
            throw DataDirectoryError.destinationInsideSource
        }
        if isStrictDescendant(srcPath, of: dstPath) {
            throw DataDirectoryError.sourceInsideDestination
        }

        if let gitRoot = enclosingGitRepositoryPath(for: destination, fileManager: fm) {
            throw DataDirectoryError.destinationInsideGitRepo(gitRoot)
        }

        var dstIsDir: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &dstIsDir) {
            guard dstIsDir.boolValue else {
                throw DataDirectoryError.destinationNotEmpty(destination.path)
            }
            let entries = (try? fm.contentsOfDirectory(atPath: destination.path)) ?? []
            let nonTrivial = entries.filter { $0 != ".DS_Store" }
            if !nonTrivial.isEmpty {
                throw DataDirectoryError.destinationNotEmpty(destination.path)
            }
        }
    }

    private static func resolveActiveContainer(
        in containersDir: URL,
        fileManager fm: FileManager
    ) throws -> (name: String, containerDir: URL, rootfsURL: URL) {
        for preferred in preferredContainerNames {
            let dir = containersDir.appendingPathComponent(preferred, isDirectory: true)
            let rootfs = dir.appendingPathComponent("rootfs.ext4")
            if isRegularFile(rootfs, fileManager: fm) {
                return (preferred, dir, rootfs)
            }
        }

        let childURLs = (try? fm.contentsOfDirectory(
            at: containersDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let candidates: [(name: String, containerDir: URL, rootfsURL: URL)] = childURLs
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { subdir in
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: subdir.path, isDirectory: &isDir), isDir.boolValue else {
                    return nil
                }
                let rootfs = subdir.appendingPathComponent("rootfs.ext4")
                guard isRegularFile(rootfs, fileManager: fm) else {
                    return nil
                }
                return (subdir.lastPathComponent, subdir, rootfs)
            }

        if candidates.count == 1, let only = candidates.first {
            return only
        }
        if candidates.isEmpty {
            throw DataDirectoryError.invalidDataDirectory(
                "No HarmonyOS system disk (containers/<name>/rootfs.ext4) found in \(containersDir.deletingLastPathComponent().path)."
            )
        }
        throw DataDirectoryError.invalidDataDirectory(
            "Multiple containers found in \(containersDir.path); expected 'harmonyos-pc', 'matebook-dev', or a single container directory."
        )
    }

    private static func discoverAllRootfsURLs(
        in dataRoot: URL,
        primary: URL,
        fileManager fm: FileManager
    ) -> [URL] {
        var found = Set<String>([primary.standardizedFileURL.path])
        let containersDir = dataRoot.appendingPathComponent("containers", isDirectory: true)
        if let children = try? fm.contentsOfDirectory(
            at: containersDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for subdir in children {
                let rootfs = subdir.appendingPathComponent("rootfs.ext4").standardizedFileURL
                if isRegularFile(rootfs, fileManager: fm) {
                    found.insert(rootfs.path)
                }
            }
        }
        return found.sorted().map { URL(fileURLWithPath: $0) }
    }

    // MARK: - Same-Volume Atomic Move

    private struct SameVolumeExdevFallback: Error {}

    private static func performSameVolumeMove(
        from source: URL,
        to destination: URL,
        totalAllocatedBytes: UInt64,
        onProgress: @escaping @Sendable (DataMigrationProgress) -> Void
    ) throws -> URL {
        let fm = FileManager.default
        onProgress(DataMigrationProgress(
            phase: "moving",
            fractionCompleted: 0.15,
            bytesCopied: 0,
            totalBytes: totalAllocatedBytes
        ))

        let destinationExisted = fm.fileExists(atPath: destination.path)
        if destinationExisted {
            // Remove Finder metadata file if present so directory rename can replace an empty dir cleanly.
            let dsStore = destination.appendingPathComponent(".DS_Store")
            if fm.fileExists(atPath: dsStore.path) {
                try? fm.removeItem(at: dsStore)
            }
        } else {
            do {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                throw DataDirectoryError.migrationFailed(
                    "Unable to create destination parent directory: \(error.localizedDescription)"
                )
            }
        }

        if Darwin.rename(source.path, destination.path) == 0 {
            onProgress(DataMigrationProgress(
                phase: "done",
                fractionCompleted: 1.0,
                bytesCopied: totalAllocatedBytes,
                totalBytes: totalAllocatedBytes
            ))
            return destination
        }

        let renameErr = errno
        if renameErr == EXDEV {
            throw SameVolumeExdevFallback()
        }

        // If destination already existed (e.g. a mountpoint or ACL-protected empty directory),
        // atomically move each top-level entry with rollback on failure.
        guard destinationExisted else {
            throw DataDirectoryError.migrationFailed(
                "Atomic move from \(source.path) to \(destination.path) failed: \(String(cString: strerror(renameErr)))"
            )
        }

        let children: [String]
        do {
            children = try fm.contentsOfDirectory(atPath: source.path).sorted()
        } catch {
            throw DataDirectoryError.migrationFailed("Failed reading source directory: \(error.localizedDescription)")
        }

        var movedPairs: [(src: URL, dst: URL)] = []
        movedPairs.reserveCapacity(children.count)

        do {
            for (index, name) in children.enumerated() {
                let srcChild = source.appendingPathComponent(name)
                let dstChild = destination.appendingPathComponent(name)
                if Darwin.rename(srcChild.path, dstChild.path) != 0 {
                    let err = errno
                    if err == EXDEV && movedPairs.isEmpty {
                        throw SameVolumeExdevFallback()
                    }
                    throw DataDirectoryError.migrationFailed(
                        "Failed moving '\(name)' to destination: \(String(cString: strerror(err)))"
                    )
                }
                movedPairs.append((src: srcChild, dst: dstChild))
                let fraction = 0.2 + 0.75 * (Double(index + 1) / Double(max(1, children.count)))
                onProgress(DataMigrationProgress(
                    phase: "moving",
                    fractionCompleted: fraction,
                    bytesCopied: UInt64(Double(totalAllocatedBytes) * fraction),
                    totalBytes: totalAllocatedBytes
                ))
            }
        } catch {
            // Roll back every moved entry in reverse order so sourceRoot remains 100% intact.
            for pair in movedPairs.reversed() {
                _ = Darwin.rename(pair.dst.path, pair.src.path)
            }
            throw error
        }

        // Remove the now-empty source directory (best-effort if source was a volume root).
        _ = Darwin.rmdir(source.path)

        onProgress(DataMigrationProgress(
            phase: "done",
            fractionCompleted: 1.0,
            bytesCopied: totalAllocatedBytes,
            totalBytes: totalAllocatedBytes
        ))
        return destination
    }

    // MARK: - Cross-Volume Sparse-Aware Migration

    private static func performCrossVolumeSparseMigration(
        from source: URL,
        to destination: URL,
        primaryRootfsRelativePath: String,
        requiredFreeSpaceMarginBytes: Int64,
        onProgress: @escaping @Sendable (DataMigrationProgress) -> Void
    ) async throws -> URL {
        let cancelFlag = CancellationFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try runCrossVolumeSparseMigrationBlocking(
                            from: source,
                            to: destination,
                            primaryRootfsRelativePath: primaryRootfsRelativePath,
                            requiredFreeSpaceMarginBytes: requiredFreeSpaceMarginBytes,
                            cancelFlag: cancelFlag,
                            onProgress: onProgress
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    private static func runCrossVolumeSparseMigrationBlocking(
        from source: URL,
        to destination: URL,
        primaryRootfsRelativePath: String,
        requiredFreeSpaceMarginBytes: Int64,
        cancelFlag: CancellationFlag,
        onProgress: @escaping @Sendable (DataMigrationProgress) -> Void
    ) throws -> URL {
        let fm = FileManager.default
        try checkNotCancelled(cancelFlag)

        onProgress(DataMigrationProgress(
            phase: "scanning",
            fractionCompleted: 0.0,
            bytesCopied: 0,
            totalBytes: 0
        ))

        let inventory = try buildSourceInventory(at: source)
        let progressTotal = max(inventory.totalCopyProgressBytes, inventory.crossVolumeAllocatedBytes)

        // Verify destination volume has allocatedBytes + 2 GiB free before creating any files.
        let availableBytes = FirmwareDownloader.availableDiskSpaceBytes(at: destination)
        let allocatedClamped = Int64(min(inventory.crossVolumeAllocatedBytes, UInt64(Int64.max)))
        let (requiredBytes, overflow) = allocatedClamped.addingReportingOverflow(max(0, requiredFreeSpaceMarginBytes))
        let effectiveRequired = overflow ? Int64.max : requiredBytes
        if availableBytes < effectiveRequired {
            throw DataDirectoryError.insufficientSpace(
                availableBytes: availableBytes,
                requiredBytes: effectiveRequired
            )
        }

        try checkNotCancelled(cancelFlag)

        let destinationExisted = fm.fileExists(atPath: destination.path)
        let stagingDir: URL
        if destinationExisted {
            stagingDir = destination.appendingPathComponent(
                ".macmony-migrate-\(UUID().uuidString.prefix(8))",
                isDirectory: true
            )
        } else {
            do {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                throw DataDirectoryError.migrationFailed(
                    "Unable to create destination parent directory: \(error.localizedDescription)"
                )
            }
            stagingDir = destination.deletingLastPathComponent().appendingPathComponent(
                ".macmony-migrate-\(UUID().uuidString.prefix(8))",
                isDirectory: true
            )
        }

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            throw DataDirectoryError.migrationFailed(
                "Unable to create migration staging directory: \(error.localizedDescription)"
            )
        }

        var promoted = false
        var deferredDirModes: [(url: URL, mode: mode_t)] = []
        defer {
            if !promoted {
                removeDirectoryTreeForcefully(at: stagingDir)
            }
        }

        onProgress(DataMigrationProgress(
            phase: "copying",
            fractionCompleted: 0.01,
            bytesCopied: 0,
            totalBytes: progressTotal
        ))

        var copiedBytes: UInt64 = 0
        var lastEmitTime = CFAbsoluteTimeGetCurrent()
        var lastEmitBytes: UInt64 = 0

        let emitCopyProgress: (UInt64, Bool) -> Void = { delta, force in
            copiedBytes &+= delta
            let now = CFAbsoluteTimeGetCurrent()
            guard force || (now - lastEmitTime) >= 0.05 || (copiedBytes &- lastEmitBytes) >= 4 * 1024 * 1024 else {
                return
            }
            lastEmitTime = now
            lastEmitBytes = copiedBytes
            let effectiveTotal = max(progressTotal, copiedBytes)
            let rawFrac = effectiveTotal > 0 ? Double(copiedBytes) / Double(effectiveTotal) : 1.0
            let clamped = min(0.94, max(0.01, rawFrac * 0.94))
            onProgress(DataMigrationProgress(
                phase: "copying",
                fractionCompleted: clamped,
                bytesCopied: copiedBytes,
                totalBytes: effectiveTotal
            ))
        }

        for entry in inventory.entries {
            try checkNotCancelled(cancelFlag)
            let dstEntryURL = stagingDir.appendingPathComponent(entry.relativePath)

            switch entry.kind {
            case .directory(let mode):
                do {
                    try fm.createDirectory(at: dstEntryURL, withIntermediateDirectories: true)
                    // Keep directories owner-writable while staging children; apply exact mode before promotion.
                    let targetMode = mode & 0o777
                    if targetMode != 0 {
                        _ = Darwin.chmod(dstEntryURL.path, targetMode | 0o700)
                        deferredDirModes.append((url: dstEntryURL, mode: targetMode))
                    }
                } catch {
                    throw DataDirectoryError.migrationFailed(
                        "Failed creating directory '\(entry.relativePath)': \(error.localizedDescription)"
                    )
                }

            case .symlink(let target):
                do {
                    try fm.createDirectory(at: dstEntryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.createSymbolicLink(atPath: dstEntryURL.path, withDestinationPath: target)
                } catch {
                    throw DataDirectoryError.migrationFailed(
                        "Failed recreating symlink '\(entry.relativePath)': \(error.localizedDescription)"
                    )
                }

            case .regularFile(_, _, let mode, let mtime):
                let srcEntryURL = source.appendingPathComponent(entry.relativePath)
                do {
                    try fm.createDirectory(at: dstEntryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                } catch {
                    throw DataDirectoryError.migrationFailed(
                        "Failed preparing parent for '\(entry.relativePath)': \(error.localizedDescription)"
                    )
                }
                try copySparseFile(
                    from: srcEntryURL,
                    to: dstEntryURL,
                    mode: mode,
                    mtime: mtime,
                    cancelFlag: cancelFlag,
                    onBytesCopied: { chunkBytes in
                        emitCopyProgress(chunkBytes, false)
                    }
                )
            }
        }

        emitCopyProgress(0, true)
        try checkNotCancelled(cancelFlag)

        // Verify staged tree completely BEFORE promoting or removing sourceRoot.
        let finalTotal = max(progressTotal, copiedBytes)
        onProgress(DataMigrationProgress(
            phase: "verifying",
            fractionCompleted: 0.95,
            bytesCopied: copiedBytes,
            totalBytes: finalTotal
        ))

        try verifyStagedCopy(
            stagingDir: stagingDir,
            expected: inventory,
            primaryRootfsRelativePath: primaryRootfsRelativePath
        )

        try checkNotCancelled(cancelFlag)

        // Restore exact directory permissions deepest-first now that all children are written and verified.
        for item in deferredDirModes.reversed() {
            _ = Darwin.chmod(item.url.path, item.mode)
        }

        // Promote staging directory into destination.
        if !destinationExisted {
            if Darwin.rename(stagingDir.path, destination.path) != 0 {
                let err = errno
                throw DataDirectoryError.migrationFailed(
                    "Failed finalizing migrated data directory: \(String(cString: strerror(err)))"
                )
            }
            promoted = true
        } else {
            let dsStore = destination.appendingPathComponent(".DS_Store")
            if fm.fileExists(atPath: dsStore.path) {
                try? fm.removeItem(at: dsStore)
            }
            let stagedChildren = (try? fm.contentsOfDirectory(atPath: stagingDir.path).sorted()) ?? []
            var promotedPairs: [(src: URL, dst: URL)] = []
            do {
                for name in stagedChildren {
                    let srcItem = stagingDir.appendingPathComponent(name)
                    let dstItem = destination.appendingPathComponent(name)
                    if Darwin.rename(srcItem.path, dstItem.path) != 0 {
                        let err = errno
                        throw DataDirectoryError.migrationFailed(
                            "Failed promoting '\(name)' into destination: \(String(cString: strerror(err)))"
                        )
                    }
                    promotedPairs.append((src: srcItem, dst: dstItem))
                }
            } catch {
                // Roll back promoted children back into stagingDir so defer cleans everything cleanly.
                for pair in promotedPairs.reversed() {
                    _ = Darwin.rename(pair.dst.path, pair.src.path)
                }
                throw error
            }
            try? fm.removeItem(at: stagingDir)
            promoted = true
        }

        // Source removal happens ONLY after full verification and destination promotion succeeded.
        onProgress(DataMigrationProgress(
            phase: "cleaning",
            fractionCompleted: 0.98,
            bytesCopied: finalTotal,
            totalBytes: finalTotal
        ))
        removeDirectoryTreeForcefully(at: source)

        onProgress(DataMigrationProgress(
            phase: "done",
            fractionCompleted: 1.0,
            bytesCopied: finalTotal,
            totalBytes: finalTotal
        ))
        return destination
    }

    // MARK: - Sparse-Aware File Copy (`SEEK_DATA` / `SEEK_HOLE`)

    /// Copies a file while preserving sparse holes via POSIX/Darwin `lseek(SEEK_DATA / SEEK_HOLE)`.
    /// Unallocated holes are never read or written, preserving APFS sparse allocation on the destination.
    internal static func copySparseFile(
        from sourceURL: URL,
        to destinationURL: URL,
        mode: mode_t? = nil,
        mtime: timespec? = nil,
        cancelFlag: CancellationFlag? = nil,
        onBytesCopied: ((UInt64) -> Void)? = nil
    ) throws {
        let srcFD = Darwin.open(sourceURL.path, O_RDONLY | O_CLOEXEC)
        guard srcFD >= 0 else {
            let err = errno
            throw DataDirectoryError.migrationFailed(
                "Failed opening source file \(sourceURL.lastPathComponent): \(String(cString: strerror(err)))"
            )
        }
        defer { Darwin.close(srcFD) }

        var srcStat = stat()
        guard Darwin.fstat(srcFD, &srcStat) == 0 else {
            let err = errno
            throw DataDirectoryError.migrationFailed(
                "Failed stating source file \(sourceURL.lastPathComponent): \(String(cString: strerror(err)))"
            )
        }

        let fileMode = (mode ?? srcStat.st_mode) & 0o777
        let effectiveMode: mode_t = (fileMode == 0) ? 0o644 : fileMode
        // Open writable regardless of read-only mode bits on source, then restore final mode via fchmod.
        let dstFD = Darwin.open(
            destinationURL.path,
            O_CREAT | O_RDWR | O_TRUNC | O_CLOEXEC,
            effectiveMode | 0o600
        )
        guard dstFD >= 0 else {
            let err = errno
            throw DataDirectoryError.migrationFailed(
                "Failed creating destination file \(destinationURL.lastPathComponent): \(String(cString: strerror(err)))"
            )
        }

        var succeeded = false
        defer {
            Darwin.close(dstFD)
            if !succeeded {
                _ = Darwin.unlink(destinationURL.path)
            }
        }

        let totalSize = srcStat.st_size
        if totalSize > 0 {
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: sparseCopyBufferSize, alignment: 4096)
            defer { buffer.deallocate() }

            var offset: off_t = 0
            var firstDataStart: off_t?
            while offset < totalSize {
                if let cancelFlag {
                    try checkNotCancelled(cancelFlag)
                }

                let dataStart = Darwin.lseek(srcFD, offset, SEEK_DATA)
                if dataStart < 0 {
                    let err = errno
                    if err == ENXIO {
                        // Trailing hole [offset, totalSize) will be materialized as a pure hole by final ftruncate.
                        break
                    }
                    if err == ENOTSUP || err == EINVAL {
                        try copyRangeDense(
                            srcFD: srcFD,
                            dstFD: dstFD,
                            start: offset,
                            end: totalSize,
                            buffer: buffer,
                            bufferSize: sparseCopyBufferSize,
                            cancelFlag: cancelFlag,
                            onBytesCopied: onBytesCopied
                        )
                        break
                    }
                    throw DataDirectoryError.migrationFailed(
                        "lseek(SEEK_DATA) failed on \(sourceURL.lastPathComponent): \(String(cString: strerror(err)))"
                    )
                }

                if dataStart >= totalSize {
                    break
                }

                let holeStart = Darwin.lseek(srcFD, dataStart, SEEK_HOLE)
                let dataEnd: off_t
                if holeStart < 0 {
                    let err = errno
                    if err == ENXIO || err == ENOTSUP || err == EINVAL {
                        dataEnd = totalSize
                    } else {
                        throw DataDirectoryError.migrationFailed(
                            "lseek(SEEK_HOLE) failed on \(sourceURL.lastPathComponent): \(String(cString: strerror(err)))"
                        )
                    }
                } else {
                    dataEnd = min(holeStart, totalSize)
                }

                guard dataEnd > dataStart else {
                    break
                }

                if firstDataStart == nil {
                    firstDataStart = dataStart
                }

                try copyRangeDense(
                    srcFD: srcFD,
                    dstFD: dstFD,
                    start: dataStart,
                    end: dataEnd,
                    buffer: buffer,
                    bufferSize: sparseCopyBufferSize,
                    cancelFlag: cancelFlag,
                    onBytesCopied: onBytesCopied
                )

                offset = dataEnd
            }

            // Call ftruncate AFTER writing data extents so APFS preserves middle and trailing sparse holes.
            guard Darwin.ftruncate(dstFD, totalSize) == 0 else {
                let err = errno
                throw DataDirectoryError.migrationFailed(
                    "Failed sizing destination file \(destinationURL.lastPathComponent): \(String(cString: strerror(err)))"
                )
            }

            // On APFS, writing past offset 0 without an initial block at offset 0 can materialize
            // the leading gap [0, firstDataStart) on flush; best-effort punch that leading hole.
            if let leadEnd = firstDataStart, leadEnd >= 4096 {
                let alignedLeadLen = leadEnd & ~off_t(4095)
                if alignedLeadLen > 0 {
                    var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: 0, fp_length: alignedLeadLen)
                    _ = Darwin.fcntl(dstFD, F_PUNCHHOLE, &hole)
                }
            }
        }

        _ = Darwin.fchmod(dstFD, effectiveMode)
        let targetMTime = mtime ?? srcStat.st_mtimespec
        var times = [srcStat.st_atimespec, targetMTime]
        _ = Darwin.futimens(dstFD, &times)

        guard Darwin.fsync(dstFD) == 0 else {
            let err = errno
            throw DataDirectoryError.migrationFailed(
                "fsync failed for \(destinationURL.lastPathComponent): \(String(cString: strerror(err)))"
            )
        }

        succeeded = true
    }

    private static func copyRangeDense(
        srcFD: Int32,
        dstFD: Int32,
        start: off_t,
        end: off_t,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        cancelFlag: CancellationFlag?,
        onBytesCopied: ((UInt64) -> Void)?
    ) throws {
        var cursor = start
        while cursor < end {
            if let cancelFlag {
                try checkNotCancelled(cancelFlag)
            }
            let chunk = Int(min(off_t(bufferSize), end - cursor))
            let bytesRead = preadRetry(fd: srcFD, buffer: buffer, count: chunk, offset: cursor)
            if bytesRead < 0 {
                let err = errno
                throw DataDirectoryError.migrationFailed("pread failed at offset \(cursor): \(String(cString: strerror(err)))")
            }
            if bytesRead == 0 {
                throw DataDirectoryError.migrationFailed("Unexpected EOF during sparse file copy at offset \(cursor)")
            }
            try pwriteAll(fd: dstFD, buffer: buffer, count: bytesRead, offset: cursor)
            cursor += off_t(bytesRead)
            onBytesCopied?(UInt64(bytesRead))
        }
    }

    private static func preadRetry(
        fd: Int32,
        buffer: UnsafeMutableRawPointer,
        count: Int,
        offset: off_t
    ) -> Int {
        while true {
            let n = Darwin.pread(fd, buffer, count, offset)
            if n < 0 && errno == EINTR {
                continue
            }
            return n
        }
    }

    private static func pwriteAll(
        fd: Int32,
        buffer: UnsafeMutableRawPointer,
        count: Int,
        offset: off_t
    ) throws {
        var written = 0
        while written < count {
            let ptr = buffer.advanced(by: written)
            let n = Darwin.pwrite(fd, ptr, count - written, offset + off_t(written))
            if n < 0 {
                if errno == EINTR { continue }
                let err = errno
                throw DataDirectoryError.migrationFailed(
                    "pwrite failed at offset \(offset + off_t(written)): \(String(cString: strerror(err)))"
                )
            }
            if n == 0 {
                throw DataDirectoryError.migrationFailed("Short zero-byte write during migration")
            }
            written += n
        }
    }

    // MARK: - Tree Inventory, Disk Footprint & Verification

    private static func buildSourceInventory(at rootURL: URL) throws -> SourceInventory {
        let fm = FileManager.default
        var entries: [StagedEntry] = []
        var totalAllocated: UInt64 = 0
        var crossVolumeAllocated: UInt64 = 0
        var totalCopyProgress: UInt64 = 0
        var regularFiles = 0
        var symlinks = 0
        var seenInodes = Set<InodeKey>()

        func walk(_ currentDir: URL, relativePrefix: String) throws {
            let childNames: [String]
            do {
                childNames = try fm.contentsOfDirectory(atPath: currentDir.path).sorted()
            } catch {
                throw DataDirectoryError.migrationFailed(
                    "Failed enumerating \(currentDir.path): \(error.localizedDescription)"
                )
            }

            for name in childNames {
                // Skip transient disk lock files and Finder clutter.
                if name == ".DS_Store" || name.hasSuffix(".ext4.lock") {
                    continue
                }
                let childURL = currentDir.appendingPathComponent(name)
                let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"

                var st = stat()
                guard Darwin.lstat(childURL.path, &st) == 0 else {
                    let err = errno
                    throw DataDirectoryError.migrationFailed(
                        "lstat failed for \(relPath): \(String(cString: strerror(err)))"
                    )
                }

                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFDIR {
                    entries.append(StagedEntry(relativePath: relPath, kind: .directory(mode: st.st_mode)))
                    try walk(childURL, relativePrefix: relPath)
                } else if fileType == S_IFLNK {
                    let target: String
                    do {
                        target = try fm.destinationOfSymbolicLink(atPath: childURL.path)
                    } catch {
                        throw DataDirectoryError.migrationFailed(
                            "Failed reading symlink '\(relPath)': \(error.localizedDescription)"
                        )
                    }
                    symlinks += 1
                    entries.append(StagedEntry(relativePath: relPath, kind: .symlink(target: target)))
                } else if fileType == S_IFREG {
                    let logical = UInt64(max(0, st.st_size))
                    let allocated = UInt64(max(0, st.st_blocks)) * 512
                    let key = InodeKey(dev: st.st_dev, ino: st.st_ino)
                    if seenInodes.insert(key).inserted {
                        totalAllocated &+= allocated
                    }
                    crossVolumeAllocated &+= allocated
                    let progressEst = allocated > 0
                        ? min(logical, allocated)
                        : (logical <= 64 * 1024 ? logical : 0)
                    totalCopyProgress &+= progressEst
                    regularFiles += 1
                    entries.append(StagedEntry(
                        relativePath: relPath,
                        kind: .regularFile(
                            logicalSize: logical,
                            allocatedBytes: allocated,
                            mode: st.st_mode,
                            mtime: st.st_mtimespec
                        )
                    ))
                }
            }
        }

        try walk(rootURL, relativePrefix: "")
        return SourceInventory(
            entries: entries,
            totalAllocatedBytes: totalAllocated,
            crossVolumeAllocatedBytes: crossVolumeAllocated,
            totalCopyProgressBytes: totalCopyProgress,
            regularFileCount: regularFiles,
            symlinkCount: symlinks
        )
    }

    private static func verifyStagedCopy(
        stagingDir: URL,
        expected: SourceInventory,
        primaryRootfsRelativePath: String
    ) throws {
        let fm = FileManager.default
        var verifiedRegularFiles = 0
        var verifiedSymlinks = 0
        var sawPrimaryRootfs = false

        for entry in expected.entries {
            let dstURL = stagingDir.appendingPathComponent(entry.relativePath)
            var st = stat()
            guard Darwin.lstat(dstURL.path, &st) == 0 else {
                throw DataDirectoryError.migrationFailed(
                    "Verification failed: missing staged entry '\(entry.relativePath)'"
                )
            }
            let fileType = st.st_mode & S_IFMT

            switch entry.kind {
            case .directory:
                guard fileType == S_IFDIR else {
                    throw DataDirectoryError.migrationFailed(
                        "Verification failed: '\(entry.relativePath)' is not a directory"
                    )
                }

            case .symlink(let expectedTarget):
                guard fileType == S_IFLNK else {
                    throw DataDirectoryError.migrationFailed(
                        "Verification failed: '\(entry.relativePath)' is not a symbolic link"
                    )
                }
                let actualTarget = try? fm.destinationOfSymbolicLink(atPath: dstURL.path)
                guard actualTarget == expectedTarget else {
                    throw DataDirectoryError.migrationFailed(
                        "Verification failed: symlink target mismatch for '\(entry.relativePath)'"
                    )
                }
                verifiedSymlinks += 1

            case .regularFile(let expectedSize, _, _, _):
                guard fileType == S_IFREG else {
                    throw DataDirectoryError.migrationFailed(
                        "Verification failed: '\(entry.relativePath)' is not a regular file"
                    )
                }
                let actualSize = UInt64(max(0, st.st_size))
                guard actualSize == expectedSize else {
                    throw DataDirectoryError.migrationFailed(
                        "Verification failed: size mismatch for '\(entry.relativePath)' (expected \(expectedSize), got \(actualSize))"
                    )
                }
                if entry.relativePath == primaryRootfsRelativePath {
                    sawPrimaryRootfs = true
                }
                verifiedRegularFiles += 1
            }
        }

        guard verifiedRegularFiles == expected.regularFileCount,
              verifiedSymlinks == expected.symlinkCount,
              sawPrimaryRootfs
        else {
            throw DataDirectoryError.migrationFailed(
                "Verification failed: file count mismatch (expected \(expected.regularFileCount) files, verified \(verifiedRegularFiles))"
            )
        }

        // Also ensure no unexpected extra regular files appeared in staging.
        let stagedInventory = try buildSourceInventory(at: stagingDir)
        guard stagedInventory.regularFileCount == expected.regularFileCount,
              stagedInventory.symlinkCount == expected.symlinkCount
        else {
            throw DataDirectoryError.migrationFailed(
                "Verification failed: staged tree file count (\(stagedInventory.regularFileCount)) differs from source (\(expected.regularFileCount))"
            )
        }
    }

    private static func computeTreeAllocatedBytes(at rootURL: URL) throws -> UInt64 {
        let inventory = try buildSourceInventory(at: rootURL)
        return inventory.totalAllocatedBytes
    }

    // MARK: - Exclusive Locking & Low-Level Helpers

    private static func withExclusiveDiskLocks<T>(
        for diskURLs: [URL],
        _ body: () async throws -> T
    ) async throws -> T {
        guard let first = diskURLs.first else {
            return try await body()
        }
        let rest = Array(diskURLs.dropFirst())
        do {
            return try await DiskImageManager.withExclusiveDiskLock(for: first) {
                try await withExclusiveDiskLocks(for: rest, body)
            }
        } catch let err as DiskImageError {
            if case .diskBusy(let path) = err {
                throw DataDirectoryError.diskBusy(path)
            }
            throw DataDirectoryError.migrationFailed(err.localizedDescription)
        }
    }

    internal static func resolveCanonicalURL(_ url: URL) -> URL {
        let fm = FileManager.default
        let standardized = url.standardizedFileURL
        var probe = standardized
        var trailing: [String] = []

        while !fm.fileExists(atPath: probe.path) {
            if probe.path == "/" {
                break
            }
            let parent = probe.deletingLastPathComponent().standardizedFileURL
            if parent.path == probe.path {
                break
            }
            trailing.append(probe.lastPathComponent)
            probe = parent
        }

        var resolved = probe.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    private static func nearestExistingAncestor(of url: URL, fileManager fm: FileManager) -> URL {
        var probe = url.standardizedFileURL
        while !fm.fileExists(atPath: probe.path) {
            if probe.path == "/" {
                break
            }
            let parent = probe.deletingLastPathComponent().standardizedFileURL
            if parent.path == probe.path {
                break
            }
            probe = parent
        }
        return probe
    }

    private static func deviceID(ofExistingPath path: String) throws -> dev_t {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            throw DataDirectoryError.migrationFailed(
                "Unable to open '\(path)' for volume inspection: \(String(cString: strerror(err)))"
            )
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            throw DataDirectoryError.migrationFailed(
                "Unable to stat '\(path)': \(String(cString: strerror(err)))"
            )
        }
        return st.st_dev
    }

    private static func enclosingGitRepositoryPath(for url: URL, fileManager fm: FileManager) -> String? {
        // Reject if any component in the destination path is `.git` itself.
        if url.pathComponents.contains(".git") {
            return url.path
        }

        var current = url.standardizedFileURL
        while true {
            let gitMarker = current.appendingPathComponent(".git")
            if fm.fileExists(atPath: gitMarker.path) {
                return current.path
            }
            if current.path == "/" {
                break
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    private static func normalizedPathForPrefixComparison(_ path: String) -> String {
        if path == "/" { return "/" }
        var p = path
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }

    private static func isStrictDescendant(_ child: String, of ancestor: String) -> Bool {
        if ancestor == "/" {
            return child != "/" && child.hasPrefix("/")
        }
        return child.hasPrefix(ancestor + "/")
    }

    private static func relativePath(of child: URL, under root: URL) -> String {
        let rootPath = normalizedPathForPrefixComparison(root.path)
        let childPath = normalizedPathForPrefixComparison(child.path)
        if rootPath == "/" {
            return String(childPath.dropFirst())
        }
        let prefix = rootPath + "/"
        if childPath.hasPrefix(prefix) {
            return String(childPath.dropFirst(prefix.count))
        }
        return child.lastPathComponent
    }

    private static func isRegularFile(_ url: URL, fileManager fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return !isDir.boolValue
    }

    private static func removeDirectoryTreeForcefully(at rootURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else { return }

        // Ensure directories inside the tree have owner rwx bits so read-only subtrees (0o555)
        // never block post-migration cleanup or rollback staging removal.
        func makeDirsWritable(_ dir: URL) {
            var st = stat()
            guard Darwin.lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
            let mode = st.st_mode & 0o777
            if (mode & 0o700) != 0o700 {
                _ = Darwin.chmod(dir.path, mode | 0o700)
            }
            if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                for name in names {
                    makeDirsWritable(dir.appendingPathComponent(name))
                }
            }
        }

        makeDirsWritable(rootURL)
        do {
            try fm.removeItem(at: rootURL)
        } catch {
            // If root itself cannot be unlinked (e.g. a mountpoint), remove its children best-effort.
            if let remaining = try? fm.contentsOfDirectory(atPath: rootURL.path) {
                for child in remaining {
                    try? fm.removeItem(at: rootURL.appendingPathComponent(child))
                }
            }
        }
    }

    private static func checkNotCancelled(_ flag: CancellationFlag) throws {
        if flag.isCancelled || Task.isCancelled {
            throw CancellationError()
        }
    }

    internal final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }
}
