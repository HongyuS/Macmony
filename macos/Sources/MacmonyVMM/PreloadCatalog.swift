import Darwin
import Foundation

/// Typed errors produced when decoding, validating, or loading a HarmonyOS preload catalog.
public enum PreloadCatalogError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedFormat(Int)
    case invalidPackageURL(index: Int, url: String)
    case invalidPackageBounds(index: Int, detail: String)
    case invalidPackageReference(bundle: String, packageIndex: Int)
    case invalidAppIdentifier(bundle: String, detail: String)
    case invalidFileEntry(bundle: String, file: String, detail: String)
    case invalidPartBounds(bundle: String, partIndex: Int, detail: String)
    case bundledCatalogUnavailable
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let format):
            return "Unsupported preload catalog format version \(format) (expected 1)."
        case .invalidPackageURL(let index, let url):
            return "Package #\(index) has an invalid or disallowed HOTA URL: \(url)"
        case .invalidPackageBounds(let index, let detail):
            return "Package #\(index) has invalid byte bounds: \(detail)"
        case .invalidPackageReference(let bundle, let packageIndex):
            return "App '\(bundle)' references out-of-range package index \(packageIndex)."
        case .invalidAppIdentifier(let bundle, let detail):
            return "App '\(bundle)' failed identifier validation: \(detail)"
        case .invalidFileEntry(let bundle, let file, let detail):
            return "App '\(bundle)' has invalid file entry '\(file)': \(detail)"
        case .invalidPartBounds(let bundle, let partIndex, let detail):
            return "App '\(bundle)' part #\(partIndex) has invalid byte bounds: \(detail)"
        case .bundledCatalogUnavailable:
            return "Bundled preload catalog resource (preload.json) could not be found."
        case .decodingFailed(let detail):
            return "Failed to decode preload catalog JSON: \(detail)"
        }
    }
}

/// Official Huawei HOTA preload archive descriptor (`update_full_preload_*.zip`).
public struct PreloadPackage: Codable, Equatable, Hashable, Sendable {
    /// Official Huawei HOTA HTTPS download URL.
    public let url: String
    /// Exact compressed `.zip` file size in bytes.
    public let size: Int64
    /// Byte offset in uncompressed `update.bin` where the EROFS filesystem image begins.
    public let image: Int64
    /// Total uncompressed size of `update.bin` in bytes.
    public let length: Int64

    public init(url: String, size: Int64, image: Int64, length: Int64) {
        self.url = url
        self.size = size
        self.image = image
        self.length = length
    }

    /// Validated Huawei HOTA URL, or `nil` if the URL fails allowlist validation.
    public var validatedURL: URL? {
        try? FirmwareDownloader.validateHOTAURL(url)
    }

    /// Logical size of the EROFS image slice (`length - image`).
    public var imageLength: Int64 {
        length - image
    }

    /// Basename of the remote HOTA archive (e.g. `update_full_preload_HAD-W24_all_cn_R13.zip`).
    public var archiveFilename: String {
        URL(string: url)?.lastPathComponent ?? ""
    }

    /// True when the package originates from a HarmonyOS PC preload archive (such as MateBook Pro `HAD-W24`).
    public var isPCPackage: Bool {
        archiveFilename.localizedCaseInsensitiveContains("HAD-")
    }
}

/// Byte-range and raw-DEFLATE window descriptor for one partial slice of `update.bin`.
///
/// Serialized in JSON as a 5-element integer tuple `[compStart, compEnd, outOffset, plainStart, plainEnd]`:
/// - `compStart..<compEnd`: byte range in the `.zip` archive containing raw DEFLATE blocks.
/// - `outOffset`: uncompressed byte offset in `update.bin` corresponding to the start of `compStart`.
/// - `plainStart..<plainEnd`: verified-accurate uncompressed byte span in `update.bin` to retain
///   after inflating with a 32 KiB zero dictionary (prefix `outOffset..<plainStart` is warmup).
public struct PreloadPart: Codable, Equatable, Hashable, Sendable {
    public let compStart: Int64
    public let compEnd: Int64
    public let outOffset: Int64
    public let plainStart: Int64
    public let plainEnd: Int64

