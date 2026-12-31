import Foundation

/// Fetched raw icon bytes returned by `AppGalleryIconClient`, tagged with whether they came from disk cache.
public struct AppGalleryIconPayload: Equatable, Sendable {
    public let data: Data
    public let fromDiskCache: Bool

    public init(data: Data, fromDiskCache: Bool) {
        self.data = data
        self.fromDiskCache = fromDiskCache
    }
}

/// Typed errors emitted internally and surfaced for diagnostics/testing by `AppGalleryIconClient`.
public enum AppGalleryIconError: Error, LocalizedError, Equatable, Sendable {
    case invalidBundleName(String)
    case disallowedURL(String)
    case redirectRejected(from: String, to: String?)
    case payloadTooLarge(limitBytes: Int)
    case httpError(Int)
    case tokenExpired
    case invalidTokenResponse
    case iconNotFound(String)
    case invalidImageData
    case networkError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidBundleName(let name):
            return "Invalid HarmonyOS bundle identifier: \(name)"
        case .disallowedURL(let url):
            return "Rejected disallowed AppGallery URL: \(url)"
        case .redirectRejected(let from, let to):
            if let to, !to.isEmpty {
                return "Rejected disallowed redirect from \(from) to \(to)"
            }
            return "Rejected disallowed redirect from \(from)"
        case .payloadTooLarge(let limit):
            return "AppGallery icon payload exceeded maximum allowed size (\(limit) bytes)"
        case .httpError(let status):
            return "AppGallery returned HTTP \(status)"
        case .tokenExpired:
            return "AppGallery interface token expired or was rejected"
        case .invalidTokenResponse:
            return "AppGallery returned an invalid interface token response"
        case .iconNotFound(let bundle):
            return "AppGallery icon metadata not found for \(bundle)"
        case .invalidImageData:
            return "Downloaded AppGallery icon payload is not a valid image"
        case .networkError(let detail):
            return "AppGallery network error: \(detail)"
        case .cancelled:
            return "AppGallery icon request was cancelled"
        }
    }
}

