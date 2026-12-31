import Foundation
import Testing
@testable import MacmonyVMM

// MARK: - Deterministic URLProtocol Mock

private final class MockIconURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> MockOutcome

    enum MockOutcome: Sendable {
        case response(statusCode: Int, headers: [String: String], body: Data, chunkSize: Int? = nil)
        case redirect(statusCode: Int, location: String)
        case error(Error)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlersBySessionID: [String: Handler] = [:]

    static let sessionIDHeader = "X-Test-Session-ID"

    static func register(sessionID: String, handler: @escaping Handler) {
        lock.withLock { handlersBySessionID[sessionID] = handler }
    }

    static func unregister(sessionID: String) {
        lock.withLock { _ = handlersBySessionID.removeValue(forKey: sessionID) }
    }

    static func makeConfiguration(sessionID: String) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockIconURLProtocol.self]
        config.httpAdditionalHeaders = [sessionIDHeader: sessionID]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let sessionID = request.value(forHTTPHeaderField: Self.sessionIDHeader) ?? ""
        let handler = Self.lock.withLock { Self.handlersBySessionID[sessionID] }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        // Preserve request body when Foundation converts httpBody into httpBodyStream.
        var normalized = request
        if normalized.httpBody == nil, let stream = normalized.httpBodyStream {
            stream.open()
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            stream.close()
            normalized.httpBody = data
        }

        do {
            let outcome = try handler(normalized)
            switch outcome {
            case .response(let statusCode, let headers, let body, let chunkSize):
                let url = request.url ?? URL(string: "https://web-drcn.hispace.dbankcloud.com")!
                let http = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                if let chunkSize, chunkSize > 0, body.count > chunkSize {
                    var offset = 0
                    while offset < body.count {
                        let end = min(body.count, offset + chunkSize)
                        client?.urlProtocol(self, didLoad: body.subdata(in: offset..<end))
                        offset = end
                    }
                } else if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: body)
                }
                client?.urlProtocolDidFinishLoading(self)

            case .redirect(let statusCode, let location):
                let url = request.url ?? URL(string: "https://appimg-drcn.dbankcdn.com")!
                let http = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": location]
                )!
                if let nextURL = URL(string: location) {
                    let nextReq = URLRequest(url: nextURL)
                    client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: http)
                } else {
                    client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                }

            case .error(let err):
                client?.urlProtocol(self, didFailWithError: err)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Test Clock & Counters

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_798_700_000)) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int = 0

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }

    var current: Int {
        lock.withLock { value }
    }
}

// MARK: - Synthetic Icon & JSON Fixtures

