import CryptoKit
import Darwin
import Foundation
import MacmonyImageUnpacker
import zlib

/// Typed errors produced while fetching, inflating, unpacking, or verifying a preload app package.
public enum PreloadExtractionError: Error, LocalizedError, Equatable, Sendable {
    case invalidPackageURL(String)
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case redirectRejected(url: String, location: String?)
    case httpError(statusCode: Int, detail: String)
    case rangeNotSupported(statusCode: Int)
    case packageSizeMismatch(expected: Int64, actual: Int64)
    case etagMismatch(expected: String, actual: String)
    case deflateFailed(partIndex: Int, code: Int32, detail: String)
    case truncatedPart(partIndex: Int, expected: Int64, actual: Int64)
    case erofsUnpackFailed(String)
    case missingExtractedFile(String)
    case checksumMismatch(file: String, expected: String, actual: String)
    case ioError(String)
    case networkError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidPackageURL(let url):
            return "Invalid or disallowed Huawei HOTA package URL: \(url)"
        case .insufficientDiskSpace(let available, let required):
            let availGB = String(format: "%.1f", Double(available) / 1_000_000_000.0)
            let reqGB = String(format: "%.1f", Double(required) / 1_000_000_000.0)
            return "Insufficient free disk space (\(availGB) GB available, \(reqGB) GB required)."
        case .redirectRejected(let url, let location):
            if let location, !location.isEmpty {
                return "Rejected unexpected HTTP redirect from \(url) to \(location)."
            }
            return "Rejected unexpected HTTP redirect from \(url)."
        case .httpError(let status, let detail):
            return detail.isEmpty ? "Server returned HTTP \(status)." : "Server returned HTTP \(status): \(detail)"
        case .rangeNotSupported(let status):
            return "Server does not support HTTP byte-range requests (received HTTP \(status) instead of 206)."
        case .packageSizeMismatch(let expected, let actual):
            return "Package size mismatch (expected \(expected) bytes, got \(actual) bytes). Refresh the app catalog."
        case .etagMismatch(let expected, let actual):
            return "Package changed on server during download (ETag \(expected) vs \(actual)). Refresh the app catalog."
        case .deflateFailed(let partIndex, let code, let detail):
            return "DEFLATE decompression failed on part #\(partIndex) (zlib error \(code)): \(detail)"
        case .truncatedPart(let partIndex, let expected, let actual):
            return "Compressed part #\(partIndex) ended early (\(actual) of \(expected) uncompressed bytes)."
        case .erofsUnpackFailed(let detail):
            return "Failed to unpack EROFS app image: \(detail)"
        case .missingExtractedFile(let filename):
            return "Expected package file '\(filename)' was not found after unpacking."
        case .checksumMismatch(let file, let expected, let actual):
            return "SHA-256 verification failed for '\(file)' (expected \(expected.prefix(12))..., got \(actual.prefix(12))...)."
        case .ioError(let detail):
            return "Filesystem I/O error during preload extraction: \(detail)"
        case .networkError(let detail):
            return "Network error during preload download: \(detail)"
        case .cancelled:
            return "Download was cancelled."
        }
    }

    /// True when the failure is a transient interruption where resumable `.z.part` chunks are still valid.
    public var isResumableInterruption: Bool {
        switch self {
        case .cancelled, .networkError:
            return true
        case .httpError(let status, _):
            return status == 429 || (500...599).contains(status)
        default:
            return false
        }
    }
}

/// Incremental progress telemetry reported while downloading, inflating, unpacking, and verifying an app.
public struct PreloadFetchProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case downloading
        case inflating
        case unpacking
        case verifying
    }

    public let phase: Phase
    public let bytesCompleted: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double

    public init(
        phase: Phase,
        bytesCompleted: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double = 0
    ) {
        self.phase = phase
        self.bytesCompleted = bytesCompleted
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return phase == .verifying ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(bytesCompleted) / Double(totalBytes)))
    }
}

/// Fetches individual HarmonyOS preload apps via parallel HTTP Range requests (or local `.zip` `pread`),
/// inflates mid-stream raw DEFLATE blocks using macOS system `libz` (`inflateInit2(-15)` + 32 KiB zero
/// `inflateSetDictionary`), reconstructs an APFS sparse temporary EROFS image, unpacks only `app/<folder>`
/// via `MacmonyImageUnpacker`, and verifies exact SHA-256 checksums for every `.hap`/`.hsp` file.
public final class PreloadRangeFetcher: Sendable {
    public static let defaultChunkSizeBytes: Int64 = 2 * 1024 * 1024 // 2 MiB
    public static let defaultMaxConcurrentChunks: Int = 8
    public static let defaultFreeSpaceMarginBytes: Int64 = 1024 * 1024 * 1024 // 1 GiB

    private static let inflateInputBufferSize = 64 * 1024
    private static let inflateOutputBufferSize = 256 * 1024
    private static let sha256BufferSize = 256 * 1024
    private static let zeroDictionarySize = 32_768
    private static let maxTransientRetries = 2

    private let sessionConfigurationTemplate: URLSessionConfiguration
    private let chunkSizeBytes: Int64
    private let maxConcurrentChunks: Int
    private let freeSpaceMarginBytes: Int64

    public init(
        sessionConfiguration: URLSessionConfiguration? = nil,
        chunkSizeBytes: Int64 = PreloadRangeFetcher.defaultChunkSizeBytes,
        maxConcurrentChunks: Int = PreloadRangeFetcher.defaultMaxConcurrentChunks,
        freeSpaceMarginBytes: Int64 = PreloadRangeFetcher.defaultFreeSpaceMarginBytes
    ) {
        if let provided = sessionConfiguration {
            self.sessionConfigurationTemplate = (provided.copy() as? URLSessionConfiguration) ?? provided
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60 * 60 * 2
            config.httpMaximumConnectionsPerHost = max(8, maxConcurrentChunks)
            self.sessionConfigurationTemplate = config
        }
        self.chunkSizeBytes = max(4096, chunkSizeBytes)
        self.maxConcurrentChunks = max(1, maxConcurrentChunks)
        self.freeSpaceMarginBytes = max(0, freeSpaceMarginBytes)
    }

