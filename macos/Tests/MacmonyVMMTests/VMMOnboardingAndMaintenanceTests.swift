import Compression
import Darwin
import Foundation
import Testing
import Virtualization
@testable import MacmonyVMM

// MARK: - GuestRuntimeLocator Tests

@Suite("GuestRuntimeLocator & Version Tracking Tests")
struct GuestRuntimeLocatorTests {
    @Test("Decodes runtime-manifest.json schema and detects provisioning support")
    func manifestDecodeAndDiscoveryPrecedence() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-rt-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let envDir = root.appendingPathComponent("env-runtime", isDirectory: true)
        let bundleApp = root.appendingPathComponent("Test.app", isDirectory: true)
        let bundleResRuntime = bundleApp.appendingPathComponent("Contents/Resources/GuestRuntime", isDirectory: true)
        try fm.createDirectory(at: envDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: bundleResRuntime, withIntermediateDirectories: true)

        // Minimal Info.plist so Bundle(url:) loads our isolated test bundle cleanly.
        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>org.macmony.test.bundle</string>
            <key>CFBundleName</key><string>Test</string>
        </dict></plist>
        """
        try Data(infoPlist.utf8).write(to: bundleApp.appendingPathComponent("Contents/Info.plist"))
        let testBundle = try #require(Bundle(url: bundleApp))

        // Populate bundle runtime WITHOUT maintenance initramfs (boot-only)
        try Data("kernel-bundle".utf8).write(to: bundleResRuntime.appendingPathComponent("Image"))
        try Data("initrd-bundle".utf8).write(to: bundleResRuntime.appendingPathComponent("initramfs.cpio.gz"))

        // Populate env runtime WITH full provisioning assets + runtime-manifest.json
        try Data("kernel-env".utf8).write(to: envDir.appendingPathComponent("Image"))
        try Data("initrd-env".utf8).write(to: envDir.appendingPathComponent("initramfs.cpio.gz"))
        try Data("maint-env".utf8).write(to: envDir.appendingPathComponent("maintenance-initramfs.cpio.gz"))
        try Data("payload-env".utf8).write(to: envDir.appendingPathComponent("payload.tar.zst"))

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "runtimeVersion": "a1b2c3d4e5f60708",
          "payloadSha256": "1111111111111111111111111111111111111111111111111111111111111111",
          "payloadBytes": 7340032,
          "kernelSha256": "2222222222222222222222222222222222222222222222222222222222222222",
          "initramfsSha256": "3333333333333333333333333333333333333333333333333333333333333333",
          "maintenanceInitramfsSha256": "4444444444444444444444444444444444444444444444444444444444444444",
          "builtAt": "2026-12-30T17:00:00Z"
        }
        """
        try Data(manifestJSON.utf8).write(to: envDir.appendingPathComponent("runtime-manifest.json"))

        // 1. Environment variable takes precedence over Bundle resources
        let fromEnv = try #require(GuestRuntimeLocator.discoverBundled(
            bundle: testBundle,
            environment: [GuestRuntimeLocator.environmentKey: envDir.path]
        ))
        #expect(fromEnv.rootURL.standardizedFileURL == envDir.standardizedFileURL)
        #expect(fromEnv.supportsProvisioning == true)
        #expect(fromEnv.maintenanceInitramfsURL?.lastPathComponent == "maintenance-initramfs.cpio.gz")
        #expect(fromEnv.payloadURL?.lastPathComponent == "payload.tar.zst")
        #expect(fromEnv.manifest?.schemaVersion == 1)
        #expect(fromEnv.manifest?.runtimeVersion == "a1b2c3d4e5f60708")
        #expect(fromEnv.manifest?.payloadBytes == 7_340_032)

        // 2. Without env override, falls back to bundle.resourceURL/GuestRuntime
        let fromBundle = try #require(GuestRuntimeLocator.discoverBundled(
            bundle: testBundle,
            environment: [:]
        ))
        #expect(fromBundle.rootURL.standardizedFileURL == bundleResRuntime.standardizedFileURL)
        #expect(fromBundle.supportsProvisioning == false)
        #expect(fromBundle.manifest == nil)

        // 3. Incomplete runtime directory (missing initramfs) returns nil
        let incompleteDir = root.appendingPathComponent("incomplete", isDirectory: true)
        try fm.createDirectory(at: incompleteDir, withIntermediateDirectories: true)
        try Data("kernel-only".utf8).write(to: incompleteDir.appendingPathComponent("Image"))
        #expect(GuestRuntimeLocator.loadBundle(from: incompleteDir) == nil)
    }

    @Test("Runtime upgrade status never auto-overwrites unknownLegacy developer containers")
    func upgradeStatusMatrix() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-rt-upg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)

        let manifest = GuestRuntimeManifest(
            schemaVersion: 1,
            runtimeVersion: "rev-0002",
            payloadSha256: "aa",
            payloadBytes: 100,
            kernelSha256: "bb",
            initramfsSha256: "cc",
            maintenanceInitramfsSha256: "dd",
            builtAt: "2026-12-30T17:00:00Z"
        )
        let fullBundle = GuestRuntimeBundle(
            rootURL: root,
            kernelURL: root.appendingPathComponent("Image"),
            initramfsURL: root.appendingPathComponent("initramfs.cpio.gz"),
            maintenanceInitramfsURL: root.appendingPathComponent("maintenance-initramfs.cpio.gz"),
            payloadURL: root.appendingPathComponent("payload.tar.zst"),
            manifest: manifest
        )
        let bootOnlyBundle = GuestRuntimeBundle(
            rootURL: root,
            kernelURL: root.appendingPathComponent("Image"),
            initramfsURL: root.appendingPathComponent("initramfs.cpio.gz"),
            maintenanceInitramfsURL: nil,
            payloadURL: nil,
            manifest: manifest
        )

        // Missing maintenance/payload -> .unavailable
        #expect(GuestRuntimeLocator.upgradeStatus(containerDir: containerDir, bundled: bootOnlyBundle) == .unavailable)
        #expect(GuestRuntimeLocator.needsRuntimeUpgrade(containerDir: containerDir, bundled: bootOnlyBundle) == false)

        // No runtime-version.json sidecar -> .unknownLegacy (MUST NOT auto-upgrade!)
        #expect(GuestRuntimeLocator.installedRuntimeVersion(for: containerDir) == nil)
        #expect(GuestRuntimeLocator.upgradeStatus(containerDir: containerDir, bundled: fullBundle) == .unknownLegacy)
        #expect(GuestRuntimeLocator.needsRuntimeUpgrade(containerDir: containerDir, bundled: fullBundle) == false)

        // Empty version string rejected
        #expect(throws: GuestRuntimeError.emptyRuntimeVersion) {
            try GuestRuntimeLocator.saveInstalledRuntimeVersion("   ", for: containerDir)
        }

        // Older sidecar version -> .upgradeAvailable -> needsRuntimeUpgrade == true
        try GuestRuntimeLocator.saveInstalledRuntimeVersion("rev-0001", for: containerDir)
        #expect(GuestRuntimeLocator.installedRuntimeVersion(for: containerDir) == "rev-0001")
        #expect(
            GuestRuntimeLocator.upgradeStatus(containerDir: containerDir, bundled: fullBundle)
                == .upgradeAvailable(from: "rev-0001", to: "rev-0002")
        )
        #expect(GuestRuntimeLocator.needsRuntimeUpgrade(containerDir: containerDir, bundled: fullBundle) == true)

        // Matching sidecar version -> .upToDate -> needsRuntimeUpgrade == false
        try GuestRuntimeLocator.saveInstalledRuntimeVersion("rev-0002", for: containerDir)
        #expect(GuestRuntimeLocator.upgradeStatus(containerDir: containerDir, bundled: fullBundle) == .upToDate)
        #expect(GuestRuntimeLocator.needsRuntimeUpgrade(containerDir: containerDir, bundled: fullBundle) == false)
    }
}

