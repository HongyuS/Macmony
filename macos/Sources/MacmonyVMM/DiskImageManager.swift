import Darwin
import Foundation

/// Logical capacity and actual APFS sparse on-disk allocation of a virtual disk image.
public struct DiskUsageInfo: Sendable, Equatable {
    public let logicalBytes: UInt64
    public let allocatedBytes: UInt64

    public init(logicalBytes: UInt64, allocatedBytes: UInt64) {
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
    }

    /// Logical capacity in SI decimal gigabytes (`1 GB = 1,000,000,000` bytes), matching macOS Finder
    /// and HarmonyOS `Settings → Storage` `RoundSize()` tiers.
    public var logicalGB: Int {
        Int((Double(logicalBytes) / 1_000_000_000.0).rounded())
    }

    public var logicalGiB: Int {
        Int((Double(logicalBytes) / Double(1024 * 1024 * 1024)).rounded())
    }

    public var formattedLogical: String {
        Self.formatBytes(logicalBytes)
    }

    public var formattedAllocated: String {
        Self.formatBytes(allocatedBytes)
    }

    /// Concise summary string such as `"128 GB logical · 11.4 GB on disk"`.
    public var summaryText: String {
        "\(formattedLogical) logical · \(formattedAllocated) on disk"
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        fmt.allowedUnits = [.useGB, .useMB]
        fmt.isAdaptive = true
        return fmt.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }
}

/// Structured progress stages reported during offline virtual disk maintenance operations.
public enum DiskProgressStage: Equatable, Sendable {
    case checking
    case growing(targetGB: Int)
    case resizing
    case verifying
    case repairing
    case trimming
    case cloningFactory
}

