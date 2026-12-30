import Darwin
import Foundation
import Metal

/// Errors raised while assembling or archiving a sanitized Macmony diagnostics bundle.
public enum DiagnosticsExportError: Error, LocalizedError, Equatable, Sendable {
    case archiveFailed(exitCode: Int32, detail: String)
    case moveFailed(String)

    public var errorDescription: String? {
        switch self {
        case .archiveFailed(let exitCode, let detail):
            if detail.isEmpty {
                return "Failed to archive diagnostics bundle (exit \(exitCode))."
            }
            return "Failed to archive diagnostics bundle (exit \(exitCode)): \(detail)"
        case .moveFailed(let detail):
            return "Failed to save diagnostics archive: \(detail)"
        }
    }
}

/// Host and container metadata inputs used to build a sanitized diagnostics `.zip` archive.
public struct DiagnosticsExportInput: Sendable {
    public let appVersion: String
    public let containerDirectoryURL: URL
    public let dataDirectoryURL: URL
    public let rootfsDiskURL: URL?
    public let serialLogURL: URL?
    public let profileSummary: [String: String]
    public let runtimeManifest: GuestRuntimeManifest?
    public let installedFirmware: InstalledFirmwareInfo?
    public let lastError: String?
    public let runStateLabel: String

    public init(
        appVersion: String,
        containerDirectoryURL: URL,
        dataDirectoryURL: URL,
        rootfsDiskURL: URL? = nil,
        serialLogURL: URL? = nil,
        profileSummary: [String: String] = [:],
        runtimeManifest: GuestRuntimeManifest? = nil,
        installedFirmware: InstalledFirmwareInfo? = nil,
        lastError: String? = nil,
        runStateLabel: String
    ) {
        self.appVersion = appVersion
        self.containerDirectoryURL = containerDirectoryURL
        self.dataDirectoryURL = dataDirectoryURL
        self.rootfsDiskURL = rootfsDiskURL
        self.serialLogURL = serialLogURL
        self.profileSummary = profileSummary
        self.runtimeManifest = runtimeManifest
        self.installedFirmware = installedFirmware
        self.lastError = lastError
        self.runStateLabel = runStateLabel
    }
}

/// Builds privacy-scrubbed diagnostic archives containing host environment summary,
/// sanitized profile configuration, sparse disk telemetry, and recent serial boot output.
public enum DiagnosticsExporter {
    /// Maximum tail bytes copied from the boot serial log (`512 KiB`).
    public static let maxSerialLogBytes: UInt64 = 512 * 1024

    private static let redactedPlaceholder = "<redacted>"

    private static let genericUsersPathRegex = try! NSRegularExpression(
        pattern: #"(?:/private)?/Users/(?!Shared(?:/|$|[\s"'`,;:)\]}\>]))[A-Za-z0-9._-]+(?=/|$|[\s"'`,;:)\]}\>])"#,
        options: []
    )

    private static let sensitiveJSONPairRegex = try! NSRegularExpression(
        pattern: #"("(?:oemSn|ohos\.boot\.sn|ssid|bssid)"\s*:\s*)"(?:[^"\\]|\\.)+""#,
        options: [.caseInsensitive]
    )

    private static let sensitiveDoubleQuotedPairRegex = try! NSRegularExpression(
        pattern: #"\b(oemSn|ohos\.boot\.sn|ssid|bssid)(\s*[=:]\s*)"(?:[^"\\]|\\.)+""#,
        options: [.caseInsensitive]
    )

    private static let sensitiveSingleQuotedPairRegex = try! NSRegularExpression(
        pattern: #"\b(oemSn|ohos\.boot\.sn|ssid|bssid)(\s*[=:]\s*)'(?:[^'\\]|\\.)+'"#,
        options: [.caseInsensitive]
    )

    private static let sensitiveUnquotedPairRegex = try! NSRegularExpression(
        pattern: #"\b(oemSn|ohos\.boot\.sn|ssid|bssid)(\s*[=:]\s*)(?:<redacted>|[^\s"'`,;)\]}\>]+)"#,
        options: [.caseInsensitive]
    )

