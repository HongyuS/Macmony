import Foundation

/// Persisted metadata describing the HarmonyOS firmware currently installed in a container.
public struct InstalledFirmwareInfo: Codable, Equatable, Sendable {
    public let model: String
    public let version: String
    public let versionCode: String
    public let updatedAt: String

    public init(
        model: String,
        version: String,
        versionCode: String,
        updatedAt: String
    ) {
        self.model = model
        self.version = version
        self.versionCode = versionCode
        self.updatedAt = updatedAt
    }

    internal static func from(
        inspected: InspectedFirmwareZip?,
        result: MaintenanceResult?,
        updatedAt: String? = nil
    ) -> InstalledFirmwareInfo? {
        let model = Self.firstNonEmpty(result?.model, inspected?.model)
        let versionCode = Self.firstNonEmpty(result?.firmwareVersionCode, inspected?.versionCode)
        let version = Self.firstNonEmpty(
            result?.firmwareVersion,
            inspected?.version,
            versionCode.flatMap { FirmwareCatalog.formatVersionCode($0) }
        )
        guard model != nil || version != nil || versionCode != nil else {
            return nil
        }
        let timestamp = updatedAt ?? ISO8601DateFormatter().string(from: Date())
        return InstalledFirmwareInfo(
            model: model ?? "HAD-W24",
            version: version ?? "",
            versionCode: versionCode ?? "",
            updatedAt: timestamp
        )
    }