public enum DiskImageError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case diskBusy(String)
    case invalidTargetSize(requestedGB: Int, currentGB: Int)
    case ext4ToolsUnavailable
    case commandFailed(tool: String, exitCode: Int32, detail: String)
    case baseImageMissing(String)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Disk image not found at \(path)"
        case .diskBusy(let path):
            return "Disk image is currently in use by a running VM or another process: \(path)"
        case .invalidTargetSize(let req, let cur):
            return "Target size (\(req) GB) must be greater than current size (\(cur) GB) and at most 512 GB."
        case .ext4ToolsUnavailable:
            return "ext4 resize tools not found. Install Homebrew e2fsprogs or OrbStack to expand ext4 disk images."
        case .commandFailed(let tool, let code, let detail):
            return "\(tool) failed (exit \(code)): \(detail)"
        case .baseImageMissing(let path):
            return "Factory base image not found at \(path)"
        case .operationFailed(let detail):
            return detail
        }
    }

    /// Returns `true` when this error indicates an ext4 filesystem check or corruption failure
    /// that can be recovered via offline `e2fsck` repair.
    public var isFilesystemCheckFailure: Bool {
        switch self {
        case .commandFailed(let tool, let exitCode, let detail):
            if exitCode == 4 || exitCode == 8 {
                return true
            }
            return Self.matchesFilesystemCheckFailure(tool) || Self.matchesFilesystemCheckFailure(detail)
        case .operationFailed(let detail):
            return Self.matchesFilesystemCheckFailure(detail)
        case .fileNotFound,
             .diskBusy,
             .invalidTargetSize,
             .ext4ToolsUnavailable,
             .baseImageMissing:
            return false
        }
    }

    private static let fsckExitCodeRegex = try? NSRegularExpression(
        pattern: #"\b(?:exit\s+|rc=)(?:4|8)(?!\d)"#,
        options: [.caseInsensitive]
    )

    internal static func matchesFilesystemCheckFailure(_ detail: String) -> Bool {
        guard !detail.isEmpty else { return false }
        let lowered = detail.lowercased()
        let markers = [
            "e2fsck",
            "fsck",
            "filesystem",
            "inode",
            "corrupt",
            "ext4-fs",
            "superblock",
        ]
        if markers.contains(where: { lowered.contains($0) }) {
            return true
        }
        if let regex = fsckExitCodeRegex {
            let range = NSRange(detail.startIndex..<detail.endIndex, in: detail)
            if regex.firstMatch(in: detail, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }
}

/// Safe offline virtual disk inspection, expansion (`e2fsck` + `truncate` + `resize2fs`), and
/// factory base reset (`clonefile`) guarded by the sibling `<disk>.lock` BSD exclusive lock.
public enum DiskImageManager {
    private enum Ext4ToolBackend {
        case native(e2fsck: String, resize2fs: String)
        case orbstack(orbPath: String)
    }

    /// Reads logical size (`st_size`) and actual APFS sparse allocated bytes (`st_blocks * 512`)
    /// directly via `fstat(2)` so post-truncate/rename reads never hit stale `URL` metadata caches.
    public static func inspect(at url: URL) throws -> DiskUsageInfo {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw DiskImageError.fileNotFound(url.path)
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw DiskImageError.fileNotFound(url.path)
        }
        let logical = UInt64(max(0, st.st_size))
        let allocated = UInt64(max(0, st.st_blocks)) * 512
        return DiskUsageInfo(logicalBytes: logical, allocatedBytes: allocated)
    }

    /// Resolves the canonical sibling factory base image (`rootfs.base.ext4`) for a rootfs disk path.
    public static func factoryBaseURL(for diskURL: URL) -> URL {
        diskURL.deletingLastPathComponent().appendingPathComponent("rootfs.base.ext4")
    }

    /// Acquires the sibling `<disk>.lock` exclusively while executing `body`.
    @discardableResult
    public static func withExclusiveDiskLock<T>(for diskURL: URL, _ body: () throws -> T) throws -> T {
        let fd = try acquireExclusiveDiskLockFD(for: diskURL)
        defer { Darwin.close(fd) }
        return try body()
    }

    /// Async variant of `withExclusiveDiskLock` holding the BSD exclusive lock FD across suspension points.
    @discardableResult
    public static func withExclusiveDiskLock<T>(for diskURL: URL, _ body: () async throws -> T) async throws -> T {
        let fd = try acquireExclusiveDiskLockFD(for: diskURL)
        defer { Darwin.close(fd) }
        return try await body()
    }

    private static func acquireExclusiveDiskLockFD(for diskURL: URL) throws -> Int32 {
        let lockPath = diskURL.path + ".lock"
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o644)
        if fd < 0 {
            let err = errno
            if err == EWOULDBLOCK || err == EAGAIN {
                throw DiskImageError.diskBusy(diskURL.path)
            }
            throw DiskImageError.operationFailed("Unable to acquire disk lock \(lockPath): errno=\(err)")
        }
        return fd
    }

    /// Converts a decimal gigabyte capacity (`1 GB = 1,000,000,000` bytes) to a 4 KiB-aligned byte
    /// count rounded DOWN so the resulting ext4 volume stays `<= targetGB * 1e9` bytes (matching
    /// macOS Finder and HarmonyOS `Settings → Storage` decimal `RoundSize()` tiers).
    public static func alignedDecimalBytes(forGB targetGB: Int) -> UInt64 {
        guard targetGB > 0 else { return 0 }
        let raw = UInt64(targetGB) * 1_000_000_000
        return raw & ~UInt64(4095)
    }

    /// Expands an offline ext4 disk image to `targetGB` (SI decimal GB, aligned down to 4 KiB) safely:
    /// 1. Acquires `<disk>.lock` exclusively
    /// 2. Runs pre-check `e2fsck -fy` (aborts before modifying disk on unrecoverable errors >= 4)
    /// 3. Extends image via sparse `truncate()`
    /// 4. Runs `resize2fs` to grow the ext4 filesystem
    /// 5. Verifies final integrity via read-only `e2fsck -fn`
    @discardableResult
    public static func expandExt4Disk(
        at diskURL: URL,
        toGB targetGB: Int,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> DiskUsageInfo {
        let current = try inspect(at: diskURL)
        let targetBytes = alignedDecimalBytes(forGB: targetGB)
        guard targetGB > 0 && targetGB <= 512 && targetBytes > current.logicalBytes else {
            throw DiskImageError.invalidTargetSize(requestedGB: targetGB, currentGB: current.logicalGB)
        }
        guard let backend = discoverExt4ToolBackend() else {
            throw DiskImageError.ext4ToolsUnavailable
        }

        return try withExclusiveDiskLock(for: diskURL) {
            onProgress?("Checking filesystem before expansion…")
            let pre = try runExt4Tool(backend: backend, tool: "e2fsck", arguments: ["-fy", diskURL.path])
            // e2fsck exit code 0 = no errors, 1 = errors corrected; >= 2 requires manual attention.
            guard pre.exitCode == 0 || pre.exitCode == 1 else {
                throw DiskImageError.commandFailed(tool: "e2fsck -fy", exitCode: pre.exitCode, detail: pre.output)
            }

            onProgress?("Growing sparse image to \(targetGB) GB…")
            if Darwin.truncate(diskURL.path, off_t(targetBytes)) != 0 {
                let err = errno
                throw DiskImageError.operationFailed("truncate(\(diskURL.path), \(targetBytes)) failed: \(String(cString: strerror(err)))")
            }

            onProgress?("Resizing ext4 filesystem…")
            let resize = try runExt4Tool(backend: backend, tool: "resize2fs", arguments: [diskURL.path])
            guard resize.exitCode == 0 else {
                throw DiskImageError.commandFailed(tool: "resize2fs", exitCode: resize.exitCode, detail: resize.output)
            }

            onProgress?("Verifying expanded filesystem…")
            let post = try runExt4Tool(backend: backend, tool: "e2fsck", arguments: ["-fn", diskURL.path])
            guard post.exitCode == 0 else {
                throw DiskImageError.commandFailed(tool: "e2fsck -fn", exitCode: post.exitCode, detail: post.output)
            }

            return try inspect(at: diskURL)
        }
    }

    /// Expands an offline ext4 disk image asynchronously, preferring the zero-Docker
    /// `MaintenanceVMRunner` when `runtimeBundle?.supportsProvisioning == true`, and falling back
    /// to host `e2fsprogs` / OrbStack only when unavailable.
    @discardableResult
    public static func expandExt4Disk(
        at diskURL: URL,
        toGB targetGB: Int,
        runtimeBundle: GuestRuntimeBundle?,
        onProgressStage: (@Sendable (DiskProgressStage) -> Void)? = nil
    ) async throws -> DiskUsageInfo {
        if let bundle = runtimeBundle, bundle.supportsProvisioning {
            let current = try inspect(at: diskURL)
            let targetBytes = alignedDecimalBytes(forGB: targetGB)
            guard targetGB > 0 && targetGB <= 512 && targetBytes > current.logicalBytes else {
                throw DiskImageError.invalidTargetSize(requestedGB: targetGB, currentGB: current.logicalGB)
            }
            onProgressStage?(.growing(targetGB: targetGB))
            return try await MaintenanceVMRunner.expandDisk(
                diskURL: diskURL,
                toGB: targetGB,
                runtimeBundle: bundle,
                onProgress: { progress in
                    switch progress.phase {
                    case "pre_fsck":
                        onProgressStage?(.checking)
                    case "resize":
                        onProgressStage?(.resizing)
                    case "post_fsck":
                        onProgressStage?(.verifying)
                    default:
                        break
                    }
                }
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let info = try expandExt4DiskHostFallback(
                        at: diskURL,
                        toGB: targetGB,
                        onProgressStage: onProgressStage
                    )
                    continuation.resume(returning: info)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Repairs and verifies an offline ext4 disk image asynchronously, preferring the zero-Docker
    /// `MaintenanceVMRunner` when `runtimeBundle?.supportsProvisioning == true`, and falling back
    /// to host `e2fsprogs` / OrbStack only when unavailable.
    @discardableResult
    public static func repairExt4Disk(
        at diskURL: URL,
        runtimeBundle: GuestRuntimeBundle?,
        onProgressStage: (@Sendable (DiskProgressStage) -> Void)? = nil
    ) async throws -> DiskUsageInfo {
        if let bundle = runtimeBundle, bundle.supportsProvisioning {
            return try await MaintenanceVMRunner.repairDisk(
                diskURL: diskURL,
                runtimeBundle: bundle,
                onProgress: { progress in
                    switch progress.phase {
                    case "repair_fsck":
                        onProgressStage?(.repairing)
                    case "post_fsck":
                        onProgressStage?(.verifying)
                    default:
                        break
                    }
                }
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let info = try repairExt4DiskHostFallback(
                        at: diskURL,
                        onProgressStage: onProgressStage
                    )
                    continuation.resume(returning: info)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Reclaims unused ext4 blocks on an offline disk image via the headless Maintenance MicroVM
    /// (`macmony.maint=trim`), punching APFS sparse holes and verifying filesystem integrity.
    @discardableResult
    public static func reclaimUnusedSpace(
        at diskURL: URL,
        runtimeBundle: GuestRuntimeBundle,
        onProgressStage: (@Sendable (DiskProgressStage) -> Void)? = nil
    ) async throws -> DiskTrimResult {
        guard runtimeBundle.maintenanceInitramfsURL != nil else {
            throw MaintenanceError.runtimeMissingProvisioningSupport
        }
        guard FileManager.default.fileExists(atPath: diskURL.path) else {
            throw DiskImageError.fileNotFound(diskURL.path)
        }
        onProgressStage?(.trimming)
        return try await MaintenanceVMRunner.trimDisk(
            diskURL: diskURL,
            runtimeBundle: runtimeBundle,
            onProgress: { progress in
                switch progress.phase {
                case "mount", "trim":
                    onProgressStage?(.trimming)
                case "verify_fsck":
                    onProgressStage?(.verifying)
                default:
                    break
                }
            }
        )
    }

    private static func expandExt4DiskHostFallback(
        at diskURL: URL,
        toGB targetGB: Int,
        onProgressStage: (@Sendable (DiskProgressStage) -> Void)?
    ) throws -> DiskUsageInfo {
        return try withExclusiveDiskLock(for: diskURL) {
            let current = try inspect(at: diskURL)
            let targetBytes = alignedDecimalBytes(forGB: targetGB)
            guard targetGB > 0 && targetGB <= 512 && targetBytes > current.logicalBytes else {
                throw DiskImageError.invalidTargetSize(requestedGB: targetGB, currentGB: current.logicalGB)
            }
            guard let backend = discoverExt4ToolBackend() else {
                throw DiskImageError.ext4ToolsUnavailable
            }

            onProgressStage?(.checking)
            let pre = try runExt4Tool(backend: backend, tool: "e2fsck", arguments: ["-fy", diskURL.path])
            guard pre.exitCode == 0 || pre.exitCode == 1 else {
                throw DiskImageError.commandFailed(tool: "e2fsck -fy", exitCode: pre.exitCode, detail: pre.output)
            }

            onProgressStage?(.growing(targetGB: targetGB))
            if Darwin.truncate(diskURL.path, off_t(targetBytes)) != 0 {
                let err = errno
                throw DiskImageError.operationFailed("truncate(\(diskURL.path), \(targetBytes)) failed: \(String(cString: strerror(err)))")
            }

            onProgressStage?(.resizing)
            let resize = try runExt4Tool(backend: backend, tool: "resize2fs", arguments: [diskURL.path])
            guard resize.exitCode == 0 else {
                throw DiskImageError.commandFailed(tool: "resize2fs", exitCode: resize.exitCode, detail: resize.output)
            }

            onProgressStage?(.verifying)
            let post = try runExt4Tool(backend: backend, tool: "e2fsck", arguments: ["-fn", diskURL.path])
            guard post.exitCode == 0 else {
                throw DiskImageError.commandFailed(tool: "e2fsck -fn", exitCode: post.exitCode, detail: post.output)
            }

            return try inspect(at: diskURL)
        }
    }

    private static func repairExt4DiskHostFallback(
        at diskURL: URL,
        onProgressStage: (@Sendable (DiskProgressStage) -> Void)?
    ) throws -> DiskUsageInfo {
        guard FileManager.default.fileExists(atPath: diskURL.path) else {
            throw DiskImageError.fileNotFound(diskURL.path)
        }
        guard let backend = discoverExt4ToolBackend() else {
            throw DiskImageError.ext4ToolsUnavailable
        }

        return try withExclusiveDiskLock(for: diskURL) {
            _ = try inspect(at: diskURL)
            onProgressStage?(.repairing)
            let repair = try runExt4Tool(backend: backend, tool: "e2fsck", arguments: ["-fy", diskURL.path])
            guard repair.exitCode == 0 || repair.exitCode == 1 else {
                throw DiskImageError.commandFailed(tool: "e2fsck -fy", exitCode: repair.exitCode, detail: repair.output)
            }

            onProgressStage?(.verifying)
            let verify = try runExt4Tool(backend: backend, tool: "e2fsck", arguments: ["-fn", diskURL.path])
            guard verify.exitCode == 0 else {
                throw DiskImageError.commandFailed(tool: "e2fsck -fn", exitCode: verify.exitCode, detail: verify.output)
            }

            return try inspect(at: diskURL)
        }
    }

    /// Backwards-compatible wrapper forwarding to decimal-GB `expandExt4Disk(at:toGB:onProgress:)`.
    @discardableResult
    public static func expandExt4Disk(
        at diskURL: URL,
        toGiB targetGiB: Int,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> DiskUsageInfo {
        try expandExt4Disk(at: diskURL, toGB: targetGiB, onProgress: onProgress)
    }

    /// Atomically resets `diskURL` from a pristine `baseURL` (`rootfs.base.ext4`) using APFS CoW
    /// `clonefile` (with copy fallback) under `<disk>.lock`, and removes stale saved VM state files.
    @discardableResult
    public static func resetToFactoryBase(
        diskURL: URL,
        baseURL: URL? = nil,
        saveStateURL: URL? = nil
    ) throws -> DiskUsageInfo {
        let resolvedBase = baseURL ?? factoryBaseURL(for: diskURL)
        let fm = FileManager.default
        guard fm.fileExists(atPath: resolvedBase.path) else {
            throw DiskImageError.baseImageMissing(resolvedBase.path)
        }
        guard resolvedBase.standardizedFileURL.path != diskURL.standardizedFileURL.path else {
            throw DiskImageError.operationFailed("Base image path cannot equal active disk path.")
        }

        return try withExclusiveDiskLock(for: diskURL) {
            let tmpURL = diskURL.deletingLastPathComponent()
                .appendingPathComponent(".reset-\(UUID().uuidString.prefix(8)).ext4")
            defer { try? fm.removeItem(at: tmpURL) }

            let cloneRC = resolvedBase.path.withCString { src in
                tmpURL.path.withCString { dst in
                    Darwin.clonefile(src, dst, 0)
                }
            }
            if cloneRC != 0 {
                try fm.copyItem(at: resolvedBase, to: tmpURL)
            }

            if Darwin.rename(tmpURL.path, diskURL.path) != 0 {
                let err = errno
                throw DiskImageError.operationFailed("Atomic replace of \(diskURL.lastPathComponent) failed: \(String(cString: strerror(err)))")
            }

            if let saveURL = saveStateURL {
                try? fm.removeItem(at: saveURL)
                try? fm.removeItem(at: VMSavedStateMetadata.sidecarURL(for: saveURL))
            }

            return try inspect(at: diskURL)
        }
    }

    private static func discoverExt4ToolBackend() -> Ext4ToolBackend? {
        let fm = FileManager.default
        let nativePrefixes = [
            "/opt/homebrew/opt/e2fsprogs/sbin",
            "/usr/local/opt/e2fsprogs/sbin",
            "/opt/homebrew/sbin",
            "/usr/local/sbin",
        ]
        for dir in nativePrefixes {
            let fsck = (dir as NSString).appendingPathComponent("e2fsck")
            let resize = (dir as NSString).appendingPathComponent("resize2fs")
            if fm.isExecutableFile(atPath: fsck) && fm.isExecutableFile(atPath: resize) {
                return .native(e2fsck: fsck, resize2fs: resize)
            }
        }
        let orbCandidates = ["/usr/local/bin/orb", "/opt/homebrew/bin/orb"]
        for orb in orbCandidates where fm.isExecutableFile(atPath: orb) {
            return .orbstack(orbPath: orb)
        }
        return nil
    }

    private static func runExt4Tool(
        backend: Ext4ToolBackend,
        tool: String,
        arguments: [String]
    ) throws -> (exitCode: Int32, output: String) {
        let proc = Process()
        switch backend {
        case .native(let e2fsck, let resize2fs):
            proc.executableURL = URL(fileURLWithPath: tool == "e2fsck" ? e2fsck : resize2fs)
            proc.arguments = arguments
        case .orbstack(let orbPath):
            proc.executableURL = URL(fileURLWithPath: orbPath)
            proc.arguments = ["sudo", tool] + arguments
        }

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, text)
    }
}