    // MARK: - Public Extraction API

    /// Downloads (or reads from a matched local `.zip`), extracts, and SHA-256 verifies all `.hap`/`.hsp`
    /// files for `app` into `destinationDirectory`.
    ///
    /// - Parameters:
    ///   - app: Deduplicated catalog app descriptor.
    ///   - destinationDirectory: Target directory where verified `.hap`/`.hsp` files are placed with original filenames.
    ///   - localPackageURL: Optional local `update_full_preload_*.zip` matching `app.package.size`; bypasses network entirely.
    ///   - resumeDirectory: Optional directory for persisting `.z.part` chunk sidecars across pauses or transient drops.
    ///     When `nil`, temporary `.z.part` files live in a per-call temporary directory and are always removed in `defer`.
    ///   - keepResumeSidecarsOnInterruption: When true and `resumeDirectory` is set, completed `.z.part` chunks are kept
    ///     if the task is cancelled or hits a transient network error, and removed on completion or permanent failure.
    ///   - onProgress: Progress callback invoked during download, inflation, unpacking, and verification.
    /// - Returns: Sorted URLs of verified `.hap`/`.hsp` files inside `destinationDirectory`.
    public func extract(
        app: PreloadAppDescriptor,
        to destinationDirectory: URL,
        localPackageURL: URL? = nil,
        resumeDirectory: URL? = nil,
        keepResumeSidecarsOnInterruption: Bool = false,
        onProgress: (@Sendable (PreloadFetchProgress) -> Void)? = nil
    ) async throws -> [URL] {
        try Task.checkCancellation()

        // Always validate the package URL even for local runs, keeping security invariants uniform.
        let validatedURL: URL
        do {
            validatedURL = try FirmwareDownloader.validateHOTAURL(app.package.url)
        } catch {
            throw PreloadExtractionError.invalidPackageURL(app.package.url)
        }

        // Pre-flight APFS free-space check: load + 2 * size + safety margin (default 1 GiB).
        let requiredSpace = requiredDiskSpaceBytes(for: app)
        try Self.verifyFreeDiskSpace(
            requiredBytes: requiredSpace,
            destinationDirectory: destinationDirectory,
            temporaryDirectory: FileManager.default.temporaryDirectory
        )

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
        let shortID = String(UUID().uuidString.prefix(12).lowercased())

        // Sparse temporary EROFS image strictly on the host temporary APFS volume; ALWAYS removed in defer.
        let sparseImageURL = tempRoot.appendingPathComponent("macmony-preload-\(shortID).image")
        let unpackTempDir = tempRoot.appendingPathComponent("mp-\(shortID)", isDirectory: true)
        let ephemeralPartDir = tempRoot.appendingPathComponent("mp-parts-\(shortID)", isDirectory: true)

        let partScratchDir: URL
        let ownsPartDir: Bool
        if let resumeDirectory {
            partScratchDir = resumeDirectory
            ownsPartDir = false
            try fm.createDirectory(at: partScratchDir, withIntermediateDirectories: true)
        } else {
            partScratchDir = ephemeralPartDir
            ownsPartDir = true
            try fm.createDirectory(at: partScratchDir, withIntermediateDirectories: true)
        }

        var imageFD: Int32 = Darwin.open(
            sparseImageURL.path,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC,
            0o600
        )
        guard imageFD >= 0 else {
            throw PreloadExtractionError.ioError(
                "Unable to create sparse temp image at \(sparseImageURL.path): \(Self.posixError(errno))"
            )
        }

        var succeeded = false
        var preserveResumeFiles = false

        defer {
            if imageFD >= 0 {
                _ = Darwin.close(imageFD)
                imageFD = -1
            }
            _ = Darwin.unlink(sparseImageURL.path)
            try? fm.removeItem(at: unpackTempDir)
            if ownsPartDir {
                try? fm.removeItem(at: ephemeralPartDir)
            } else if succeeded || !preserveResumeFiles {
                Self.removeSidecars(forBundle: app.bundle, partCount: app.parts.count, in: partScratchDir)
            }
        }

        do {
            if let localPackageURL {
                try await inflateFromLocalZip(
                    app: app,
                    localPackageURL: localPackageURL,
                    imageFD: imageFD,
                    onProgress: onProgress
                )
            } else {
                try await fetchAndInflateOverHTTP(
                    app: app,
                    url: validatedURL,
                    imageFD: imageFD,
                    partScratchDir: partScratchDir,
                    onProgress: onProgress
                )
            }

            try Task.checkCancellation()

            // Extend sparse EROFS image to its exact full logical size AFTER writing extents so APFS
            // preserves unwritten holes without materializing gigabytes of zero blocks.
            guard Darwin.ftruncate(imageFD, off_t(app.package.imageLength)) == 0 else {
                throw PreloadExtractionError.ioError(
                    "ftruncate to \(app.package.imageLength) bytes failed: \(Self.posixError(errno))"
                )
            }

            // Unpack only `app/<folder>` via MacmonyImageUnpacker into the short temporary directory.
            onProgress?(PreloadFetchProgress(
                phase: .unpacking,
                bytesCompleted: app.loadBytes,
                totalBytes: app.loadBytes
            ))
            try fm.createDirectory(at: unpackTempDir, withIntermediateDirectories: true)
            try Self.unpackEROFSFolder(
                imageFD: imageFD,
                fromDir: "app/\(app.folder)",
                outDir: unpackTempDir
            )

            // Reclaim sparse image storage immediately before copying verified packages to destination.
            _ = Darwin.close(imageFD)
            imageFD = -1
            _ = Darwin.unlink(sparseImageURL.path)

            // Verify every cataloged `.hap`/`.hsp` file's SHA-256 and move only verified files to destination.
            onProgress?(PreloadFetchProgress(
                phase: .verifying,
                bytesCompleted: app.loadBytes,
                totalBytes: app.loadBytes
            ))
            let extractedFolder = unpackTempDir
                .appendingPathComponent("app", isDirectory: true)
                .appendingPathComponent(app.folder, isDirectory: true)

            let verifiedSourceURLs = try Self.verifyDirectoryContents(extractedFolder, matching: app)
            let stagedURLs = try Self.stageVerifiedFiles(
                verifiedSourceURLs,
                into: destinationDirectory
            )

            succeeded = true
            return stagedURLs
        } catch let err as PreloadExtractionError {
            if !ownsPartDir && keepResumeSidecarsOnInterruption && err.isResumableInterruption {
                preserveResumeFiles = true
            }
            throw err
        } catch is CancellationError {
            if !ownsPartDir && keepResumeSidecarsOnInterruption {
                preserveResumeFiles = true
            }
            throw PreloadExtractionError.cancelled
        } catch {
            let mapped = Self.mapTransportError(error)
            if !ownsPartDir && keepResumeSidecarsOnInterruption && mapped.isResumableInterruption {
                preserveResumeFiles = true
            }
            throw mapped
        }
    }