    public init(
        compStart: Int64,
        compEnd: Int64,
        outOffset: Int64,
        plainStart: Int64,
        plainEnd: Int64
    ) {
        self.compStart = compStart
        self.compEnd = compEnd
        self.outOffset = outOffset
        self.plainStart = plainStart
        self.plainEnd = plainEnd
    }

    /// Number of compressed bytes to fetch for this part.
    public var compressedLength: Int64 {
        compEnd - compStart
    }

    /// Number of verified uncompressed bytes produced by this part.
    public var plainLength: Int64 {
        plainEnd - plainStart
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var values: [Int64] = []
        values.reserveCapacity(5)
        while !container.isAtEnd {
            values.append(try container.decode(Int64.self))
        }
        guard values.count == 5 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "PreloadPart must be a 5-element integer array, got \(values.count) elements"
                )
            )
        }
        self.compStart = values[0]
        self.compEnd = values[1]
        self.outOffset = values[2]
        self.plainStart = values[3]
        self.plainEnd = values[4]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(compStart)
        try container.encode(compEnd)
        try container.encode(outOffset)
        try container.encode(plainStart)
        try container.encode(plainEnd)
    }
}

/// Raw catalog entry describing one version of a Huawei-preinstalled HarmonyOS app.
public struct PreloadAppEntry: Codable, Equatable, Hashable, Sendable {
    public let bundle: String
    public let name: String
    public let version: String
    public let code: Int64
    public let min: Int64
    public let types: [String]
    public let folder: String
    public let size: Int64
    public let files: [String: String]
    public let parts: [PreloadPart]
    public let package: Int

    public init(
        bundle: String,
        name: String,
        version: String,
        code: Int64,
        min: Int64,
        types: [String],
        folder: String,
        size: Int64,
        files: [String: String],
        parts: [PreloadPart],
        package: Int
    ) {
        self.bundle = bundle
        self.name = name
        self.version = version
        self.code = code
        self.min = min
        self.types = types
        self.folder = folder
        self.size = size
        self.files = files
        self.parts = parts
        self.package = package
    }

    /// Total compressed bytes that must be fetched across all parts.
    public var loadBytes: Int64 {
        parts.reduce(0) { $0 + $1.compressedLength }
    }

    /// Encoded major/minor/patch HarmonyOS platform level (`min / 1000`, e.g. `50003` for 5.0.3).
    public var minPlatformVersion: Int64 {
        min / 1000
    }

    /// Minimum OpenHarmony API version (`min % 1000`, e.g. `15`, `20`).
    public var minAPIVersion: Int {
        Int(min % 1000)
    }
}

/// Root Format-1 preload catalog JSON document (`preload.json`).
public struct PreloadCatalogDocument: Codable, Equatable, Sendable {
    public let format: Int
    public let made: Int64
    public let packages: [PreloadPackage]
    public let apps: [PreloadAppEntry]

    public init(format: Int, made: Int64, packages: [PreloadPackage], apps: [PreloadAppEntry]) {
        self.format = format
        self.made = made
        self.packages = packages
        self.apps = apps
    }

    /// Timestamp when the catalog was generated.
    public var madeDate: Date {
        Date(timeIntervalSince1970: TimeInterval(made))
    }
}

/// Deduplicated, package-resolved preload app descriptor ready for display and extraction.
public struct PreloadAppDescriptor: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { entry.bundle }

    public let entry: PreloadAppEntry
    public let package: PreloadPackage
    public let packageIndex: Int
    /// True for MateBook Pro / desktop-first PC apps (15 apps); false for cross-device universal apps (22 apps).
    public let isPCNative: Bool
    /// Curated English name/alias used for `en` locale presentation and bilingual search.
    public let englishAlias: String?

    public init(
        entry: PreloadAppEntry,
        package: PreloadPackage,
        packageIndex: Int,
        isPCNative: Bool,
        englishAlias: String?
    ) {
        self.entry = entry
        self.package = package
        self.packageIndex = packageIndex
        self.isPCNative = isPCNative
        self.englishAlias = englishAlias
    }

    public var bundle: String { entry.bundle }
    public var name: String { entry.name }
    public var version: String { entry.version }
    public var versionCode: Int64 { entry.code }
    public var minAPIVersion: Int { entry.minAPIVersion }
    public var folder: String { entry.folder }
    public var loadBytes: Int64 { entry.loadBytes }
    public var size: Int64 { entry.size }
    public var files: [String: String] { entry.files }
    public var parts: [PreloadPart] { entry.parts }
    public var fileCount: Int { entry.files.count }

    /// Returns a locale-appropriate display name, preferring the curated English alias under non-Chinese locales.
    public func displayName(for locale: Locale = .current) -> String {
        let lang = locale.language.languageCode?.identifier.lowercased() ?? "en"
        if lang.hasPrefix("zh") {
            return entry.name
        }
        if let alias = englishAlias, !alias.isEmpty {
            return alias
        }
        return entry.name
    }

    /// Case-insensitive search helper matching the catalog name, English alias, and bundle identifier.
    public func matchesSearch(_ rawQuery: String) -> Bool {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        if entry.name.localizedCaseInsensitiveContains(query) { return true }
        if entry.bundle.localizedCaseInsensitiveContains(query) { return true }
        if let alias = englishAlias, alias.localizedCaseInsensitiveContains(query) { return true }
        return false
    }
}