private enum IconFixtures {
    /// Valid minimal 24+ byte PNG signature payload for deterministic client validation tests.
    static func makePNG(tag: UInt8 = 1, extraBytes: Int = 64) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52])
        data.append(Data(repeating: tag, count: max(16, extraBytes)))
        return data
    }

    /// Valid minimal WebP RIFF/WEBP payload.
    static func makeWebP(tag: UInt8 = 2, extraBytes: Int = 64) -> Data {
        var data = Data("RIFF".utf8)
        data.append(contentsOf: [0x48, 0x00, 0x00, 0x00])
        data.append(Data("WEBP".utf8))
        data.append(Data("VP8 ".utf8))
        data.append(Data(repeating: tag, count: max(16, extraBytes)))
        return data
    }

    static func pageDetailJSON(
        bundleName: String,
        iconURL: String,
        rtnCode: Int = 0
    ) -> Data {
        let obj: [String: Any] = [
            "rtnCode": rtnCode,
            "pages": [
                [
                    "data": [
                        "cardlist": [
                            "layoutData": [
                                [
                                    "data": [
                                        [
                                            "list": [
                                                [
                                                    "refs_app": [
                                                        "package": bundleName,
                                                        "icon": iconURL,
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    static func makeTempCacheDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-icon-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

// MARK: - Suite

@Suite("AppGalleryIconClient Security, Token, Caching & Coalescing Tests")
struct AppGalleryIconClientTests {
    @Test("JWT is fetched once, reused across concurrent requests, and parses page-detail WebP/PNG icons")
    func jwtReuseAndPageDetailParsing() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let tokenCalls = AtomicInt()
        let detailCalls = AtomicInt()
        let iconCalls = AtomicInt()

        let wpsWebP = IconFixtures.makeWebP(tag: 0x11)
        let dingPNG = IconFixtures.makePNG(tag: 0x22)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                tokenCalls.increment()
                #expect(req.value(forHTTPHeaderField: "Identity-Id") == "test-id-1")
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data("\"jwt.token.one\"".utf8)
                )
            }
            if path.hasSuffix("/page-detail") {
                detailCalls.increment()
                let code = req.value(forHTTPHeaderField: "Interface-Code") ?? ""
                #expect(code.hasPrefix("jwt.token.one_"))
                let bodyObj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any]
                let pageId = bodyObj?["pageId"] as? String ?? ""
                if pageId == "webAgPackage|cn.wps.office.hap" {
                    return .response(
                        statusCode: 200,
                        headers: ["Content-Type": "application/json"],
                        body: IconFixtures.pageDetailJSON(
                            bundleName: "cn.wps.office.hap",
                            iconURL: "https://appimg-drcn.dbankcdn.com/application/icon144/phone/wps.webp"
                        )
                    )
                }
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.dingtalk.hmos.pc",
                        iconURL: "https://appimg-drcn.dbankcdn.com/application/icon144/pc/dingtalk.png"
                    )
                )
            }
            if path.hasSuffix("/wps.webp") {
                iconCalls.increment()
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/octet-stream"],
                    body: wpsWebP
                )
            }
            if path.hasSuffix("/dingtalk.png") {
                iconCalls.increment()
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/octet-stream"],
                    body: dingPNG
                )
            }
            return .response(statusCode: 404, headers: [:], body: Data())
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID),
            identityID: "test-id-1"
        )

        async let first = client.fetchIconData(for: "cn.wps.office.hap")
        async let second = client.fetchIconData(for: "com.dingtalk.hmos.pc")
        let (res1, res2) = await (first, second)

        #expect(res1 == AppGalleryIconPayload(data: wpsWebP, fromDiskCache: false))
        #expect(res2 == AppGalleryIconPayload(data: dingPNG, fromDiskCache: false))
        #expect(tokenCalls.current == 1)
        #expect(detailCalls.current == 2)
        #expect(iconCalls.current == 2)
    }

    @Test("HTTP 403 and rtnCode 1002 trigger automatic token refresh and single retry")
    func tokenRefreshRetryOn403AndRtnCode1002() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let tokenCount = AtomicInt()
        let detailCount = AtomicInt()
        let expectedPNG = IconFixtures.makePNG(tag: 0x33)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                let n = tokenCount.increment()
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data("\"jwt.v\(n)\"".utf8)
                )
            }
            if path.hasSuffix("/page-detail") {
                let n = detailCount.increment()
                let code = req.value(forHTTPHeaderField: "Interface-Code") ?? ""
                if n == 1 {
                    #expect(code.hasPrefix("jwt.v1_"))
                    return .response(statusCode: 403, headers: [:], body: Data("{\"rtnCode\":1002}".utf8))
                }
                if n == 2 {
                    #expect(code.hasPrefix("jwt.v2_"))
                    return .response(
                        statusCode: 200,
                        headers: ["Content-Type": "application/json"],
                        body: IconFixtures.pageDetailJSON(
                            bundleName: "com.foxit.foxitpdfeditor",
                            iconURL: "https://appimg-drcn.dbankcdn.com/application/icon144/pc/foxit.png"
                        )
                    )
                }
                if n == 3 {
                    // Simulate HTTP 200 with rtnCode: 1002 for a second bundle
                    return .response(
                        statusCode: 200,
                        headers: ["Content-Type": "application/json"],
                        body: Data("{\"rtnCode\":1002}".utf8)
                    )
                }
                #expect(code.hasPrefix("jwt.v3_"))
                return .response(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.strato.webprinter",
                        iconURL: "https://appimg-drcn.dbankcdn.com/application/icon144/pc/webprinter.png"
                    )
                )
            }
            return .response(
                statusCode: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: expectedPNG
            )
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID)
        )

        let first = await client.fetchIconData(for: "com.foxit.foxitpdfeditor")
        #expect(first?.data == expectedPNG)
        #expect(tokenCount.current == 2)

        let second = await client.fetchIconData(for: "com.strato.webprinter")
        #expect(second?.data == expectedPNG)
        #expect(tokenCount.current == 3)
        #expect(detailCount.current == 4)
    }

    @Test("Rejects disallowed hosts, non-HTTPS URLs, cross-host redirects, and path-traversal bundle names")
    func securityAllowlistsAndRedirectBlocking() async throws {
        // Static allowlist assertions
        #expect((try? AppGalleryIconClient.validateIconURL("https://appimg-drcn.dbankcdn.com/a.webp")) != nil)
        #expect((try? AppGalleryIconClient.validateIconURL("https://cdn.hicloud.com/a.png")) != nil)
        #expect((try? AppGalleryIconClient.validateIconURL("https://img.dbankcloud.com/a.png")) != nil)
        #expect((try? AppGalleryIconClient.validateIconURL("http://appimg-drcn.dbankcdn.com/a.webp")) == nil)
        #expect((try? AppGalleryIconClient.validateIconURL("https://evil-dbankcdn.com/a.webp")) == nil)
        #expect((try? AppGalleryIconClient.validateIconURL("https://appimg-drcn.dbankcdn.com:8443/a.webp")) == nil)
        #expect((try? AppGalleryIconClient.validateIconURL("https://user:pass@appimg-drcn.dbankcdn.com/a.webp")) == nil)
        #expect(!AppGalleryIconClient.isSafeBundleName("../etc/passwd"))
        #expect(!AppGalleryIconClient.isSafeBundleName("com.foo/bar"))
        #expect(!AppGalleryIconClient.isSafeBundleName("com.foo..bar"))

        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let evilHit = AtomicInt()

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let host = req.url?.host ?? ""
            let path = req.url?.path ?? ""
            if host == "evil.example.com" {
                evilHit.increment()
                return .response(statusCode: 200, headers: [:], body: IconFixtures.makePNG())
            }
            if path.hasSuffix("/getInterfaceCode") {
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.sec\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                let bodyObj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any]
                let pageId = bodyObj?["pageId"] as? String ?? ""
                if pageId.contains("disallowed.host") {
                    return .response(
                        statusCode: 200,
                        headers: [:],
                        body: IconFixtures.pageDetailJSON(
                            bundleName: "com.test.disallowed.host",
                            iconURL: "https://evil.example.com/icon.png"
                        )
                    )
                }
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.test.redirect",
                        iconURL: "https://appimg-drcn.dbankcdn.com/redirect-to-evil.png"
                    )
                )
            }
            if path.hasSuffix("/redirect-to-evil.png") {
                return .redirect(statusCode: 302, location: "https://evil.example.com/stolen.png")
            }
            return .response(statusCode: 404, headers: [:], body: Data())
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID)
        )

        #expect(await client.fetchIconData(for: "../escape") == nil)
        #expect(await client.fetchIconData(for: "com.test.disallowed.host") == nil)
        #expect(await client.fetchIconData(for: "com.test.redirect") == nil)
        #expect(evilHit.current == 0)
    }

    @Test("Enforces streaming icon payload size cap")
    func enforcesPayloadSizeCap() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        // Send > 4096 bytes in chunks without Content-Length to prove mid-stream enforcement.
        let oversized = IconFixtures.makePNG(tag: 0x99, extraBytes: 8192)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.cap\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.test.oversized",
                        iconURL: "https://appimg-drcn.dbankcdn.com/huge.png"
                    )
                )
            }
            return .response(statusCode: 200, headers: [:], body: oversized, chunkSize: 1024)
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID),
            maxIconBytes: 4096
        )

        let res = await client.fetchIconData(for: "com.test.oversized")
        #expect(res == nil)
    }

    @Test("Disk cache hit avoids network, TTL expiry refreshes, and corrupt cache file self-heals")
    func diskCacheHitTTLExpiryAndCorruptRecovery() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_798_700_000))
        let iconCalls = AtomicInt()
        let v1 = IconFixtures.makeWebP(tag: 0x01)
        let v2 = IconFixtures.makeWebP(tag: 0x02)
        let v3 = IconFixtures.makeWebP(tag: 0x03)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.cache\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "yylx.danmaku.bili",
                        iconURL: "https://appimg-drcn.dbankcdn.com/bili.webp"
                    )
                )
            }
            let n = iconCalls.increment()
            let payload = n == 1 ? v1 : (n == 2 ? v2 : v3)
            return .response(statusCode: 200, headers: [:], body: payload)
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID),
            cacheTTLSeconds: 600,
            clock: { clock.now() }
        )

        // 1. Cold fetch populates disk cache.
        let cold = await client.fetchIconData(for: "yylx.danmaku.bili")
        #expect(cold == AppGalleryIconPayload(data: v1, fromDiskCache: false))
        #expect(iconCalls.current == 1)

        // 2. Warm hit reads directly from disk with zero additional network calls.
        let warm = await client.fetchIconData(for: "yylx.danmaku.bili")
        #expect(warm == AppGalleryIconPayload(data: v1, fromDiskCache: true))
        #expect(iconCalls.current == 1)

        // 3. Corrupt the cached file on disk -> client evicts it and self-heals from network.
        let cacheFile = cacheDir.appendingPathComponent("yylx.danmaku.bili.icon")
        try Data("<html>corrupt</html>".utf8).write(to: cacheFile, options: .atomic)
        let healed = await client.fetchIconData(for: "yylx.danmaku.bili")
        #expect(healed == AppGalleryIconPayload(data: v2, fromDiskCache: false))
        #expect(iconCalls.current == 2)

        // 4. Backdate file mtime beyond TTL -> client refetches fresh v3 bytes.
        let staleDate = clock.now().addingTimeInterval(-1200)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: cacheFile.path)
        let refreshed = await client.fetchIconData(for: "yylx.danmaku.bili")
        #expect(refreshed == AppGalleryIconPayload(data: v3, fromDiskCache: false))
        #expect(iconCalls.current == 3)
    }

    @Test("Coalesces concurrent fetches for the same bundle into a single network round-trip")
    func coalescesConcurrentSameBundleFetches() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let detailCalls = AtomicInt()
        let iconCalls = AtomicInt()
        let expected = IconFixtures.makeWebP(tag: 0x55)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.coal\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                detailCalls.increment()
                Thread.sleep(forTimeInterval: 0.05)
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.xingin.xhs_hos",
                        iconURL: "https://appimg-drcn.dbankcdn.com/xhs.webp"
                    )
                )
            }
            iconCalls.increment()
            return .response(statusCode: 200, headers: [:], body: expected)
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID)
        )

        let results = await withTaskGroup(of: AppGalleryIconPayload?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await client.fetchIconData(for: "com.xingin.xhs_hos")
                }
            }
            var collected: [AppGalleryIconPayload?] = []
            for await r in group {
                collected.append(r)
            }
            return collected
        }

        #expect(results.count == 8)
        for item in results {
            #expect(item?.data == expected)
        }
        #expect(detailCalls.current == 1)
        #expect(iconCalls.current == 1)
    }

    @Test("Negative cache backs off after 429/failure and resets on clearNegativeCache()")
    func negativeCacheBackoffAndClear() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_798_800_000))
        let detailCalls = AtomicInt()
        let recovered = IconFixtures.makePNG(tag: 0x77)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.neg\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                let n = detailCalls.increment()
                if n == 1 {
                    return .response(statusCode: 429, headers: [:], body: Data())
                }
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.amap.hmapp",
                        iconURL: "https://appimg-drcn.dbankcdn.com/amap.png"
                    )
                )
            }
            return .response(statusCode: 200, headers: [:], body: recovered)
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID),
            negativeCacheTTLSeconds: 600,
            clock: { clock.now() }
        )

        // 1. First request hits 429 -> enters negative cache.
        #expect(await client.fetchIconData(for: "com.amap.hmapp") == nil)
        #expect(detailCalls.current == 1)

        // 2. Retry within backoff window skips network completely.
        clock.advance(by: 120)
        #expect(await client.fetchIconData(for: "com.amap.hmapp") == nil)
        #expect(detailCalls.current == 1)

        // 3. Clearing negative cache (manual Refresh) allows immediate retry and succeeds.
        await client.clearNegativeCache()
        let afterClear = await client.fetchIconData(for: "com.amap.hmapp")
        #expect(afterClear == AppGalleryIconPayload(data: recovered, fromDiskCache: false))
        #expect(detailCalls.current == 2)
    }

    @Test("Proactively refreshes JWT before 900s expiry and respects negative-cache TTL expiry")
    func proactiveTokenRefreshAndNegativeCacheExpiry() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_798_900_000))
        let tokenCalls = AtomicInt()
        let failOnce = AtomicInt()
        let png = IconFixtures.makePNG(tag: 0x88)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                let n = tokenCalls.increment()
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.ttl.\(n)\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                let bodyObj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any]
                let pageId = bodyObj?["pageId"] as? String ?? ""
                if pageId.contains("com.test.flaky"), failOnce.increment() == 1 {
                    return .response(statusCode: 500, headers: [:], body: Data())
                }
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.test.app",
                        iconURL: "https://appimg-drcn.dbankcdn.com/app.png"
                    )
                )
            }
            return .response(statusCode: 200, headers: [:], body: png)
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID),
            tokenTTLSeconds: 840,
            negativeCacheTTLSeconds: 600,
            clock: { clock.now() }
        )

        // Zero network calls on init()
        #expect(tokenCalls.current == 0)

        // First call fetches token #1 and enters negative cache for flaky bundle.
        #expect(await client.fetchIconData(for: "com.test.flaky") == nil)
        #expect(tokenCalls.current == 1)

        // Advance past both negativeCacheTTL (600s) and tokenTTL (840s).
        clock.advance(by: 850)
        let recovered = await client.fetchIconData(for: "com.test.flaky")
        #expect(recovered?.data == png)
        #expect(tokenCalls.current == 2)
    }

    @Test("Caps concurrent remote icon fetches to maxConcurrentFetches and allows allowlisted CDN redirects")
    func concurrencyCapAndAllowlistedRedirect() async throws {
        let sessionID = UUID().uuidString
        let cacheDir = try IconFixtures.makeTempCacheDir()
        defer {
            MockIconURLProtocol.unregister(sessionID: sessionID)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let activeLock = NSLock()
        let state = ConcurrencyRecorder()
        let png = IconFixtures.makePNG(tag: 0xAA)

        MockIconURLProtocol.register(sessionID: sessionID) { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/getInterfaceCode") {
                return .response(statusCode: 200, headers: [:], body: Data("\"jwt.cap2\"".utf8))
            }
            if path.hasSuffix("/page-detail") {
                state.enter(lock: activeLock)
                Thread.sleep(forTimeInterval: 0.04)
                state.leave(lock: activeLock)
                return .response(
                    statusCode: 200,
                    headers: [:],
                    body: IconFixtures.pageDetailJSON(
                        bundleName: "com.test.multi",
                        iconURL: "https://appimg-drcn.dbankcdn.com/hop.png"
                    )
                )
            }
            if path.hasSuffix("/hop.png") {
                return .redirect(statusCode: 302, location: "https://cdn.hicloud.com/final.png")
            }
            if path.hasSuffix("/final.png") {
                return .response(statusCode: 200, headers: [:], body: png)
            }
            return .response(statusCode: 404, headers: [:], body: Data())
        }

        let client = AppGalleryIconClient(
            cacheDirectory: cacheDir,
            sessionConfiguration: MockIconURLProtocol.makeConfiguration(sessionID: sessionID),
            maxConcurrentFetches: 2
        )

        let bundles = (0..<6).map { "com.test.concurrent.\($0)" }
        let results = await withTaskGroup(of: Bool.self) { group in
            for bundle in bundles {
                group.addTask {
                    await client.fetchIconData(for: bundle)?.data == png
                }
            }
            var ok = 0
            for await hit in group where hit {
                ok += 1
            }
            return ok
        }

        #expect(results == 6)
        #expect(state.peak(lock: activeLock) <= 2)
    }
}

private final class ConcurrencyRecorder: @unchecked Sendable {
    private var current = 0
    private var maxObserved = 0

    func enter(lock: NSLock) {
        lock.withLock {
            current += 1
            if current > maxObserved { maxObserved = current }
        }
    }

    func leave(lock: NSLock) {
        lock.withLock {
            current -= 1
        }
    }

    func peak(lock: NSLock) -> Int {
        lock.withLock { maxObserved }
    }
}