    private static func firstNonEmpty(_ candidates: String?...) -> String? {
        for raw in candidates {
            if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

/// Official HarmonyOS HOTA catalog entry pointing strictly to verified Huawei CDN packages.
public struct FirmwareCatalogEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let model: String
    public let version: String
    public let versionCode: String
    public let url: String
    public let expectedBytes: Int64
    public let releaseNotes: String?

    public init(
        id: String,
        name: String,
        model: String,
        version: String,
        versionCode: String,
        url: String,
        expectedBytes: Int64,
        releaseNotes: String? = nil
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.version = version
        self.versionCode = versionCode
        self.url = url
        self.expectedBytes = expectedBytes
        self.releaseNotes = releaseNotes
    }

    /// Validated Huawei HOTA download URL, or `nil` if the entry fails strict domain validation.
    public var validatedURL: URL? {
        try? FirmwareDownloader.validateHOTAURL(url)
    }
}

/// Result of checking a container's installed HarmonyOS firmware against the catalog.
public enum FirmwareUpdateCheckResult: Equatable, Sendable {
    case upToDate(installed: InstalledFirmwareInfo?)
    case updateAvailable(installed: InstalledFirmwareInfo?, available: FirmwareCatalogEntry)
}

/// Official HarmonyOS PC firmware catalog, local firmware metadata store, and upgrade validator.
public enum FirmwareCatalog {
    public static let installedFirmwareFilename = "firmware-version.json"
    private static let containerMetadataFilename = "container.json"
    private static let cachedCatalogFilename = "firmware-catalog.cache.json"
    private static let cachedETagFilename = "firmware-catalog.etag"
    private static let supportedModelToken = "HAD-W24"
    private static let catalogFetchTimeoutSeconds: TimeInterval = 8.0

    /// Built-in official Huawei HOTA offers used offline or whenever the remote catalog is unavailable.
    public static let builtInEntries: [FirmwareCatalogEntry] = [
        FirmwareCatalogEntry(
            id: FirmwareOffer.matebookProDefault.id,
            name: FirmwareOffer.matebookProDefault.name,
            model: FirmwareOffer.matebookProDefault.model,
            version: FirmwareOffer.matebookProDefault.version,
            versionCode: "20700105",
            url: FirmwareOffer.matebookProDefault.url.absoluteString,
            expectedBytes: FirmwareOffer.matebookProDefault.expectedBytes,
            releaseNotes: "HarmonyOS 7 PC (MateBook Pro HAD-W24, 7.0.0.105 SP10)"
        )
    ]

    /// Lightweight static metadata catalog published in the Macmony repository.
    /// Every entry URL is still strictly validated against Huawei HOTA domains via `FirmwareDownloader.validateHOTAURL`.
    public static let defaultCatalogURL: URL = URL(
        string: "https://raw.githubusercontent.com/HongyuS/Macmony/main/docs/firmware-catalog.json"
    )!

    private struct FlexibleFirmwareRecord: Decodable {
        let model: String?
        let devmodel: String?
        let version: String?
        let versionCode: String?
        let version_code: String?
        let updatedAt: String?
        let updated_at: String?
        let upgraded_at: String?
        let provisioned_at: String?

        func toInstalledInfo() -> InstalledFirmwareInfo? {
            let resolvedModel = Self.nonEmpty(model) ?? Self.nonEmpty(devmodel) ?? ""
            let resolvedCode = Self.nonEmpty(versionCode) ?? Self.nonEmpty(version_code) ?? ""
            let resolvedVersion = Self.nonEmpty(version)
                ?? (resolvedCode.isEmpty ? "" : (FirmwareCatalog.formatVersionCode(resolvedCode) ?? resolvedCode))
            guard !resolvedModel.isEmpty || !resolvedVersion.isEmpty || !resolvedCode.isEmpty else {
                return nil
            }
            let resolvedUpdatedAt = Self.nonEmpty(updatedAt)
                ?? Self.nonEmpty(updated_at)
                ?? Self.nonEmpty(upgraded_at)
                ?? Self.nonEmpty(provisioned_at)
                ?? ""
            return InstalledFirmwareInfo(
                model: resolvedModel,
                version: resolvedVersion,
                versionCode: resolvedCode,
                updatedAt: resolvedUpdatedAt
            )
        }

        private static func nonEmpty(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }
    }

    private struct RemoteCatalogDocument: Decodable {
        let schemaVersion: Int?
        let entries: [FirmwareCatalogEntry]
    }

    // MARK: - Installed Firmware Metadata

    /// Reads `<containerDir>/firmware-version.json`, falling back to `<containerDir>/container.json`
    /// for containers provisioned with host-side metadata.
    public static func installedFirmware(for containerDir: URL) -> InstalledFirmwareInfo? {
        let primaryURL = containerDir.appendingPathComponent(installedFirmwareFilename)
        if let info = decodeInstalledFirmware(at: primaryURL) {
            return info
        }
        let fallbackURL = containerDir.appendingPathComponent(containerMetadataFilename)
        return decodeInstalledFirmware(at: fallbackURL)
    }

    /// Atomically persists `<containerDir>/firmware-version.json`.
    public static func saveInstalledFirmware(_ info: InstalledFirmwareInfo, for containerDir: URL) throws {
        try FileManager.default.createDirectory(at: containerDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(info)
        let sidecarURL = containerDir.appendingPathComponent(installedFirmwareFilename)
        try data.write(to: sidecarURL, options: .atomic)
    }

    // MARK: - Version Comparison

    /// Compares Huawei 8-digit numeric `versionCode` values (e.g. `20700105` < `20700130`)
    /// numerically, falling back to dotted semantic version comparison (e.g. `7.0.0.105` vs `7.0.0.130`).
    public static func compareVersionCodes(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if a == b { return .orderedSame }
        if a.isEmpty { return .orderedAscending }
        if b.isEmpty { return .orderedDescending }

        let aNumeric = parsePureUInt64(a)
        let bNumeric = parsePureUInt64(b)
        if let na = aNumeric, let nb = bNumeric {
            if na < nb { return .orderedAscending }
            if na > nb { return .orderedDescending }
            return .orderedSame
        }

        let aDotted = parseVersionComponents(a)
        let bDotted = parseVersionComponents(b)
        if let va = aDotted, let vb = bDotted {
            let maxCount = max(va.segments.count, vb.segments.count)
            for idx in 0..<maxCount {
                let sa = idx < va.segments.count ? va.segments[idx] : 0
                let sb = idx < vb.segments.count ? vb.segments[idx] : 0
                if sa < sb { return .orderedAscending }
                if sa > sb { return .orderedDescending }
            }
            // Only compare SP suffix when both sides explicitly carry one, so "7.0.0.105"
            // matches "7.0.0.105 SP10" without triggering a false update prompt.
            if let spA = va.servicePack, let spB = vb.servicePack {
                if spA < spB { return .orderedAscending }
                if spA > spB { return .orderedDescending }
            }
            return .orderedSame
        }

        return a.localizedStandardCompare(b)
    }

    // MARK: - Update Checking

    /// Checks whether a newer compatible HarmonyOS PC firmware package is available.
    /// Fetches the optional remote catalog with `If-None-Match` ETag support and a short 8s timeout,
    /// validating every entry's download URL via `FirmwareDownloader.validateHOTAURL`, and silently
    /// merges/falls back to `builtInEntries` if offline or unavailable.
    public static func checkForUpdates(
        containerDir: URL,
        catalogURL: URL? = defaultCatalogURL,
        cacheDir: URL? = nil
    ) async -> FirmwareUpdateCheckResult {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = catalogFetchTimeoutSeconds
        config.timeoutIntervalForResource = catalogFetchTimeoutSeconds
        return await checkForUpdates(
            containerDir: containerDir,
            catalogURL: catalogURL,
            cacheDir: cacheDir,
            sessionConfiguration: config
        )
    }

    internal static func checkForUpdates(
        containerDir: URL,
        catalogURL: URL?,
        cacheDir: URL?,
        sessionConfiguration: URLSessionConfiguration
    ) async -> FirmwareUpdateCheckResult {
        let installed = installedFirmware(for: containerDir)
        let remoteEntries = await fetchValidatedRemoteEntries(
            catalogURL: catalogURL,
            cacheDir: cacheDir,
            sessionConfiguration: sessionConfiguration
        )

        let merged = mergeEntries(builtIn: builtInEntries, remote: remoteEntries)
        let compatible = merged.filter { entry in
            isCompatibleModel(entry.model)
                && (installed == nil
                    || installed?.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
                    || isCompatibleModel(installed?.model ?? ""))
        }

        guard let best = selectNewestEntry(from: compatible) else {
            return .upToDate(installed: installed)
        }

        guard let installed else {
            return .updateAvailable(installed: nil, available: best)
        }

        let comparison = compareInstalled(installed, against: best)
        if comparison == .orderedAscending {
            return .updateAvailable(installed: installed, available: best)
        }
        return .upToDate(installed: installed)
    }

    // MARK: - Local Upgrade Candidate Validation

    /// Inspects a local HOTA `.zip` package, enforces MateBook Pro (`HAD-W24`) compatibility,
    /// and classifies whether it is a downgrade or the same version relative to `installed`.
    public static func inspectUpgradeCandidate(
        zipURL: URL,
        installed: InstalledFirmwareInfo?
    ) throws -> (inspected: InspectedFirmwareZip, isDowngrade: Bool, isSameVersion: Bool) {
        let inspected = try FirmwareDownloader.inspectLocalZip(at: zipURL)
        try validateCompatibleModel(inspected.model)

        guard let installed else {
            return (inspected: inspected, isDowngrade: false, isSameVersion: false)
        }

        let candidateCode = inspected.versionCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let installedCode = installed.versionCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmp: ComparisonResult
        if !candidateCode.isEmpty && !installedCode.isEmpty {
            cmp = compareVersionCodes(candidateCode, installedCode)
        } else {
            let candidateVer = inspected.version.trimmingCharacters(in: .whitespacesAndNewlines)
            let installedVer = installed.version.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidateVer.isEmpty || installedVer.isEmpty {
                return (inspected: inspected, isDowngrade: false, isSameVersion: false)
            }
            cmp = compareVersionCodes(candidateVer, installedVer)
        }

        switch cmp {
        case .orderedAscending:
            return (inspected: inspected, isDowngrade: true, isSameVersion: false)
        case .orderedSame:
            return (inspected: inspected, isDowngrade: false, isSameVersion: true)
        case .orderedDescending:
            return (inspected: inspected, isDowngrade: false, isSameVersion: false)
        }
    }

    // MARK: - Shared Model & Parsing Helpers

    internal static func isCompatibleModel(_ model: String) -> Bool {
        model.localizedCaseInsensitiveContains(supportedModelToken)
    }

    internal static func validateCompatibleModel(_ model: String) throws {
        guard isCompatibleModel(model) else {
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = trimmed.isEmpty ? "unknown" : trimmed
            throw FirmwareError.invalidArchive(
                "Unsupported firmware model '\(display)' (only MateBook Pro HarmonyOS PC \(supportedModelToken) packages are supported)."
            )
        }
    }

    internal static func formatVersionCode(_ code: String) -> String? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 8, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        let chars = Array(trimmed)
        let major = Int(String(chars[1...2])) ?? 0
        let minor = Int(String(chars[3])) ?? 0
        let patch = Int(String(chars[4])) ?? 0
        let build = Int(String(chars[5...7])) ?? 0
        return "\(major).\(minor).\(patch).\(build)"
    }

    private static func decodeInstalledFirmware(at url: URL) -> InstalledFirmwareInfo? {
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(FlexibleFirmwareRecord.self, from: data)
        else {
            return nil
        }
        return record.toInstalledInfo()
    }

    private static func fetchValidatedRemoteEntries(
        catalogURL: URL?,
        cacheDir: URL?,
        sessionConfiguration: URLSessionConfiguration
    ) async -> [FirmwareCatalogEntry] {
        let cachedData = loadCachedCatalogData(from: cacheDir)
        let cachedETag = loadCachedETag(from: cacheDir)

        guard let catalogURL,
              catalogURL.scheme?.lowercased() == "https"
        else {
            return cachedData.flatMap(parseAndValidateCatalogData) ?? []
        }

        var request = URLRequest(url: catalogURL)
        request.timeoutInterval = catalogFetchTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let cachedETag, !cachedETag.isEmpty, cachedData != nil {
            request.setValue(cachedETag, forHTTPHeaderField: "If-None-Match")
        }

        let session = URLSession(configuration: sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return cachedData.flatMap(parseAndValidateCatalogData) ?? []
            }
            if http.statusCode == 304 {
                return cachedData.flatMap(parseAndValidateCatalogData) ?? []
            }
            guard http.statusCode == 200 else {
                return cachedData.flatMap(parseAndValidateCatalogData) ?? []
            }

            let parsed = parseAndValidateCatalogData(data)
            if !parsed.isEmpty {
                let etag = http.value(forHTTPHeaderField: "ETag")
                saveCachedCatalog(data: data, etag: etag, to: cacheDir)
            }
            return parsed
        } catch {
            return cachedData.flatMap(parseAndValidateCatalogData) ?? []
        }
    }

    internal static func parseAndValidateCatalogData(_ data: Data) -> [FirmwareCatalogEntry] {
        let decoder = JSONDecoder()
        let rawEntries: [FirmwareCatalogEntry]
        if let doc = try? decoder.decode(RemoteCatalogDocument.self, from: data) {
            if let schemaVersion = doc.schemaVersion, schemaVersion < 1 {
                return []
            }
            rawEntries = doc.entries
        } else if let directEntries = try? decoder.decode([FirmwareCatalogEntry].self, from: data) {
            rawEntries = directEntries
        } else {
            return []
        }

        return rawEntries.filter(isValidCatalogEntry)
    }

    private static func isValidCatalogEntry(_ entry: FirmwareCatalogEntry) -> Bool {
        guard !entry.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isCompatibleModel(entry.model),
              entry.expectedBytes >= 0,
              (!entry.versionCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  || !entry.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
              (try? FirmwareDownloader.validateHOTAURL(entry.url)) != nil
        else {
            return false
        }
        return true
    }

    private static func mergeEntries(
        builtIn: [FirmwareCatalogEntry],
        remote: [FirmwareCatalogEntry]
    ) -> [FirmwareCatalogEntry] {
        var byID: [String: FirmwareCatalogEntry] = [:]
        var order: [String] = []
        for entry in builtIn where isValidCatalogEntry(entry) {
            byID[entry.id] = entry
            order.append(entry.id)
        }
        for entry in remote where isValidCatalogEntry(entry) {
            if byID[entry.id] == nil {
                order.append(entry.id)
            }
            byID[entry.id] = entry
        }
        return order.compactMap { byID[$0] }
    }

    private static func selectNewestEntry(from entries: [FirmwareCatalogEntry]) -> FirmwareCatalogEntry? {
        entries.max { lhs, rhs in
            compareEntries(lhs, rhs) == .orderedAscending
        }
    }

    private static func compareEntries(_ lhs: FirmwareCatalogEntry, _ rhs: FirmwareCatalogEntry) -> ComparisonResult {
        let lCode = lhs.versionCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let rCode = rhs.versionCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lCode.isEmpty && !rCode.isEmpty {
            let cmp = compareVersionCodes(lCode, rCode)
            if cmp != .orderedSame { return cmp }
        }
        return compareVersionCodes(lhs.version, rhs.version)
    }

    private static func compareInstalled(
        _ installed: InstalledFirmwareInfo,
        against entry: FirmwareCatalogEntry
    ) -> ComparisonResult {
        let instCode = installed.versionCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let availCode = entry.versionCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instCode.isEmpty && !availCode.isEmpty {
            return compareVersionCodes(instCode, availCode)
        }
        let instVer = installed.version.trimmingCharacters(in: .whitespacesAndNewlines)
        let availVer = entry.version.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instVer.isEmpty && !availVer.isEmpty {
            return compareVersionCodes(instVer, availVer)
        }
        // If installed lacks comparable version info, treat available entry as newer.
        return .orderedAscending
    }

    private static func loadCachedCatalogData(from cacheDir: URL?) -> Data? {
        guard let cacheDir else { return nil }
        let fileURL = cacheDir.appendingPathComponent(cachedCatalogFilename)
        return try? Data(contentsOf: fileURL)
    }

    private static func loadCachedETag(from cacheDir: URL?) -> String? {
        guard let cacheDir else { return nil }
        let etagURL = cacheDir.appendingPathComponent(cachedETagFilename)
        guard let raw = try? String(contentsOf: etagURL, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func saveCachedCatalog(data: Data, etag: String?, to cacheDir: URL?) {
        guard let cacheDir else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try data.write(to: cacheDir.appendingPathComponent(cachedCatalogFilename), options: .atomic)
            if let etag = etag?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty {
                try Data(etag.utf8).write(
                    to: cacheDir.appendingPathComponent(cachedETagFilename),
                    options: .atomic
                )
            }
        } catch {
            // Caching is strictly best-effort and never breaks update checks.
        }
    }

    private static func parsePureUInt64(_ s: String) -> UInt64? {
        guard !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return UInt64(s)
    }

    private struct ParsedVersionComponents {
        let segments: [UInt64]
        let servicePack: UInt64?
    }

    private static func parseVersionComponents(_ raw: String) -> ParsedVersionComponents? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Normalize an 8-digit Huawei versionCode into its dotted components when compared against a dotted string.
        if let formatted = formatVersionCode(trimmed) {
            return parseVersionComponents(formatted)
        }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard let firstRaw = tokens.first else { return nil }

        let versionCore: Substring
        var suffixCandidates: [Substring] = Array(tokens.dropFirst())
        if let parenIdx = firstRaw.firstIndex(of: "(") {
            versionCore = firstRaw[..<parenIdx]
            let inner = firstRaw[firstRaw.index(after: parenIdx)...]
                .trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if !inner.isEmpty {
                suffixCandidates.insert(Substring(inner), at: 0)
            }
        } else {
            versionCore = firstRaw
        }

        let dotParts = versionCore.split(separator: ".", omittingEmptySubsequences: false)
        guard !dotParts.isEmpty else { return nil }

        var segments: [UInt64] = []
        segments.reserveCapacity(dotParts.count)
        for part in dotParts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt64(part)
            else {
                return nil
            }
            segments.append(value)
        }

        var sp: UInt64?
        for token in suffixCandidates {
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "()")).uppercased()
            if cleaned.hasPrefix("SP") {
                let digits = cleaned.dropFirst(2)
                if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                   let val = UInt64(digits)
                {
                    sp = val
                    break
                }
            }
        }

        return ParsedVersionComponents(segments: segments, servicePack: sp)
    }
}