/// Outcome of refreshing the preload catalog from the remote repository.
public struct PreloadCatalogRefreshResult: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        case bundled
        case cached
        case remoteUpdated
        case remoteNotModified
    }

    public let document: PreloadCatalogDocument
    public let source: Source
    public let errorDescription: String?

    public init(
        document: PreloadCatalogDocument,
        source: Source,
        errorDescription: String? = nil
    ) {
        self.document = document
        self.source = source
        self.errorDescription = errorDescription
    }
}

/// Loads, validates, filters, and refreshes the HarmonyOS PC preinstalled app catalog.
public enum PreloadCatalog {
    public static let supportedFormatVersion = 1
    public static let maxImageLengthBytes: Int64 = 1 << 35 // 32 GiB sanity cap
    public static let defaultDeviceType = "2in1"
    public static let remoteRefreshTimeoutSeconds: TimeInterval = 8.0

    public static let defaultCatalogURL: URL = URL(
        string: "https://raw.githubusercontent.com/HongyuS/Macmony/main/docs/preload-catalog.json"
    )!

    private static let cachedCatalogFilename = "preload-catalog.cache.json"
    private static let cachedETagFilename = "preload-catalog.etag"

    /// Curated English aliases for the HarmonyOS PC preload apps (used in `en` locale and search).
    public static let englishAliases: [String: String] = [
        // MateBook Pro / PC-Native Apps (15)
        "com.strato.webprinter": "WebPrinter",
        "com.haozip2345.app": "2345 HaoZip",
        "com.xunlei.xmp": "Xunlei Player",
        "com.ss.ohpc.ugc.aweme": "Douyin PC",
        "com.haitai.htbrowser": "Haitai Browser",
        "com.edrawsoft.mindmaster.pc": "MindMaster",
        "com.photosir.himirage": "Wukong Image",
        "com.meitu.mtxxpro": "Meitu",
        "com.zwsoft.zwcad.PE": "ZWCAD",
        "com.foxit.foxitpdfeditor": "Foxit PDF Editor",
        "com.edrawsoft.edrawmax.pc": "EdrawMax",
        "com.dingtalk.hmos.pc": "DingTalk",
        "cn.wondershare.filmora.2in1": "Filmora",
        "com.lemon.lvpro": "CapCut Pro",
        "cn.wps.office.hap": "WPS Office PC",

        // Cross-Device Universal Apps (22)
        "com.xunmeng.pinduoduo.hos": "Pinduoduo",
        "com.kanyun.hos.leo": "Xiaoyuan AI",
        "com.wuba.life": "58.com",
        "com.ximalaya.ting.xmharmony": "Ximalaya",
        "com.zuoyebang.homework": "Zuoyebang",
        "com.xingin.xhs_hos": "Xiaohongshu (RedNote)",
        "yylx.danmaku.bili": "Bilibili",
        "com.xunlei.thunder": "Xunlei",
        "com.sankuai.hmeituan": "Meituan",
        "com.qiyi.video.hmy": "iQIYI",
        "com.vip.hosapp": "Vipshop",
        "com.youku.next": "Youku",
        "com.jd.hm.mall": "JD.com",
        "com.dragon.read.next": "Tomato Novel",
        "com.phoenix.read.next": "Hongguo Drama",
        "com.baidu.baiduapp": "Baidu",
        "com.ss.hm.article.news": "Toutiao",
        "com.quark.ohosbrowser": "Quark",
        "cn.wps.mobileoffice.hap": "WPS Mobile Edition",
        "com.ss.hm.ugc.aweme": "Douyin",
        "com.kuaishou.hmapp": "Kuaishou",
        "com.amap.hmapp": "Amap",
    ]