    /// Computes the required host APFS free space (`load + 2 * size + margin`).
    public func requiredDiskSpaceBytes(for app: PreloadAppDescriptor) -> Int64 {
        let doubleSize = app.size.multipliedReportingOverflow(by: 2)
        let loadPlusSize = app.loadBytes.addingReportingOverflow(doubleSize.overflow ? Int64.max : doubleSize.partialValue)
        let total = loadPlusSize.partialValue.addingReportingOverflow(freeSpaceMarginBytes)
        return (doubleSize.overflow || loadPlusSize.overflow || total.overflow) ? Int64.max : total.partialValue
    }

    /// Removes any resumable `.z.part` / `.z.meta` sidecar files left in `directory` for `bundle`.
    public static func removeSidecars(forBundle bundle: String, partCount: Int? = nil, in directory: URL) {
        let fm = FileManager.default
        if let partCount {
            for idx in 0..<partCount {
                try? fm.removeItem(at: sidecarDataURL(bundle: bundle, partIndex: idx, in: directory))
                try? fm.removeItem(at: sidecarMetaURL(bundle: bundle, partIndex: idx, in: directory))
            }
            return
        }
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        let prefix = "\(bundle).part"
        for item in items where item.lastPathComponent.hasPrefix(prefix) {
            try? fm.removeItem(at: item)
        }
    }

    /// Verifies that every expected `.hap`/`.hsp` file for `app` exists as a regular file inside
    /// `directory` and matches its catalog SHA-256 digest verbatim.
    public static func verifyCachedDirectory(
        _ directory: URL,
        matching app: PreloadAppDescriptor
    ) throws -> [URL] {
        try verifyDirectoryContents(directory, matching: app)
    }

    /// Computes the lowercase hexadecimal SHA-256 digest of a regular file using streaming 256 KiB reads.
    public static func sha256Hex(of fileURL: URL) throws -> String {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw PreloadExtractionError.ioError(
                "Unable to open '\(fileURL.lastPathComponent)' for SHA-256: \(posixError(errno))"
            )
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PreloadExtractionError.ioError("'\(fileURL.lastPathComponent)' is not a regular file")
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: sha256BufferSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                while true {
                    let r = Darwin.read(fd, base, raw.count)
                    if r < 0 && errno == EINTR { continue }
                    return r
                }
            }
            if n < 0 {
                throw PreloadExtractionError.ioError(
                    "Read failed while hashing '\(fileURL.lastPathComponent)': \(posixError(errno))"
                )
            }
            if n == 0 { break }
            hasher.update(data: buffer[0..<n])
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Local ZIP Extraction Path

    private func inflateFromLocalZip(
        app: PreloadAppDescriptor,
        localPackageURL: URL,
        imageFD: Int32,
        onProgress: (@Sendable (PreloadFetchProgress) -> Void)?
    ) async throws {
        let zipFD = Darwin.open(localPackageURL.path, O_RDONLY | O_CLOEXEC)
        guard zipFD >= 0 else {
            throw PreloadExtractionError.ioError(
                "Unable to open local preload package '\(localPackageURL.lastPathComponent)': \(Self.posixError(errno))"
            )
        }
        defer { _ = Darwin.close(zipFD) }

        var st = stat()
        guard Darwin.fstat(zipFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PreloadExtractionError.ioError("Local preload package is not a regular file")
        }
        let actualSize = Int64(st.st_size)
        guard actualSize == app.package.size else {
            throw PreloadExtractionError.packageSizeMismatch(expected: app.package.size, actual: actualSize)
        }

        let totalLoad = app.loadBytes
        var completedBytes: Int64 = 0
        let tracker = ProgressTracker(totalBytes: totalLoad, onProgress: onProgress)

        for (partIndex, part) in app.parts.enumerated() {
            try Task.checkCancellation()
            try Self.inflatePartFromFD(
                partIndex: partIndex,
                part: part,
                package: app.package,
                sourceFD: zipFD,
                sourceBaseOffset: part.compStart,
                imageFD: imageFD,
                onCompressedConsumed: { delta in
                    completedBytes += delta
                    tracker.advance(by: delta, phase: .inflating)
                }
            )
        }
        tracker.emit(phase: .inflating, completed: totalLoad, force: true)
    }

    // MARK: - Parallel HTTP Range Fetch + Inflate Path