/// Asynchronous, clean-room client for fetching official HarmonyOS app icons from Huawei AppGallery's
/// public web API (`getInterfaceCode` -> `harmony/page-detail` -> `appimg-drcn.dbankcdn.com`).
///
/// Design invariants:
/// - Zero network or disk I/O during `init()`.
/// - Serializes anonymous JWT acquisition so concurrent lookups share one token call, proactively
///   refreshes before the 900s expiry (default 840s), and auto-refreshes + retries once on HTTP 403
///   or `rtnCode == 1002`.
/// - Enforces strict HTTPS host allowlists for both API and icon CDN endpoints, blocks disallowed
///   cross-host redirects via `URLSessionTaskDelegate`, caps icon payloads at 2 MiB while streaming,
///   and validates strict bundle identifier filenames to prevent path traversal.
/// - Coalesces concurrent fetches for the same `bundleName`, caps concurrent remote requests, and
///   persists validated icons in an off-main-thread disk cache (14-day TTL) with 10-minute
///   negative-cache backoff on failures.
public actor AppGalleryIconClient {
    public static let apiHost = "web-drcn.hispace.dbankcloud.com"
    public static let tokenEndpointURL = URL(string: "https://web-drcn.hispace.dbankcloud.com/edge/webedge/getInterfaceCode")!
    public static let pageDetailEndpointURL = URL(string: "https://web-drcn.hispace.dbankcloud.com/edge/harmony/page-detail")!

    public static let allowedIconHostSuffixes: [String] = [
        "dbankcdn.com",
        "hicloud.com",
        "dbankcloud.com",
    ]

    public static let defaultMaxConcurrentFetches: Int = 6
    public static let defaultMaxIconBytes: Int = 2 * 1024 * 1024 // 2 MiB
    public static let defaultMaxAPIResponseBytes: Int = 512 * 1024 // 512 KiB
    public static let defaultTokenTTLSeconds: TimeInterval = 840 // Proactive refresh before 900s JWT exp
    public static let defaultCacheTTLSeconds: TimeInterval = 14 * 24 * 60 * 60 // 14 days
    public static let defaultNegativeCacheTTLSeconds: TimeInterval = 10 * 60 // 10 minutes
    public static let defaultRequestTimeoutSeconds: TimeInterval = 10.0

    private static let userAgent = "Macmony/1.0"
    private static let maxIconRedirects = 3

    private struct CachedToken: Sendable {
        let jwt: String
        let expiresAt: Date
    }

    private let cacheDirectory: URL?
    private let maxConcurrentFetches: Int
    private let maxIconBytes: Int
    private let tokenTTLSeconds: TimeInterval
    private let cacheTTLSeconds: TimeInterval
    private let negativeCacheTTLSeconds: TimeInterval
    private let identityID: String
    private let clock: @Sendable () -> Date

    private let coordinator: TransferCoordinator
    private let session: URLSession

    private var cachedToken: CachedToken?
    private var inFlightTokenTask: Task<String, Error>?
    private var inFlightBundleTasks: [String: Task<AppGalleryIconPayload?, Never>] = [:]
    private var negativeCache: [String: Date] = [:]

    private var activeRemoteSlots: Int = 0
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []

    /// Creates a new AppGallery icon client without performing any network or filesystem work.
    public init(
        cacheDirectory: URL? = AppGalleryIconClient.defaultCacheDirectory(),
        sessionConfiguration: URLSessionConfiguration? = nil,
        maxConcurrentFetches: Int = AppGalleryIconClient.defaultMaxConcurrentFetches,
        maxIconBytes: Int = AppGalleryIconClient.defaultMaxIconBytes,
        tokenTTLSeconds: TimeInterval = AppGalleryIconClient.defaultTokenTTLSeconds,
        cacheTTLSeconds: TimeInterval = AppGalleryIconClient.defaultCacheTTLSeconds,
        negativeCacheTTLSeconds: TimeInterval = AppGalleryIconClient.defaultNegativeCacheTTLSeconds,
        identityID: String = UUID().uuidString.lowercased(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cacheDirectory = cacheDirectory?.standardizedFileURL
        self.maxConcurrentFetches = max(1, maxConcurrentFetches)
        self.maxIconBytes = max(1024, maxIconBytes)
        self.tokenTTLSeconds = max(1, tokenTTLSeconds)
        self.cacheTTLSeconds = max(1, cacheTTLSeconds)
        self.negativeCacheTTLSeconds = max(1, negativeCacheTTLSeconds)
        self.identityID = identityID
        self.clock = clock

        let config: URLSessionConfiguration
        if let provided = sessionConfiguration {
            config = (provided.copy() as? URLSessionConfiguration) ?? provided
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.requestCachePolicy = .reloadIgnoringLocalCacheData
            ephemeral.urlCache = nil
            ephemeral.httpCookieAcceptPolicy = .never
            ephemeral.httpShouldSetCookies = false
            ephemeral.timeoutIntervalForRequest = Self.defaultRequestTimeoutSeconds
            ephemeral.timeoutIntervalForResource = Self.defaultRequestTimeoutSeconds * 2
            ephemeral.httpMaximumConnectionsPerHost = max(6, maxConcurrentFetches)
            config = ephemeral
        }

        let coordinator = TransferCoordinator()
        self.coordinator = coordinator
        self.session = URLSession(configuration: config, delegate: coordinator, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Standard macOS user cache location (`~/Library/Caches/Macmony/AppGalleryIcons`).
    public static func defaultCacheDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Macmony", isDirectory: true)
            .appendingPathComponent("AppGalleryIcons", isDirectory: true)
    }

    // MARK: - Public API

    /// Fetches raw icon bytes (WebP or PNG) for `bundleName`, consulting the on-disk cache first,
    /// coalescing concurrent lookups, and falling back to `nil` cleanly on offline/miss/error.
    public func fetchIconData(for bundleName: String) async -> AppGalleryIconPayload? {
        guard Self.isSafeBundleName(bundleName) else {
            return nil
        }

        // 1. Check valid, non-expired disk cache first (no concurrency slot needed).
        if let cached = readValidDiskCache(for: bundleName) {
            return AppGalleryIconPayload(data: cached, fromDiskCache: true)
        }

        // 2. Respect negative-cache backoff window for recently failed/missing bundles.
        if let blockedUntil = negativeCache[bundleName] {
            if clock() < blockedUntil {
                return nil
            }
            negativeCache.removeValue(forKey: bundleName)
        }

        // 3. Coalesce concurrent remote requests for the same bundle.
        if let existing = inFlightBundleTasks[bundleName] {
            return await existing.value
        }

        let task = Task<AppGalleryIconPayload?, Never> { [self] in
            await self.performCoalescedRemoteFetch(for: bundleName)
        }
        inFlightBundleTasks[bundleName] = task
        return await task.value
    }

    /// Clears all negative-cache backoff entries (e.g., on explicit user Refresh).
    public func clearNegativeCache() {
        negativeCache.removeAll()
    }

    /// Removes the on-disk cached icon and any negative-cache entry for `bundleName`
    /// (for example, when downstream `ImageIO` decoding rejects a corrupt cached file).
    public func invalidateCachedIcon(for bundleName: String) {
        negativeCache.removeValue(forKey: bundleName)
        guard let fileURL = cacheFileURL(for: bundleName) else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Records a downstream decode failure in the negative cache and removes any cached file.
    public func recordDecodeFailure(for bundleName: String) {
        if let fileURL = cacheFileURL(for: bundleName) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        recordNegativeCache(for: bundleName)
    }

    // MARK: - URL, Payload & Identifier Security Validators

    /// Validates an AppGallery API URL (`https://web-drcn.hispace.dbankcloud.com/...`, no credentials/ports).
    public static func validateAPIURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let host = components.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              host == apiHost
        else {
            throw AppGalleryIconError.disallowedURL(raw)
        }
        return url
    }

    /// Validates an AppGallery icon CDN URL (`https` on `*.dbankcdn.com` / `*.hicloud.com` / `*.dbankcloud.com`,
    /// no credentials or custom ports).
    public static func validateIconURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let rawHost = components.host
        else {
            throw AppGalleryIconError.disallowedURL(raw)
        }

        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let allowed = allowedIconHostSuffixes.contains { suffix in
            host == suffix || host.hasSuffix(".\(suffix)")
        }
        guard allowed else {
            throw AppGalleryIconError.disallowedURL(raw)
        }
        return url
    }

    /// Strict bundle identifier sanitization preventing path traversal or unsafe cache filenames.
    public static func isSafeBundleName(_ bundleName: String) -> Bool {
        PreloadCatalog.isValidIdentifier(bundleName)
    }

    /// Validates that raw bytes begin with a recognized PNG, WebP, or JPEG image signature.
    public static func isValidImagePayload(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let bytes = Array(data.prefix(16))

        // PNG: 89 50 4E 47 0D 0A 1A 0A (minimum valid PNG is >= 24 bytes)
        if data.count >= 24,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A
        {
            return true
        }

        // WebP: "RIFF" <4-byte size> "WEBP" (minimum >= 20 bytes)
        if data.count >= 20,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50
        {
            return true
        }

        // JPEG: FF D8 FF
        if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return true
        }

        return false
    }

    /// Parses the icon URL string from a `harmony/page-detail` JSON payload.
    ///
    /// Throws `.tokenExpired` when `rtnCode == 1002`, and `.iconNotFound` when the app is filtered
    /// or absent from `pages[].data.cardlist.layoutData[].data[].list[].refs_app.icon`.
    public static func parseIconURL(fromPageDetailJSON data: Data, bundleName: String) throws -> URL {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppGalleryIconError.iconNotFound(bundleName)
        }

        if let code = parseIntValue(root["rtnCode"]) {
            if code == 1002 {
                throw AppGalleryIconError.tokenExpired
            }
            if code != 0 {
                throw AppGalleryIconError.iconNotFound(bundleName)
            }
        }

        guard let pages = root["pages"] as? [[String: Any]] else {
            throw AppGalleryIconError.iconNotFound(bundleName)
        }

        var fallbackIconString: String?
        for page in pages {
            guard let pageData = page["data"] as? [String: Any],
                  let cardlist = pageData["cardlist"] as? [String: Any],
                  let layoutData = cardlist["layoutData"] as? [[String: Any]]
            else {
                continue
            }

            for layout in layoutData {
                guard let sections = layout["data"] as? [[String: Any]] else { continue }
                for section in sections {
                    guard let list = section["list"] as? [[String: Any]] else { continue }
                    for item in list {
                        guard let refsApp = item["refs_app"] as? [String: Any],
                              let icon = refsApp["icon"] as? String
                        else {
                            continue
                        }
                        let trimmed = icon.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }

                        if let pkg = refsApp["package"] as? String, pkg == bundleName {
                            return try validateIconURL(trimmed)
                        }
                        if fallbackIconString == nil {
                            fallbackIconString = trimmed
                        }
                    }
                }
            }
        }

        guard let fallbackIconString else {
            throw AppGalleryIconError.iconNotFound(bundleName)
        }
        return try validateIconURL(fallbackIconString)
    }

    /// Parses the anonymous HS384 JWT returned by `edge/webedge/getInterfaceCode`.
    public static func parseInterfaceToken(from data: Data) throws -> String {
        var candidate: String?

        // Primary format: JSON string literal ("eyJ...").
        if let decodedString = try? JSONDecoder().decode(String.self, from: data) {
            candidate = decodedString
        } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["interfaceCode", "data", "token"] {
                if let value = obj[key] as? String {
                    candidate = value
                    break
                }
            }
        } else if let raw = String(data: data, encoding: .utf8) {
            candidate = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        }

        guard let token = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty,
              token.count <= 4096,
              !token.contains(where: { $0.isNewline || $0.isWhitespace })
        else {
            throw AppGalleryIconError.invalidTokenResponse
        }
        return token
    }

    // MARK: - Internal Coalesced Fetch & Concurrency Control

    private func performCoalescedRemoteFetch(for bundleName: String) async -> AppGalleryIconPayload? {
        defer {
            inFlightBundleTasks.removeValue(forKey: bundleName)
        }

        await acquireConcurrencySlot()
        defer { releaseConcurrencySlot() }

        do {
            let iconURL = try await resolveIconURLWithTokenRetry(for: bundleName)
            let bytes = try await downloadIconBytes(from: iconURL)
            guard Self.isValidImagePayload(bytes) else {
                throw AppGalleryIconError.invalidImageData
            }
            writeDiskCache(bytes, for: bundleName)
            negativeCache.removeValue(forKey: bundleName)
            return AppGalleryIconPayload(data: bytes, fromDiskCache: false)
        } catch let err as AppGalleryIconError where err == .cancelled {
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            recordNegativeCache(for: bundleName)
            return nil
        }
    }

    private func acquireConcurrencySlot() async {
        if activeRemoteSlots < maxConcurrentFetches {
            activeRemoteSlots += 1
            return
        }
        await withCheckedContinuation { continuation in
            slotWaiters.append(continuation)
        }
    }

    private func releaseConcurrencySlot() {
        if !slotWaiters.isEmpty {
            let next = slotWaiters.removeFirst()
            next.resume()
        } else {
            activeRemoteSlots = max(0, activeRemoteSlots - 1)
        }
    }

    // MARK: - Token Management

    private func acquireToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let cached = cachedToken, clock() < cached.expiresAt {
            return cached.jwt
        }

        if let existing = inFlightTokenTask {
            return try await existing.value
        }

        let tokenTask = Task<String, Error> { [self] in
            try await self.requestNewInterfaceToken()
        }
        inFlightTokenTask = tokenTask

        do {
            let jwt = try await tokenTask.value
            inFlightTokenTask = nil
            cachedToken = CachedToken(
                jwt: jwt,
                expiresAt: clock().addingTimeInterval(tokenTTLSeconds)
            )
            return jwt
        } catch {
            inFlightTokenTask = nil
            throw error
        }
    }

    private func invalidateToken(ifMatching failedJWT: String) {
        if cachedToken?.jwt == failedJWT {
            cachedToken = nil
        }
    }

    private func requestNewInterfaceToken() async throws -> String {
        let url = try Self.validateAPIURL(Self.tokenEndpointURL.absoluteString)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.defaultRequestTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(identityID, forHTTPHeaderField: "Identity-Id")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("{}".utf8)

        let (data, http) = try await coordinator.perform(
            session: session,
            request: request,
            maxBytes: Self.defaultMaxAPIResponseBytes,
            maxRedirects: 0,
            allowRedirect: { _ in false }
        )

        guard http.statusCode == 200 else {
            throw AppGalleryIconError.httpError(http.statusCode)
        }
        return try Self.parseInterfaceToken(from: data)
    }

    // MARK: - Page Detail Lookup & Icon Download

    private func resolveIconURLWithTokenRetry(for bundleName: String) async throws -> URL {
        let firstJWT = try await acquireToken(forceRefresh: false)
        do {
            return try await fetchPageDetailIconURL(for: bundleName, jwt: firstJWT)
        } catch AppGalleryIconError.tokenExpired {
            invalidateToken(ifMatching: firstJWT)
            // If another concurrent request already refreshed to a newer token, reuse it instead of double-refreshing.
            let refreshedJWT = try await acquireToken(forceRefresh: false)
            return try await fetchPageDetailIconURL(for: bundleName, jwt: refreshedJWT)
        }
    }

    private func fetchPageDetailIconURL(for bundleName: String, jwt: String) async throws -> URL {
        let url = try Self.validateAPIURL(Self.pageDetailEndpointURL.absoluteString)
        let epochMs = Int64((clock().timeIntervalSince1970 * 1000.0).rounded())

        let payload: [String: Any] = [
            "pageNum": 1,
            "pageSize": 1,
            "pageId": "webAgPackage|\(bundleName)",
            "clientPackage": "com.huawei.hmsapp.appgallery",
            "accountZone": "CN",
        ]
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.defaultRequestTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(identityID, forHTTPHeaderField: "Identity-Id")
        request.setValue("\(jwt)_\(epochMs)", forHTTPHeaderField: "Interface-Code")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        let (data, http) = try await coordinator.perform(
            session: session,
            request: request,
            maxBytes: Self.defaultMaxAPIResponseBytes,
            maxRedirects: 0,
            allowRedirect: { _ in false }
        )

        if http.statusCode == 403 {
            throw AppGalleryIconError.tokenExpired
        }
        guard http.statusCode == 200 else {
            throw AppGalleryIconError.httpError(http.statusCode)
        }
        return try Self.parseIconURL(fromPageDetailJSON: data, bundleName: bundleName)
    }

    private func downloadIconBytes(from iconURL: URL) async throws -> Data {
        let validated = try Self.validateIconURL(iconURL.absoluteString)
        var request = URLRequest(url: validated)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.defaultRequestTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, http) = try await coordinator.perform(
            session: session,
            request: request,
            maxBytes: maxIconBytes,
            maxRedirects: Self.maxIconRedirects,
            allowRedirect: { candidateURL in
                (try? AppGalleryIconClient.validateIconURL(candidateURL.absoluteString)) != nil
            }
        )

        guard http.statusCode == 200 else {
            throw AppGalleryIconError.httpError(http.statusCode)
        }
        guard data.count <= maxIconBytes else {
            throw AppGalleryIconError.payloadTooLarge(limitBytes: maxIconBytes)
        }
        return data
    }

    // MARK: - Disk & Negative Cache Helpers

    private func cacheFileURL(for bundleName: String) -> URL? {
        guard let cacheDirectory, Self.isSafeBundleName(bundleName) else { return nil }
        let fileURL = cacheDirectory.appendingPathComponent("\(bundleName).icon", isDirectory: false).standardizedFileURL
        let rootPrefix = cacheDirectory.path.hasSuffix("/") ? cacheDirectory.path : cacheDirectory.path + "/"
        guard fileURL.path.hasPrefix(rootPrefix) else { return nil }
        return fileURL
    }

    private func readValidDiskCache(for bundleName: String) -> Data? {
        guard let fileURL = cacheFileURL(for: bundleName) else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return nil }

        guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true
        else {
            try? fm.removeItem(at: fileURL)
            return nil
        }

        if let fileSize = values.fileSize, fileSize > maxIconBytes {
            try? fm.removeItem(at: fileURL)
            return nil
        }

        if let modifiedAt = values.contentModificationDate {
            let age = clock().timeIntervalSince(modifiedAt)
            if age > cacheTTLSeconds {
                return nil
            }
        }

        guard let data = try? Data(contentsOf: fileURL),
              data.count <= maxIconBytes,
              Self.isValidImagePayload(data)
        else {
            // Corrupt or truncated file on disk: remove immediately so remote fetch self-heals it.
            try? fm.removeItem(at: fileURL)
            return nil
        }
        return data
    }

    private func writeDiskCache(_ data: Data, for bundleName: String) {
        guard let cacheDirectory, let fileURL = cacheFileURL(for: bundleName) else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.modificationDate: clock()], ofItemAtPath: fileURL.path)
        } catch {
            // Best-effort disk caching; failure does not block returning the fetched icon.
        }
    }

    private func recordNegativeCache(for bundleName: String) {
        negativeCache[bundleName] = clock().addingTimeInterval(negativeCacheTTLSeconds)
    }

    private static func parseIntValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int { return intVal }
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.intValue
        }
        if let str = raw as? String {
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}