    private static let macAddressRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9A-Fa-f:-])([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{2}(?:-[0-9A-Fa-f]{2}){5})(?![0-9A-Fa-f:-])"#,
        options: []
    )

    private static let sensitiveProfileKeys: Set<String> = [
        "oemsn",
        "ohos.boot.sn",
        "ssid",
        "bssid",
        "wifissid",
        "wifibssid",
        "serial",
        "serialno",
        "serialnumber",
        "deviceserial",
        "udid",
        "password",
        "token",
        "secret",
    ]

    // MARK: - Public API

    /// Scrubs sensitive host paths, device serial numbers, Wi-Fi SSID/BSSID fields, and hardware
    /// MAC addresses while preserving locally administered Virtio-NET MACs (`52:54:00:*`).
    public static func sanitize(
        _ text: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        guard !text.isEmpty else { return text }

        var result = text

        // 1. Replace explicit user home directory paths (raw, symlink-resolved, and percent-encoded).
        var homeCandidates: [String] = []
        let standardized = stripTrailingSlashes(homeDirectory.standardizedFileURL.path)
        let resolved = stripTrailingSlashes(homeDirectory.resolvingSymlinksInPath().path)
        for candidate in [standardized, resolved] where !candidate.isEmpty && candidate != "/" {
            var variants = [candidate]
            if candidate.hasPrefix("/Users/") {
                variants.append("/private" + candidate)
            }
            for variant in variants {
                if !homeCandidates.contains(variant) {
                    homeCandidates.append(variant)
                }
                if let encoded = variant.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                   encoded != variant,
                   !homeCandidates.contains(encoded)
                {
                    homeCandidates.append(encoded)
                }
            }
        }
        // Replace longer variants first (e.g. `/private/Users/name` before `/Users/name`).
        homeCandidates.sort { $0.count > $1.count }

        for homePath in homeCandidates {
            let escaped = NSRegularExpression.escapedPattern(for: homePath)
            let pattern = escaped + #"(?=/|$|[\s"'`,;:)\]}\>])"#
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "~")
            }
        }

        // 2. Replace any remaining `/Users/<username>` paths so multi-user or stale logs never leak usernames.
        do {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = genericUsersPathRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "~"
            )
        }

        // 3. Scrub JSON key-value pairs (`"oemSn": "..."`, `"ssid": "..."`, `"bssid": "..."`, `"ohos.boot.sn": "..."`).
        do {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = sensitiveJSONPairRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1\"\(redactedPlaceholder)\""
            )
        }

        // 4. Scrub double- and single-quoted key-value pairs (including apostrophes / inner quotes,
        //    e.g. `ssid="Alice's iPhone"`, `ssid='Bob "Home" WiFi'`, `oemSn="ABC123"`).
        do {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = sensitiveDoubleQuotedPairRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1$2\"\(redactedPlaceholder)\""
            )
        }
        do {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = sensitiveSingleQuotedPairRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1$2'\(redactedPlaceholder)'"
            )
        }

        // 5. Scrub unquoted key-value pairs (`oemSn=VAL`, `ohos.boot.sn=VAL`, `ssid=VAL`, `bssid=VAL`).
        do {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = sensitiveUnquotedPairRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1$2\(redactedPlaceholder)"
            )
        }

        // 6. Scrub hardware MAC addresses while preserving locally administered Virtio-NET `52:54:00:*`.
        result = scrubHardwareMACAddresses(in: result)

        return result
    }

    /// Generates the default diagnostic archive filename: `Macmony-Diagnostics-YYYYMMDD-HHMMSS.zip`.
    public static func defaultArchiveFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "Macmony-Diagnostics-\(formatter.string(from: date)).zip"
    }

    /// Creates a sanitized diagnostics `.zip` archive at `destinationZipURL` and returns its URL.
    @discardableResult
    public static func exportArchive(
        input: DiagnosticsExportInput,
        to destinationZipURL: URL
    ) throws -> URL {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("macmony-diagnostics-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let rawBundleName = destinationZipURL.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleFolderName = (rawBundleName.isEmpty || rawBundleName == "." || rawBundleName == "..")
            ? "Macmony-Diagnostics"
            : rawBundleName
        let bundleDir = stagingRoot.appendingPathComponent(bundleFolderName, isDirectory: true)
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        // 1. system-summary.json
        let systemSummary = buildSystemSummary(from: input)
        try encoder.encode(systemSummary)
            .write(to: bundleDir.appendingPathComponent("system-summary.json"), options: .atomic)

        // 2. profile-sanitized.json
        let sanitizedProfile = sanitizeProfileSummary(input.profileSummary)
        try encoder.encode(sanitizedProfile)
            .write(to: bundleDir.appendingPathComponent("profile-sanitized.json"), options: .atomic)

        // 3. disk-status.json
        let diskStatus = buildDiskStatus(rootfsDiskURL: input.rootfsDiskURL)
        try encoder.encode(diskStatus)
            .write(to: bundleDir.appendingPathComponent("disk-status.json"), options: .atomic)

        // 4. last-boot-serial.log (last 512 KiB, sanitized, if file exists)
        if let serialURL = input.serialLogURL, isRegularFile(serialURL, fileManager: fm) {
            let serialTail = try readSanitizedSerialTail(from: serialURL, maxBytes: maxSerialLogBytes)
            try Data(serialTail.utf8)
                .write(to: bundleDir.appendingPathComponent("last-boot-serial.log"), options: .atomic)
        }

        // 5. Archive via `/usr/bin/ditto` into a sibling temp zip and atomically rename into place.
        let destinationDir = destinationZipURL.deletingLastPathComponent()
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let tempZipURL = destinationDir
            .appendingPathComponent(".macmony-diag-\(UUID().uuidString.prefix(8)).tmp.zip")
        var moved = false
        defer {
            if !moved {
                try? fm.removeItem(at: tempZipURL)
            }
        }

        try createZipArchive(sourceDirectory: bundleDir, destinationZip: tempZipURL)

        if Darwin.rename(tempZipURL.path, destinationZipURL.path) != 0 {
            let err = errno
            throw DiagnosticsExportError.moveFailed(String(cString: strerror(err)))
        }
        moved = true

        return destinationZipURL
    }

    // MARK: - Structured JSON Payloads

    private struct SystemSummaryPayload: Codable {
        let exportedAt: String
        let macOSVersion: String
        let hardwareModel: String
        let cpuArchitecture: String
        let logicalCPUCount: Int
        let physicalMemoryBytes: UInt64
        let metalDeviceName: String
        let appVersion: String
        let runtimeVersion: String?
        let runtimeManifest: GuestRuntimeManifest?
        let installedFirmware: InstalledFirmwareInfo?
        let runStateLabel: String
        let lastError: String?
        let containerDirectory: String
        let dataDirectory: String
    }

    private struct DiskStatusPayload: Codable {
        let rootfsPath: String?
        let exists: Bool
        let logicalBytes: UInt64?
        let allocatedBytes: UInt64?
        let logicalGB: Int?
        let summaryText: String?
        let factoryBasePath: String?
        let factoryBaseExists: Bool
        let factoryBaseAllocatedBytes: UInt64?
    }

    private static func buildSystemSummary(from input: DiagnosticsExportInput) -> SystemSummaryPayload {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let sanitizedFirmware = input.installedFirmware.map { fw in
            InstalledFirmwareInfo(
                model: sanitize(fw.model),
                version: sanitize(fw.version),
                versionCode: sanitize(fw.versionCode),
                updatedAt: sanitize(fw.updatedAt)
            )
        }

        let metalName = MTLCreateSystemDefaultDevice()?.name ?? "Unavailable"

        return SystemSummaryPayload(
            exportedAt: iso.string(from: Date()),
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            hardwareModel: sysctlString("hw.model") ?? "Unknown",
            cpuArchitecture: sysctlString("hw.machine") ?? "arm64",
            logicalCPUCount: ProcessInfo.processInfo.processorCount,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            metalDeviceName: metalName,
            appVersion: sanitize(input.appVersion),
            runtimeVersion: input.runtimeManifest.map { sanitize($0.runtimeVersion) },
            runtimeManifest: input.runtimeManifest,
            installedFirmware: sanitizedFirmware,
            runStateLabel: sanitize(input.runStateLabel),
            lastError: input.lastError.map { sanitize($0) },
            containerDirectory: sanitize(input.containerDirectoryURL.path),
            dataDirectory: sanitize(input.dataDirectoryURL.path)
        )
    }

    private static func sanitizeProfileSummary(_ summary: [String: String]) -> [String: String] {
        var sanitized: [String: String] = Dictionary(minimumCapacity: summary.count)
        for (rawKey, rawValue) in summary {
            let key = sanitize(rawKey)
            let normalizedKey = rawKey
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: "-", with: "")
            if sensitiveProfileKeys.contains(normalizedKey) {
                sanitized[key] = rawValue.isEmpty ? "" : redactedPlaceholder
            } else {
                sanitized[key] = sanitize(rawValue)
            }
        }
        return sanitized
    }

    private static func buildDiskStatus(rootfsDiskURL: URL?) -> DiskStatusPayload {
        guard let rootfsDiskURL else {
            return DiskStatusPayload(
                rootfsPath: nil,
                exists: false,
                logicalBytes: nil,
                allocatedBytes: nil,
                logicalGB: nil,
                summaryText: nil,
                factoryBasePath: nil,
                factoryBaseExists: false,
                factoryBaseAllocatedBytes: nil
            )
        }

        let fm = FileManager.default
        let exists = fm.fileExists(atPath: rootfsDiskURL.path)
        let usage = exists ? (try? DiskImageManager.inspect(at: rootfsDiskURL)) : nil

        let baseURL = DiskImageManager.factoryBaseURL(for: rootfsDiskURL)
        let baseExists = fm.fileExists(atPath: baseURL.path)
        let baseUsage = baseExists ? (try? DiskImageManager.inspect(at: baseURL)) : nil

        return DiskStatusPayload(
            rootfsPath: sanitize(rootfsDiskURL.path),
            exists: exists,
            logicalBytes: usage?.logicalBytes,
            allocatedBytes: usage?.allocatedBytes,
            logicalGB: usage?.logicalGB,
            summaryText: usage?.summaryText,
            factoryBasePath: sanitize(baseURL.path),
            factoryBaseExists: baseExists,
            factoryBaseAllocatedBytes: baseUsage?.allocatedBytes
        )
    }

    // MARK: - Internal Helpers

    private static func scrubHardwareMACAddresses(in text: String) -> String {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = macAddressRegex.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else { return text }

        var mutable = text
        for match in matches.reversed() {
            guard let swiftRange = Range(match.range, in: mutable) else { continue }
            let token = mutable[swiftRange]
            let normalized = token.lowercased().replacingOccurrences(of: "-", with: ":")
            if normalized.hasPrefix("52:54:00:") {
                continue
            }
            mutable.replaceSubrange(swiftRange, with: redactedPlaceholder)
        }
        return mutable
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    private static func isRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return !isDir.boolValue
    }

    private static func readSanitizedSerialTail(from url: URL, maxBytes: UInt64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let totalSize = try handle.seekToEnd()
        let truncated = totalSize > maxBytes
        let offset = truncated ? (totalSize - maxBytes) : 0
        try handle.seek(toOffset: offset)

        var data = (try handle.readToEnd()) ?? Data()
        if truncated {
            // Advance to the next newline within the first 4 KiB so truncation never slices a path or
            // PII token in half while preserving single-line logs that only end with a trailing newline.
            if let newlineIdx = data.prefix(4096).firstIndex(of: 0x0A), newlineIdx + 1 < data.count {
                data.removeFirst(newlineIdx + 1)
            } else {
                // Fallback for newline-free logs: advance past partial leading UTF-8 continuation bytes (`10xxxxxx`).
                var dropCount = 0
                while dropCount < min(3, data.count) && (data[dropCount] & 0xC0) == 0x80 {
                    dropCount += 1
                }
                if dropCount > 0 {
                    data.removeFirst(dropCount)
                }
            }
        }

        let decoded = String(decoding: data, as: UTF8.self)
        let sanitized = sanitize(decoded)
        if truncated {
            return "[truncated to last \(maxBytes) bytes of \(totalSize) bytes]\n" + sanitized
        }
        return sanitized
    }

    private static func createZipArchive(sourceDirectory: URL, destinationZip: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [
            "-c",
            "-k",
            "--sequesterRsrc",
            "--keepParent",
            sourceDirectory.path,
            destinationZip.path,
        ]

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        try process.run()
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let detail = String(decoding: outputData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw DiagnosticsExportError.archiveFailed(
                exitCode: process.terminationStatus,
                detail: detail
            )
        }
    }

    private static func sysctlString(_ key: String) -> String? {
        var size: Int = 0
        guard Darwin.sysctlbyname(key, nil, &size, nil, 0) == 0, size > 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard Darwin.sysctlbyname(key, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let raw = buffer.withUnsafeBufferPointer { ptr -> String in
            let bytes = UnsafeRawBufferPointer(ptr)
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes[0..<end], as: UTF8.self)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