// MARK: - FirmwareDownloader & ZIP64 Inspector Tests

@Suite("FirmwareDownloader & ZIP64 Inspection Tests")
struct FirmwareDownloaderTests {
    @Test("Default MateBook Pro offer matches official HOTA metadata and URL validation enforces strict host allowlist")
    func offerAndURLValidation() throws {
        let offer = FirmwareOffer.matebookProDefault
        #expect(offer.id == "matebook-7.0.0.105")
        #expect(offer.name == "MateBook Pro")
        #expect(offer.version == "7.0.0.105 SP10")
        #expect(offer.model == "HAD-W24")
        #expect(offer.expectedBytes == 11_960_779_168)

        let validatedDefault = try FirmwareDownloader.validateHOTAURL(offer.url.absoluteString)
        #expect(validatedDefault == offer.url)

        // All allowed Huawei domains & subdomains accepted
        _ = try FirmwareDownloader.validateHOTAURL("HTTPS://Update.DBANKCDN.COM/pkg/update_full_base.zip")
        _ = try FirmwareDownloader.validateHOTAURL("https://cdn.dbankcdn.cn/full/update.zip")
        _ = try FirmwareDownloader.validateHOTAURL("https://download.hicloud.com/full/update.zip")
        _ = try FirmwareDownloader.validateHOTAURL("https://consumer.huawei.com/full/update.zip")

        // Reject HTTP, embedded credentials, custom ports, malformed URLs
        #expect(throws: FirmwareError.invalidURL) {
            _ = try FirmwareDownloader.validateHOTAURL("http://update.dbankcdn.com/full/update_full_base.zip")
        }
        #expect(throws: FirmwareError.invalidURL) {
            _ = try FirmwareDownloader.validateHOTAURL("https://user:pass@update.dbankcdn.com/full/update_full_base.zip")
        }
        #expect(throws: FirmwareError.invalidURL) {
            _ = try FirmwareDownloader.validateHOTAURL("https://update.dbankcdn.com:8443/full/update_full_base.zip")
        }
        #expect(throws: FirmwareError.invalidURL) {
            _ = try FirmwareDownloader.validateHOTAURL("   ")
        }

        // Reject non-Huawei & lookalike domains
        #expect(throws: FirmwareError.disallowedHost("evil.example.com")) {
            _ = try FirmwareDownloader.validateHOTAURL("https://evil.example.com/update_full_base.zip")
        }
        #expect(throws: FirmwareError.disallowedHost("evil-dbankcdn.com")) {
            _ = try FirmwareDownloader.validateHOTAURL("https://evil-dbankcdn.com/update_full_base.zip")
        }
    }

    @Test("inspectLocalZip parses standard ZIP and ZIP64 archives with raw-DEFLATE packageinfo.mbn")
    func inspectLocalZipStandardAndZip64() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-zip-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let packageInfoText = """
        # Huawei HOTA package metadata
        deviceModel=HAD-W24
        versionCode=20700105
        """
        let deflatedUpdateBin = try rawDeflate(Data("synthetic-update-bin-payload".utf8))
        let deflatedPkgInfo = try rawDeflate(Data(packageInfoText.utf8))

        // 1. Standard ZIP (STORED package_info + DEFLATE update.bin)
        let stdZipURL = tmpDir.appendingPathComponent("std_update.zip")
        let stdZip = buildTestZip(
            entries: [
                TestZipEntry(name: "package_info", method: 0, compressed: Data(packageInfoText.utf8), uncompressedSize: UInt64(packageInfoText.utf8.count)),
                TestZipEntry(name: "update.bin", method: 8, compressed: deflatedUpdateBin, uncompressedSize: 4096),
            ],
            forceZip64: false
        )
        try stdZip.write(to: stdZipURL)

        let stdInfo = try FirmwareDownloader.inspectLocalZip(at: stdZipURL)
        #expect(stdInfo.url == stdZipURL)
        #expect(stdInfo.model == "HAD-W24")
        #expect(stdInfo.versionCode == "20700105")
        #expect(stdInfo.version == "7.0.0.105")
        #expect(stdInfo.fileSizeBytes == Int64(stdZip.count))
        #expect(stdInfo.updateBinSizeBytes == 4096)

        // 2. ZIP64 EOCD + ZIP64 Extra Field (> 4 GiB uncompressed update.bin size + DEFLATE packageinfo.mbn)
        let zip64URL = tmpDir.appendingPathComponent("zip64_update.zip")
        let largeLogicalSize: UInt64 = 16_666_632_208
        let zip64Data = buildTestZip(
            entries: [
                TestZipEntry(name: "packageinfo.mbn", method: 8, compressed: deflatedPkgInfo, uncompressedSize: UInt64(packageInfoText.utf8.count)),
                TestZipEntry(name: "update.bin", method: 8, compressed: deflatedUpdateBin, uncompressedSize: largeLogicalSize),
            ],
            forceZip64: true
        )
        try zip64Data.write(to: zip64URL)

        let z64Info = try FirmwareDownloader.inspectLocalZip(at: zip64URL)
        #expect(z64Info.model == "HAD-W24")
        #expect(z64Info.versionCode == "20700105")
        #expect(z64Info.version == "7.0.0.105")
        #expect(z64Info.fileSizeBytes == Int64(zip64Data.count))
        #expect(z64Info.updateBinSizeBytes == Int64(largeLogicalSize))

        // 3. Reject archive missing update.bin
        let noBinURL = tmpDir.appendingPathComponent("no_bin.zip")
        try buildTestZip(
            entries: [
                TestZipEntry(name: "package_info", method: 0, compressed: Data(packageInfoText.utf8), uncompressedSize: UInt64(packageInfoText.utf8.count)),
            ],
            forceZip64: false
        ).write(to: noBinURL)
        #expect(throws: FirmwareError.self) {
            _ = try FirmwareDownloader.inspectLocalZip(at: noBinURL)
        }

        // 4. Reject non-ZIP garbage
        let garbageURL = tmpDir.appendingPathComponent("garbage.zip")
        try Data("not a zip archive at all".utf8).write(to: garbageURL)
        #expect(throws: FirmwareError.self) {
            _ = try FirmwareDownloader.inspectLocalZip(at: garbageURL)
        }

        // 5. availableDiskSpaceBytes walks up to existing ancestor
        let nestedFuture = tmpDir.appendingPathComponent("future/subdir/file.zip")
        #expect(FirmwareDownloader.availableDiskSpaceBytes(at: nestedFuture) > 0)
    }

    @Test("FirmwareDownloader supports full download, cache skip, pause/resume (HTTP 206), cancel cleanup, and error handling")
    func resumableDownloadPauseResumeAndErrors() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-dl-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        // Deterministic 256 KiB payload
        var payload = Data(count: 256 * 1024)
        for i in 0..<payload.count {
            payload[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        let expectedSize = Int64(payload.count)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockFirmwareURLProtocol.self]

        // 1. Fresh download with chunked delivery & atomic promotion
        let fullURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/full.zip")!
        let dest1 = tmpDir.appendingPathComponent("full.zip")
        let fullRoute = MockFirmwareRoute(payload: payload, chunkSize: 32 * 1024)
        MockFirmwareURLProtocol.register(fullRoute, for: fullURL)
        defer { MockFirmwareURLProtocol.unregister(fullURL) }

        let progressCount = AtomicCounterBox()
        let downloader = FirmwareDownloader(sessionConfiguration: sessionConfig)
        let downloaded1 = try await downloader.download(
            url: fullURL,
            expectedBytes: expectedSize,
            destinationURL: dest1
        ) { progress in
            progressCount.increment()
            #expect(progress.fractionCompleted >= 0.0 && progress.fractionCompleted <= 1.0)
        }
        #expect(downloaded1 == dest1)
        #expect(try Data(contentsOf: dest1) == payload)
        #expect(!fm.fileExists(atPath: dest1.appendingPathExtension("part").path))
        #expect(progressCount.get() >= 1)
        #expect(fullRoute.requestCount == 1)

        // 2. Cache hit skips network request completely
        let cached = try await downloader.download(
            url: fullURL,
            expectedBytes: expectedSize,
            destinationURL: dest1
        ) { _ in }
        #expect(cached == dest1)
        #expect(fullRoute.requestCount == 1)

        // 3. Pause preserves .part, then resume uses HTTP Range + 206 Partial Content
        let resumeURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/resume.zip")!
        let dest2 = tmpDir.appendingPathComponent("resume.zip")
        let part2 = dest2.appendingPathExtension("part")
        let pauseSignal = AsyncSignal()
        let pauseRoute = MockFirmwareRoute(payload: payload, chunkSize: 16 * 1024, pauseAfterChunkIndex: 2)
        MockFirmwareURLProtocol.register(pauseRoute, for: resumeURL)
        defer { MockFirmwareURLProtocol.unregister(resumeURL) }

        let dl2 = FirmwareDownloader(sessionConfiguration: sessionConfig)
        let pauseTask = Task {
            try await dl2.download(url: resumeURL, expectedBytes: expectedSize, destinationURL: dest2) { progress in
                if progress.bytesDownloaded > 0 {
                    pauseSignal.signal()
                }
            }
        }
        // Wait until FirmwareDownloader has written bytes to .part and reported progress, then pause
        await pauseSignal.wait()
        dl2.pause()

        do {
            _ = try await pauseTask.value
            Issue.record("Expected paused download to throw FirmwareError.cancelled")
        } catch let err as FirmwareError {
            #expect(err == .cancelled)
        }

        // .part must remain on disk with partial bytes
        #expect(fm.fileExists(atPath: part2.path))
        let partialSize = (try fm.attributesOfItem(atPath: part2.path)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(partialSize > 0 && partialSize < expectedSize)

        // Resume on a fresh route without gate and verify Range header & 206 completion
        let resumeRoute = MockFirmwareRoute(payload: payload, chunkSize: 32 * 1024)
        MockFirmwareURLProtocol.register(resumeRoute, for: resumeURL)
        let resumedDest = try await dl2.download(url: resumeURL, expectedBytes: expectedSize, destinationURL: dest2) { _ in }
        #expect(resumedDest == dest2)
        #expect(resumeRoute.lastRangeHeader == "bytes=\(partialSize)-")
        #expect(try Data(contentsOf: dest2) == payload)
        #expect(!fm.fileExists(atPath: part2.path))

        // 3b. Server ignoring Range header (returns HTTP 200) resets .part cleanly from byte 0
        let ignoreRangeURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/ignore-range.zip")!
        let destIgnoreRange = tmpDir.appendingPathComponent("ignore-range.zip")
        try payload.prefix(32 * 1024).write(to: destIgnoreRange.appendingPathExtension("part"))
        let ignoreRangeRoute = MockFirmwareRoute(payload: payload, chunkSize: 32 * 1024, ignoreRange: true)
        MockFirmwareURLProtocol.register(ignoreRangeRoute, for: ignoreRangeURL)
        defer { MockFirmwareURLProtocol.unregister(ignoreRangeURL) }
        let recoveredDest = try await dl2.download(url: ignoreRangeURL, expectedBytes: expectedSize, destinationURL: destIgnoreRange) { _ in }
        #expect(recoveredDest == destIgnoreRange)
        #expect(try Data(contentsOf: destIgnoreRange) == payload)

        // 4. Cancel removes .part cleanly
        let cancelURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/cancel.zip")!
        let dest3 = tmpDir.appendingPathComponent("cancel.zip")
        let part3 = dest3.appendingPathExtension("part")
        let cancelSignal = AsyncSignal()
        let cancelRoute = MockFirmwareRoute(payload: payload, chunkSize: 16 * 1024, pauseAfterChunkIndex: 1)
        MockFirmwareURLProtocol.register(cancelRoute, for: cancelURL)
        defer { MockFirmwareURLProtocol.unregister(cancelURL) }

        let dl3 = FirmwareDownloader(sessionConfiguration: sessionConfig)
        let cancelTask = Task {
            try await dl3.download(url: cancelURL, expectedBytes: expectedSize, destinationURL: dest3) { progress in
                if progress.bytesDownloaded > 0 {
                    cancelSignal.signal()
                }
            }
        }
        await cancelSignal.wait()
        dl3.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected cancelled download to throw FirmwareError.cancelled")
        } catch let err as FirmwareError {
            #expect(err == .cancelled)
        }
        #expect(!fm.fileExists(atPath: part3.path))

        // 5. HTTP 404 surfaces .httpError(404)
        let missingURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/404.zip")!
        MockFirmwareURLProtocol.register(MockFirmwareRoute(payload: Data(), forcedStatusCode: 404), for: missingURL)
        defer { MockFirmwareURLProtocol.unregister(missingURL) }
        do {
            _ = try await dl3.download(url: missingURL, expectedBytes: 1024, destinationURL: tmpDir.appendingPathComponent("404.zip")) { _ in }
            Issue.record("Expected HTTP 404 failure")
        } catch let err as FirmwareError {
            #expect(err == .httpError(404))
        }

        // 6. Size mismatch surfaces .sizeMismatch
        let mismatchURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/mismatch.zip")!
        MockFirmwareURLProtocol.register(MockFirmwareRoute(payload: Data(repeating: 1, count: 1024)), for: mismatchURL)
        defer { MockFirmwareURLProtocol.unregister(mismatchURL) }
        do {
            _ = try await dl3.download(url: mismatchURL, expectedBytes: 2048, destinationURL: tmpDir.appendingPathComponent("mismatch.zip")) { _ in }
            Issue.record("Expected sizeMismatch failure")
        } catch let err as FirmwareError {
            #expect(err == .sizeMismatch(expected: 2048, actual: 1024))
        }

        // 7. Insufficient disk space fails before sending network request
        do {
            _ = try await dl3.download(
                url: fullURL,
                expectedBytes: Int64.max / 2,
                destinationURL: tmpDir.appendingPathComponent("too-big.zip")
            ) { _ in }
            Issue.record("Expected insufficientDiskSpace failure")
        } catch let err as FirmwareError {
            if case .insufficientDiskSpace = err {
                // Expected
            } else {
                Issue.record("Unexpected FirmwareError: \(err)")
            }
        }

        // 8. HTTP 206 resume with missing Content-Range MUST fail rather than blindly appending
        let missingCRURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/missing-cr.zip")!
        let destMissingCR = tmpDir.appendingPathComponent("missing-cr.zip")
        try payload.prefix(16 * 1024).write(to: destMissingCR.appendingPathExtension("part"))
        MockFirmwareURLProtocol.register(
            MockFirmwareRoute(payload: payload, forcedStatusCode: 206, omitContentRange: true),
            for: missingCRURL
        )
        defer { MockFirmwareURLProtocol.unregister(missingCRURL) }
        do {
            _ = try await dl3.download(url: missingCRURL, expectedBytes: expectedSize, destinationURL: destMissingCR) { _ in }
            Issue.record("Expected networkError for HTTP 206 without Content-Range")
        } catch let err as FirmwareError {
            if case .networkError(let msg) = err {
                #expect(msg.contains("Content-Range"))
            } else {
                Issue.record("Unexpected FirmwareError: \(err)")
            }
        }

        // 9. HTTP 206 resume with mismatched Content-Range start offset MUST fail
        let badCRURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/bad-cr.zip")!
        let destBadCR = tmpDir.appendingPathComponent("bad-cr.zip")
        try payload.prefix(16 * 1024).write(to: destBadCR.appendingPathExtension("part"))
        MockFirmwareURLProtocol.register(
            MockFirmwareRoute(payload: payload, forcedStatusCode: 206, forcedContentRange: "bytes 0-\(payload.count - 1)/\(payload.count)"),
            for: badCRURL
        )
        defer { MockFirmwareURLProtocol.unregister(badCRURL) }
        do {
            _ = try await dl3.download(url: badCRURL, expectedBytes: expectedSize, destinationURL: destBadCR) { _ in }
            Issue.record("Expected networkError for mismatched Content-Range start")
        } catch let err as FirmwareError {
            if case .networkError(let msg) = err {
                #expect(msg.contains("Content-Range"))
            } else {
                Issue.record("Unexpected FirmwareError: \(err)")
            }
        }

        // 10. HTTP 416 with expectedBytes == nil removes stale .part so subsequent retry succeeds cleanly
        let r416URL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/stale-416.zip")!
        let dest416 = tmpDir.appendingPathComponent("stale-416.zip")
        let part416 = dest416.appendingPathExtension("part")
        try Data(repeating: 0xEE, count: payload.count + 4096).write(to: part416)
        MockFirmwareURLProtocol.register(
            MockFirmwareRoute(payload: payload, forcedStatusCode: 416, forcedContentRange: "bytes */\(payload.count)"),
            for: r416URL
        )
        defer { MockFirmwareURLProtocol.unregister(r416URL) }
        do {
            _ = try await dl3.download(url: r416URL, expectedBytes: nil, destinationURL: dest416) { _ in }
            Issue.record("Expected httpError(416)")
        } catch let err as FirmwareError {
            #expect(err == .httpError(416))
        }
        #expect(!fm.fileExists(atPath: part416.path))

        // Retrying now downloads fresh from byte 0 without getting wedged
        MockFirmwareURLProtocol.register(MockFirmwareRoute(payload: payload), for: r416URL)
        let retried416 = try await dl3.download(url: r416URL, expectedBytes: nil, destinationURL: dest416) { _ in }
        #expect(retried416 == dest416)
        #expect(try Data(contentsOf: dest416) == payload)

        // 11. Empty 0-byte HTTP 200 response with expectedBytes == nil MUST NOT promote an empty file
        let emptyURL = URL(string: "https://update.dbankcdn.com/test/\(UUID().uuidString)/empty.zip")!
        let destEmpty = tmpDir.appendingPathComponent("empty.zip")
        MockFirmwareURLProtocol.register(MockFirmwareRoute(payload: Data()), for: emptyURL)
        defer { MockFirmwareURLProtocol.unregister(emptyURL) }
        do {
            _ = try await dl3.download(url: emptyURL, expectedBytes: nil, destinationURL: destEmpty) { _ in }
            Issue.record("Expected networkError on 0-byte response")
        } catch let err as FirmwareError {
            if case .networkError(let msg) = err {
                #expect(msg.contains("empty"))
            } else {
                Issue.record("Unexpected FirmwareError: \(err)")
            }
        }
        #expect(!fm.fileExists(atPath: destEmpty.path))
        #expect(!fm.fileExists(atPath: destEmpty.appendingPathExtension("part").path))
    }
}