    private func fetchAndInflateOverHTTP(
        app: PreloadAppDescriptor,
        url: URL,
        imageFD: Int32,
        partScratchDir: URL,
        onProgress: (@Sendable (PreloadFetchProgress) -> Void)?
    ) async throws {
        let config = (sessionConfigurationTemplate.copy() as? URLSessionConfiguration) ?? sessionConfigurationTemplate
        let session = URLSession(configuration: config, delegate: NoRedirectSessionDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // 1. Initial 1-byte Range probe verifying HTTP 206, exact package size, and ETag pinning.
        let probe = try await probePackage(session: session, url: url, expectedSize: app.package.size)
        let pinnedETag = probe.etag

        let tracker = ProgressTracker(totalBytes: app.loadBytes, onProgress: onProgress)
        tracker.emit(phase: .downloading, completed: 0, force: true)

        // 2. Fetch and inflate each catalog part in order.
        for (partIndex, part) in app.parts.enumerated() {
            try Task.checkCancellation()

            if part.compressedLength <= chunkSizeBytes {
                // Small part: single direct HTTP Range request into memory -> immediate libz inflate.
                let compressed = try await fetchRangeWithRetries(
                    session: session,
                    url: url,
                    start: part.compStart,
                    endExclusive: part.compEnd,
                    expectedTotalSize: app.package.size,
                    pinnedETag: pinnedETag
                )
                tracker.advance(by: Int64(compressed.count), phase: .downloading)

                try Self.inflatePartFromData(
                    partIndex: partIndex,
                    part: part,
                    package: app.package,
                    compressedData: compressed,
                    imageFD: imageFD
                )
            } else {
                // Large part (> chunkSizeBytes): parallel 2 MiB chunks backed by a resumable `.z.part` sidecar.
                let sidecarURL = Self.sidecarDataURL(bundle: app.bundle, partIndex: partIndex, in: partScratchDir)
                let metaURL = Self.sidecarMetaURL(bundle: app.bundle, partIndex: partIndex, in: partScratchDir)

                try await fetchLargePartParallel(
                    session: session,
                    url: url,
                    part: part,
                    packageSize: app.package.size,
                    pinnedETag: pinnedETag,
                    sidecarURL: sidecarURL,
                    metaURL: metaURL,
                    tracker: tracker
                )

                // Inflate verified compressed stream from `.z.part` into sparse `.image`.
                tracker.emitCurrent(phase: .inflating)
                let partFD = Darwin.open(sidecarURL.path, O_RDONLY | O_CLOEXEC)
                guard partFD >= 0 else {
                    throw PreloadExtractionError.ioError(
                        "Unable to open downloaded part sidecar '\(sidecarURL.lastPathComponent)': \(Self.posixError(errno))"
                    )
                }
                defer { _ = Darwin.close(partFD) }

                try Self.inflatePartFromFD(
                    partIndex: partIndex,
                    part: part,
                    package: app.package,
                    sourceFD: partFD,
                    sourceBaseOffset: 0,
                    imageFD: imageFD,
                    onCompressedConsumed: nil
                )

                // Part has been inflated into the sparse image; remove its `.z.part` sidecar immediately.
                try? FileManager.default.removeItem(at: sidecarURL)
                try? FileManager.default.removeItem(at: metaURL)
            }
        }
    }

    private struct ProbeResult: Sendable {
        let totalSize: Int64
        let etag: String?
    }

    private func probePackage(
        session: URLSession,
        url: URL,
        expectedSize: Int64
    ) async throws -> ProbeResult {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let taskDelegate = NoRedirectTaskDelegate()
            do {
                let (data, response) = try await session.data(for: request, delegate: taskDelegate)
                if let rejected = taskDelegate.rejectedRedirect {
                    throw PreloadExtractionError.redirectRejected(url: rejected.url, location: rejected.location)
                }
                guard let http = response as? HTTPURLResponse else {
                    throw PreloadExtractionError.networkError("Unexpected non-HTTP response during range probe")
                }

                if (300...399).contains(http.statusCode) {
                    throw PreloadExtractionError.redirectRejected(
                        url: url.absoluteString,
                        location: http.value(forHTTPHeaderField: "Location")
                    )
                }
                if http.statusCode == 200 {
                    throw PreloadExtractionError.rangeNotSupported(statusCode: 200)
                }
                guard http.statusCode == 206 else {
                    let err = PreloadExtractionError.httpError(
                        statusCode: http.statusCode,
                        detail: "Initial byte-range probe failed"
                    )
                    if attempt < Self.maxTransientRetries && err.isResumableInterruption {
                        attempt += 1
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                        continue
                    }
                    throw err
                }

                guard data.count == 1 else {
                    throw PreloadExtractionError.networkError(
                        "Range probe returned \(data.count) bytes instead of 1"
                    )
                }
                guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                      let parsed = Self.parseContentRange(contentRange),
                      parsed.start == 0,
                      parsed.end == 0
                else {
                    throw PreloadExtractionError.rangeNotSupported(statusCode: http.statusCode)
                }
                guard parsed.total == expectedSize else {
                    throw PreloadExtractionError.packageSizeMismatch(expected: expectedSize, actual: parsed.total)
                }

                let etag = Self.normalizedETag(http.value(forHTTPHeaderField: "ETag"))
                return ProbeResult(totalSize: parsed.total, etag: etag)
            } catch let err as PreloadExtractionError {
                throw err
            } catch is CancellationError {
                if let rejected = taskDelegate.rejectedRedirect {
                    throw PreloadExtractionError.redirectRejected(url: rejected.url, location: rejected.location)
                }
                throw PreloadExtractionError.cancelled
            } catch {
                if let rejected = taskDelegate.rejectedRedirect {
                    throw PreloadExtractionError.redirectRejected(url: rejected.url, location: rejected.location)
                }
                let mapped = Self.mapTransportError(error)
                if attempt < Self.maxTransientRetries && mapped.isResumableInterruption {
                    attempt += 1
                    try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                    continue
                }
                throw mapped
            }
        }
    }