    // MARK: - Decoding & Strict Validation

    /// Decodes raw JSON data and runs full security & bounds validation.
    public static func parseAndValidate(_ data: Data) throws -> PreloadCatalogDocument {
        let document: PreloadCatalogDocument
        do {
            document = try JSONDecoder().decode(PreloadCatalogDocument.self, from: data)
        } catch {
            throw PreloadCatalogError.decodingFailed(error.localizedDescription)
        }
        try validate(document)
        return document
    }

    /// Strictly validates a decoded Format-1 preload catalog document.
    public static func validate(_ document: PreloadCatalogDocument) throws {
        guard document.format == supportedFormatVersion else {
            throw PreloadCatalogError.unsupportedFormat(document.format)
        }
        guard document.made >= 0 else {
            throw PreloadCatalogError.decodingFailed("Catalog timestamp 'made' cannot be negative")
        }

        for (index, pkg) in document.packages.enumerated() {
            do {
                _ = try FirmwareDownloader.validateHOTAURL(pkg.url)
            } catch {
                throw PreloadCatalogError.invalidPackageURL(index: index, url: pkg.url)
            }
            guard pkg.size > 0 else {
                throw PreloadCatalogError.invalidPackageBounds(index: index, detail: "Package size must be positive")
            }
            guard pkg.image >= 0 && pkg.image < pkg.length && pkg.length < maxImageLengthBytes else {
                throw PreloadCatalogError.invalidPackageBounds(
                    index: index,
                    detail: "Expected 0 <= image (\(pkg.image)) < length (\(pkg.length)) < \(maxImageLengthBytes)"
                )
            }
        }

        for app in document.apps {
            guard app.package >= 0 && app.package < document.packages.count else {
                throw PreloadCatalogError.invalidPackageReference(bundle: app.bundle, packageIndex: app.package)
            }
            let pkg = document.packages[app.package]

            guard isValidIdentifier(app.bundle) else {
                throw PreloadCatalogError.invalidAppIdentifier(
                    bundle: app.bundle,
                    detail: "Invalid bundle identifier"
                )
            }
            guard isValidIdentifier(app.folder) else {
                throw PreloadCatalogError.invalidAppIdentifier(
                    bundle: app.bundle,
                    detail: "Invalid folder name '\(app.folder)'"
                )
            }
            guard app.code >= 0 && app.min >= 0 && app.size >= 0 else {
                throw PreloadCatalogError.invalidAppIdentifier(
                    bundle: app.bundle,
                    detail: "Negative version code, min API version, or unpacked size"
                )
            }
            guard !app.files.isEmpty else {
                throw PreloadCatalogError.invalidAppIdentifier(
                    bundle: app.bundle,
                    detail: "App must declare at least one .hap or .hsp file"
                )
            }

            for (filename, sha256) in app.files {
                guard isValidIdentifier(filename),
                      filename.hasSuffix(".hap") || filename.hasSuffix(".hsp")
                else {
                    throw PreloadCatalogError.invalidFileEntry(
                        bundle: app.bundle,
                        file: filename,
                        detail: "Filename must match safe identifier rules and end with .hap or .hsp"
                    )
                }
                guard isValidSHA256Hex(sha256) else {
                    throw PreloadCatalogError.invalidFileEntry(
                        bundle: app.bundle,
                        file: filename,
                        detail: "SHA-256 digest must be exactly 64 lowercase hexadecimal characters"
                    )
                }
            }

            guard !app.parts.isEmpty else {
                throw PreloadCatalogError.invalidAppIdentifier(
                    bundle: app.bundle,
                    detail: "App must declare at least one compressed part"
                )
            }

            var totalLoad: Int64 = 0
            for (partIndex, part) in app.parts.enumerated() {
                guard part.compStart >= 0 && part.compStart < part.compEnd && part.compEnd <= pkg.size else {
                    throw PreloadCatalogError.invalidPartBounds(
                        bundle: app.bundle,
                        partIndex: partIndex,
                        detail: "Compressed range [\(part.compStart), \(part.compEnd)) outside package size \(pkg.size)"
                    )
                }
                guard part.outOffset >= 0 && part.outOffset <= part.plainStart
                    && part.plainStart < part.plainEnd && part.plainEnd <= pkg.length
                else {
                    throw PreloadCatalogError.invalidPartBounds(
                        bundle: app.bundle,
                        partIndex: partIndex,
                        detail: "Plain range [out=\(part.outOffset), plainStart=\(part.plainStart), plainEnd=\(part.plainEnd)) outside update.bin length \(pkg.length)"
                    )
                }
                let (nextLoad, overflow) = totalLoad.addingReportingOverflow(part.compressedLength)
                guard !overflow else {
                    throw PreloadCatalogError.invalidPartBounds(
                        bundle: app.bundle,
                        partIndex: partIndex,
                        detail: "Total compressed download size overflowed Int64"
                    )
                }
                totalLoad = nextLoad
            }
        }
    }