// MARK: - MaintenanceVMRunner & Async DiskImageManager Tests

@Suite("MaintenanceVMRunner & Async DiskImageManager Tests")
struct MaintenanceVMRunnerTests {
    @Test("Parses MACMONY_MAINT_PROGRESS and MACMONY_MAINT_RESULT lines accurately")
    func parsesMaintenanceProtocolLines() throws {
        let p1 = try #require(MaintenanceVMRunner.parseProgressLine(
            #"MACMONY_MAINT_PROGRESS {"phase":"unpack_system","percent":42,"detail":"Extracting system partition"}"#
        ))
        #expect(p1 == MaintenanceProgress(phase: "unpack_system", percent: 42, detail: "Extracting system partition"))

        // Handles kernel timestamp prefix, CRLF, and percent clamping
        let p2 = try #require(MaintenanceVMRunner.parseProgressLine(
            "[   12.345678] MACMONY_MAINT_PROGRESS {\"phase\":\"verify_fsck\",\"percent\":140,\"detail\":\"Verifying ext4\"}\r\n"
        ))
        #expect(p2 == MaintenanceProgress(phase: "verify_fsck", percent: 100, detail: "Verifying ext4"))

        #expect(MaintenanceVMRunner.parseProgressLine("regular kernel log line") == nil)
        #expect(MaintenanceVMRunner.parseProgressLine("MACMONY_MAINT_PROGRESS {broken json") == nil)

        let rOk = try #require(MaintenanceVMRunner.parseResultLine(
            #"MACMONY_MAINT_RESULT {"ok":true,"op":"provision","runtime_version":"a1b2c3d4e5f60708","error":""}"#
        ))
        #expect(rOk == MaintenanceResult(ok: true, op: "provision", runtimeVersion: "a1b2c3d4e5f60708", error: ""))

        let rErr = try #require(MaintenanceVMRunner.parseResultLine(
            "[   45.000] MACMONY_MAINT_RESULT {\"ok\":false,\"op\":\"fsck\",\"runtime_version\":\"\",\"error\":\"unrecoverable superblock\"}"
        ))
        #expect(rErr == MaintenanceResult(ok: false, op: "fsck", runtimeVersion: nil, error: "unrecoverable superblock"))
        #expect(MaintenanceVMRunner.parseResultLine("MACMONY_MAINT_RESULT not-json") == nil)

        // Trailing kernel printk text after closing brace and embedded '}' inside quoted JSON strings
        let rTrailing = try #require(MaintenanceVMRunner.parseResultLine(
            #"MACMONY_MAINT_RESULT {"ok":true,"op":"provision","runtime_version":"v9","error":""} [   51.234] reboot: Power down {extra}"#
        ))
        #expect(rTrailing == MaintenanceResult(ok: true, op: "provision", runtimeVersion: "v9", error: ""))

        let rBraceInString = try #require(MaintenanceVMRunner.parseResultLine(
            #"MACMONY_MAINT_RESULT {"ok":false,"op":"fsck","runtime_version":"","error":"bad token } in block"} trailing"#
        ))
        #expect(rBraceInString == MaintenanceResult(ok: false, op: "fsck", runtimeVersion: nil, error: "bad token } in block"))

        // maint_config.json encodes timezone without escaping forward slashes
        let cfgData = try MaintenanceVMRunner.encodeMaintConfig(
            MaintenanceVMRunner.MaintConfig(
                zip_filename: "update_full_base.zip",
                serial: "",
                zone: "Asia/Shanghai",
                include_llm: false,
                label: "macmony-rootfs"
            )
        )
        let cfgString = String(decoding: cfgData, as: UTF8.self)
        #expect(cfgString.contains(#""zone":"Asia/Shanghai""#))
        #expect(!cfgString.contains(#"\/"#))
    }

    @Test("expandDisk rollback policy only shrinks when VM never started or failed cleanly before resize")
    func expandDiskRollbackPolicy() async throws {
        // Policy matrix: only .vmStartFailed or (resultOK == false && !resizeStarted) allows rollback
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: .vmStartFailed("no entitlement"), resultOK: false, resizeStarted: false) == true)
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: .cancelled, resultOK: false, resizeStarted: false) == false)
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: .vmStoppedWithError("crash"), resultOK: false, resizeStarted: false) == false)
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: .missingResultMarker(op: "expand", serialTail: ""), resultOK: false, resizeStarted: false) == false)
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: nil, resultOK: false, resizeStarted: false) == true)
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: nil, resultOK: false, resizeStarted: true) == false)
        #expect(MaintenanceVMRunner.shouldRollbackExpandTruncate(error: nil, resultOK: true, resizeStarted: true) == false)

        // End-to-end check on unentitled test runner: config.validate() throws .vmStartFailed before boot,
        // and expandDisk rolls the file size cleanly back to exact originalBytes.
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-expand-rb-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let kernel = tmpDir.appendingPathComponent("Image")
        let initrd = tmpDir.appendingPathComponent("initramfs.cpio.gz")
        let maintInitrd = tmpDir.appendingPathComponent("maintenance-initramfs.cpio.gz")
        let payload = tmpDir.appendingPathComponent("payload.tar.zst")
        let disk = tmpDir.appendingPathComponent("rootfs.ext4")
        try Data(repeating: 0, count: 4096).write(to: kernel)
        try Data(repeating: 0, count: 1024).write(to: initrd)
        try Data(repeating: 0, count: 1024).write(to: maintInitrd)
        try Data(repeating: 0, count: 1024).write(to: payload)
        let originalSize: UInt64 = 1024 * 1024
        try Data(repeating: 0xAA, count: Int(originalSize)).write(to: disk)

        let bundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: kernel,
            initramfsURL: initrd,
            maintenanceInitramfsURL: maintInitrd,
            payloadURL: payload,
            manifest: nil
        )

        do {
            _ = try await MaintenanceVMRunner.expandDisk(diskURL: disk, toGB: 2, runtimeBundle: bundle, onProgress: { _ in })
            Issue.record("Expected vmStartFailed under unentitled swift test runner")
        } catch let err as MaintenanceError {
            if case .vmStartFailed = err {
                // Expected
            } else {
                Issue.record("Unexpected MaintenanceError: \(err)")
            }
        }
        let afterUsage = try DiskImageManager.inspect(at: disk)
        #expect(afterUsage.logicalBytes == originalSize)
    }

    @Test("Assembles headless Maintenance MicroVM configurations matching maintenance initramfs contract")
    func assemblesHeadlessMaintenanceConfigurations() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-maint-cfg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let kernel = tmpDir.appendingPathComponent("Image")
        let initrd = tmpDir.appendingPathComponent("initramfs.cpio.gz")
        let maintInitrd = tmpDir.appendingPathComponent("maintenance-initramfs.cpio.gz")
        let payload = tmpDir.appendingPathComponent("payload.tar.zst")
        let disk = tmpDir.appendingPathComponent("rootfs.ext4")
        let fwDir = tmpDir.appendingPathComponent("fw", isDirectory: true)
        let cfgDir = tmpDir.appendingPathComponent("cfg", isDirectory: true)

        try fm.createDirectory(at: fwDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 4096).write(to: kernel)
        try Data(repeating: 0, count: 1024).write(to: initrd)
        try Data(repeating: 0, count: 1024).write(to: maintInitrd)
        try Data(repeating: 0, count: 1024).write(to: payload)
        try Data(repeating: 0, count: 1024 * 1024).write(to: disk)

        let bundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: kernel,
            initramfsURL: initrd,
            maintenanceInitramfsURL: maintInitrd,
            payloadURL: payload,
            manifest: nil
        )

        let inPipe = Pipe()
        let outPipe = Pipe()
        let provCfg = try MaintenanceVMRunner.assembleConfiguration(
            operation: .provision,
            diskURL: disk,
            runtimeBundle: bundle,
            firmwareDirectoryURL: fwDir,
            payloadDirectoryURL: tmpDir,
            configDirectoryURL: cfgDir,
            consoleInputReadHandle: inPipe.fileHandleForReading,
            consoleOutputWriteHandle: outPipe.fileHandleForWriting
        )

        let boot = try #require(provCfg.bootLoader as? VZLinuxBootLoader)
        #expect(boot.kernelURL == kernel)
        #expect(boot.initialRamdiskURL == maintInitrd)
        #expect(boot.commandLine == "console=hvc0 rdinit=/init macmony.maint=provision macmony.maint_disk=/dev/vda")
        #expect(provCfg.cpuCount == min(4, VZVirtualMachineConfiguration.maximumAllowedCPUCount))
        #expect(provCfg.memorySize == 2 * 1024 * 1024 * 1024)
        #expect(provCfg.storageDevices.count == 1)
        #expect(provCfg.consoleDevices.count == 1)
        #expect(provCfg.entropyDevices.count == 1)
        #expect(provCfg.networkDevices.isEmpty)
        #expect(provCfg.audioDevices.isEmpty)
        #expect(provCfg.customVirtioDevices.isEmpty)

        let fsTags = provCfg.directorySharingDevices
            .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
            .map(\.tag)
        #expect(fsTags == ["firmware", "payload", "config"])

        // Upgrade-runtime attaches payload + config only
        let upgCfg = try MaintenanceVMRunner.assembleConfiguration(
            operation: .upgradeRuntime,
            diskURL: disk,
            runtimeBundle: bundle,
            firmwareDirectoryURL: nil,
            payloadDirectoryURL: tmpDir,
            configDirectoryURL: cfgDir,
            consoleInputReadHandle: nil,
            consoleOutputWriteHandle: nil
        )
        let upgBoot = try #require(upgCfg.bootLoader as? VZLinuxBootLoader)
        #expect(upgBoot.commandLine == "console=hvc0 rdinit=/init macmony.maint=upgrade-runtime macmony.maint_disk=/dev/vda")
        let upgTags = upgCfg.directorySharingDevices
            .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
            .map(\.tag)
        #expect(upgTags == ["payload", "config"])
    }

    @Test("Validates runtime capabilities, target disk sizes, and async exclusive locks")
    func maintenanceAndAsyncDiskGuards() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("macmony-maint-guard-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let disk = tmpDir.appendingPathComponent("rootfs.ext4")
        try Data(repeating: 0, count: 64 * 1024).write(to: disk)

        let incompleteBundle = GuestRuntimeBundle(
            rootURL: tmpDir,
            kernelURL: tmpDir.appendingPathComponent("Image"),
            initramfsURL: tmpDir.appendingPathComponent("initramfs.cpio.gz"),
            maintenanceInitramfsURL: nil,
            payloadURL: nil,
            manifest: nil
        )

        // Missing maintenance/payload rejected immediately
        do {
            _ = try await MaintenanceVMRunner.provisionRootfs(
                zipURL: tmpDir.appendingPathComponent("fw.zip"),
                containerDir: tmpDir,
                runtimeBundle: incompleteBundle,
                onProgress: { _ in }
            )
            Issue.record("Expected runtimeMissingProvisioningSupport")
        } catch let err as MaintenanceError {
            #expect(err == .runtimeMissingProvisioningSupport)
        }

        // Async exclusive disk lock blocks concurrent attempts with .diskBusy
        try await DiskImageManager.withExclusiveDiskLock(for: disk) {
            do {
                _ = try await DiskImageManager.withExclusiveDiskLock(for: disk) { () async -> Int in 1 }
                Issue.record("Expected DiskImageError.diskBusy")
            } catch let err as DiskImageError {
                #expect(err == .diskBusy(disk.path))
            }
        }

        // Async expand rejects targetGB > 512 before mutating disk
        do {
            _ = try await DiskImageManager.expandExt4Disk(at: disk, toGB: 1024, runtimeBundle: nil)
            Issue.record("Expected invalidTargetSize")
        } catch let err as DiskImageError {
            if case .invalidTargetSize(let req, _) = err {
                #expect(req == 1024)
            } else {
                Issue.record("Unexpected DiskImageError: \(err)")
            }
        }

        // Async repair rejects missing disk
        let missingDisk = tmpDir.appendingPathComponent("missing.ext4")
        do {
            _ = try await DiskImageManager.repairExt4Disk(at: missingDisk, runtimeBundle: nil)
            Issue.record("Expected fileNotFound")
        } catch let err as DiskImageError {
            #expect(err == .fileNotFound(missingDisk.path))
        }
    }
}

