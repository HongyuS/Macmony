import Compression
import Darwin
import Foundation

/// Official Huawei HOTA firmware package descriptor.
public struct FirmwareOffer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let model: String
    public let url: URL
    public let expectedBytes: Int64

    public init(
        id: String,
        name: String,
        version: String,
        model: String,
        url: URL,
        expectedBytes: Int64
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.model = model
        self.url = url
        self.expectedBytes = expectedBytes
    }

    /// MateBook Pro HarmonyOS 7 PC (`HAD-W24`, `7.0.0.105 SP10`) official HOTA full package.
    public static let matebookProDefault = FirmwareOffer(
        id: "matebook-7.0.0.105",
        name: "MateBook Pro",
        version: "7.0.0.105 SP10",
        model: "HAD-W24",
        url: URL(string: "https://update.dbankcdn.com/download/data/pub_13/HWHOTA_hota_900_9/b3/v3/1T3Rl5lJSrmu4ysms3HOZw/full/update_full_base.zip")!,
        expectedBytes: 11_960_779_168
    )
}

/// Metadata extracted by inspecting a local HarmonyOS HOTA `.zip` package.
public struct InspectedFirmwareZip: Equatable, Sendable {
    public let url: URL
    public let model: String
    public let version: String
    public let versionCode: String
    public let fileSizeBytes: Int64
    public let updateBinSizeBytes: Int64

    public init(
        url: URL,
        model: String,
        version: String,
        versionCode: String,
        fileSizeBytes: Int64,
        updateBinSizeBytes: Int64
    ) {
        self.url = url
        self.model = model
        self.version = version
        self.versionCode = versionCode
        self.fileSizeBytes = fileSizeBytes
        self.updateBinSizeBytes = updateBinSizeBytes
    }
}

/// Live download telemetry emitted while fetching a firmware package.
public struct FirmwareDownloadProgress: Equatable, Sendable {
    public let bytesDownloaded: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double
    public let etaSeconds: Double?

    public init(
        bytesDownloaded: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double,
        etaSeconds: Double?
    ) {
        self.bytesDownloaded = bytesDownloaded
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.etaSeconds = etaSeconds
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(bytesDownloaded) / Double(totalBytes)))
    }
}

/// Typed firmware validation, inspection, and download errors.
public enum FirmwareError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case disallowedHost(String)
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case httpError(Int)
    case sizeMismatch(expected: Int64, actual: Int64)
    case invalidArchive(String)
    case cancelled
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid firmware URL. Provide a valid HTTPS Huawei HOTA download link without credentials or custom ports."
        case .disallowedHost(let host):
            return "Download host '\(host)' is not an official Huawei HOTA domain."
        case .insufficientDiskSpace(let available, let required):
            let availGB = String(format: "%.1f", Double(available) / 1_000_000_000.0)
            let reqGB = String(format: "%.1f", Double(required) / 1_000_000_000.0)
            return "Insufficient disk space (\(availGB) GB available, \(reqGB) GB required)."
        case .httpError(let status):
            return "Firmware server returned HTTP \(status)."
        case .sizeMismatch(let expected, let actual):
            return "Downloaded firmware size mismatch (expected \(expected) bytes, got \(actual) bytes)."
        case .invalidArchive(let detail):
            return "Invalid HarmonyOS firmware archive: \(detail)"
        case .cancelled:
            return "Firmware download was cancelled."
        case .networkError(let detail):
            return "Firmware download failed: \(detail)"
        }
    }
}