    // MARK: - PC Filtering & Deduplication

    /// Filters and deduplicates apps compatible with the target HarmonyOS device type, platform version,
    /// and guest API version.
    ///
    /// Selection rule per bundle:
    /// 1. `deviceType` (default `"2in1"`) must appear in `entry.types`.
    /// 2. When `firmwareVersion` is provided and parseable (e.g. `"7.0.0.105 SP10"` -> `70000`),
    ///    `entry.min / 1000 <= majorMinorPatch`.
    /// 3. When `guestAPIVersion` is known (e.g. `26`), `entry.min % 1000 <= guestAPIVersion`.
    /// 4. Among remaining entries for the same `bundle`, pick the highest `code`, breaking ties by
    ///    smallest `loadBytes`, then lowest `package` index.
    public static func compatibleApps(
        from document: PreloadCatalogDocument,
        deviceType: String = defaultDeviceType,
        firmwareVersion: String? = nil,
        guestAPIVersion: Int? = nil
    ) -> [PreloadAppDescriptor] {
        let maxPlatformVersion = firmwareVersion.flatMap(parsePlatformVersion) ?? Int64.max

        // Track bundles that ever ship in a HarmonyOS PC package (e.g., HAD-W24) so even if a
        // newer build is sourced from a tablet package (such as Meitu), PC-native classification stays accurate.
        var bundlesFromPCPackage: Set<String> = []
        for entry in document.apps {
            if entry.package >= 0 && entry.package < document.packages.count,
               document.packages[entry.package].isPCPackage
            {
                bundlesFromPCPackage.insert(entry.bundle)
            }
        }

        var grouped: [String: [PreloadAppEntry]] = [:]
        for entry in document.apps {
            guard entry.package >= 0 && entry.package < document.packages.count else { continue }
            guard entry.types.contains(deviceType) else { continue }
            guard entry.minPlatformVersion <= maxPlatformVersion else { continue }
            if let guestAPIVersion, entry.minAPIVersion > guestAPIVersion {
                continue
            }
            grouped[entry.bundle, default: []].append(entry)
        }

        var descriptors: [PreloadAppDescriptor] = []
        descriptors.reserveCapacity(grouped.count)

        for (_, candidates) in grouped {
            guard let chosen = candidates.max(by: { lhs, rhs in
                if lhs.code != rhs.code {
                    return lhs.code < rhs.code
                }
                if lhs.loadBytes != rhs.loadBytes {
                    return lhs.loadBytes > rhs.loadBytes
                }
                return lhs.package > rhs.package
            }) else {
                continue
            }

            let pkg = document.packages[chosen.package]
            let isPCNative = pkg.isPCPackage
                || bundlesFromPCPackage.contains(chosen.bundle)
                || (chosen.types.contains(defaultDeviceType) && !chosen.types.contains("phone"))

            descriptors.append(
                PreloadAppDescriptor(
                    entry: chosen,
                    package: pkg,
                    packageIndex: chosen.package,
                    isPCNative: isPCNative,
                    englishAlias: englishAliases[chosen.bundle]
                )
            )
        }

        return descriptors.sorted { lhs, rhs in
            if lhs.loadBytes != rhs.loadBytes {
                return lhs.loadBytes < rhs.loadBytes
            }
            return lhs.bundle < rhs.bundle
        }
    }