// MARK: - BootProgressTracker, SerialConsoleCapture & Detailed Lifecycle Classifier Tests

@Suite("BootProgressTracker, Serial Line Streaming & Detailed Lifecycle Tests")
struct BootProgressAndLifecycleTests {
    @Test("BootProgressTracker advances strictly monotonically through full serial boot sequence")
    func bootProgressTrackerMonotonicSequence() {
        let recorded = RecordedPhasesBox()
        let tracker = BootProgressTracker { phase in
            recorded.append(phase)
        }

        #expect(tracker.currentPhase == .startingVM)

        #expect(tracker.processLine("Linux version 6.12.0") == nil)
        #expect(tracker.processLine("MACMONY_INIT_START") == .bootingKernel)
        #expect(tracker.processLine("MACMONY_ROOT_MOUNTED dev=/dev/vda target=/mnt/rootfs") == .mountingRootfs)
        #expect(tracker.processLine("MACMONY_MSH_DAEMON_START") == .startingRuntime)
        // Duplicate same-phase marker does NOT re-emit
        #expect(tracker.processLine("MACMONY_MSH_DAEMON_READY pid=42") == nil)
        #expect(tracker.processLine("MACMONY_OHOS_INIT_START") == .startingHarmonyOS)
        #expect(tracker.processLine("MACMONY_COMPOSER_HOST_ALIVE pid=99 t=4s") == .startingDisplay)
        #expect(tracker.processLine("MACMONY_RENDER_SERVICE_ALIVE pid=105 t=6s") == nil)

        // Display handshake advances to .waitingFirstFrame; late earlier marker MUST NOT regress
        #expect(tracker.advance(to: .waitingFirstFrame) == true)
        #expect(tracker.processLine("MACMONY_COMPOSER_HOST_ALIVE pid=99 t=8s") == nil)
        #expect(tracker.currentPhase == .waitingFirstFrame)

        // First frame / boot completed reaches .ready
        #expect(tracker.processLine("MACMONY_BOOT_COMPLETED t=14s") == .ready)
        #expect(tracker.advance(to: .startingDisplay) == false)
        #expect(tracker.currentPhase == .ready)

        #expect(recorded.get() == [
            .bootingKernel,
            .mountingRootfs,
            .startingRuntime,
            .startingHarmonyOS,
            .startingDisplay,
            .waitingFirstFrame,
            .ready,
        ])
    }

    @Test("SerialConsoleCapture delivers O(N) onLine callbacks across split chunks, CRLF, and trailing EOF")
    func serialCaptureOnLineStreaming() throws {
        let pipe = Pipe()
        let linesBox = RecordedLinesBox()
        let tracker = BootProgressTracker()

        let capture = try SerialConsoleCapture(
            readHandle: pipe.fileHandleForReading,
            echoToStdout: false,
            onLine: { line in
                linesBox.append(line)
                tracker.processLine(line)
            }
        )
        capture.start()

        try pipe.fileHandleForWriting.write(contentsOf: Data("MACMONY_INIT_".utf8))
        try pipe.fileHandleForWriting.write(contentsOf: Data("START\r\nMACMONY_ROOT_MOUNTED\n".utf8))
        // Write 1000 noise lines in one burst to verify linear processing
        let burst = (0..<1000).map { "noise line \($0)" }.joined(separator: "\n") + "\n"
        try pipe.fileHandleForWriting.write(contentsOf: Data(burst.utf8))
        // Final line WITHOUT trailing newline must still flush on EOF
        try pipe.fileHandleForWriting.write(contentsOf: Data("MACMONY_BOOT_COMPLETED".utf8))
        try pipe.fileHandleForWriting.close()

        capture.waitForDrain(timeoutSeconds: 3.0)
        // Second drain call must return immediately (idempotent) and not re-deliver the trailing line
        let t0 = CFAbsoluteTimeGetCurrent()
        capture.waitForDrain(timeoutSeconds: 2.0)
        #expect(CFAbsoluteTimeGetCurrent() - t0 < 0.25)

        let capturedLines = linesBox.get()
        #expect(capturedLines.count == 1003)
        #expect(capturedLines.first == "MACMONY_INIT_START")
        #expect(capturedLines[1] == "MACMONY_ROOT_MOUNTED")
        #expect(capturedLines.last == "MACMONY_BOOT_COMPLETED")
        #expect(tracker.currentPhase == .ready)
    }

    @Test("GuestLifecycleClassifier.classifyDetailed distinguishes ext4, boot script, and early-exit failures")
    func detailedLifecycleClassification() {
        let ext4Out = GuestLifecycleClassifier.classifyDetailed(
            serialLog: "EXT4-fs (vda): warning: mounting fs with errors\nMACMONY_BOOT_EXIT=2\n",
            elapsedSeconds: 3.0,
            userRequestedStop: false,
            framesRendered: 0
        )
        if case .bootFailure(let kind, let detail) = ext4Out {
            #expect(kind == .ext4Errors(exitCode: 2))
            #expect(detail.contains("filesystem errors"))
        } else {
            Issue.record("Expected ext4Errors bootFailure")
        }

        let mountFailOut = GuestLifecycleClassifier.classifyDetailed(
            serialLog: "MACMONY_ROOT_MOUNT_FAIL dev=/dev/vda\nMACMONY_BOOT_EXIT=126\n",
            elapsedSeconds: 2.0,
            userRequestedStop: false,
            framesRendered: 0
        )
        if case .bootFailure(let kind, _) = mountFailOut {
            #expect(kind == .ext4Errors(exitCode: 126))
        } else {
            Issue.record("Expected ext4Errors for MACMONY_ROOT_MOUNT_FAIL")
        }

        let scriptFailOut = GuestLifecycleClassifier.classifyDetailed(
            serialLog: "MACMONY_BOOT_ERR missing executable /mnt/rootfs/msh\nMACMONY_BOOT_EXIT=1\n",
            elapsedSeconds: 2.0,
            userRequestedStop: false,
            framesRendered: 0
        )
        if case .bootFailure(let kind, _) = scriptFailOut {
            #expect(kind == .bootScriptFailed(exitCode: 1))
        } else {
            Issue.record("Expected bootScriptFailed")
        }

        let earlyExitOut = GuestLifecycleClassifier.classifyDetailed(
            serialLog: "MACMONY_INIT_START\n",
            elapsedSeconds: 5.4,
            userRequestedStop: false,
            framesRendered: 0
        )
        if case .bootFailure(let kind, _) = earlyExitOut {
            #expect(kind == .exitedBeforeFirstFrame(elapsedSeconds: 5))
        } else {
            Issue.record("Expected exitedBeforeFirstFrame")
        }

        #expect(
            GuestLifecycleClassifier.classifyDetailed(
                serialLog: "MACMONY_GUEST_POWER_ACTION=reboot\nMACMONY_BOOT_EXIT=0\n",
                elapsedSeconds: 30.0,
                userRequestedStop: false,
                framesRendered: 120
            ) == .guestReboot
        )
    }
}