// MARK: - Streaming Size-Capped & Redirect-Validating URLSession Delegate

private final class TransferCoordinator: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class TransferState {
        let maxBytes: Int
        let maxRedirects: Int
        let allowRedirect: @Sendable (URL) -> Bool
        var redirectCount: Int = 0
        var response: HTTPURLResponse?
        var buffer = Data()
        var overrideError: AppGalleryIconError?
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?

        init(
            maxBytes: Int,
            maxRedirects: Int,
            allowRedirect: @escaping @Sendable (URL) -> Bool,
            continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
        ) {
            self.maxBytes = maxBytes
            self.maxRedirects = maxRedirects
            self.allowRedirect = allowRedirect
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var transfers: [Int: TransferState] = [:]

    func perform(
        session: URLSession,
        request: URLRequest,
        maxBytes: Int,
        maxRedirects: Int,
        allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                transfers[taskID] = TransferState(
                    maxBytes: maxBytes,
                    maxRedirects: maxRedirects,
                    allowRedirect: allowRedirect,
                    continuation: continuation
                )
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        let sourceURL = task.originalRequest?.url?.absoluteString ?? response.url?.absoluteString ?? ""
        let location = response.value(forHTTPHeaderField: "Location") ?? request.url?.absoluteString

        lock.lock()
        guard let state = transfers[taskID] else {
            lock.unlock()
            completionHandler(nil)
            return
        }
        let permitted: Bool
        if state.redirectCount < state.maxRedirects,
           let nextURL = request.url,
           state.allowRedirect(nextURL)
        {
            state.redirectCount += 1
            permitted = true
        } else {
            state.overrideError = .redirectRejected(from: sourceURL, to: location)
            permitted = false
        }
        lock.unlock()

        if permitted {
            completionHandler(request)
        } else {
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let taskID = dataTask.taskIdentifier
        lock.lock()
        guard let state = transfers[taskID] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        if let http = response as? HTTPURLResponse {
            state.response = http
            if (300...399).contains(http.statusCode) {
                let sourceURL = dataTask.originalRequest?.url?.absoluteString ?? http.url?.absoluteString ?? ""
                let location = http.value(forHTTPHeaderField: "Location")
                state.overrideError = .redirectRejected(from: sourceURL, to: location)
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        }

        if response.expectedContentLength > Int64(state.maxBytes) {
            state.overrideError = .payloadTooLarge(limitBytes: state.maxBytes)
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskID = dataTask.taskIdentifier
        var exceeded = false
        lock.lock()
        if let state = transfers[taskID] {
            if state.buffer.count + data.count > state.maxBytes {
                state.overrideError = .payloadTooLarge(limitBytes: state.maxBytes)
                exceeded = true
            } else {
                state.buffer.append(data)
            }
        }
        lock.unlock()
        if exceeded {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        lock.lock()
        let state = transfers.removeValue(forKey: taskID)
        lock.unlock()

        guard let state, let continuation = state.continuation else { return }
        state.continuation = nil

        if let overrideError = state.overrideError {
            continuation.resume(throwing: overrideError)
            return
        }

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                continuation.resume(throwing: AppGalleryIconError.cancelled)
            } else {
                continuation.resume(throwing: AppGalleryIconError.networkError(error.localizedDescription))
            }
            return
        }

        guard let http = state.response else {
            continuation.resume(throwing: AppGalleryIconError.networkError("Missing HTTP response"))
            return
        }

        continuation.resume(returning: (state.buffer, http))
    }
}