    // MARK: - Bundled, Cached & Remote ETag Loading

    /// Loads and validates the bundled offline copy of `preload.json` from `Bundle.module`.
    public static func loadBundled(bundle: Bundle? = nil) throws -> PreloadCatalogDocument {
        let resolvedBundle = bundle ?? .module
        let resourceURL = resolvedBundle.url(forResource: "preload", withExtension: "json")
            ?? resolvedBundle.url(forResource: "preload", withExtension: "json", subdirectory: "Resources")
        guard let resourceURL else {
            throw PreloadCatalogError.bundledCatalogUnavailable
        }
        let data: Data
        do {
            data = try Data(contentsOf: resourceURL)
        } catch {
            throw PreloadCatalogError.decodingFailed(error.localizedDescription)
        }
        return try parseAndValidate(data)
    }

    /// Loads the newest valid catalog between the bundled copy and any cached remote copy
    /// (enforcing monotonic `max(bundled.made, cached.made)`).
    public static func loadNewestAvailable(
        cacheDir: URL?,
        bundle: Bundle? = nil
    ) throws -> (document: PreloadCatalogDocument, source: PreloadCatalogRefreshResult.Source) {
        let bundled = try loadBundled(bundle: bundle)
        if let cachedData = loadCachedCatalogData(from: cacheDir),
           let cached = try? parseAndValidate(cachedData),
           cached.made > bundled.made
        {
            return (cached, .cached)
        }
        return (bundled, .bundled)
    }

    /// Attempts an optional remote catalog refresh using `If-None-Match` (ETag) with an 8-second timeout.
    ///
    /// Guarantees:
    /// - Rejects non-HTTPS URLs and any catalog failing full strict validation.
    /// - Enforces monotonic `made` timestamps so neither remote responses nor stale caches can downgrade
    ///   a newer bundled or cached catalog.
    /// - Writes validated updates atomically to `<cacheDir>/preload-catalog.cache.json`.
    /// - Always falls back cleanly to the newest local catalog when offline or on error.
    public static func refreshCatalog(
        catalogURL: URL? = defaultCatalogURL,
        cacheDir: URL?,
        bundle: Bundle? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) async throws -> PreloadCatalogRefreshResult {
        let local = try loadNewestAvailable(cacheDir: cacheDir, bundle: bundle)

        guard let catalogURL, catalogURL.scheme?.lowercased() == "https" else {
            return PreloadCatalogRefreshResult(
                document: local.document,
                source: local.source,
                errorDescription: catalogURL == nil ? nil : "Catalog URL must use HTTPS"
            )
        }

        let config: URLSessionConfiguration
        if let provided = sessionConfiguration {
            config = (provided.copy() as? URLSessionConfiguration) ?? provided
        } else {
            config = URLSessionConfiguration.ephemeral
        }
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = remoteRefreshTimeoutSeconds
        config.timeoutIntervalForResource = remoteRefreshTimeoutSeconds

        let cachedData = loadCachedCatalogData(from: cacheDir)
        let cachedETag = loadCachedETag(from: cacheDir)

        var request = URLRequest(url: catalogURL)
        request.timeoutInterval = remoteRefreshTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let cachedETag, !cachedETag.isEmpty, cachedData != nil {
            request.setValue(cachedETag, forHTTPHeaderField: "If-None-Match")
        }

        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return PreloadCatalogRefreshResult(
                    document: local.document,
                    source: local.source,
                    errorDescription: "Unexpected non-HTTP response"
                )
            }

            if http.statusCode == 304 {
                return PreloadCatalogRefreshResult(
                    document: local.document,
                    source: .remoteNotModified
                )
            }

            guard http.statusCode == 200 else {
                return PreloadCatalogRefreshResult(
                    document: local.document,
                    source: local.source,
                    errorDescription: "Catalog server returned HTTP \(http.statusCode)"
                )
            }

            let remote = try parseAndValidate(data)
            let etag = http.value(forHTTPHeaderField: "ETag")

            // Enforce monotonic freshness: never downgrade below the newest local catalog.
            if remote.made > local.document.made {
                saveCachedCatalog(data: data, etag: etag, to: cacheDir)
                return PreloadCatalogRefreshResult(
                    document: remote,
                    source: .remoteUpdated
                )
            }