    private func fetchRangeWithRetries(
        session: URLSession,
        url: URL,
        start: Int64,
        endExclusive: Int64,
        expectedTotalSize: Int64,
        pinnedETag: String?
    ) async throws -> Data {
        let expectedLength = Int(endExclusive - start)
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("bytes=\(start)-\(endExclusive - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let taskDelegate = NoRedirectTaskDelegate()
            do {
                let (data, response) = try await session.data(for: request, delegate: taskDelegate)
                if let rejected = taskDelegate.rejectedRedirect {
                    throw PreloadExtractionError.redirectRejected(url: rejected.url, location: rejected.location)
                }
                guard let http = response as? HTTPURLResponse else {
                    throw PreloadExtractionError.networkError("Unexpected non-HTTP response for byte range")
                }

                if (300...399).contains(http.statusCode) {
                    throw PreloadExtractionError.redirectRejected(
                        url: url.absoluteString,
                        location: http.value(forHTTPHeaderField: "Location")
                    )
                }
                if http.statusCode == 200 {
                    throw PreloadExtractionError.rangeNotSupported(statusCode: 200)
                }
                guard http.statusCode == 206 else {
                    let err = PreloadExtractionError.httpError(
                        statusCode: http.statusCode,
                        detail: "Byte-range fetch [\(start)-\(endExclusive - 1)] failed"
                    )
                    if attempt < Self.maxTransientRetries && err.isResumableInterruption {
                        attempt += 1
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                        continue
                    }
                    throw err
                }

                if let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                    guard let parsed = Self.parseContentRange(contentRange),
                          parsed.start == start,
                          parsed.end == endExclusive - 1
                    else {
                        throw PreloadExtractionError.rangeNotSupported(statusCode: http.statusCode)
                    }
                    guard parsed.total == expectedTotalSize else {
                        throw PreloadExtractionError.packageSizeMismatch(
                            expected: expectedTotalSize,
                            actual: parsed.total
                        )
                    }
                }

                if let expectedETag = pinnedETag {
                    let actualETag = Self.normalizedETag(http.value(forHTTPHeaderField: "ETag"))
                    guard actualETag == expectedETag else {
                        throw PreloadExtractionError.etagMismatch(
                            expected: expectedETag,
                            actual: actualETag ?? "<missing>"
                        )
                    }
                }

                guard data.count == expectedLength else {
                    let err = PreloadExtractionError.networkError(
                        "Short range read: expected \(expectedLength) bytes, got \(data.count)"
                    )
                    if attempt < Self.maxTransientRetries {
                        attempt += 1
                        try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                        continue
                    }
                    throw err
                }

                return data
            } catch let err as PreloadExtractionError {
                throw err
            } catch is CancellationError {
                if let rejected = taskDelegate.rejectedRedirect {
                    throw PreloadExtractionError.redirectRejected(url: rejected.url, location: rejected.location)
                }
                throw PreloadExtractionError.cancelled
            } catch {
                if let rejected = taskDelegate.rejectedRedirect {
                    throw PreloadExtractionError.redirectRejected(url: rejected.url, location: rejected.location)
                }
                let mapped = Self.mapTransportError(error)
                if attempt < Self.maxTransientRetries && mapped.isResumableInterruption {
                    attempt += 1
                    try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                    continue
                }
                throw mapped
            }
        }
    }

    private struct PartSidecarMetadata: Codable, Equatable, Sendable {
        let etag: String?
        let compStart: Int64
        let compEnd: Int64
        let chunkSize: Int64
        var completedChunks: [Int]
    }

    private func fetchLargePartParallel(
        session: URLSession,
        url: URL,
        part: PreloadPart,
        packageSize: Int64,
        pinnedETag: String?,
        sidecarURL: URL,
        metaURL: URL,
        tracker: ProgressTracker
    ) async throws {
        let totalLen = part.compressedLength
        let chunkSize = self.chunkSizeBytes
        let chunkCount = Int((totalLen + chunkSize - 1) / chunkSize)

        var completedSet: Set<Int> = []
        var canResume = false
        if let pinnedETag,
           let metaData = try? Data(contentsOf: metaURL),
           let existingMeta = try? JSONDecoder().decode(PartSidecarMetadata.self, from: metaData),
           existingMeta.compStart == part.compStart,
           existingMeta.compEnd == part.compEnd,
           existingMeta.chunkSize == chunkSize,
           existingMeta.etag == pinnedETag
        {
            var st = Darwin.stat()
            if stat(sidecarURL.path, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFREG,
               Int64(st.st_size) <= totalLen
            {
                let validIndices = existingMeta.completedChunks.filter { idx in
                    guard idx >= 0 && idx < chunkCount else { return false }
                    let chunkEnd = min(totalLen, Int64(idx + 1) * chunkSize)
                    return Int64(st.st_size) >= chunkEnd
                }
                completedSet = Set(validIndices)
                canResume = true
            }
        }

        let openFlags: Int32 = canResume
            ? (O_RDWR | O_CREAT | O_CLOEXEC)
            : (O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC)
        let partFD = Darwin.open(sidecarURL.path, openFlags, 0o600)
        guard partFD >= 0 else {
            throw PreloadExtractionError.ioError(
                "Unable to open part sidecar '\(sidecarURL.lastPathComponent)': \(Self.posixError(errno))"
            )
        }
        defer { _ = Darwin.close(partFD) }

        if !canResume {
            try? FileManager.default.removeItem(at: metaURL)
        }

        // Credit bytes already present on disk from a prior interrupted download.
        var resumedBytes: Int64 = 0
        for idx in completedSet {
            let chunkOffset = Int64(idx) * chunkSize
            let chunkLen = min(chunkSize, totalLen - chunkOffset)
            resumedBytes += chunkLen
        }
        if resumedBytes > 0 {
            tracker.advance(by: resumedBytes, phase: .downloading)
        }

        let pendingIndices = (0..<chunkCount).filter { !completedSet.contains($0) }
        if pendingIndices.isEmpty {
            return
        }

        let metaRecorder = PartMetadataRecorder(
            metaURL: metaURL,
            metadata: PartSidecarMetadata(
                etag: pinnedETag,
                compStart: part.compStart,
                compEnd: part.compEnd,
                chunkSize: chunkSize,
                completedChunks: completedSet.sorted()
            )
        )

        let concurrency = min(maxConcurrentChunks, pendingIndices.count)
        let compStart = part.compStart

        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIndex = 0

            func scheduleNext() {
                guard nextIndex < pendingIndices.count else { return }
                let chunkIdx = pendingIndices[nextIndex]
                nextIndex += 1

                let localOffset = Int64(chunkIdx) * chunkSize
                let chunkLen = min(chunkSize, totalLen - localOffset)
                let remoteStart = compStart + localOffset
                let remoteEnd = remoteStart + chunkLen

                group.addTask { [self] in
                    let data = try await self.fetchRangeWithRetries(
                        session: session,
                        url: url,
                        start: remoteStart,
                        endExclusive: remoteEnd,
                        expectedTotalSize: packageSize,
                        pinnedETag: pinnedETag
                    )
                    try Self.pwriteAll(fd: partFD, data: data, offset: localOffset)
                    metaRecorder.markCompleted(chunkIdx)
                    tracker.advance(by: chunkLen, phase: .downloading)
                }
            }

            for _ in 0..<concurrency {
                scheduleNext()
            }

            while try await group.next() != nil {
                try Task.checkCancellation()
                scheduleNext()
            }
        }
    }

    // MARK: - System libz Mid-Stream Raw DEFLATE Inflater

    /// Inflates compressed bytes from an in-memory `Data` buffer for one `PreloadPart`, writing
    /// verified bytes overlapping `[max(plainStart, package.image), plainEnd)` into `imageFD`.
    internal static func inflatePartFromData(
        partIndex: Int,
        part: PreloadPart,
        package: PreloadPackage,
        compressedData: Data,
        imageFD: Int32
    ) throws {
        var offset = 0
        try inflatePart(
            partIndex: partIndex,
            part: part,
            package: package,
            imageFD: imageFD,
            readCompressedChunk: { buffer in
                let remaining = compressedData.count - offset
                guard remaining > 0 else { return 0 }
                let count = min(remaining, buffer.count)
                compressedData.copyBytes(to: buffer, from: offset..<(offset + count))
                offset += count
                return count
            }
        )
    }

    /// Inflates compressed bytes streamed via `pread` from `sourceFD` starting at `sourceBaseOffset`.
    internal static func inflatePartFromFD(
        partIndex: Int,
        part: PreloadPart,
        package: PreloadPackage,
        sourceFD: Int32,
        sourceBaseOffset: Int64,
        imageFD: Int32,
        onCompressedConsumed: ((Int64) -> Void)?
    ) throws {
        var remaining = part.compressedLength
        var fileOffset = sourceBaseOffset
        try inflatePart(
            partIndex: partIndex,
            part: part,
            package: package,
            imageFD: imageFD,
            readCompressedChunk: { buffer in
                guard remaining > 0 else { return 0 }
                let want = Int(min(Int64(buffer.count), remaining))
                let got = try preadSome(fd: sourceFD, into: buffer, maxCount: want, offset: fileOffset)
                fileOffset += Int64(got)
                remaining -= Int64(got)
                if got > 0 {
                    onCompressedConsumed?(Int64(got))
                }
                return got
            }
        )
    }

    /// Core system `libz` raw-DEFLATE (`windowBits = -15`) inflater initialized with a 32 KiB
    /// all-zero preset dictionary so mid-stream DEFLATE blocks never fail with `Z_DATA_ERROR`.
    private static func inflatePart(
        partIndex: Int,
        part: PreloadPart,
        package: PreloadPackage,
        imageFD: Int32,
        readCompressedChunk: (UnsafeMutableBufferPointer<UInt8>) throws -> Int
    ) throws {
        var stream = z_stream()
        let initRC = inflateInit2_(
            &stream,
            -15,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initRC == Z_OK else {
            throw PreloadExtractionError.deflateFailed(
                partIndex: partIndex,
                code: initRC,
                detail: "inflateInit2(-15) failed"
            )
        }
        defer { _ = inflateEnd(&stream) }

        let zeroDict = [UInt8](repeating: 0, count: zeroDictionarySize)
        let dictRC = zeroDict.withUnsafeBufferPointer { dictBuf -> Int32 in
            inflateSetDictionary(&stream, dictBuf.baseAddress, uInt(dictBuf.count))
        }
        guard dictRC == Z_OK else {
            throw PreloadExtractionError.deflateFailed(
                partIndex: partIndex,
                code: dictRC,
                detail: "inflateSetDictionary(32 KiB zero window) failed"
            )
        }

        var inBuf = [UInt8](repeating: 0, count: inflateInputBufferSize)
        var outBuf = [UInt8](repeating: 0, count: inflateOutputBufferSize)

        var at = part.outOffset
        let writeStart = max(part.plainStart, package.image)

        while at < part.plainEnd {
            try Task.checkCancellation()

            let readCount = try inBuf.withUnsafeMutableBufferPointer { buf in
                try readCompressedChunk(buf)
            }
            if readCount == 0 {
                throw PreloadExtractionError.truncatedPart(
                    partIndex: partIndex,
                    expected: part.plainEnd - part.outOffset,
                    actual: at - part.outOffset
                )
            }

            try inBuf.withUnsafeMutableBufferPointer { inPtr in
                guard let inBase = inPtr.baseAddress else { return }
                stream.next_in = inBase
                stream.avail_in = uInt(readCount)

                try outBuf.withUnsafeMutableBufferPointer { outPtr in
                    guard let outBase = outPtr.baseAddress else { return }

                    while at < part.plainEnd {
                        let maxOut = Int(min(Int64(outPtr.count), part.plainEnd - at))
                        stream.next_out = outBase
                        stream.avail_out = uInt(maxOut)

                        let rc = inflate(&stream, Z_NO_FLUSH)
                        let produced = maxOut - Int(stream.avail_out)

                        if produced > 0 {
                            let producedEnd = at + Int64(produced)
                            if producedEnd > writeStart {
                                let skip = Int(max(0, writeStart - at))
                                let writeLen = produced - skip
                                let imageOffset = (at + Int64(skip)) - package.image
                                try pwriteAll(
                                    fd: imageFD,
                                    pointer: outBase.advanced(by: skip),
                                    count: writeLen,
                                    offset: imageOffset
                                )
                            }
                            at = producedEnd
                        }

                        if at >= part.plainEnd {
                            break
                        }

                        if rc == Z_OK {
                            if stream.avail_in == 0 && stream.avail_out > 0 {
                                break
                            }
                            continue
                        }
                        if rc == Z_BUF_ERROR {
                            if stream.avail_in == 0 {
                                break
                            }
                            throw PreloadExtractionError.deflateFailed(
                                partIndex: partIndex,
                                code: rc,
                                detail: "inflate stalled with \(stream.avail_in) bytes unconsumed"
                            )
                        }
                        if rc == Z_STREAM_END {
                            throw PreloadExtractionError.truncatedPart(
                                partIndex: partIndex,
                                expected: part.plainEnd - part.outOffset,
                                actual: at - part.outOffset
                            )
                        }

                        let msg = stream.msg.map { String(cString: $0) } ?? "corrupt deflate stream"
                        throw PreloadExtractionError.deflateFailed(
                            partIndex: partIndex,
                            code: rc,
                            detail: msg
                        )
                    }
                }
            }
        }
    }

    // MARK: - EROFS Unpack, Verification & Staging

    private static func unpackEROFSFolder(imageFD: Int32, fromDir: String, outDir: URL) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc: Int32 = fromDir.withCString { cFrom in
            outDir.path.withCString { cOut in
                macmony_erofs_unpack_dir(imageFD, cFrom, cOut, &errBuf, errBuf.count)
            }
        }
        guard rc == 0 else {
            let errText = errBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "unknown EROFS error" }
                return String(cString: base)
            }
            let detail = errText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw PreloadExtractionError.erofsUnpackFailed(
                detail.isEmpty ? "macmony_erofs_unpack_dir returned \(rc)" : detail
            )
        }
    }

    private static func verifyDirectoryContents(
        _ directory: URL,
        matching app: PreloadAppDescriptor
    ) throws -> [URL] {
        var verified: [URL] = []
        verified.reserveCapacity(app.files.count)

        for (filename, expectedSHA) in app.files.sorted(by: { $0.key < $1.key }) {
            let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
            var st = stat()
            guard Darwin.lstat(fileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw PreloadExtractionError.missingExtractedFile(filename)
            }
            let actualSHA = try sha256Hex(of: fileURL)
            guard actualSHA == expectedSHA else {
                throw PreloadExtractionError.checksumMismatch(
                    file: filename,
                    expected: expectedSHA,
                    actual: actualSHA
                )
            }
            verified.append(fileURL)
        }

        return verified
    }

    private static func stageVerifiedFiles(
        _ verifiedSourceURLs: [URL],
        into destinationDirectory: URL
    ) throws -> [URL] {
        let fm = FileManager.default
        let parent = destinationDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        // Stage into a sibling temporary directory first, then swap cleanly so destination never
        // contains partial or stale files if a failure occurs mid-copy.
        let stagingSibling = parent.appendingPathComponent(
            ".staging-\(destinationDirectory.lastPathComponent)-\(UUID().uuidString.prefix(8).lowercased())",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingSibling, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingSibling) }

        var stagedNames: [String] = []
        stagedNames.reserveCapacity(verifiedSourceURLs.count)

        for srcURL in verifiedSourceURLs {
            let filename = srcURL.lastPathComponent
            let dstURL = stagingSibling.appendingPathComponent(filename, isDirectory: false)
            do {
                try fm.moveItem(at: srcURL, to: dstURL)
            } catch {
                // Cross-volume fallback (e.g., /tmp APFS -> external drive).
                try fm.copyItem(at: srcURL, to: dstURL)
            }
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dstURL.path)
            stagedNames.append(filename)
        }

        if fm.fileExists(atPath: destinationDirectory.path) {
            try fm.removeItem(at: destinationDirectory)
        }
        try fm.moveItem(at: stagingSibling, to: destinationDirectory)

        return stagedNames.sorted().map { destinationDirectory.appendingPathComponent($0, isDirectory: false) }
    }

    // MARK: - Disk Space & POSIX Helpers

    internal static func verifyFreeDiskSpace(
        requiredBytes: Int64,
        destinationDirectory: URL,
        temporaryDirectory: URL
    ) throws {
        guard requiredBytes > 0 else { return }

        if let dstAvailable = availableVolumeBytes(for: destinationDirectory),
           dstAvailable < requiredBytes
        {
            throw PreloadExtractionError.insufficientDiskSpace(
                availableBytes: dstAvailable,
                requiredBytes: requiredBytes
            )
        }

        if let tmpAvailable = availableVolumeBytes(for: temporaryDirectory),
           tmpAvailable < requiredBytes
        {
            throw PreloadExtractionError.insufficientDiskSpace(
                availableBytes: tmpAvailable,
                requiredBytes: requiredBytes
            )
        }
    }

    internal static func availableVolumeBytes(for url: URL) -> Int64? {
        let fm = FileManager.default
        var probe = url.standardizedFileURL
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        if let values = try? probe.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        ) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let standard = values.volumeAvailableCapacity, standard > 0 {
                return Int64(standard)
            }
        }
        var statBuf = Darwin.statfs()
        if statfs(probe.path, &statBuf) == 0 {
            let (bytes, overflow) = Int64(statBuf.f_bavail).multipliedReportingOverflow(
                by: Int64(statBuf.f_bsize)
            )
            return overflow ? Int64.max : bytes
        }
        return nil
    }

    internal struct ContentRange: Equatable, Sendable {
        let start: Int64
        let end: Int64
        let total: Int64
    }

    /// Parses `Content-Range: bytes <start>-<end>/<total>`.
    internal static func parseContentRange(_ header: String) -> ContentRange? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let slashParts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard slashParts.count == 2,
              let total = Int64(slashParts[1]), total > 0
        else {
            return nil
        }
        let dashParts = slashParts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard dashParts.count == 2,
              let start = Int64(dashParts[0]), start >= 0,
              let end = Int64(dashParts[1]), end >= start,
              end < total
        else {
            return nil
        }
        return ContentRange(start: start, end: end, total: total)
    }

    private static func normalizedETag(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func sidecarDataURL(bundle: String, partIndex: Int, in directory: URL) -> URL {
        directory.appendingPathComponent("\(bundle).part\(partIndex).z.part", isDirectory: false)
    }

    private static func sidecarMetaURL(bundle: String, partIndex: Int, in directory: URL) -> URL {
        directory.appendingPathComponent("\(bundle).part\(partIndex).z.meta", isDirectory: false)
    }

    private static func pwriteAll(fd: Int32, data: Data, offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            try pwriteAll(fd: fd, pointer: base, count: raw.count, offset: offset)
        }
    }

    private static func pwriteAll(
        fd: Int32,
        pointer: UnsafeRawPointer,
        count: Int,
        offset: Int64
    ) throws {
        var written = 0
        while written < count {
            let n = Darwin.pwrite(
                fd,
                pointer.advanced(by: written),
                count - written,
                off_t(offset + Int64(written))
            )
            if n < 0 {
                if errno == EINTR { continue }
                throw PreloadExtractionError.ioError("pwrite failed at offset \(offset + Int64(written)): \(posixError(errno))")
            }
            if n == 0 {
                throw PreloadExtractionError.ioError("Short pwrite (0 bytes) at offset \(offset + Int64(written))")
            }
            written += n
        }
    }

    private static func preadSome(
        fd: Int32,
        into buffer: UnsafeMutableBufferPointer<UInt8>,
        maxCount: Int,
        offset: Int64
    ) throws -> Int {
        guard let base = buffer.baseAddress, maxCount > 0 else { return 0 }
        while true {
            let n = Darwin.pread(fd, base, maxCount, off_t(offset))
            if n < 0 {
                if errno == EINTR { continue }
                throw PreloadExtractionError.ioError("pread failed at offset \(offset): \(posixError(errno))")
            }
            return n
        }
    }

    private static func posixError(_ code: Int32) -> String {
        String(cString: Darwin.strerror(code))
    }

    private static func mapTransportError(_ error: Error) -> PreloadExtractionError {
        if let extraction = error as? PreloadExtractionError {
            return extraction
        }
        if error is CancellationError {
            return .cancelled
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return .cancelled
        }
        return .networkError(error.localizedDescription)
    }

    // MARK: - Internal Concurrency Helpers

    private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
            task.cancel()
        }
    }

    private final class NoRedirectTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _rejectedRedirect: (url: String, location: String?)?

        var rejectedRedirect: (url: String, location: String?)? {
            lock.withLock { _rejectedRedirect }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let sourceURL = task.originalRequest?.url?.absoluteString ?? response.url?.absoluteString ?? ""
            let location = response.value(forHTTPHeaderField: "Location") ?? request.url?.absoluteString
            lock.withLock {
                _rejectedRedirect = (sourceURL, location)
            }
            completionHandler(nil)
            task.cancel()
        }
    }

    private final class PartMetadataRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private let metaURL: URL
        private var metadata: PartSidecarMetadata
        private var completedSet: Set<Int>

        init(metaURL: URL, metadata: PartSidecarMetadata) {
            self.metaURL = metaURL
            self.metadata = metadata
            self.completedSet = Set(metadata.completedChunks)
        }

        func markCompleted(_ chunkIndex: Int) {
            lock.withLock {
                completedSet.insert(chunkIndex)
                metadata.completedChunks = completedSet.sorted()
                if let encoded = try? JSONEncoder().encode(metadata) {
                    try? encoded.write(to: metaURL, options: .atomic)
                }
            }
        }
    }

    private final class ProgressTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let totalBytes: Int64
        private let onProgress: (@Sendable (PreloadFetchProgress) -> Void)?
        private var completedBytes: Int64 = 0
        private var lastSampleTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        private var lastSampleBytes: Int64 = 0
        private var smoothedSpeed: Double = 0
        private var lastEmitTime: CFAbsoluteTime = 0

        init(totalBytes: Int64, onProgress: (@Sendable (PreloadFetchProgress) -> Void)?) {
            self.totalBytes = totalBytes
            self.onProgress = onProgress
        }

        func advance(by delta: Int64, phase: PreloadFetchProgress.Phase) {
            guard delta > 0 else { return }
            let payload: PreloadFetchProgress?
            lock.lock()
            completedBytes = min(totalBytes, completedBytes + delta)
            let now = CFAbsoluteTimeGetCurrent()
            let dt = now - lastSampleTime
            if dt >= 0.25 {
                let instant = Double(completedBytes - lastSampleBytes) / dt
                smoothedSpeed = smoothedSpeed == 0 ? instant : (smoothedSpeed * 0.7 + instant * 0.3)
                lastSampleTime = now
                lastSampleBytes = completedBytes
            }
            if now - lastEmitTime >= 0.1 || completedBytes >= totalBytes {
                lastEmitTime = now
                payload = PreloadFetchProgress(
                    phase: phase,
                    bytesCompleted: completedBytes,
                    totalBytes: totalBytes,
                    bytesPerSecond: smoothedSpeed
                )
            } else {
                payload = nil
            }
            lock.unlock()

            if let payload {
                onProgress?(payload)
            }
        }

        func emit(phase: PreloadFetchProgress.Phase, completed: Int64, force: Bool) {
            let payload: PreloadFetchProgress
            lock.lock()
            completedBytes = min(totalBytes, completed)
            if force {
                lastEmitTime = CFAbsoluteTimeGetCurrent()
            }
            payload = PreloadFetchProgress(
                phase: phase,
                bytesCompleted: completedBytes,
                totalBytes: totalBytes,
                bytesPerSecond: smoothedSpeed
            )
            lock.unlock()
            onProgress?(payload)
        }

        func emitCurrent(phase: PreloadFetchProgress.Phase) {
            let payload: PreloadFetchProgress
            lock.lock()
            payload = PreloadFetchProgress(
                phase: phase,
                bytesCompleted: completedBytes,
                totalBytes: totalBytes,
                bytesPerSecond: smoothedSpeed
            )
            lock.unlock()
            onProgress?(payload)
        }
    }
}