/// Native resumable HTTPS HOTA firmware downloader and pure-Swift ZIP64 archive inspector.
public final class FirmwareDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let allowedHOTAHosts = [
        "dbankcdn.com",
        "dbankcdn.cn",
        "hicloud.com",
        "huawei.com",
    ]
    private static let maxCentralDirectoryBytes: UInt64 = 4 * 1024 * 1024
    private static let maxCentralDirectoryEntries: UInt64 = 4096
    private static let maxPackageInfoUnpackedBytes: Int = 256 * 1024

    private enum StopIntent {
        case none
        case pause
        case cancel
    }

    private struct ActiveDownload {
        let destinationURL: URL
        let partURL: URL
        let expectedBytes: Int64?
        let initialOffset: Int64
        var bytesDownloaded: Int64
        var totalBytes: Int64
        var fileHandle: FileHandle?
        var session: URLSession?
        var task: URLSessionDataTask?
        var onProgress: @Sendable (FirmwareDownloadProgress) -> Void
        var continuation: CheckedContinuation<URL, Error>?
        var stopIntent: StopIntent = .none
        var failureOverride: FirmwareError?
        var removePartOnFailure: Bool = false
        var lastSampleTime: CFAbsoluteTime
        var lastSampleBytes: Int64
        var smoothedBytesPerSecond: Double = 0.0
        var lastProgressEmitTime: CFAbsoluteTime = 0.0
    }

    private let sessionConfigurationTemplate: URLSessionConfiguration
    private let delegateQueue: OperationQueue
    private let lock = NSLock()
    private var active: ActiveDownload?

    public override convenience init() {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 12
        self.init(sessionConfiguration: config)
    }

    public init(sessionConfiguration: URLSessionConfiguration) {
        self.sessionConfigurationTemplate = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? sessionConfiguration
        let queue = OperationQueue()
        queue.name = "org.macmony.vmm.firmware-downloader"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        self.delegateQueue = queue
        super.init()
    }

    // MARK: - Static Validation & Inspection

    /// Validates that `raw` is a clean HTTPS URL targeting an official Huawei HOTA host,
    /// rejecting embedded credentials, non-HTTPS schemes, and custom ports.
    public static func validateHOTAURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty
        else {
            throw FirmwareError.invalidURL
        }

        let isAllowedHost = allowedHOTAHosts.contains { allowed in
            rawHost == allowed || rawHost.hasSuffix(".\(allowed)")
        }
        guard isAllowedHost else {
            throw FirmwareError.disallowedHost(rawHost)
        }

        var normalized = components
        normalized.scheme = "https"
        normalized.host = rawHost
        guard let finalURL = normalized.url else {
            throw FirmwareError.invalidURL
        }
        return finalURL
    }

    /// Parses a local ZIP / ZIP64 HOTA archive without invoking external tools, verifying that
    /// `update.bin` is present (DEFLATE) and extracting model/version metadata from
    /// `package_info` or `packageinfo.mbn` via Apple's `Compression` (`COMPRESSION_ZLIB`).
    public static func inspectLocalZip(at url: URL) throws -> InspectedFirmwareZip {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw FirmwareError.invalidArchive("File does not exist or is a directory: \(url.lastPathComponent)")
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw FirmwareError.invalidArchive("Unable to open archive: \(error.localizedDescription)")
        }
        defer { try? handle.close() }

        var st = stat()
        guard Darwin.fstat(handle.fileDescriptor, &st) == 0, st.st_size >= 22 else {
            throw FirmwareError.invalidArchive("File too small to be a valid ZIP archive")
        }
        let fileSize = UInt64(st.st_size)

        let tailLen = Int(min(fileSize, 70_000))
        let tail = try readExact(handle: handle, offset: fileSize - UInt64(tailLen), count: tailLen)

        var eocdPos: Int?
        for i in stride(from: tailLen - 22, through: 0, by: -1) {
            if u32LE(tail, i) == 0x0605_4B50 {
                let commentLen = Int(u16LE(tail, i + 20))
                if i + 22 + commentLen == tailLen {
                    eocdPos = i
                    break
                }
            }
        }
        guard let eocd = eocdPos else {
            throw FirmwareError.invalidArchive("Not a valid ZIP archive (EOCD signature not found)")
        }

        var entryCount = UInt64(u16LE(tail, eocd + 10))
        var cdSize = UInt64(u32LE(tail, eocd + 12))
        var cdOffset = UInt64(u32LE(tail, eocd + 16))

        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocd >= 20, u32LE(tail, eocd - 20) == 0x0706_4B50 else {
                throw FirmwareError.invalidArchive("ZIP64 EOCD locator missing")
            }
            let z64Offset = u64LE(tail, eocd - 12)
            guard z64Offset <= fileSize, fileSize - z64Offset >= 56 else {
                throw FirmwareError.invalidArchive("ZIP64 EOCD record offset out of range")
            }
            let z64 = try readExact(handle: handle, offset: z64Offset, count: 56)
            guard u32LE(z64, 0) == 0x0606_4B50 else {
                throw FirmwareError.invalidArchive("ZIP64 EOCD record signature invalid")
            }
            entryCount = u64LE(z64, 32)
            cdSize = u64LE(z64, 40)
            cdOffset = u64LE(z64, 48)
        }

        guard cdSize <= maxCentralDirectoryBytes,
              entryCount <= maxCentralDirectoryEntries,
              cdOffset <= fileSize,
              cdSize <= fileSize - cdOffset
        else {
            throw FirmwareError.invalidArchive("ZIP central directory bounds are out of range")
        }

        let cd = try readExact(handle: handle, offset: cdOffset, count: Int(cdSize))
        var pos = 0
        var infoText = ""
        var updateBinSize: UInt64?

        for _ in 0..<entryCount {
            guard pos + 46 <= cd.count, u32LE(cd, pos) == 0x0201_4B50 else {
                throw FirmwareError.invalidArchive("Damaged ZIP central directory entry")
            }
            let method = u16LE(cd, pos + 10)
            var packed = UInt64(u32LE(cd, pos + 20))
            var plain = UInt64(u32LE(cd, pos + 24))
            let nameLen = Int(u16LE(cd, pos + 28))
            let extraLen = Int(u16LE(cd, pos + 30))
            let commentLen = Int(u16LE(cd, pos + 32))
            var localOff = UInt64(u32LE(cd, pos + 42))

            let nameStart = pos + 46
            let exStart = nameStart + nameLen
            let exEnd = exStart + extraLen
            let nextPos = exEnd + commentLen
            guard nextPos <= cd.count else {
                throw FirmwareError.invalidArchive("ZIP central directory entry exceeds bounds")
            }

            let name = String(decoding: cd[nameStart..<exStart], as: UTF8.self)

            var exPos = exStart
            while exPos + 4 <= exEnd {
                let exID = u16LE(cd, exPos)
                let exSize = Int(u16LE(cd, exPos + 2))
                let fieldStart = exPos + 4
                let fieldEnd = fieldStart + exSize
                guard fieldEnd <= exEnd else { break }

                if exID == 0x0001 {
                    var q = fieldStart
                    if plain == 0xFFFF_FFFF {
                        guard q + 8 <= fieldEnd else {
                            throw FirmwareError.invalidArchive("Truncated ZIP64 uncompressed size extra field")
                        }
                        plain = u64LE(cd, q)
                        q += 8
                    }
                    if packed == 0xFFFF_FFFF {
                        guard q + 8 <= fieldEnd else {
                            throw FirmwareError.invalidArchive("Truncated ZIP64 compressed size extra field")
                        }
                        packed = u64LE(cd, q)
                        q += 8
                    }
                    if localOff == 0xFFFF_FFFF {
                        guard q + 8 <= fieldEnd else {
                            throw FirmwareError.invalidArchive("Truncated ZIP64 local offset extra field")
                        }
                        localOff = u64LE(cd, q)
                        q += 8
                    }
                }
                exPos = fieldEnd
            }
            pos = nextPos

            if name == "update.bin" || name == "package_info" || name == "packageinfo.mbn" {
                guard localOff <= fileSize, fileSize - localOff >= 30 else {
                    throw FirmwareError.invalidArchive("Local file header offset out of range for \(name)")
                }
                let lh = try readExact(handle: handle, offset: localOff, count: 30)
                guard u32LE(lh, 0) == 0x0403_4B50 else {
                    throw FirmwareError.invalidArchive("Damaged local file header for \(name)")
                }
                let lhNameLen = UInt64(u16LE(lh, 26))
                let lhExtraLen = UInt64(u16LE(lh, 28))
                let bodyOffset = localOff + 30 + lhNameLen + lhExtraLen
                guard bodyOffset <= fileSize, packed <= fileSize - bodyOffset else {
                    throw FirmwareError.invalidArchive("ZIP entry \(name) extends past EOF")
                }

                if name == "update.bin" {
                    guard method == 8 else {
                        throw FirmwareError.invalidArchive("Unsupported compression method \(method) for update.bin (expected DEFLATE)")
                    }
                    updateBinSize = plain
                } else if infoText.isEmpty && packed < 65_536 {
                    let raw = try readExact(handle: handle, offset: bodyOffset, count: Int(packed))
                    if method == 0 {
                        infoText = String(decoding: raw, as: UTF8.self)
                    } else if method == 8 {
                        let inflated = try inflateRawDeflate(raw, maxOutputBytes: maxPackageInfoUnpackedBytes)
                        infoText = String(decoding: inflated, as: UTF8.self)
                    }
                }
            }
        }

        guard let resolvedUpdateBinSize = updateBinSize else {
            throw FirmwareError.invalidArchive("ZIP does not contain update.bin (not a full HOTA package)")
        }

        let kv = parseSettingsKV(infoText)
        let versionCode = kv["versionCode"] ?? ""
        return InspectedFirmwareZip(
            url: url,
            model: kv["deviceModel"] ?? "",
            version: formatVersionCode(versionCode),
            versionCode: versionCode,
            fileSizeBytes: Int64(min(fileSize, UInt64(Int64.max))),
            updateBinSizeBytes: Int64(min(resolvedUpdateBinSize, UInt64(Int64.max)))
        )
    }

    /// Returns available disk space in bytes on the volume containing `url` (walking upward if `url`
    /// does not yet exist).
    public static func availableDiskSpaceBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        var probe = url.standardizedFileURL
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path {
                break
            }
            probe = parent
        }

        if let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let standard = values.volumeAvailableCapacity {
                return Int64(standard)
            }
        }

        if let attrs = try? fm.attributesOfFileSystem(forPath: probe.path),
           let free = attrs[.systemFreeSize] as? NSNumber
        {
            return free.int64Value
        }
        return 0
    }

    // MARK: - Resumable Download Lifecycle

    /// Downloads `url` into `destinationURL` using a resumable `.part` sidecar file and HTTP
    /// `Range: bytes=<offset>-` / `206 Partial Content`.
    ///
    /// - If `destinationURL` already exists and matches `expectedBytes`, returns immediately.
    /// - On completion, atomically renames `.part` into `destinationURL`.
    /// - `pause()` stops the transfer while preserving `.part` for seamless resume.
    /// - `cancel()` stops the transfer and deletes `.part`.
    public func download(
        url: URL,
        expectedBytes: Int64?,
        destinationURL: URL,
        onProgress: @escaping @Sendable (FirmwareDownloadProgress) -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let dest = destinationURL.standardizedFileURL
        let partURL = dest.appendingPathExtension("part")

        if let expected = expectedBytes,
           expected > 0,
           let existingSize = fileSizeBytes(at: dest),
           existingSize == expected
        {
            onProgress(FirmwareDownloadProgress(
                bytesDownloaded: expected,
                totalBytes: expected,
                bytesPerSecond: 0,
                etaSeconds: 0
            ))
            return dest
        }

        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        var existingOffset = fileSizeBytes(at: partURL) ?? 0
        if let expected = expectedBytes, expected > 0 {
            if existingOffset > expected {
                try? fm.removeItem(at: partURL)
                existingOffset = 0
            } else if existingOffset == expected {
                try atomicPromote(partURL: partURL, to: dest)
                onProgress(FirmwareDownloadProgress(
                    bytesDownloaded: expected,
                    totalBytes: expected,
                    bytesPerSecond: 0,
                    etaSeconds: 0
                ))
                return dest
            }
        }

        if let expected = expectedBytes, expected > 0 {
            let remaining = max(Int64(0), expected - existingOffset)
            let available = Self.availableDiskSpaceBytes(at: dest.deletingLastPathComponent())
            if remaining > 0 && available < remaining {
                throw FirmwareError.insufficientDiskSpace(availableBytes: available, requiredBytes: remaining)
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.lock.lock()
                guard self.active == nil else {
                    self.lock.unlock()
                    continuation.resume(throwing: FirmwareError.networkError("A firmware download is already in progress"))
                    return
                }
                if Task.isCancelled {
                    self.lock.unlock()
                    continuation.resume(throwing: FirmwareError.cancelled)
                    return
                }

                let now = CFAbsoluteTimeGetCurrent()
                var request = URLRequest(url: url)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if existingOffset > 0 {
                    request.setValue("bytes=\(existingOffset)-", forHTTPHeaderField: "Range")
                }

                let sessionConfig = (self.sessionConfigurationTemplate.copy() as? URLSessionConfiguration)
                    ?? self.sessionConfigurationTemplate
                let session = URLSession(configuration: sessionConfig, delegate: self, delegateQueue: self.delegateQueue)
                let task = session.dataTask(with: request)

                self.active = ActiveDownload(
                    destinationURL: dest,
                    partURL: partURL,
                    expectedBytes: expectedBytes,
                    initialOffset: existingOffset,
                    bytesDownloaded: existingOffset,
                    totalBytes: expectedBytes ?? 0,
                    fileHandle: nil,
                    session: session,
                    task: task,
                    onProgress: onProgress,
                    continuation: continuation,
                    stopIntent: .none,
                    failureOverride: nil,
                    lastSampleTime: now,
                    lastSampleBytes: existingOffset,
                    smoothedBytesPerSecond: 0,
                    lastProgressEmitTime: 0
                )
                self.lock.unlock()

                if existingOffset > 0, let expected = expectedBytes, expected > 0 {
                    onProgress(FirmwareDownloadProgress(
                        bytesDownloaded: existingOffset,
                        totalBytes: expected,
                        bytesPerSecond: 0,
                        etaSeconds: nil
                    ))
                }
                task.resume()
            }
        } onCancel: {
            self.pause()
        }
    }

    /// Pauses the active download while preserving the `.part` file on disk so a subsequent
    /// `download(...)` resumes via HTTP `Range`.
    public func pause() {
        lock.lock()
        guard var current = active, current.stopIntent == .none else {
            lock.unlock()
            return
        }
        current.stopIntent = .pause
        let task = current.task
        active = current
        lock.unlock()
        task?.cancel()
    }

    /// Cancels the active download and removes the incomplete `.part` file.
    public func cancel() {
        lock.lock()
        guard var current = active else {
            lock.unlock()
            return
        }
        current.stopIntent = .cancel
        let task = current.task
        active = current
        lock.unlock()
        task?.cancel()
    }

    // MARK: - URLSessionDataDelegate

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            failActive(.networkError("Non-HTTP response received"))
            completionHandler(.cancel)
            return
        }

        lock.lock()
        guard var current = active, current.task === dataTask else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        let status = http.statusCode
        let contentLength = http.expectedContentLength
        let contentRangeHeader = http.value(forHTTPHeaderField: "Content-Range")
        var writeOffset: Int64 = 0
        var resolvedTotal: Int64 = current.expectedBytes ?? 0

        if current.initialOffset > 0 {
            if status == 206 {
                guard let rangeHeader = contentRangeHeader,
                      let parsedRange = Self.parseContentRange(rangeHeader),
                      parsedRange.start == current.initialOffset
                else {
                    current.failureOverride = .networkError(
                        "Server returned missing or mismatched Content-Range for partial resume: \(contentRangeHeader ?? "<missing>")"
                    )
                    active = current
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
                if let total = parsedRange.total {
                    resolvedTotal = total
                } else if contentLength > 0 {
                    resolvedTotal = current.initialOffset + contentLength
                }
                writeOffset = current.initialOffset
            } else if status == 200 {
                // Server ignored Range header; restart cleanly from byte 0.
                writeOffset = 0
                if contentLength > 0 {
                    resolvedTotal = contentLength
                }
            } else if status == 416 {
                // Stale or oversized `.part` file: remove it so the next retry restarts cleanly from byte 0.
                current.removePartOnFailure = true
                current.failureOverride = .httpError(status)
                active = current
                lock.unlock()
                completionHandler(.cancel)
                return
            } else {
                current.failureOverride = .httpError(status)
                active = current
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        } else {
            guard status == 200 || status == 206 else {
                current.failureOverride = .httpError(status)
                active = current
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            writeOffset = 0
            if status == 206 {
                guard let rangeHeader = contentRangeHeader,
                      let parsedRange = Self.parseContentRange(rangeHeader),
                      parsedRange.start == 0
                else {
                    current.failureOverride = .networkError(
                        "Server returned invalid Content-Range for initial download: \(contentRangeHeader ?? "<missing>")"
                    )
                    active = current
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
                if let total = parsedRange.total {
                    resolvedTotal = total
                } else if contentLength > 0 {
                    resolvedTotal = contentLength
                }
            } else if contentLength > 0 {
                resolvedTotal = contentLength
            }
        }

        if let expected = current.expectedBytes, expected > 0, resolvedTotal > 0, resolvedTotal != expected {
            current.failureOverride = .sizeMismatch(expected: expected, actual: resolvedTotal)
            active = current
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        if resolvedTotal > 0 {
            let remaining = max(Int64(0), resolvedTotal - writeOffset)
            let available = Self.availableDiskSpaceBytes(at: current.destinationURL.deletingLastPathComponent())
            if remaining > 0 && available < remaining {
                current.failureOverride = .insufficientDiskSpace(availableBytes: available, requiredBytes: remaining)
                active = current
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        }

        do {
            let fh = try openPartFileForWriting(at: current.partURL, offset: writeOffset)
            current.fileHandle = fh
            current.bytesDownloaded = writeOffset
            current.lastSampleBytes = writeOffset
            current.lastSampleTime = CFAbsoluteTimeGetCurrent()
            current.totalBytes = resolvedTotal
            active = current
            lock.unlock()
            completionHandler(.allow)
        } catch {
            current.failureOverride = .networkError("Unable to open partial download file: \(error.localizedDescription)")
            active = current
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var current = active, current.task === dataTask, let fh = current.fileHandle else {
            lock.unlock()
            return
        }

        do {
            try fh.write(contentsOf: data)
        } catch {
            current.failureOverride = .networkError("Failed writing download data: \(error.localizedDescription)")
            let task = current.task
            active = current
            lock.unlock()
            task?.cancel()
            return
        }

        current.bytesDownloaded += Int64(data.count)
        let now = CFAbsoluteTimeGetCurrent()
        let sampleDT = now - current.lastSampleTime
        if sampleDT >= 0.25 {
            let instantRate = Double(current.bytesDownloaded - current.lastSampleBytes) / sampleDT
            if current.smoothedBytesPerSecond <= 0 {
                current.smoothedBytesPerSecond = instantRate
            } else {
                current.smoothedBytesPerSecond = 0.25 * instantRate + 0.75 * current.smoothedBytesPerSecond
            }
            current.lastSampleTime = now
            current.lastSampleBytes = current.bytesDownloaded
        }

        var progressToEmit: FirmwareDownloadProgress?
        let emitDT = now - current.lastProgressEmitTime
        if emitDT >= 0.1 || (current.totalBytes > 0 && current.bytesDownloaded >= current.totalBytes) {
            current.lastProgressEmitTime = now
            let eta: Double?
            if current.totalBytes > 0 {
                let remaining = max(Int64(0), current.totalBytes - current.bytesDownloaded)
                if remaining == 0 {
                    eta = 0
                } else if current.smoothedBytesPerSecond > 1.0 {
                    eta = Double(remaining) / current.smoothedBytesPerSecond
                } else {
                    eta = nil
                }
            } else {
                eta = nil
            }
            progressToEmit = FirmwareDownloadProgress(
                bytesDownloaded: current.bytesDownloaded,
                totalBytes: current.totalBytes,
                bytesPerSecond: current.smoothedBytesPerSecond,
                etaSeconds: eta
            )
        }

        let callback = current.onProgress
        active = current
        lock.unlock()

        if let progressToEmit {
            callback(progressToEmit)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard var current = active, current.task === task else {
            lock.unlock()
            session.finishTasksAndInvalidate()
            return
        }
        let continuation = current.continuation
        current.continuation = nil
        let fh = current.fileHandle
        current.fileHandle = nil
        let partURL = current.partURL
        let destURL = current.destinationURL
        let expectedBytes = current.expectedBytes
        let bytesDownloaded = current.bytesDownloaded
        let totalBytes = current.totalBytes
        let smoothedRate = current.smoothedBytesPerSecond
        let stopIntent = current.stopIntent
        let failureOverride = current.failureOverride
        let removePartOnFailure = current.removePartOnFailure
        let onProgress = current.onProgress
        active = nil
        lock.unlock()

        try? fh?.synchronize()
        try? fh?.close()
        session.finishTasksAndInvalidate()

        guard let continuation else { return }

        if let overrideError = failureOverride {
            if removePartOnFailure {
                try? FileManager.default.removeItem(at: partURL)
            }
            continuation.resume(throwing: overrideError)
            return
        }

        switch stopIntent {
        case .pause:
            continuation.resume(throwing: FirmwareError.cancelled)
            return
        case .cancel:
            try? FileManager.default.removeItem(at: partURL)
            continuation.resume(throwing: FirmwareError.cancelled)
            return
        case .none:
            break
        }

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                continuation.resume(throwing: FirmwareError.cancelled)
            } else {
                continuation.resume(throwing: FirmwareError.networkError(error.localizedDescription))
            }
            return
        }

        guard bytesDownloaded > 0 else {
            try? FileManager.default.removeItem(at: partURL)
            continuation.resume(throwing: FirmwareError.networkError("Server returned an empty (0-byte) firmware response"))
            return
        }

        if let expected = expectedBytes, expected > 0, bytesDownloaded != expected {
            continuation.resume(throwing: FirmwareError.sizeMismatch(expected: expected, actual: bytesDownloaded))
            return
        }
        if totalBytes > 0 && bytesDownloaded != totalBytes {
            continuation.resume(throwing: FirmwareError.sizeMismatch(expected: totalBytes, actual: bytesDownloaded))
            return
        }

        do {
            try atomicPromote(partURL: partURL, to: destURL)
            onProgress(FirmwareDownloadProgress(
                bytesDownloaded: bytesDownloaded,
                totalBytes: max(totalBytes, bytesDownloaded),
                bytesPerSecond: smoothedRate,
                etaSeconds: 0
            ))
            continuation.resume(returning: destURL)
        } catch {
            continuation.resume(throwing: FirmwareError.networkError("Failed finalizing downloaded file: \(error.localizedDescription)"))
        }
    }

    // MARK: - Private Helpers

    private func failActive(_ err: FirmwareError) {
        lock.lock()
        active?.failureOverride = err
        lock.unlock()
    }

    private func fileSizeBytes(at url: URL) -> Int64? {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        return Int64(st.st_size)
    }

    private func openPartFileForWriting(at partURL: URL, offset: Int64) throws -> FileHandle {
        let fm = FileManager.default
        if !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
        }
        let fh = try FileHandle(forUpdating: partURL)
        if offset == 0 {
            try fh.truncate(atOffset: 0)
            try fh.seek(toOffset: 0)
        } else {
            try fh.seek(toOffset: UInt64(offset))
        }
        return fh
    }

    private func atomicPromote(partURL: URL, to destinationURL: URL) throws {
        if Darwin.rename(partURL.path, destinationURL.path) != 0 {
            let err = errno
            throw FirmwareError.networkError("Atomic rename failed: \(String(cString: strerror(err)))")
        }
    }

    private static func parseContentRange(_ header: String) -> (start: Int64, end: Int64, total: Int64?)? {
        // Expected format: "bytes <start>-<end>/<total|*>"
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = rest.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let rangeParts = parts[0].split(separator: "-", maxSplits: 1)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0]),
              let end = Int64(rangeParts[1]),
              start >= 0, end >= start
        else {
            return nil
        }
        let totalStr = String(parts[1])
        let total = (totalStr == "*") ? nil : Int64(totalStr)
        return (start, end, total)
    }

    private static func formatVersionCode(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 8, trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber) {
            let chars = Array(trimmed)
            let major = Int(String(chars[1...2])) ?? 0
            let minor = Int(String(chars[3])) ?? 0
            let patch = Int(String(chars[4])) ?? 0
            let build = Int(String(chars[5...7])) ?? 0
            return "\(major).\(minor).\(patch).\(build)"
        }
        return trimmed
    }

    private static func parseSettingsKV(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let eqIdx = trimmed.firstIndex(of: "=")
            else {
                continue
            }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            out[key] = value
        }
        return out
    }

    private static func readExact(handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        guard count >= 0 else {
            throw FirmwareError.invalidArchive("Negative read length")
        }
        if count == 0 { return Data() }
        do {
            try handle.seek(toOffset: offset)
        } catch {
            throw FirmwareError.invalidArchive("Seek failed at offset \(offset): \(error.localizedDescription)")
        }
        var accumulated = Data()
        accumulated.reserveCapacity(count)
        while accumulated.count < count {
            guard let piece = try? handle.read(upToCount: count - accumulated.count), !piece.isEmpty else {
                break
            }
            accumulated.append(piece)
        }
        guard accumulated.count == count else {
            throw FirmwareError.invalidArchive("Unexpected EOF at offset \(offset) (wanted \(count), got \(accumulated.count))")
        }
        return accumulated
    }

    private static func inflateRawDeflate(_ compressed: Data, maxOutputBytes: Int) throws -> Data {
        if compressed.isEmpty { return Data() }
        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPtr),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw FirmwareError.invalidArchive("Failed to initialize DEFLATE decoder")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkCap = 16 * 1024
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkCap)
        defer { outBuf.deallocate() }

        var result = Data()
        try compressed.withUnsafeBytes { rawBuf in
            let base = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
            stream.src_ptr = base
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = outBuf
                stream.dst_size = chunkCap
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkCap - stream.dst_size
                if produced > 0 {
                    if result.count + produced > maxOutputBytes {
                        throw FirmwareError.invalidArchive("Decompressed metadata exceeds \(maxOutputBytes) bytes")
                    }
                    result.append(outBuf, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    if stream.src_size == 0 && produced == 0 {
                        return
                    }
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw FirmwareError.invalidArchive("Corrupt DEFLATE stream in package metadata")
                }
            }
        }
        return result
    }

    private static func u16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func u32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func u64LE(_ data: Data, _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(data[offset + i]) << UInt64(i * 8)
        }
        return value
    }
}