            if remote.made == local.document.made {
                // Keep ETag warm for subsequent 304 responses without downgrading content.
                if let etag, !etag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    saveCachedCatalog(data: data, etag: etag, to: cacheDir)
                }
                return PreloadCatalogRefreshResult(
                    document: local.document,
                    source: .remoteNotModified
                )
            }

            return PreloadCatalogRefreshResult(
                document: local.document,
                source: local.source,
                errorDescription: "Remote catalog timestamp (\(remote.made)) is older than local catalog (\(local.document.made))"
            )
        } catch {
            return PreloadCatalogRefreshResult(
                document: local.document,
                source: local.source,
                errorDescription: error.localizedDescription
            )
        }
    }

    // MARK: - Local Package Matching

    /// Matches user-supplied local `update_full_preload_*.zip` files (or directories containing them)
    /// against catalog packages by exact regular file byte size.
    ///
    /// Returns a map of `packageIndex -> localZipURL`.
    public static func matchLocalPackages(
        at urls: [URL],
        in document: PreloadCatalogDocument
    ) -> [Int: URL] {
        var sizeToPackageIndices: [Int64: [Int]] = [:]
        for (index, pkg) in document.packages.enumerated() {
            sizeToPackageIndices[pkg.size, default: []].append(index)
        }

        var candidates: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let children = try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for child in children where child.pathExtension.lowercased() == "zip" {
                        candidates.append(child)
                    }
                }
            } else {
                candidates.append(url)
            }
        }

        var matched: [Int: URL] = [:]
        for candidate in candidates {
            guard let fileSize = regularFileSize(at: candidate),
                  let indices = sizeToPackageIndices[fileSize]
            else {
                continue
            }
            for index in indices where matched[index] == nil {
                matched[index] = candidate
            }
        }
        return matched
    }

    /// Matches a single local preload `.zip` file to a package index in `document` by exact byte size.
    public static func matchLocalPackage(
        at url: URL,
        in document: PreloadCatalogDocument
    ) -> Int? {
        guard let fileSize = regularFileSize(at: url) else { return nil }
        return document.packages.firstIndex { $0.size == fileSize }
    }

    // MARK: - Internal Helpers

    /// Parses leading `major.minor.patch` from strings like `"7.0.0.105 SP10"` into `major*10000 + minor*100 + patch`.
    internal static func parsePlatformVersion(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let token = trimmed.split(whereSeparator: \.isWhitespace).first ?? Substring(trimmed)
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let major = Int64(parts[0]), major >= 0,
              let minor = Int64(parts[1]), minor >= 0 && minor < 100,
              let patch = Int64(parts[2]), patch >= 0 && patch < 100
        else {
            return nil
        }
        return major * 10_000 + minor * 100 + patch
    }

    /// Strict ASCII identifier check (`^[A-Za-z0-9][A-Za-z0-9_.-]{0,199}$`) with explicit `..` rejection.
    internal static func isValidIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty && bytes.count <= 200 else { return false }
        guard !value.contains("..") else { return false }

        func isASCIIAlphaNum(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        func isAllowedBody(_ b: UInt8) -> Bool {
            isASCIIAlphaNum(b) || b == 0x5F || b == 0x2E || b == 0x2D // '_', '.', '-'
        }

        guard isASCIIAlphaNum(bytes[0]) else { return false }
        for b in bytes.dropFirst() {
            if !isAllowedBody(b) { return false }
        }
        return true
    }

    /// Validates an exact 64-character lowercase ASCII hexadecimal SHA-256 digest.
    internal static func isValidSHA256Hex(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) // '0'-'9', 'a'-'f'
        }
    }

    private static func regularFileSize(at url: URL) -> Int64? {
        var st = Darwin.stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return Int64(st.st_size)
    }

    private static func loadCachedCatalogData(from cacheDir: URL?) -> Data? {
        guard let cacheDir else { return nil }
        return try? Data(contentsOf: cacheDir.appendingPathComponent(cachedCatalogFilename))
    }

    private static func loadCachedETag(from cacheDir: URL?) -> String? {
        guard let cacheDir else { return nil }
        guard let raw = try? String(
            contentsOf: cacheDir.appendingPathComponent(cachedETagFilename),
            encoding: .utf8
        ) else {
            return nil
        }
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
            // Best-effort cache write; offline fallback always remains valid.
        }
    }
}