// MARK: - Test Helpers (ZIP64 Builder, DEFLATE Encoder, Mock HTTP URLProtocol)

private struct TestZipEntry {
    let name: String
    let method: UInt16
    let compressed: Data
    let uncompressedSize: UInt64
}

private func rawDeflate(_ input: Data) throws -> Data {
    let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
    defer { dummyPtr.deallocate() }
    var stream = compression_stream(
        dst_ptr: dummyPtr,
        dst_size: 0,
        src_ptr: UnsafePointer(dummyPtr),
        src_size: 0,
        state: nil
    )
    guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
        throw FirmwareError.invalidArchive("Failed to init DEFLATE encoder")
    }
    defer { compression_stream_destroy(&stream) }

    let outCap = max(4096, input.count * 2)
    let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
    defer { outBuf.deallocate() }

    var out = Data()
    input.withUnsafeBytes { rawBuf in
        stream.src_ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
        stream.src_size = input.count
        while true {
            stream.dst_ptr = outBuf
            stream.dst_size = outCap
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = outCap - stream.dst_size
            if produced > 0 {
                out.append(outBuf, count: produced)
            }
            if status == COMPRESSION_STATUS_END || status == COMPRESSION_STATUS_ERROR {
                break
            }
        }
    }
    return out
}

private func buildTestZip(entries: [TestZipEntry], forceZip64: Bool) -> Data {
    var out = Data()
    var cd = Data()

    for entry in entries {
        let localOffset = UInt64(out.count)
        let nameBytes = Data(entry.name.utf8)
        let needsZip64Size = forceZip64 || entry.uncompressedSize >= 0xFFFF_FFFF || UInt64(entry.compressed.count) >= 0xFFFF_FFFF

        // Local File Header
        appendU32LE(0x0403_4B50, to: &out)
        appendU16LE(needsZip64Size ? 45 : 20, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(entry.method, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(0, to: &out)
        appendU32LE(0, to: &out) // CRC32 unused by metadata inspector
        appendU32LE(needsZip64Size ? 0xFFFF_FFFF : UInt32(entry.compressed.count), to: &out)
        appendU32LE(needsZip64Size ? 0xFFFF_FFFF : UInt32(entry.uncompressedSize), to: &out)
        appendU16LE(UInt16(nameBytes.count), to: &out)
        appendU16LE(0, to: &out)
        out.append(nameBytes)
        out.append(entry.compressed)

        // Central Directory Header
        var extra = Data()
        if needsZip64Size {
            appendU16LE(0x0001, to: &extra)
            appendU16LE(16, to: &extra)
            appendU64LE(entry.uncompressedSize, to: &extra)
            appendU64LE(UInt64(entry.compressed.count), to: &extra)
        }

        appendU32LE(0x0201_4B50, to: &cd)
        appendU16LE(45, to: &cd)
        appendU16LE(needsZip64Size ? 45 : 20, to: &cd)
        appendU16LE(0, to: &cd)
        appendU16LE(entry.method, to: &cd)
        appendU16LE(0, to: &cd)
        appendU16LE(0, to: &cd)
        appendU32LE(0, to: &cd)
        appendU32LE(needsZip64Size ? 0xFFFF_FFFF : UInt32(entry.compressed.count), to: &cd)
        appendU32LE(needsZip64Size ? 0xFFFF_FFFF : UInt32(entry.uncompressedSize), to: &cd)
        appendU16LE(UInt16(nameBytes.count), to: &cd)
        appendU16LE(UInt16(extra.count), to: &cd)
        appendU16LE(0, to: &cd)
        appendU16LE(0, to: &cd)
        appendU16LE(0, to: &cd)
        appendU32LE(0, to: &cd)
        appendU32LE(UInt32(localOffset), to: &cd)
        cd.append(nameBytes)
        cd.append(extra)
    }

    let cdOffset = UInt64(out.count)
    let cdSize = UInt64(cd.count)
    out.append(cd)

    if forceZip64 {
        let z64RecordOffset = UInt64(out.count)
        // ZIP64 End of Central Directory Record (56 bytes)
        appendU32LE(0x0606_4B50, to: &out)
        appendU64LE(44, to: &out)
        appendU16LE(45, to: &out)
        appendU16LE(45, to: &out)
        appendU32LE(0, to: &out)
        appendU32LE(0, to: &out)
        appendU64LE(UInt64(entries.count), to: &out)
        appendU64LE(UInt64(entries.count), to: &out)
        appendU64LE(cdSize, to: &out)
        appendU64LE(cdOffset, to: &out)

        // ZIP64 End of Central Directory Locator (20 bytes)
        appendU32LE(0x0706_4B50, to: &out)
        appendU32LE(0, to: &out)
        appendU64LE(z64RecordOffset, to: &out)
        appendU32LE(1, to: &out)

        // Standard EOCD pointing to ZIP64
        appendU32LE(0x0605_4B50, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(0xFFFF, to: &out)
        appendU16LE(0xFFFF, to: &out)
        appendU32LE(0xFFFF_FFFF, to: &out)
        appendU32LE(0xFFFF_FFFF, to: &out)
        appendU16LE(0, to: &out)
    } else {
        appendU32LE(0x0605_4B50, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(UInt16(entries.count), to: &out)
        appendU16LE(UInt16(entries.count), to: &out)
        appendU32LE(UInt32(cdSize), to: &out)
        appendU32LE(UInt32(cdOffset), to: &out)
        appendU16LE(0, to: &out)
    }
    return out
}

private func appendU16LE(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func appendU32LE(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}

private func appendU64LE(_ value: UInt64, to data: inout Data) {
    for shift in stride(from: 0, through: 56, by: 8) {
        data.append(UInt8((value >> shift) & 0xFF))
    }
}

private final class MockFirmwareRoute: @unchecked Sendable {
    let payload: Data
    let chunkSize: Int
    let forcedStatusCode: Int?
    let pauseAfterChunkIndex: Int?
    let ignoreRange: Bool
    let omitContentRange: Bool
    let forcedContentRange: String?

    private let lock = NSLock()
    private var _requestCount = 0
    private var _lastRangeHeader: String?

    init(
        payload: Data,
        chunkSize: Int = 32 * 1024,
        forcedStatusCode: Int? = nil,
        pauseAfterChunkIndex: Int? = nil,
        ignoreRange: Bool = false,
        omitContentRange: Bool = false,
        forcedContentRange: String? = nil
    ) {
        self.payload = payload
        self.chunkSize = chunkSize
        self.forcedStatusCode = forcedStatusCode
        self.pauseAfterChunkIndex = pauseAfterChunkIndex
        self.ignoreRange = ignoreRange
        self.omitContentRange = omitContentRange
        self.forcedContentRange = forcedContentRange
    }

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _requestCount
    }

    var lastRangeHeader: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastRangeHeader
    }

    func recordRequest(rangeHeader: String?) {
        lock.lock()
        _requestCount += 1
        _lastRangeHeader = rangeHeader
        lock.unlock()
    }
}

private final class MockFirmwareURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var routes: [URL: MockFirmwareRoute] = [:]

    private let cancelLock = NSLock()
    private var stopped = false

    static func register(_ route: MockFirmwareRoute, for url: URL) {
        lock.lock()
        routes[url] = route
        lock.unlock()
    }

    static func unregister(_ url: URL) {
        lock.lock()
        routes.removeValue(forKey: url)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        lock.lock(); defer { lock.unlock() }
        return routes[url] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        let route = Self.routes[url]
        Self.lock.unlock()
        guard let route else { return }

        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        route.recordRequest(rangeHeader: rangeHeader)

        if let forced = route.forcedStatusCode {
            var forcedHeaders: [String: String] = [:]
            if let cr = route.forcedContentRange {
                forcedHeaders["Content-Range"] = cr
            } else if !route.omitContentRange && forced == 206 && !route.payload.isEmpty {
                forcedHeaders["Content-Range"] = "bytes 0-\(route.payload.count - 1)/\(route.payload.count)"
            }
            forcedHeaders["Content-Length"] = "\(route.payload.count)"
            let resp = HTTPURLResponse(url: url, statusCode: forced, httpVersion: "HTTP/1.1", headerFields: forcedHeaders)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let total = route.payload.count
        var startOffset = 0
        var statusCode = 200
        var headers: [String: String] = [:]

        if !route.ignoreRange, let rangeHeader, rangeHeader.hasPrefix("bytes=") {
            let rawStart = rangeHeader.dropFirst(6).split(separator: "-").first.map(String.init) ?? "0"
            if let parsed = Int(rawStart), parsed >= 0, parsed < total {
                startOffset = parsed
                statusCode = 206
                headers["Content-Range"] = "bytes \(startOffset)-\(total - 1)/\(total)"
            }
        }
        let body = route.payload.subdata(in: startOffset..<total)
        headers["Content-Length"] = "\(body.count)"

        let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var offset = 0
            var chunkIdx = 0
            while offset < body.count {
                if self.isStopped { return }
                let end = min(body.count, offset + route.chunkSize)
                let slice = body.subdata(in: offset..<end)
                self.client?.urlProtocol(self, didLoad: slice)
                offset = end
                chunkIdx += 1

                if let pauseIdx = route.pauseAfterChunkIndex, chunkIdx == pauseIdx {
                    // Hold stream open until caller calls pause() or cancel()
                    let deadline = Date().addingTimeInterval(5.0)
                    while !self.isStopped && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    return
                }
            }
            if !self.isStopped {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        cancelLock.lock()
        stopped = true
        cancelLock.unlock()
    }

    private var isStopped: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return stopped
    }
}

private final class AtomicCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        guard !signaled else {
            lock.unlock()
            return
        }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if signaled {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }
}

private final class RecordedPhasesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [VMBootPhase] = []
    func append(_ p: VMBootPhase) { lock.lock(); items.append(p); lock.unlock() }
    func get() -> [VMBootPhase] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class RecordedLinesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    func get() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
}
