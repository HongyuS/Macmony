import CryptoKit
import Darwin
import Foundation
import MacmonySideload
import Testing
import zlib
@testable import MacmonyVMM

// MARK: - Test Fixtures & Synthetic Builders

private enum PreloadTestFixtures {
    static let validHOTAURL = "https://update.dbankcdn.com/download/data/pub_13/HWHOTA_hota_900_9/test/update_full_preload_HAD-W24_test.zip"

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func makeMinimalHAPZip(
        bundleName: String,
        versionName: String = "1.0.0",
        versionCode: Int = 1000000,
        moduleName: String = "entry",
        moduleType: String = "entry",
        paddingBytes: Int = 1024
    ) -> Data {
        let moduleJSON = """
        {
          "app": {
            "bundleName": "\(bundleName)",
            "versionName": "\(versionName)",
            "versionCode": \(versionCode)
          },
          "module": {
            "name": "\(moduleName)",
            "type": "\(moduleType)",
            "mainElement": "EntryAbility",
            "deviceTypes": ["2in1"]
          }
        }
        """
        var entries: [(name: String, content: Data)] = [
            ("module.json", Data(moduleJSON.utf8)),
        ]
        if paddingBytes > 0 {
            // Deterministic high-entropy bytes (SplitMix64) so DEFLATE cannot collapse the payload
            // into a tiny block, accurately modeling compressed `.hap`/`.hsp` contents.
            var payload = Data(count: paddingBytes)
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(bundleName.utf8.reduce(0) { ($0 &* 131) &+ UInt64($1) })
            for i in 0..<paddingBytes {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                payload[i] = UInt8(truncatingIfNeeded: z ^ (z >> 31))
            }
            entries.append(("resources/payload.bin", payload))
        }
        return makeStoredZip(entries: entries)
    }

    static func makeStoredZip(entries: [(name: String, content: Data)]) -> Data {
        var zip = Data()
        var centralDirectory = Data()

        func appendU16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            d.append(contentsOf: withUnsafeBytes(of: &le) { Array($0) })
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            d.append(contentsOf: withUnsafeBytes(of: &le) { Array($0) })
        }

        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let localHeaderOffset = UInt32(zip.count)
            let crc = entry.content.withUnsafeBytes { raw -> UInt32 in
                let ptr = raw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                return UInt32(zlib.crc32(0, ptr, uInt(raw.count)))
            }
            let size = UInt32(entry.content.count)

            // Local file header
            appendU32(&zip, 0x04034B50)
            appendU16(&zip, 20) // version needed
            appendU16(&zip, 0)  // flags
            appendU16(&zip, 0)  // method = STORE
            appendU16(&zip, 0)  // time
            appendU16(&zip, 0)  // date
            appendU32(&zip, crc)
            appendU32(&zip, size)
            appendU32(&zip, size)
            appendU16(&zip, UInt16(nameBytes.count))
            appendU16(&zip, 0)  // extra len
            zip.append(nameBytes)
            zip.append(entry.content)

            // Central directory header
            appendU32(&centralDirectory, 0x02014B50)
            appendU16(&centralDirectory, 20) // version made by
            appendU16(&centralDirectory, 20) // version needed
            appendU16(&centralDirectory, 0)  // flags
            appendU16(&centralDirectory, 0)  // method = STORE
            appendU16(&centralDirectory, 0)  // time
            appendU16(&centralDirectory, 0)  // date
            appendU32(&centralDirectory, crc)
            appendU32(&centralDirectory, size)
            appendU32(&centralDirectory, size)
            appendU16(&centralDirectory, UInt16(nameBytes.count))
            appendU16(&centralDirectory, 0)  // extra len
            appendU16(&centralDirectory, 0)  // comment len
            appendU16(&centralDirectory, 0)  // disk start
            appendU16(&centralDirectory, 0)  // internal attr
            appendU32(&centralDirectory, 0)  // external attr
            appendU32(&centralDirectory, localHeaderOffset)
            centralDirectory.append(nameBytes)
        }

        let cdOffset = UInt32(zip.count)
        let cdSize = UInt32(centralDirectory.count)
        zip.append(centralDirectory)

        // End of Central Directory record
        appendU32(&zip, 0x06054B50)
        appendU16(&zip, 0)
        appendU16(&zip, 0)
        appendU16(&zip, UInt16(entries.count))
        appendU16(&zip, UInt16(entries.count))
        appendU32(&zip, cdSize)
        appendU32(&zip, cdOffset)
        appendU16(&zip, 0)
        return zip
    }

    /// Builds a valid uncompressed EROFS image containing `app/<folder>/<files...>` with an intentional
    /// sparse hole between metadata blocks and file payload blocks.
    static func makeSyntheticEROFSImage(
        folderName: String,
        files: [(name: String, content: Data)],
        sparseGapBlocks: Int = 20
    ) -> (image: Data, metadataEndOffset: Int, payloadStartOffset: Int) {
        let blockSize = 4096

        func writeU16(_ buf: inout Data, at offset: Int, _ val: UInt16) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { raw in
                buf.replaceSubrange(offset..<(offset + 2), with: raw)
            }
        }
        func writeU32(_ buf: inout Data, at offset: Int, _ val: UInt32) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { raw in
                buf.replaceSubrange(offset..<(offset + 4), with: raw)
            }
        }
        func writeU64(_ buf: inout Data, at offset: Int, _ val: UInt64) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { raw in
                buf.replaceSubrange(offset..<(offset + 8), with: raw)
            }
        }

        func makeDirectoryBlock(entries: [(nid: UInt64, name: String, fileType: UInt8)]) -> Data {
            var block = Data(count: blockSize)
            let nameBase = entries.count * 12
            var cursor = nameBase
            for (idx, entry) in entries.enumerated() {
                let nameBytes = Array(entry.name.utf8)
                writeU64(&block, at: idx * 12, entry.nid)
                writeU16(&block, at: idx * 12 + 8, UInt16(cursor))
                block[idx * 12 + 10] = entry.fileType
                block[idx * 12 + 11] = 0
                block.replaceSubrange(cursor..<(cursor + nameBytes.count), with: nameBytes)
                cursor += nameBytes.count
            }
            return block
        }

        // Block allocation:
        // 0: superblock (at byte 1024)
        // 1: metadata block (inodes at nid 0, 1, 2, 3...)
        // 2: root dir (/)
        // 3: /app dir
        // 4: /app/<folderName> dir
        // 5 ..< 5 + sparseGapBlocks: unreferenced zero gap (tests sparse APFS holes & mid-stream DEFLATE)
        // payloadStartBlock...: regular file payloads
        let payloadStartBlock = 5 + sparseGapBlocks
        var fileBlocks: [(startBlock: Int, content: Data)] = []
        var nextBlock = payloadStartBlock
        for file in files {
            fileBlocks.append((startBlock: nextBlock, content: file.content))
            let blocksNeeded = max(1, (file.content.count + blockSize - 1) / blockSize)
            nextBlock += blocksNeeded
        }

        let totalBlocks = nextBlock + 2 // extra tail gap to verify final ftruncate
        var image = Data(count: totalBlocks * blockSize)

        // Superblock at offset 1024
        writeU32(&image, at: 1024 + 0, 0xE0F5_E1E2) // magic
        image[1024 + 12] = 12 // blkszbits = 12 (4096)
        writeU16(&image, at: 1024 + 14, 0) // root_nid = 0
        writeU32(&image, at: 1024 + 40, 1) // meta_blkaddr = 1
        writeU32(&image, at: 1024 + 80, 0) // feature_incompat = 0

        func writeCompactInode(nid: Int, mode: UInt16, size: UInt32, rawBlkAddr: UInt32) {
            let base = blockSize + nid * 32
            writeU16(&image, at: base + 0, 0) // compact 32B, layout 0 (flat plain)
            writeU16(&image, at: base + 2, 0) // xattr_icount = 0
            writeU16(&image, at: base + 4, mode)
            writeU16(&image, at: base + 6, 1) // nlink = 1
            writeU32(&image, at: base + 8, size)
            writeU32(&image, at: base + 16, rawBlkAddr)
        }

        // Directory blocks & inodes
        let rootDir = makeDirectoryBlock(entries: [(nid: 1, name: "app", fileType: 2)])
        let appDir = makeDirectoryBlock(entries: [(nid: 2, name: folderName, fileType: 2)])
        let folderEntries = files.enumerated().map { idx, file in
            (nid: UInt64(3 + idx), name: file.name, fileType: UInt8(1))
        }
        let folderDir = makeDirectoryBlock(entries: folderEntries)

        writeCompactInode(nid: 0, mode: 0o040755, size: UInt32(blockSize), rawBlkAddr: 2)
        writeCompactInode(nid: 1, mode: 0o040755, size: UInt32(blockSize), rawBlkAddr: 3)
        writeCompactInode(nid: 2, mode: 0o040755, size: UInt32(blockSize), rawBlkAddr: 4)

        image.replaceSubrange((2 * blockSize)..<(3 * blockSize), with: rootDir)
        image.replaceSubrange((3 * blockSize)..<(4 * blockSize), with: appDir)
        image.replaceSubrange((4 * blockSize)..<(5 * blockSize), with: folderDir)

        for (idx, fb) in fileBlocks.enumerated() {
            writeCompactInode(
                nid: 3 + idx,
                mode: 0o100644,
                size: UInt32(fb.content.count),
                rawBlkAddr: UInt32(fb.startBlock)
            )
            let startOffset = fb.startBlock * blockSize
            image.replaceSubrange(startOffset..<(startOffset + fb.content.count), with: fb.content)
        }

        return (
            image: image,
            metadataEndOffset: 5 * blockSize,
            payloadStartOffset: payloadStartBlock * blockSize
        )
    }

    struct SyntheticArchiveBundle {
        let zipBytes: Data
        let descriptor: PreloadAppDescriptor
        let expectedFiles: [String: Data]
        let midStreamPartCompressed: Data
    }

    /// Creates a synthetic `.zip` containing a multi-block raw-DEFLATE `update.bin` whose second
    /// block explicitly requires a 32 KiB zero dictionary (`inflateSetDictionary`) to decode mid-stream!
    static func makeSyntheticPreloadArchive(
        bundle: String = "com.example.synthetic",
        folder: String = "SyntheticApp",
        url: String = PreloadTestFixtures.validHOTAURL,
        entryPayloadSize: Int = 14_000,
        hspPayloadSize: Int = 10_000
    ) throws -> SyntheticArchiveBundle {
        let entryData = makeMinimalHAPZip(
            bundleName: bundle,
            versionName: "2.1.0",
            versionCode: 2010000,
            moduleName: "entry",
            moduleType: "entry",
            paddingBytes: entryPayloadSize
        )
        let hspData = makeMinimalHAPZip(
            bundleName: bundle,
            versionName: "2.1.0",
            versionCode: 2010000,
            moduleName: "shared",
            moduleType: "shared",
            paddingBytes: hspPayloadSize
        )
        let extraConfig = Data(#"{"ignored":true}"#.utf8)

        let erofs = makeSyntheticEROFSImage(
            folderName: folder,
            files: [
                ("entry.hap", entryData),
                ("shared.hsp", hspData),
                ("ag_config.json", extraConfig),
            ],
            sparseGapBlocks: 20 // 80 KiB zero gap between metadata and file payloads
        )

        let headerSize = 3013
        var updateBin = Data(repeating: 0x5A, count: headerSize)
        updateBin.append(erofs.image)

        // Split update.bin into 3 raw DEFLATE chunks using Z_SYNC_FLUSH on chunk 0 and chunk 1:
        // - Chunk 0: header + EROFS metadata + 36 KiB of zeros (fills the 32 KiB LZ77 sliding window with zeros!)
        // - Chunk 1: remaining 44 KiB of zeros (compiles into LZ77 back-references into the 32 KiB zero window!)
        //            + all file payloads -> starting raw inflate at Chunk 1 REQUIRES inflateSetDictionary(zeros, 32768)!
        let metaSpanEnd = headerSize + erofs.metadataEndOffset
        let zeroWindowWarmupEnd = metaSpanEnd + 36_864 // 36 KiB of zeros inside the sparse gap
        let payloadSpanStart = headerSize + erofs.payloadStartOffset

        let chunk0Plain = Data(updateBin[0..<zeroWindowWarmupEnd])
        let chunk1Plain = Data(updateBin[zeroWindowWarmupEnd..<updateBin.count])

        var dStream = z_stream()
        let initRC = deflateInit2_(
            &dStream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -15,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        try #require(initRC == Z_OK)
        defer { _ = deflateEnd(&dStream) }

        func compressChunk(_ input: Data, flush: Int32) throws -> Data {
            var output = Data()
            var outBuf = [UInt8](repeating: 0, count: 65_536)
            try input.withUnsafeBytes { rawIn in
                let baseIn = rawIn.baseAddress?.assumingMemoryBound(to: Bytef.self)
                dStream.next_in = UnsafeMutablePointer(mutating: baseIn)
                dStream.avail_in = uInt(rawIn.count)

                while true {
                    let rc: Int32 = outBuf.withUnsafeMutableBufferPointer { outPtr in
                        dStream.next_out = outPtr.baseAddress
                        dStream.avail_out = uInt(outPtr.count)
                        let r = deflate(&dStream, flush)
                        let produced = outPtr.count - Int(dStream.avail_out)
                        if produced > 0, let base = outPtr.baseAddress {
                            output.append(base, count: produced)
                        }
                        return r
                    }
                    if flush == Z_FINISH {
                        if rc == Z_STREAM_END { break }
                        try #require(rc == Z_OK || rc == Z_BUF_ERROR)
                    } else {
                        try #require(rc == Z_OK || rc == Z_BUF_ERROR)
                        if dStream.avail_in == 0 && dStream.avail_out > 0 { break }
                    }
                }
            }
            return output
        }

        let comp0 = try compressChunk(chunk0Plain, flush: Z_SYNC_FLUSH)
        let comp1 = try compressChunk(chunk1Plain, flush: Z_FINISH)

        // Wrap raw DEFLATE stream inside a synthetic zip prefix + trailing footer
        let zipPrefix = Data(repeating: 0xAB, count: 128)
        let zipSuffix = Data(repeating: 0xCD, count: 64)
        var zipBytes = Data()
        zipBytes.append(zipPrefix)
        let part0CompStart = Int64(zipBytes.count)
        zipBytes.append(comp0)
        let part0CompEnd = Int64(zipBytes.count)
        let part1CompStart = Int64(zipBytes.count)
        zipBytes.append(comp1)
        let part1CompEnd = Int64(zipBytes.count)
        zipBytes.append(zipSuffix)

        let pkg = PreloadPackage(
            url: url,
            size: Int64(zipBytes.count),
            image: Int64(headerSize),
            length: Int64(updateBin.count)
        )

        let part0 = PreloadPart(
            compStart: part0CompStart,
            compEnd: part0CompEnd,
            outOffset: 0,
            plainStart: Int64(headerSize),
            plainEnd: Int64(metaSpanEnd)
        )
        let part1 = PreloadPart(
            compStart: part1CompStart,
            compEnd: part1CompEnd,
            outOffset: Int64(zeroWindowWarmupEnd),
            plainStart: Int64(payloadSpanStart),
            plainEnd: Int64(updateBin.count)
        )

        let entry = PreloadAppEntry(
            bundle: bundle,
            name: "Synthetic App",
            englishName: "Synthetic App",
            version: "2.1.0",
            code: 2010000,
            min: 50000012,
            types: ["2in1"],
            folder: folder,
            size: Int64(entryData.count + hspData.count),
            files: [
                "entry.hap": sha256Hex(entryData),
                "shared.hsp": sha256Hex(hspData),
            ],
            parts: [part0, part1],
            package: 0
        )

        let descriptor = PreloadAppDescriptor(
            entry: entry,
            package: pkg,
            packageIndex: 0,
            isPCNative: true
        )

        return SyntheticArchiveBundle(
            zipBytes: zipBytes,
            descriptor: descriptor,
            expectedFiles: [
                "entry.hap": entryData,
                "shared.hsp": hspData,
            ],
            midStreamPartCompressed: comp1
        )
    }
}

// MARK: - Thread-Safe Mock URLProtocol

private final class PreloadMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data, URLRequest?)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlersByPath: [String: Handler] = [:]

    static func register(path: String, handler: @escaping Handler) {
        lock.lock()
        handlersByPath[path] = handler
        lock.unlock()
    }

    static func unregister(path: String) {
        lock.lock()
        handlersByPath.removeValue(forKey: path)
        lock.unlock()
    }

    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PreloadMockURLProtocol.self]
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
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let handler: Handler?
        Self.lock.lock()
        handler = Self.handlersByPath[url.path]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }

        do {
            let (response, data, redirectRequest) = try handler(request)
            if let redirectRequest {
                client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - PreloadTests Root Suite

@Suite("Preload Backend Tests")
struct PreloadTests {

// MARK: - Suite 1: PreloadCatalog Tests

@Suite("PreloadCatalog Validation, Filtering & Refresh Tests")
struct CatalogTests {
    @Test("Bundled preload.json satisfies dynamic deduplication, manifest-driven classification, and API-level invariants")
    func bundledCatalogInvariantsAndDynamicDeduplication() throws {
        let doc = try PreloadCatalog.loadBundled()
        #expect(doc.format == 1)
        #expect(!doc.packages.isEmpty)
        #expect(!doc.apps.isEmpty)

        for pkg in doc.packages {
            let validated = try FirmwareDownloader.validateHOTAURL(pkg.url)
            #expect(validated.scheme == "https")
            #expect(pkg.validatedURL == validated)
        }

        let targetAPI = 26
        let pcApps = PreloadCatalog.compatibleApps(
            from: doc,
            deviceType: PreloadCatalog.defaultDeviceType,
            firmwareVersion: "7.0.0.105 SP10",
            guestAPIVersion: targetAPI
        )

        // Expected unique compatible bundles derived directly from the manifest (zero hardcoded bundle IDs).
        let eligibleEntries = doc.apps.filter {
            $0.types.contains(PreloadCatalog.defaultDeviceType)
                && $0.minPlatformVersion <= 70_000
                && $0.minAPIVersion <= targetAPI
        }
        let groupedEligible = Dictionary(grouping: eligibleEntries, by: \.bundle)
        #expect(pcApps.count == groupedEligible.count)
        #expect(Set(pcApps.map(\.bundle)).count == pcApps.count)
        #expect(!pcApps.isEmpty)

        let pcNative = pcApps.filter(\.isPCNative)
        let universal = pcApps.filter { !$0.isPCNative }
        #expect(!pcNative.isEmpty)
        #expect(!universal.isEmpty)
        #expect(pcNative.count + universal.count == pcApps.count)

        for app in pcApps {
            // Strictly manifest-driven classification: `types` determines `isPCNative`, never archive name.
            #expect(app.entry.types.contains(PreloadCatalog.defaultDeviceType))
            #expect(app.isPCNative == !app.entry.types.contains("phone"))

            // Highest versionCode among eligible entries for each duplicate bundle is always chosen.
            let maxEligibleCode = try #require(groupedEligible[app.bundle]?.map(\.code).max())
            #expect(app.versionCode == maxEligibleCode)

            // Bundled 2in1 entries carry optional English names; zh always shows entry.name.
            #expect(app.englishName?.isEmpty == false)
            #expect(app.displayName(for: Locale(identifier: "zh-Hans")) == app.name)
            #expect(app.displayName(for: Locale(identifier: "en")) == (app.englishName ?? app.name))
        }

        // Strict guest API level filtering derived dynamically from manifest entries.
        let api15Apps = PreloadCatalog.compatibleApps(
            from: doc,
            deviceType: PreloadCatalog.defaultDeviceType,
            firmwareVersion: "7.0.0.105 SP10",
            guestAPIVersion: 15
        )
        let api15Eligible = doc.apps.filter {
            $0.types.contains(PreloadCatalog.defaultDeviceType)
                && $0.minPlatformVersion <= 70_000
                && $0.minAPIVersion <= 15
        }
        let groupedAPI15 = Dictionary(grouping: api15Eligible, by: \.bundle)
        #expect(api15Apps.count == groupedAPI15.count)
        #expect(api15Apps.count < pcApps.count) // verifies API filtering is non-vacuous on bundled catalog

        for app in api15Apps {
            #expect(app.minAPIVersion <= 15)
            let maxAPI15Code = try #require(groupedAPI15[app.bundle]?.map(\.code).max())
            #expect(app.versionCode == maxAPI15Code)
        }
    }

    @Test("Manifest-driven isPCNative classification depends solely on entry.types, never archive model name")
    func manifestDrivenClassificationIgnoresArchiveModelName() throws {
        let validSHA = String(repeating: "a", count: 64)
        let part = PreloadPart(compStart: 0, compEnd: 200, outOffset: 0, plainStart: 100, plainEnd: 500)

        let hadNamedArchive = PreloadPackage(
            url: "https://update.dbankcdn.com/download/data/pub_13/test/update_full_preload_HAD-W24_all_cn_R1.zip",
            size: 10_000, image: 100, length: 20_000
        )
        let phoneNamedArchive = PreloadPackage(
            url: "https://update.dbankcdn.com/download/data/pub_13/test/update_full_preload_PHONE-Z9_all_cn_R1.zip",
            size: 10_000, image: 100, length: 20_000
        )
        let foldNamedArchive = PreloadPackage(
            url: "https://update.dbankcdn.com/download/data/pub_13/test/update_full_preload_FOLD-X1_all_cn_R1.zip",
            size: 10_000, image: 100, length: 20_000
        )

        let universalInsideHAD = PreloadAppEntry(
            bundle: "com.test.universal.in.had",
            name: "Universal In HAD",
            version: "1.0",
            code: 10,
            min: 50000012,
            types: ["2in1", "phone", "tablet"],
            folder: "UniversalInHad",
            size: 1000,
            files: ["entry.hap": validSHA],
            parts: [part],
            package: 0
        )
        let pcInsidePhoneArchive = PreloadAppEntry(
            bundle: "com.test.pc.in.phone",
            name: "PC In Phone Archive",
            version: "1.0",
            code: 10,
            min: 50000012,
            types: ["2in1", "tablet"],
            folder: "PCInPhone",
            size: 1000,
            files: ["entry.hap": validSHA],
            parts: [part],
            package: 1
        )
        let pure2in1InsideFold = PreloadAppEntry(
            bundle: "com.test.pure.2in1",
            name: "Pure 2in1",
            version: "1.0",
            code: 10,
            min: 50000012,
            types: ["2in1"],
            folder: "Pure2in1",
            size: 1000,
            files: ["entry.hap": validSHA],
            parts: [part],
            package: 2
        )
        let phoneOnly = PreloadAppEntry(
            bundle: "com.test.phone.only",
            name: "Phone Only",
            version: "1.0",
            code: 10,
            min: 50000012,
            types: ["phone", "tablet"],
            folder: "PhoneOnly",
            size: 1000,
            files: ["entry.hap": validSHA],
            parts: [part],
            package: 1
        )

        let doc = PreloadCatalogDocument(
            format: 1,
            made: 100,
            packages: [hadNamedArchive, phoneNamedArchive, foldNamedArchive],
            apps: [universalInsideHAD, pcInsidePhoneArchive, pure2in1InsideFold, phoneOnly]
        )
        try PreloadCatalog.validate(doc)

        let apps = PreloadCatalog.compatibleApps(from: doc, deviceType: "2in1")
        let byBundle = Dictionary(uniqueKeysWithValues: apps.map { ($0.bundle, $0) })

        #expect(apps.count == 3)
        #expect(byBundle["com.test.phone.only"] == nil)
        // "HAD-" in archive filename must NOT force isPCNative when manifest includes "phone".
        #expect(byBundle["com.test.universal.in.had"]?.isPCNative == false)
        // Non-"HAD-" archives still classify as PC-native when manifest has "2in1" without "phone".
        #expect(byBundle["com.test.pc.in.phone"]?.isPCNative == true)
        #expect(byBundle["com.test.pure.2in1"]?.isPCNative == true)
    }

    @Test("Optional englishName JSON decoding, absent-field fallback, whitespace trimming, and bilingual search")
    func optionalEnglishNameDecodingAndFallback() throws {
        let validSHA = String(repeating: "b", count: 64)
        let rawJSON = """
        {
          "format": 1,
          "made": 1700000000,
          "packages": [
            {
              "url": "https://update.dbankcdn.com/download/data/pub_13/test/update_full_preload_MODEL-A_all_cn_R1.zip",
              "size": 10000,
              "image": 100,
              "length": 20000
            }
          ],
          "apps": [
            {
              "bundle": "com.test.with.english",
              "name": "桌面笔记",
              "englishName": "Desk Notes",
              "version": "1.0.0",
              "code": 100,
              "min": 50000012,
              "types": ["2in1", "tablet"],
              "folder": "DeskNotes",
              "size": 1024,
              "files": {"entry.hap": "\(validSHA)"},
              "parts": [[0, 200, 0, 100, 500]],
              "package": 0
            },
            {
              "bundle": "com.test.without.english",
              "name": "原生工具",
              "version": "1.0.0",
              "code": 100,
              "min": 50000012,
              "types": ["2in1"],
              "folder": "NativeTool",
              "size": 1024,
              "files": {"entry.hap": "\(validSHA)"},
              "parts": [[0, 300, 0, 100, 500]],
              "package": 0
            },
            {
              "bundle": "com.test.blank.english",
              "name": "空白名称",
              "englishName": "   ",
              "version": "1.0.0",
              "code": 100,
              "min": 50000012,
              "types": ["2in1"],
              "folder": "BlankName",
              "size": 1024,
              "files": {"entry.hap": "\(validSHA)"},
              "parts": [[0, 400, 0, 100, 500]],
              "package": 0
            }
          ]
        }
        """

        let doc = try PreloadCatalog.parseAndValidate(Data(rawJSON.utf8))
        let apps = PreloadCatalog.compatibleApps(from: doc)
        let byBundle = Dictionary(uniqueKeysWithValues: apps.map { ($0.bundle, $0) })

        let withEnglish = try #require(byBundle["com.test.with.english"])
        #expect(withEnglish.entry.englishName == "Desk Notes")
        #expect(withEnglish.englishName == "Desk Notes")
        #expect(withEnglish.displayName(for: Locale(identifier: "zh-Hans")) == "桌面笔记")
        #expect(withEnglish.displayName(for: Locale(identifier: "zh-Hant")) == "桌面笔记")
        #expect(withEnglish.displayName(for: Locale(identifier: "en")) == "Desk Notes")
        #expect(withEnglish.displayName(for: Locale(identifier: "en_US")) == "Desk Notes")
        #expect(withEnglish.matchesSearch("desk"))
        #expect(withEnglish.matchesSearch("笔记"))
        #expect(withEnglish.matchesSearch("with.english"))

        let withoutEnglish = try #require(byBundle["com.test.without.english"])
        #expect(withoutEnglish.entry.englishName == nil)
        #expect(withoutEnglish.englishName == nil)
        #expect(withoutEnglish.displayName(for: Locale(identifier: "zh-Hans")) == "原生工具")
        #expect(withoutEnglish.displayName(for: Locale(identifier: "en")) == "原生工具")
        #expect(withoutEnglish.matchesSearch("原生"))

        let blankEnglish = try #require(byBundle["com.test.blank.english"])
        #expect(blankEnglish.englishName == nil)
        #expect(blankEnglish.displayName(for: Locale(identifier: "en")) == "空白名称")
    }

    @Test("Dynamic archive tie-breaking prefers desktop-focused archives, then smallest download, then lowest package index")
    func duplicateBundleDynamicArchiveTieBreaking() throws {
        let validSHA = String(repeating: "c", count: 64)
        func makePart(_ compEnd: Int64) -> PreloadPart {
            PreloadPart(compStart: 0, compEnd: compEnd, outOffset: 0, plainStart: 100, plainEnd: 600)
        }
        func makePkg(_ tag: String) -> PreloadPackage {
            PreloadPackage(
                url: "https://update.dbankcdn.com/download/data/pub_13/test/update_full_preload_\(tag)_all_cn_R1.zip",
                size: 10_000, image: 100, length: 20_000
            )
        }

        // 1. At equal versionCode, prefer archive with higher non-phone 2in1 ratio (no "HAD-" anywhere).
        let phoneFocusedPkg = makePkg("ALPHA-01") // 0 / 3 desktop entries
        let desktopFocusedPkg = makePkg("BETA-02") // 2 / 3 desktop entries
        let doc1 = PreloadCatalogDocument(
            format: 1,
            made: 1,
            packages: [phoneFocusedPkg, desktopFocusedPkg],
            apps: [
                // Phone-focused archive filler entries
                PreloadAppEntry(
                    bundle: "com.filler.p1", name: "P1", version: "1.0", code: 1, min: 50000012,
                    types: ["phone"], folder: "P1", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 0
                ),
                PreloadAppEntry(
                    bundle: "com.filler.p2", name: "P2", version: "1.0", code: 1, min: 50000012,
                    types: ["phone"], folder: "P2", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 0
                ),
                // Desktop-focused archive filler entries
                PreloadAppEntry(
                    bundle: "com.filler.d1", name: "D1", version: "1.0", code: 1, min: 50000012,
                    types: ["2in1", "tablet"], folder: "D1", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 1
                ),
                PreloadAppEntry(
                    bundle: "com.filler.d2", name: "D2", version: "1.0", code: 1, min: 50000012,
                    types: ["2in1"], folder: "D2", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 1
                ),
                // Duplicate bundle at equal code: pkg 0 has smaller loadBytes & lower index, but pkg 1 is desktop-focused.
                PreloadAppEntry(
                    bundle: "com.tie.shared", name: "Shared", version: "2.0", code: 200, min: 50000012,
                    types: ["2in1", "phone", "tablet"], folder: "SharedPhonePkg", size: 1000,
                    files: ["a.hap": validSHA], parts: [makePart(120)], package: 0
                ),
                PreloadAppEntry(
                    bundle: "com.tie.shared", name: "Shared", version: "2.0", code: 200, min: 50000012,
                    types: ["2in1", "phone", "tablet"], folder: "SharedDesktopPkg", size: 1000,
                    files: ["a.hap": validSHA], parts: [makePart(350)], package: 1
                ),
            ]
        )
        try PreloadCatalog.validate(doc1)
        let resolved1 = Dictionary(uniqueKeysWithValues: PreloadCatalog.compatibleApps(from: doc1).map { ($0.bundle, $0) })
        let chosenShared = try #require(resolved1["com.tie.shared"])
        #expect(chosenShared.packageIndex == 1)
        #expect(chosenShared.folder == "SharedDesktopPkg")

        // 2. Equal desktop ratio across archives (1/2 == 2/4 exact rational equality) falls through to smallest loadBytes.
        let ratioPkgA = makePkg("GAMMA-01") // 1 / 2 desktop entries
        let ratioPkgB = makePkg("DELTA-02") // 2 / 4 desktop entries
        let doc2 = PreloadCatalogDocument(
            format: 1,
            made: 1,
            packages: [ratioPkgA, ratioPkgB],
            apps: [
                PreloadAppEntry(
                    bundle: "com.r.a1", name: "A1", version: "1.0", code: 1, min: 50000012,
                    types: ["2in1"], folder: "A1", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 0
                ),
                PreloadAppEntry(
                    bundle: "com.r.tie", name: "Tie", version: "1.0", code: 10, min: 50000012,
                    types: ["2in1", "phone"], folder: "HeavyA", size: 1000, files: ["a.hap": validSHA],
                    parts: [makePart(500)], package: 0
                ),
                PreloadAppEntry(
                    bundle: "com.r.b1", name: "B1", version: "1.0", code: 1, min: 50000012,
                    types: ["2in1"], folder: "B1", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 1
                ),
                PreloadAppEntry(
                    bundle: "com.r.b2", name: "B2", version: "1.0", code: 1, min: 50000012,
                    types: ["2in1", "tablet"], folder: "B2", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 1
                ),
                PreloadAppEntry(
                    bundle: "com.r.b3", name: "B3", version: "1.0", code: 1, min: 50000012,
                    types: ["phone"], folder: "B3", size: 100, files: ["a.hap": validSHA],
                    parts: [makePart(100)], package: 1
                ),
                PreloadAppEntry(
                    bundle: "com.r.tie", name: "Tie", version: "1.0", code: 10, min: 50000012,
                    types: ["2in1", "phone"], folder: "LightB", size: 1000, files: ["a.hap": validSHA],
                    parts: [makePart(200)], package: 1
                ),
            ]
        )
        try PreloadCatalog.validate(doc2)
        let resolved2 = Dictionary(uniqueKeysWithValues: PreloadCatalog.compatibleApps(from: doc2).map { ($0.bundle, $0) })
        let chosenTie = try #require(resolved2["com.r.tie"])
        #expect(chosenTie.loadBytes == 200)
        #expect(chosenTie.folder == "LightB")

        // 3. Equal versionCode, equal desktop ratio, equal loadBytes -> lowest package index wins.
        let doc3 = PreloadCatalogDocument(
            format: 1,
            made: 1,
            packages: [makePkg("EPS-01"), makePkg("ZETA-02")],
            apps: [
                PreloadAppEntry(
                    bundle: "com.idx.tie", name: "Idx", version: "1.0", code: 5, min: 50000012,
                    types: ["2in1"], folder: "FromPkg1", size: 1000, files: ["a.hap": validSHA],
                    parts: [makePart(250)], package: 1
                ),
                PreloadAppEntry(
                    bundle: "com.idx.tie", name: "Idx", version: "1.0", code: 5, min: 50000012,
                    types: ["2in1"], folder: "FromPkg0", size: 1000, files: ["a.hap": validSHA],
                    parts: [makePart(250)], package: 0
                ),
            ]
        )
        try PreloadCatalog.validate(doc3)
        let chosenIdx = try #require(PreloadCatalog.compatibleApps(from: doc3).first)
        #expect(chosenIdx.packageIndex == 0)
        #expect(chosenIdx.folder == "FromPkg0")
    }

    @Test("Strict validator rejects unsupported format, bad URLs, traversal names, invalid SHA-256, and out-of-bounds parts")
    func strictValidatorRejectsMalformedAndUnsafeCatalogs() {
        let validSHA = String(repeating: "0", count: 64)
        let validPkg = PreloadPackage(url: PreloadTestFixtures.validHOTAURL, size: 10_000, image: 1024, length: 20_000)
        let validPart = PreloadPart(compStart: 100, compEnd: 500, outOffset: 0, plainStart: 1024, plainEnd: 4096)
        let validApp = PreloadAppEntry(
            bundle: "com.valid.app",
            name: "Valid",
            version: "1.0",
            code: 1,
            min: 50000012,
            types: ["2in1"],
            folder: "ValidApp",
            size: 1024,
            files: ["entry.hap": validSHA],
            parts: [validPart],
            package: 0
        )

        // 1. Bad format
        let badFormat = PreloadCatalogDocument(format: 2, made: 100, packages: [validPkg], apps: [validApp])
        #expect(throws: PreloadCatalogError.unsupportedFormat(2)) {
            try PreloadCatalog.validate(badFormat)
        }

        // 2. Disallowed URL
        let evilPkg = PreloadPackage(url: "https://evil.example.com/update.zip", size: 10_000, image: 1024, length: 20_000)
        #expect(throws: PreloadCatalogError.invalidPackageURL(index: 0, url: evilPkg.url)) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [evilPkg], apps: [validApp]))
        }

        // 3. Path traversal in bundle, folder, and filename
        let badBundle = PreloadAppEntry(
            bundle: "../etc/passwd", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "Ok", size: 1, files: ["a.hap": validSHA], parts: [validPart], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [badBundle]))
        }

        let badFolder = PreloadAppEntry(
            bundle: "com.ok.app", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "app/../../escape", size: 1, files: ["a.hap": validSHA], parts: [validPart], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [badFolder]))
        }

        let badFileExt = PreloadAppEntry(
            bundle: "com.ok.app", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "Ok", size: 1, files: ["script.sh": validSHA], parts: [validPart], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [badFileExt]))
        }

        let badFileTraversal = PreloadAppEntry(
            bundle: "com.ok.app", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "Ok", size: 1, files: ["a..b.hap": validSHA], parts: [validPart], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [badFileTraversal]))
        }

        // 4. Invalid SHA-256 (uppercase or wrong length)
        let badSHA = PreloadAppEntry(
            bundle: "com.ok.app", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "Ok", size: 1, files: ["a.hap": String(repeating: "A", count: 64)], parts: [validPart], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [badSHA]))
        }

        // 5. Out-of-bounds parts (compEnd > zipSize and plainEnd > length)
        let oobComp = PreloadPart(compStart: 100, compEnd: 10_001, outOffset: 0, plainStart: 1024, plainEnd: 4096)
        let appOOBComp = PreloadAppEntry(
            bundle: "com.ok.app", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "Ok", size: 1, files: ["a.hap": validSHA], parts: [oobComp], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [appOOBComp]))
        }

        let oobPlain = PreloadPart(compStart: 100, compEnd: 500, outOffset: 0, plainStart: 1024, plainEnd: 20_001)
        let appOOBPlain = PreloadAppEntry(
            bundle: "com.ok.app", name: "X", version: "1", code: 1, min: 1, types: ["2in1"],
            folder: "Ok", size: 1, files: ["a.hap": validSHA], parts: [oobPlain], package: 0
        )
        #expect(throws: PreloadCatalogError.self) {
            try PreloadCatalog.validate(PreloadCatalogDocument(format: 1, made: 100, packages: [validPkg], apps: [appOOBPlain]))
        }
    }

    @Test("Remote ETag 304 refresh and monotonic made timestamp guard prevent stale downgrades")
    func remoteETagRefresh304AndMonotonicMadeGuard() async throws {
        let fm = FileManager.default
        let cacheDir = fm.temporaryDirectory.appendingPathComponent("macmony-preload-cat-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: cacheDir) }

        let bundled = try PreloadCatalog.loadBundled()
        let testPath = "/preload-catalog-refresh-\(UUID().uuidString).json"
        let remoteURL = URL(string: "https://raw.githubusercontent.com\(testPath)")!
        defer { PreloadMockURLProtocol.unregister(path: testPath) }

        let newerDoc = PreloadCatalogDocument(
            format: 1,
            made: bundled.made + 3600,
            packages: bundled.packages,
            apps: bundled.apps
        )
        let newerData = try JSONEncoder().encode(newerDoc)

        let olderDoc = PreloadCatalogDocument(
            format: 1,
            made: bundled.made - 3600,
            packages: bundled.packages,
            apps: bundled.apps
        )
        let olderData = try JSONEncoder().encode(olderDoc)

        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var mode: Int = 0
            var observedIfNoneMatch: [String?] = []

            func nextMode(ifNoneMatch: String?) -> Int {
                lock.lock(); defer { lock.unlock() }
                observedIfNoneMatch.append(ifNoneMatch)
                return mode
            }

            func setMode(_ m: Int) {
                lock.lock(); defer { lock.unlock() }
                mode = m
            }
        }

        let recorder = RequestRecorder()
        PreloadMockURLProtocol.register(path: testPath) { req in
            let mode = recorder.nextMode(ifNoneMatch: req.value(forHTTPHeaderField: "If-None-Match"))
            switch mode {
            case 0:
                let resp = HTTPURLResponse(
                    url: remoteURL, statusCode: 200, httpVersion: nil,
                    headerFields: ["ETag": "\"catalog-v2\""]
                )!
                return (resp, newerData, nil)
            case 1:
                let resp = HTTPURLResponse(
                    url: remoteURL, statusCode: 304, httpVersion: nil,
                    headerFields: ["ETag": "\"catalog-v2\""]
                )!
                return (resp, Data(), nil)
            default:
                let resp = HTTPURLResponse(
                    url: remoteURL, statusCode: 200, httpVersion: nil,
                    headerFields: ["ETag": "\"catalog-old\""]
                )!
                return (resp, olderData, nil)
            }
        }

        let config = PreloadMockURLProtocol.makeSessionConfiguration()

        // 1. Initial refresh receives newer catalog + ETag -> cached atomically.
        let r1 = try await PreloadCatalog.refreshCatalog(
            catalogURL: remoteURL,
            cacheDir: cacheDir,
            sessionConfiguration: config
        )
        #expect(r1.source == .remoteUpdated)
        #expect(r1.document.made == bundled.made + 3600)

        // 2. Subsequent refresh sends If-None-Match and handles 304 Not Modified cleanly.
        recorder.setMode(1)
        let r2 = try await PreloadCatalog.refreshCatalog(
            catalogURL: remoteURL,
            cacheDir: cacheDir,
            sessionConfiguration: config
        )
        #expect(r2.source == .remoteNotModified)
        #expect(r2.document.made == bundled.made + 3600)
        #expect(recorder.observedIfNoneMatch.count == 2)
        #expect(recorder.observedIfNoneMatch[1] == "\"catalog-v2\"")

        // 3. Stale remote response (older `made`) is rejected by monotonic guard.
        recorder.setMode(2)
        let r3 = try await PreloadCatalog.refreshCatalog(
            catalogURL: remoteURL,
            cacheDir: cacheDir,
            sessionConfiguration: config
        )
        #expect(r3.source == .cached)
        #expect(r3.document.made == bundled.made + 3600)
        #expect(r3.errorDescription != nil)

        // 4. Stale on-disk cache older than bundled never downgrades bundled catalog.
        let staleCacheDir = fm.temporaryDirectory.appendingPathComponent("macmony-preload-stale-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staleCacheDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staleCacheDir) }
        try olderData.write(to: staleCacheDir.appendingPathComponent("preload-catalog.cache.json"))
        let newest = try PreloadCatalog.loadNewestAvailable(cacheDir: staleCacheDir)
        #expect(newest.source == .bundled)
        #expect(newest.document.made == bundled.made)
    }

    @Test("Matches local preload zip files by exact regular file byte size")
    func localPackageMatcherByFileSize() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("macmony-local-match-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let doc = PreloadCatalogDocument(
            format: 1,
            made: 100,
            packages: [
                PreloadPackage(url: PreloadTestFixtures.validHOTAURL, size: 1234, image: 100, length: 2000),
                PreloadPackage(url: PreloadTestFixtures.validHOTAURL, size: 5678, image: 100, length: 8000),
            ],
            apps: []
        )

        let zip0 = dir.appendingPathComponent("update_full_preload_HAD-W24.zip")
        let other = dir.appendingPathComponent("unrelated.zip")
        try Data(repeating: 0x11, count: 1234).write(to: zip0)
        try Data(repeating: 0x22, count: 999).write(to: other)

        #expect(PreloadCatalog.matchLocalPackage(at: zip0, in: doc) == 0)
        #expect(PreloadCatalog.matchLocalPackage(at: other, in: doc) == nil)

        let matched = PreloadCatalog.matchLocalPackages(at: [dir], in: doc)
        #expect(matched.count == 1)
        #expect(matched[0]?.standardizedFileURL == zip0.standardizedFileURL)
    }
}

// MARK: - Suite 2: PreloadRangeFetcher (libz + MacmonyImageUnpacker + HTTP Range) Tests

@Suite("PreloadRangeFetcher libz, EROFS & HTTP Range Tests", .serialized)
struct RangeFetcherTests {
    @Test("Inflates mid-stream raw DEFLATE via libz 32 KiB zero dictionary, unpacks real EROFS via MacmonyImageUnpacker, verifies SHA-256, and cleans up temp files")
    func midStreamDeflateZeroDictionaryAndRealEROFSUnpackOverHTTP() async throws {
        let testPath = "/download/data/pub_13/test-midstream-\(UUID().uuidString).zip"
        let testURL = "https://update.dbankcdn.com\(testPath)"
        defer { PreloadMockURLProtocol.unregister(path: testPath) }

        let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive(url: testURL)

        // Prove that part 1 genuinely requires a 32 KiB zero dictionary: raw inflate WITHOUT
        // inflateSetDictionary MUST fail with Z_DATA_ERROR!
        do {
            var rawStream = z_stream()
            try #require(inflateInit2_(&rawStream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
            defer { _ = inflateEnd(&rawStream) }
            var out = [UInt8](repeating: 0, count: 128 * 1024)
            let rc: Int32 = archive.midStreamPartCompressed.withUnsafeBytes { inRaw in
                rawStream.next_in = UnsafeMutablePointer(mutating: inRaw.baseAddress?.assumingMemoryBound(to: Bytef.self))
                rawStream.avail_in = uInt(inRaw.count)
                return out.withUnsafeMutableBufferPointer { outBuf in
                    rawStream.next_out = outBuf.baseAddress
                    rawStream.avail_out = uInt(outBuf.count)
                    return inflate(&rawStream, Z_NO_FLUSH)
                }
            }
            #expect(rc == Z_DATA_ERROR)
        }

        final class HTTPStats: @unchecked Sendable {
            private let lock = NSLock()
            var ranges: [String] = []
            var acceptEncodings: [String?] = []

            func record(range: String, encoding: String?) {
                lock.lock()
                ranges.append(range)
                acceptEncodings.append(encoding)
                lock.unlock()
            }
        }

        let stats = HTTPStats()
        let zipBytes = archive.zipBytes
        let etag = "\"synthetic-etag-1\""

        PreloadMockURLProtocol.register(path: testPath) { req in
            let rangeHeader = req.value(forHTTPHeaderField: "Range") ?? ""
            stats.record(range: rangeHeader, encoding: req.value(forHTTPHeaderField: "Accept-Encoding"))
            guard rangeHeader.hasPrefix("bytes=") else {
                let resp = HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (resp, Data(), nil)
            }
            let bounds = rangeHeader.dropFirst(6).split(separator: "-")
            let start = Int(bounds[0])!
            let end = Int(bounds[1])!
            let slice = zipBytes[start...end]
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 206,
                httpVersion: nil,
                headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/\(zipBytes.count)",
                    "ETag": etag,
                ]
            )!
            return (resp, Data(slice), nil)
        }

        let fm = FileManager.default
        let dstDir = fm.temporaryDirectory.appendingPathComponent("macmony-extract-dst-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dstDir) }

        let beforeTmp = Set((try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? [])

        // Use 4 KiB chunkSize so multi-chunk parallel HTTP fetching + `.z.part` path is also exercised.
        let fetcher = PreloadRangeFetcher(
            sessionConfiguration: PreloadMockURLProtocol.makeSessionConfiguration(),
            chunkSizeBytes: 4096,
            maxConcurrentChunks: 4,
            freeSpaceMarginBytes: 1024 * 1024
        )

        let extracted = try await fetcher.extract(app: archive.descriptor, to: dstDir)
        #expect(extracted.map(\.lastPathComponent) == ["entry.hap", "shared.hsp"])

        // Extra non-catalog file (`ag_config.json`) must NOT be staged into destination.
        #expect(!fm.fileExists(atPath: dstDir.appendingPathComponent("ag_config.json").path))

        // Bit-exact verification of extracted `.hap` and `.hsp` files.
        for (name, expectedData) in archive.expectedFiles {
            let actualData = try Data(contentsOf: dstDir.appendingPathComponent(name))
            #expect(actualData == expectedData)
        }

        // Verify Range probe + identity encoding headers.
        #expect(stats.ranges.first == "bytes=0-0")
        #expect(stats.ranges.count >= 3)
        #expect(stats.acceptEncodings.allSatisfy { $0 == "identity" })

        // Verify zero temp `.image` or `.z.part` files leaked in temporaryDirectory.
        let afterTmp = Set((try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? [])
        let leaked = afterTmp.subtracting(beforeTmp).filter {
            $0.hasPrefix("macmony-preload-") || $0.hasPrefix("mp-")
        }
        #expect(leaked.isEmpty)
    }

    @Test("Local zip pread extraction bypasses network completely and unpacks bit-identical files")
    func localZipPreadExtractionBypassesNetwork() async throws {
        let testPath = "/download/data/pub_13/test-local-\(UUID().uuidString).zip"
        let testURL = "https://update.dbankcdn.com\(testPath)"
        defer { PreloadMockURLProtocol.unregister(path: testPath) }

        let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive(url: testURL)

        PreloadMockURLProtocol.register(path: testPath) { _ in
            Issue.record("Network request was issued despite matching local .zip")
            throw URLError(.notConnectedToInternet)
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("macmony-local-extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let localZip = workDir.appendingPathComponent("update_full_preload_local.zip")
        try archive.zipBytes.write(to: localZip)

        let dstDir = workDir.appendingPathComponent("out", isDirectory: true)
        let fetcher = PreloadRangeFetcher(
            sessionConfiguration: PreloadMockURLProtocol.makeSessionConfiguration(),
            freeSpaceMarginBytes: 1024 * 1024
        )

        let extracted = try await fetcher.extract(
            app: archive.descriptor,
            to: dstDir,
            localPackageURL: localZip
        )
        #expect(extracted.map(\.lastPathComponent) == ["entry.hap", "shared.hsp"])
        for (name, expectedData) in archive.expectedFiles {
            #expect(try Data(contentsOf: dstDir.appendingPathComponent(name)) == expectedData)
        }
    }

    @Test("Rejects HTTP redirects, mid-transfer ETag mismatches, package size mismatches, and SHA-256 tampering")
    func rejectsRedirectETagMismatchSizeMismatchAndChecksumTampering() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("macmony-sec-fetch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let fetcher = PreloadRangeFetcher(
            sessionConfiguration: PreloadMockURLProtocol.makeSessionConfiguration(),
            chunkSizeBytes: 4096,
            maxConcurrentChunks: 2,
            freeSpaceMarginBytes: 1024 * 1024
        )

        // 1. HTTP 302 redirect rejection
        do {
            let redirPath = "/download/data/pub_13/test-redir-\(UUID().uuidString).zip"
            let redirURL = "https://update.dbankcdn.com\(redirPath)"
            defer { PreloadMockURLProtocol.unregister(path: redirPath) }
            let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive(url: redirURL)

            PreloadMockURLProtocol.register(path: redirPath) { req in
                let target = URL(string: "https://evil.example.com/hijacked.zip")!
                let resp = HTTPURLResponse(
                    url: req.url!, statusCode: 302, httpVersion: nil,
                    headerFields: ["Location": target.absoluteString]
                )!
                return (resp, Data(), URLRequest(url: target))
            }

            await #expect(throws: PreloadExtractionError.redirectRejected(
                url: redirURL,
                location: "https://evil.example.com/hijacked.zip"
            )) {
                _ = try await fetcher.extract(app: archive.descriptor, to: workDir.appendingPathComponent("redir"))
            }
        }

        // 2. Mid-transfer ETag mismatch
        do {
            let etagPath = "/download/data/pub_13/test-etag-\(UUID().uuidString).zip"
            let etagURL = "https://update.dbankcdn.com\(etagPath)"
            defer { PreloadMockURLProtocol.unregister(path: etagPath) }
            let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive(url: etagURL)
            let zipBytes = archive.zipBytes

            PreloadMockURLProtocol.register(path: etagPath) { req in
                let rangeHeader = req.value(forHTTPHeaderField: "Range") ?? ""
                let bounds = rangeHeader.dropFirst(6).split(separator: "-")
                let start = Int(bounds[0])!
                let end = Int(bounds[1])!
                let isProbe = (start == 0 && end == 0)
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 206,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Range": "bytes \(start)-\(end)/\(zipBytes.count)",
                        "ETag": isProbe ? "\"v1\"" : "\"v2\"",
                    ]
                )!
                return (resp, Data(zipBytes[start...end]), nil)
            }

            await #expect(throws: PreloadExtractionError.etagMismatch(expected: "\"v1\"", actual: "\"v2\"")) {
                _ = try await fetcher.extract(app: archive.descriptor, to: workDir.appendingPathComponent("etag"))
            }
        }

        // 3. SHA-256 mismatch leaves destination untouched
        do {
            let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive()
            let localZip = workDir.appendingPathComponent("tamper.zip")
            try archive.zipBytes.write(to: localZip)

            var tamperedFiles = archive.descriptor.entry.files
            tamperedFiles["entry.hap"] = String(repeating: "f", count: 64)
            let tamperedEntry = PreloadAppEntry(
                bundle: archive.descriptor.bundle,
                name: archive.descriptor.name,
                version: archive.descriptor.version,
                code: archive.descriptor.versionCode,
                min: archive.descriptor.entry.min,
                types: archive.descriptor.entry.types,
                folder: archive.descriptor.folder,
                size: archive.descriptor.size,
                files: tamperedFiles,
                parts: archive.descriptor.parts,
                package: archive.descriptor.packageIndex
            )
            let tamperedDesc = PreloadAppDescriptor(
                entry: tamperedEntry,
                package: archive.descriptor.package,
                packageIndex: 0,
                isPCNative: true
            )

            let outDir = workDir.appendingPathComponent("tamper-out")
            do {
                _ = try await fetcher.extract(app: tamperedDesc, to: outDir, localPackageURL: localZip)
                Issue.record("Expected checksumMismatch error")
            } catch let err as PreloadExtractionError {
                if case .checksumMismatch(let file, _, _) = err {
                    #expect(file == "entry.hap")
                } else {
                    Issue.record("Unexpected error: \(err)")
                }
            }
            #expect(!fm.fileExists(atPath: outDir.path))
        }

        // 4. Host disk-space pre-flight check rejects impossible required space
        do {
            let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive()
            let strictDiskFetcher = PreloadRangeFetcher(
                sessionConfiguration: PreloadMockURLProtocol.makeSessionConfiguration(),
                freeSpaceMarginBytes: Int64.max / 2
            )
            do {
                _ = try await strictDiskFetcher.extract(app: archive.descriptor, to: workDir.appendingPathComponent("nospace"))
                Issue.record("Expected insufficientDiskSpace error")
            } catch let err as PreloadExtractionError {
                if case .insufficientDiskSpace = err {
                    // expected
                } else {
                    Issue.record("Unexpected error: \(err)")
                }
            }
        }
    }

    @Test("Resumable .z.part sidecar skips completed chunks on retry and cleans up after completion")
    func resumableSidecarReusesCompletedChunks() async throws {
        let testPath = "/download/data/pub_13/test-resume-\(UUID().uuidString).zip"
        let testURL = "https://update.dbankcdn.com\(testPath)"
        defer { PreloadMockURLProtocol.unregister(path: testPath) }

        let archive = try PreloadTestFixtures.makeSyntheticPreloadArchive(
            url: testURL,
            entryPayloadSize: 20_000,
            hspPayloadSize: 16_000
        )
        let zipBytes = archive.zipBytes
        let part1 = archive.descriptor.parts[1]
        try #require(part1.compressedLength > 4096)

        final class ResumeMockState: @unchecked Sendable {
            private let lock = NSLock()
            var failSecondChunk = true
            var secondPassRanges: [String] = []
            var recordingSecondPass = false

            func shouldFail(start: Int64) -> Bool {
                lock.lock(); defer { lock.unlock() }
                if recordingSecondPass {
                    secondPassRanges.append("\(start)")
                }
                return failSecondChunk && start >= part1Start + 4096
            }

            let part1Start: Int64
            init(part1Start: Int64) { self.part1Start = part1Start }

            func switchToSecondPass() {
                lock.lock(); defer { lock.unlock() }
                failSecondChunk = false
                recordingSecondPass = true
            }

            func recordedSecondPassStarts() -> [String] {
                lock.lock(); defer { lock.unlock() }
                return secondPassRanges
            }
        }

        let state = ResumeMockState(part1Start: part1.compStart)
        PreloadMockURLProtocol.register(path: testPath) { req in
            let rangeHeader = req.value(forHTTPHeaderField: "Range") ?? ""
            let bounds = rangeHeader.dropFirst(6).split(separator: "-")
            let start = Int64(bounds[0])!
            let end = Int64(bounds[1])!
            if state.shouldFail(start: start) {
                let resp = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (resp, Data(), nil)
            }
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 206,
                httpVersion: nil,
                headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/\(zipBytes.count)",
                    "ETag": "\"resume-etag\"",
                ]
            )!
            return (resp, Data(zipBytes[Int(start)...Int(end)]), nil)
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("macmony-resume-\(UUID().uuidString)", isDirectory: true)
        let resumeDir = workDir.appendingPathComponent("parts", isDirectory: true)
        let dstDir = workDir.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: resumeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        // Serial chunks (concurrency 1) ensure chunk 0 finishes deterministically before chunk 1 fails.
        let fetcher = PreloadRangeFetcher(
            sessionConfiguration: PreloadMockURLProtocol.makeSessionConfiguration(),
            chunkSizeBytes: 4096,
            maxConcurrentChunks: 1,
            freeSpaceMarginBytes: 1024 * 1024
        )

        do {
            _ = try await fetcher.extract(
                app: archive.descriptor,
                to: dstDir,
                resumeDirectory: resumeDir,
                keepResumeSidecarsOnInterruption: true
            )
            Issue.record("Expected HTTP 503 on first pass")
        } catch let err as PreloadExtractionError {
            #expect(err.isResumableInterruption)
        }

        // Verify `.z.part` and `.z.meta` sidecar persisted for part 1!
        let sidecarData = resumeDir.appendingPathComponent("\(archive.descriptor.bundle).part1.z.part")
        let sidecarMeta = resumeDir.appendingPathComponent("\(archive.descriptor.bundle).part1.z.meta")
        #expect(fm.fileExists(atPath: sidecarData.path))
        #expect(fm.fileExists(atPath: sidecarMeta.path))

        // Second pass resumes: chunk 0 of part 1 must NOT be re-requested!
        state.switchToSecondPass()
        let extracted = try await fetcher.extract(
            app: archive.descriptor,
            to: dstDir,
            resumeDirectory: resumeDir,
            keepResumeSidecarsOnInterruption: true
        )
        #expect(extracted.map(\.lastPathComponent) == ["entry.hap", "shared.hsp"])
        #expect(!state.recordedSecondPassStarts().contains("\(part1.compStart)"))

        // Sidecars must be deleted cleanly after successful extraction!
        #expect(!fm.fileExists(atPath: sidecarData.path))
        #expect(!fm.fileExists(atPath: sidecarMeta.path))
    }
}

// MARK: - Suite 3: PreloadInstallManager Tests

@Suite("PreloadInstallManager Online-Only Pipeline & Wire Integration Tests")
struct InstallManagerTests {
    private final class StubExtractor: PreloadPackageExtracting, @unchecked Sendable {
        struct RecordedCall: Sendable {
            let bundle: String
            let destinationDirectory: URL
            let localPackageURL: URL?
            let resumeDirectory: URL?
            let keepResumeSidecarsOnInterruption: Bool
        }

        private let lock = NSLock()
        private var extractCounts: [String: Int] = [:]
        private var recordedCalls: [RecordedCall] = []
        private var activeCount: Int = 0
        private var peakConcurrentCount: Int = 0
        private let handler: @Sendable (PreloadAppDescriptor, URL) throws -> [URL]

        init(handler: @escaping @Sendable (PreloadAppDescriptor, URL) throws -> [URL]) {
            self.handler = handler
        }

        func count(for bundle: String) -> Int {
            lock.withLock { extractCounts[bundle] ?? 0 }
        }

        func calls() -> [RecordedCall] {
            lock.withLock { recordedCalls }
        }

        func maxConcurrency() -> Int {
            lock.withLock { peakConcurrentCount }
        }

        func extract(
            app: PreloadAppDescriptor,
            to destinationDirectory: URL,
            localPackageURL: URL?,
            resumeDirectory: URL?,
            keepResumeSidecarsOnInterruption: Bool,
            onProgress: (@Sendable (PreloadFetchProgress) -> Void)?
        ) async throws -> [URL] {
            lock.withLock {
                extractCounts[app.bundle, default: 0] += 1
                recordedCalls.append(
                    RecordedCall(
                        bundle: app.bundle,
                        destinationDirectory: destinationDirectory,
                        localPackageURL: localPackageURL,
                        resumeDirectory: resumeDirectory,
                        keepResumeSidecarsOnInterruption: keepResumeSidecarsOnInterruption
                    )
                )
                activeCount += 1
                peakConcurrentCount = max(peakConcurrentCount, activeCount)
            }
            defer {
                lock.withLock { activeCount -= 1 }
            }

            onProgress?(PreloadFetchProgress(phase: .downloading, bytesCompleted: app.loadBytes / 2, totalBytes: app.loadBytes))
            onProgress?(PreloadFetchProgress(phase: .verifying, bytesCompleted: app.loadBytes, totalBytes: app.loadBytes))
            return try handler(app, destinationDirectory)
        }
    }

    private final class StubDriver: PreloadSideloadDriver, @unchecked Sendable {
        private let lock = NSLock()
        private var status: PreloadGuestStatus
        private var installed: [String: PreloadInstalledRecord] = [:]
        private var installHandler: @Sendable (String, [URL], TimeInterval) throws -> SideloadInstallResult
        private var recordedInstalls: [(bundle: String, files: [String], timeout: TimeInterval)] = []
        private var pingCounter: Int = 0
        private var versionsCounter: Int = 0
        private var activeInstalls: Int = 0
        private var peakConcurrentInstalls: Int = 0

        init(
            status: PreloadGuestStatus,
            installed: [String: PreloadInstalledRecord] = [:],
            installHandler: @escaping @Sendable (String, [URL], TimeInterval) throws -> SideloadInstallResult
        ) {
            self.status = status
            self.installed = installed
            self.installHandler = installHandler
        }

        func setStatus(_ newStatus: PreloadGuestStatus) {
            lock.withLock { self.status = newStatus }
        }

        func setInstallHandler(_ handler: @escaping @Sendable (String, [URL], TimeInterval) throws -> SideloadInstallResult) {
            lock.withLock { self.installHandler = handler }
        }

        func installs() -> [(bundle: String, files: [String], timeout: TimeInterval)] {
            lock.withLock { recordedInstalls }
        }

        func pingCount() -> Int {
            lock.withLock { pingCounter }
        }

        func versionsCount() -> Int {
            lock.withLock { versionsCounter }
        }

        func maxInstallConcurrency() -> Int {
            lock.withLock { peakConcurrentInstalls }
        }

        func ping(timeoutSeconds: TimeInterval) async throws -> PreloadGuestStatus {
            lock.withLock {
                pingCounter += 1
                return status
            }
        }

        func listInstalledVersions(
            bundles: [String],
            timeoutSeconds: TimeInterval
        ) async throws -> [String: PreloadInstalledRecord] {
            lock.withLock {
                versionsCounter += 1
                return installed.filter { bundles.contains($0.key) }
            }
        }

        func installPackages(
            urls: [URL],
            bundleName: String,
            timeoutSeconds: TimeInterval,
            onProgress: (@Sendable (SideloadProgress) -> Void)?
        ) async throws -> SideloadInstallResult {
            let handler: @Sendable (String, [URL], TimeInterval) throws -> SideloadInstallResult = lock.withLock {
                recordedInstalls.append((bundle: bundleName, files: urls.map(\.lastPathComponent), timeout: timeoutSeconds))
                activeInstalls += 1
                peakConcurrentInstalls = max(peakConcurrentInstalls, activeInstalls)
                return installHandler
            }
            defer {
                lock.withLock { activeInstalls -= 1 }
            }

            let res = try handler(bundleName, urls, timeoutSeconds)
            if res.ok && res.installed {
                let installedMeta = urls.first.flatMap { try? HAPSigner.inspect(hapURL: $0) }
                lock.withLock {
                    if let meta = installedMeta, meta.versionCode > 0 {
                        installed[bundleName] = PreloadInstalledRecord(
                            versionCode: Int64(meta.versionCode),
                            versionName: meta.versionName
                        )
                    } else if installed[bundleName] == nil {
                        installed[bundleName] = PreloadInstalledRecord(versionCode: 2_000_000, versionName: "2.0.0")
                    }
                }
            }
            return res
        }
    }

    private func makeSyntheticCatalog(bundles: [(id: String, name: String, version: String, code: Int64, payload: Data)]) throws -> PreloadCatalogDocument {
        let pkg = PreloadPackage(url: PreloadTestFixtures.validHOTAURL, size: 100_000, image: 1024, length: 200_000)
        let part = PreloadPart(compStart: 0, compEnd: 4096, outOffset: 0, plainStart: 1024, plainEnd: 8192)
        let apps = bundles.map { item in
            PreloadAppEntry(
                bundle: item.id,
                name: item.name,
                version: item.version,
                code: item.code,
                min: 50000012,
                types: ["2in1"],
                folder: item.id.replacingOccurrences(of: ".", with: "_"),
                size: Int64(item.payload.count),
                files: ["entry.hap": PreloadTestFixtures.sha256Hex(item.payload)],
                parts: [part],
                package: 0
            )
        }
        let doc = PreloadCatalogDocument(format: 1, made: 1_800_000_000, packages: [pkg], apps: apps)
        try PreloadCatalog.validate(doc)
        return doc
    }

    @MainActor
    @Test("Hard online gate refuses enqueue when detached, booting, BMS not ready, or in HarmonyOS OOBE")
    func refusesEnqueueWhenNotDesktopReady() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-gate-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let hapA = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.alpha")
        let hapB = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.beta")
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.alpha", "Alpha", "1.0.0", 100, hapA),
            ("com.test.beta", "Beta", "1.0.0", 100, hapB),
        ])

        let extractor = StubExtractor { _, dst in
            Issue.record("Extractor must never be invoked while desktop is not ready")
            return [dst.appendingPathComponent("entry.hap")]
        }
        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: false, bmsReady: false, apiVersion: 26, oobeCompleted: false)
        ) { bundle, _, _ in
            Issue.record("Driver install must never be invoked while desktop is not ready")
            return SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.05
        )
        defer { manager.detachSession() }

        // 1. Detached (VM stopped)
        #expect(manager.isDesktopReady == false)
        manager.enqueue(bundles: ["com.test.alpha", "com.test.beta"])
        await manager.waitUntilIdle()
        #expect(manager.queuedBundles.isEmpty)
        #expect(manager.state(for: "com.test.alpha") == .notInstalled)
        #expect(manager.state(for: "com.test.beta") == .notInstalled)
        #expect(extractor.calls().isEmpty)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))

        // 2. Attached while booting
        manager.attachDriver(driver)
        _ = await manager.pollGuestStatusNow()
        #expect(manager.isVMConnected == true)
        #expect(manager.isDesktopReady == false)
        manager.enqueue(bundle: "com.test.alpha")
        await manager.waitUntilIdle()
        #expect(manager.queuedBundles.isEmpty)
        #expect(extractor.calls().isEmpty)

        // 3. Booted, BMS not yet ready
        driver.setStatus(PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: false, apiVersion: 26, oobeCompleted: true))
        _ = await manager.pollGuestStatusNow()
        #expect(manager.isDesktopReady == false)
        manager.enqueue(bundle: "com.test.alpha")
        await manager.waitUntilIdle()
        #expect(manager.queuedBundles.isEmpty)
        #expect(extractor.calls().isEmpty)

        // 4. Booted + BMS ready, but still inside HarmonyOS OOBE
        driver.setStatus(PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: false))
        _ = await manager.pollGuestStatusNow()
        #expect(manager.isWaitingForGuestOOBE == true)
        #expect(manager.isDesktopReady == false)
        manager.enqueue(bundles: ["com.test.alpha", "com.test.beta"])
        await manager.waitUntilIdle()
        #expect(manager.queuedBundles.isEmpty)
        #expect(manager.state(for: "com.test.alpha") == .notInstalled)
        #expect(extractor.calls().isEmpty)
        #expect(driver.installs().isEmpty)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
    }

    @MainActor
    @Test("Lightweight ping watcher detects OOBE-to-desktop transition, stops polling, and unlocks online installs")
    func oobeToDesktopWatcherUnlocksInstallsAndStopsPolling() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-oobe-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let hapData = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.oobe", versionName: "2.0.0", versionCode: 2_000_000)
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.oobe", "OOBE App", "2.0.0", 2_000_000, hapData),
        ])

        let extractor = StubExtractor { _, dst in
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let fileURL = dst.appendingPathComponent("entry.hap")
            try hapData.write(to: fileURL)
            return [fileURL]
        }

        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: false)
        ) { bundle, _, _ in
            SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        defer { manager.detachSession() }

        manager.attachDriver(driver)
        for _ in 0..<50 {
            if manager.isWaitingForGuestOOBE { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(manager.isWaitingForGuestOOBE == true)
        #expect(manager.isDesktopReady == false)
        #expect(manager.guestAPIVersion == 26)

        // Enqueue while in OOBE is ignored (no offline/pre-download staging).
        manager.enqueue(bundle: "com.test.oobe")
        await manager.waitUntilIdle()
        #expect(manager.state(for: "com.test.oobe") == .notInstalled)
        #expect(extractor.count(for: "com.test.oobe") == 0)

        // User completes HarmonyOS OOBE -> readiness watcher flips isDesktopReady automatically.
        driver.setStatus(PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: true))
        for _ in 0..<100 {
            if manager.isDesktopReady { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(manager.isDesktopReady == true)
        #expect(manager.isWaitingForGuestOOBE == false)

        // Verify background ping polling stops once desktop is ready.
        let pingsAfterReady = driver.pingCount()
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(driver.pingCount() == pingsAfterReady)

        // Verify local zip archive forwarding + crash-leftover preload-tmp cleanup on init + zero persisted queue across reload.
        let localZipURL = root.appendingPathComponent("update_full_preload_local.zip")
        try Data(repeating: 0x00, count: 100_000).write(to: localZipURL)
        let matched = manager.setLocalPackageURLs([localZipURL])
        #expect(matched[0] == localZipURL)

        // Online install now runs as one continuous download -> verify -> install -> versions -> cleanup pipeline.
        let versionsBefore = driver.versionsCount()
        manager.enqueue(bundle: "com.test.oobe")
        await manager.waitUntilIdle()

        #expect(manager.state(for: "com.test.oobe") == .installed(versionName: "2.0.0", versionCode: 2_000_000))
        #expect(driver.installs().count == 1)
        #expect(driver.installs()[0].timeout == 300.0)
        #expect(driver.versionsCount() > versionsBefore)
        #expect(extractor.calls().count == 1)
        #expect(extractor.calls()[0].localPackageURL == localZipURL)
        #expect(extractor.calls()[0].resumeDirectory == nil)
        #expect(extractor.calls()[0].keepResumeSidecarsOnInterruption == false)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
        #expect(fm.fileExists(atPath: manager.installedCacheFileURL.path))
        #expect(manager.queuedBundles.isEmpty)

        // Only installed-version snapshot lives in containerDirectory (zero persisted queue files).
        let containerFiles = try fm.contentsOfDirectory(atPath: containerDir.path)
        #expect(containerFiles == [PreloadInstallManager.installedCacheFilename])

        // Reinitializing cleans up any orphaned crash-leftover staging dir and restores installed snapshot only.
        let orphanDir = sideloadDir.appendingPathComponent(PreloadInstallManager.stagingDirectoryName, isDirectory: true)
        try fm.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanDir.appendingPathComponent("stale.hap"))

        let reloaded = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        #expect(!fm.fileExists(atPath: reloaded.stagingRootURL.path))
        #expect(reloaded.queuedBundles.isEmpty)
        #expect(reloaded.failedBundles.isEmpty)
        #expect(reloaded.state(for: "com.test.oobe") == .installed(versionName: "2.0.0", versionCode: 2_000_000))
    }

    @MainActor
    @Test("SHA-256 verification failure blocks guest install and immediately deletes temporary staging directory")
    func sha256VerificationFailureBlocksInstallAndCleansTempDir() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-sha-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let expectedHap = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.corrupt")
        let corruptedHap = Data("corrupted-bytes-mismatch".utf8)
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.corrupt", "Corrupt", "1.0.0", 100, expectedHap),
        ])

        let extractor = StubExtractor { _, dst in
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let fileURL = dst.appendingPathComponent("entry.hap")
            try corruptedHap.write(to: fileURL)
            return [fileURL]
        }
        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: true)
        ) { bundle, _, _ in
            Issue.record("Corrupted package must never reach driver.installPackages")
            return SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        defer { manager.detachSession() }

        manager.attachDriver(driver)
        _ = await manager.pollGuestStatusNow()

        manager.enqueue(bundle: "com.test.corrupt")
        await manager.waitUntilIdle()

        if case .failed(let reason) = manager.state(for: "com.test.corrupt") {
            #expect(reason.localizedCaseInsensitiveContains("SHA-256"))
        } else {
            Issue.record("Expected .failed on SHA-256 mismatch, got \(manager.state(for: "com.test.corrupt"))")
        }
        #expect(driver.installs().isEmpty)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
    }

    @MainActor
    @Test("Sequential one-by-one execution isolates single-app failures, cleans temp dirs, and supports retry/clearFailed")
    func sequentialExecutionFailureIsolationAndRetry() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-iso-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let hapConflict = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.conflict", versionName: "1.0.0", versionCode: 100)
        let hapNetFail = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.netfail", versionName: "1.0.0", versionCode: 100)
        let hapGood = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.good", versionName: "2.0.0", versionCode: 2_000_000)
        let payloads = [
            "com.test.conflict": hapConflict,
            "com.test.netfail": hapNetFail,
            "com.test.good": hapGood,
        ]
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.conflict", "Conflict", "1.0.0", 100, hapConflict),
            ("com.test.netfail", "NetFail", "1.0.0", 100, hapNetFail),
            ("com.test.good", "Good", "2.0.0", 2_000_000, hapGood),
        ])

        let extractor = StubExtractor { app, dst in
            if app.bundle == "com.test.netfail" {
                throw PreloadExtractionError.networkError("simulated timeout")
            }
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let fileURL = dst.appendingPathComponent("entry.hap")
            try payloads[app.bundle]!.write(to: fileURL)
            return [fileURL]
        }

        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: true)
        ) { bundle, _, _ in
            if bundle == "com.test.conflict" {
                return SideloadInstallResult(
                    ok: false,
                    bundleName: bundle,
                    installed: false,
                    signatureConflict: true,
                    bmOutput: "error: failed to install bundle. code:9568332 error: install sign info inconsistent."
                )
            }
            return SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        defer { manager.detachSession() }
        manager.attachDriver(driver)
        _ = await manager.pollGuestStatusNow()

        manager.enqueue(bundles: ["com.test.conflict", "com.test.netfail", "com.test.good"])
        await manager.waitUntilIdle()

        // Strictly one app at a time.
        #expect(extractor.maxConcurrency() == 1)
        #expect(driver.maxInstallConcurrency() == 1)
        #expect(extractor.calls().map(\.bundle) == ["com.test.conflict", "com.test.netfail", "com.test.good"])
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))

        // App 1 failed with signatureConflict error message
        if case .failed(let reason) = manager.state(for: "com.test.conflict") {
            #expect(reason.localizedCaseInsensitiveContains("signature"))
            #expect(reason.contains("9568332"))
        } else {
            Issue.record("Expected com.test.conflict to be .failed, got \(manager.state(for: "com.test.conflict"))")
        }

        // App 2 failed download
        if case .failed(let reason) = manager.state(for: "com.test.netfail") {
            #expect(reason.contains("simulated timeout"))
        } else {
            Issue.record("Expected com.test.netfail to be .failed, got \(manager.state(for: "com.test.netfail"))")
        }

        // App 3 still installed cleanly despite prior two failures!
        #expect(manager.state(for: "com.test.good") == .installed(versionName: "2.0.0", versionCode: 2_000_000))
        #expect(manager.failedBundles == ["com.test.conflict", "com.test.netfail"])

        // Retry conflict app -> runs fresh download->verify->install pipeline (no persistent cache) and cleans temp dir!
        driver.setInstallHandler { bundle, _, _ in
            SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }
        manager.retry(bundle: "com.test.conflict")
        await manager.waitUntilIdle()

        #expect(manager.state(for: "com.test.conflict") == .installed(versionName: "1.0.0", versionCode: 100))
        #expect(extractor.count(for: "com.test.conflict") == 2)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))

        // clearFailed() clears remaining failed items cleanly; retryAllFailed() retries all failed bundles.
        #expect(manager.failedBundles == ["com.test.netfail"])
        manager.retryAllFailed()
        await manager.waitUntilIdle()
        // Still fails due to simulated timeout, proving retryAllFailed re-invoked the extractor.
        #expect(extractor.count(for: "com.test.netfail") == 2)
        #expect(manager.failedBundles == ["com.test.netfail"])

        manager.clearFailed()
        #expect(manager.failedBundles.isEmpty)
        #expect(manager.state(for: "com.test.netfail") == .notInstalled)
    }

    @MainActor
    @Test("Mid-install disconnect aborts cleanly and clearForFactoryReset wipes installed snapshot and temp files")
    func midInstallDisconnectAndFactoryResetCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-reset-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let hapA = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.recover")
        let hapB = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.installed")
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.recover", "Recover", "1.0.0", 100, hapA),
            ("com.test.installed", "Installed", "1.0.0", 100, hapB),
        ])

        let extractor = StubExtractor { _, dst in
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let fileURL = dst.appendingPathComponent("entry.hap")
            try hapA.write(to: fileURL)
            return [fileURL]
        }

        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: true),
            installed: ["com.test.installed": PreloadInstalledRecord(versionCode: 100, versionName: "1.0.0")]
        ) { _, _, _ in
            throw SideloadError.notConnected
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        manager.attachDriver(driver)
        _ = await manager.pollGuestStatusNow()
        await manager.refreshInstalledVersions()

        manager.enqueue(bundle: "com.test.recover")
        await manager.waitUntilIdle()

        // Mid-install disconnect aborts cleanly: detached, queue empty, temp staging deleted.
        #expect(manager.isVMConnected == false)
        #expect(manager.isDesktopReady == false)
        #expect(manager.queuedBundles.isEmpty)
        #expect(manager.failedBundles.isEmpty)
        #expect(manager.state(for: "com.test.recover") == .notInstalled)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
        #expect(fm.fileExists(atPath: manager.installedCacheFileURL.path))

        // Factory reset must wipe installed snapshot and any staging directory.
        try fm.createDirectory(at: manager.stagingRootURL, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: manager.stagingRootURL.appendingPathComponent("leftover.tmp"))
        manager.clearForFactoryReset()

        #expect(manager.queuedBundles.isEmpty)
        #expect(manager.installedVersions.isEmpty)
        #expect(manager.installedCacheObservedAt == nil)
        #expect(manager.state(for: "com.test.recover") == .notInstalled)
        #expect(manager.state(for: "com.test.installed") == .notInstalled)
        #expect(!fm.fileExists(atPath: manager.installedCacheFileURL.path))
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
    }

    @MainActor
    @Test("LivePreloadSideloadDriver integrates end-to-end with SideloadCoordinator and SideloadSession over socketpair")
    func liveSideloadWireIntegrationOverSocketPair() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-wire-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        try fm.createDirectory(at: containerDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sideloadDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let hapData = PreloadTestFixtures.makeMinimalHAPZip(
            bundleName: "com.test.wire",
            versionName: "3.2.1",
            versionCode: 3020100
        )
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.wire", "WireApp", "3.2.1", 3_020_100, hapData),
        ])

        // Spin up a real local socketpair speaking the macmony_sideloadd NDJSON wire protocol.
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]

        final class WireAudit: @unchecked Sendable {
            private let lock = NSLock()
            var receivedPaths: [String] = []
            var receivedTimeoutSec: Int?
            var installedMap: [String: [String: Any]] = [:]

            func recordInstall(paths: [String], timeoutSec: Int?) {
                lock.lock()
                receivedPaths = paths
                receivedTimeoutSec = timeoutSec
                installedMap["com.test.wire"] = ["version_code": 3_020_100, "version_name": "3.2.1"]
                lock.unlock()
            }

            func currentInstalled() -> [String: [String: Any]] {
                lock.lock(); defer { lock.unlock() }
                return installedMap
            }
        }

        let audit = WireAudit()
        let guestThread = Thread {
            defer { _ = Darwin.close(guestFD) }

            func sendJSON(_ obj: [String: Any]) {
                guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
                data.append(0x0A)
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < raw.count {
                        let n = Darwin.write(guestFD, base.advanced(by: sent), raw.count - sent)
                        if n <= 0 { break }
                        sent += n
                    }
                }
            }

            sendJSON(["type": "ready", "version": 1, "sideload_dir": "/mnt/sideload", "trust_applied": true])

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(guestFD, &chunk, chunk.count)
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: 0..<nl)
                    buf.removeSubrange(0...nl)
                    guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = req["id"] as? String,
                          let op = req["op"] as? String
                    else { continue }

                    switch op {
                    case "ping":
                        sendJSON([
                            "id": id,
                            "type": "result",
                            "ok": true,
                            "boot_completed": true,
                            "bms_ready": true,
                            "api_version": 26,
                            "oobe_completed": true,
                            "error": "",
                        ])
                    case "versions":
                        sendJSON([
                            "id": id,
                            "type": "result",
                            "ok": true,
                            "installed": audit.currentInstalled(),
                            "error": "",
                        ])
                    case "install":
                        let paths = req["paths"] as? [String] ?? []
                        let timeoutSec = (req["timeout_sec"] as? NSNumber)?.intValue
                        audit.recordInstall(paths: paths, timeoutSec: timeoutSec)
                        sendJSON([
                            "id": id,
                            "type": "result",
                            "ok": true,
                            "bundle": req["bundle"] as? String ?? "",
                            "ability": "EntryAbility",
                            "installed": true,
                            "verified": true,
                            "launched": false,
                            "signature_untrusted": false,
                            "signature_conflict": false,
                            "bm_output": "install bundle successfully.",
                            "error": "",
                        ])
                    default:
                        sendJSON(["id": id, "type": "result", "ok": false, "error": "unknown op"])
                    }
                }
            }
        }
        guestThread.start()

        let session = SideloadSession(fileDescriptor: hostFD)
        session.start()
        defer { session.stop() }
        _ = try session.waitUntilReady(timeoutSeconds: 5.0)

        let coordinator = SideloadCoordinator(sideloadDirectory: sideloadDir)
        let extractor = StubExtractor { _, dst in
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let fileURL = dst.appendingPathComponent("entry.hap")
            try hapData.write(to: fileURL)
            return [fileURL]
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        manager.attachSideloadSession(coordinator: coordinator, session: session)
        _ = await manager.pollGuestStatusNow()

        manager.enqueue(bundle: "com.test.wire")
        await manager.waitUntilIdle()

        #expect(manager.state(for: "com.test.wire") == .installed(versionName: "3.2.1", versionCode: 3_020_100))
        #expect(audit.receivedTimeoutSec == 300)
        // Because allowLocalResign == false, original validated filename (`entry.hap`, no `0-` prefix) is preserved!
        #expect(audit.receivedPaths.count == 1)
        #expect(audit.receivedPaths[0].hasSuffix("/entry.hap"))
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
    }

    @MainActor
    @Test("Detects updateAvailable and upgrades installed app cleanly with immediate temp cleanup")
    func updateAvailableDetectionAndUpgradePipeline() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-upd-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let hapUpd = PreloadTestFixtures.makeMinimalHAPZip(bundleName: "com.test.upd", versionName: "2.0.0", versionCode: 200)
        let doc = try makeSyntheticCatalog(bundles: [
            ("com.test.upd", "Updater", "2.0.0", 200, hapUpd),
        ])

        let extractor = StubExtractor { _, dst in
            try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
            let fileURL = dst.appendingPathComponent("entry.hap")
            try hapUpd.write(to: fileURL)
            return [fileURL]
        }

        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: true),
            installed: ["com.test.upd": PreloadInstalledRecord(versionCode: 100, versionName: "1.0.0")]
        ) { bundle, _, _ in
            SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        defer { manager.detachSession() }

        manager.attachDriver(driver)
        _ = await manager.pollGuestStatusNow()
        await manager.refreshInstalledVersions()

        #expect(manager.state(for: "com.test.upd") == .updateAvailable(
            installedVersionName: "1.0.0",
            installedVersionCode: 100,
            availableVersionName: "2.0.0",
            availableVersionCode: 200
        ))
        #expect(manager.updateAvailableCount == 1)

        manager.enqueue(bundle: "com.test.upd")
        await manager.waitUntilIdle()

        #expect(manager.state(for: "com.test.upd") == .installed(versionName: "2.0.0", versionCode: 200))
        #expect(manager.updateAvailableCount == 0)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))
    }

    @MainActor
    @Test("Mid-download cancel cleans temp dir and continues next queued app; detachSession aborts and cleans everything")
    func midDownloadCancelAndDetachAbortCleanTempDirectories() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("macmony-mgr-abort-\(UUID().uuidString)", isDirectory: true)
        let containerDir = root.appendingPathComponent("container", isDirectory: true)
        let sideloadDir = root.appendingPathComponent("sideload", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let bundleFirst = "com.test.first"
        let bundleSecond = "com.test.second"
        let hapFirst = PreloadTestFixtures.makeMinimalHAPZip(bundleName: bundleFirst, versionName: "1.0.0", versionCode: 100)
        let hapSecond = PreloadTestFixtures.makeMinimalHAPZip(bundleName: bundleSecond, versionName: "1.0.0", versionCode: 100)
        let doc = try makeSyntheticCatalog(bundles: [
            (bundleFirst, "First", "1.0.0", 100, hapFirst),
            (bundleSecond, "Second", "1.0.0", 100, hapSecond),
        ])

        final class GatedExtractor: PreloadPackageExtracting, @unchecked Sendable {
            private let lock = NSLock()
            private let gatedBundle: String
            private let payloads: [String: Data]
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var unwoundContinuation: CheckedContinuation<Void, Never>?
            private var startedFlag = false
            private var unwoundFlag = false

            init(gatedBundle: String, payloads: [String: Data]) {
                self.gatedBundle = gatedBundle
                self.payloads = payloads
            }

            func resetGates() {
                lock.withLock {
                    startedContinuation = nil
                    unwoundContinuation = nil
                    startedFlag = false
                    unwoundFlag = false
                }
            }

            func waitUntilStarted() async {
                await withCheckedContinuation { cont in
                    lock.withLock {
                        if startedFlag {
                            cont.resume()
                        } else {
                            startedContinuation = cont
                        }
                    }
                }
            }

            func waitUntilUnwound() async {
                await withCheckedContinuation { cont in
                    lock.withLock {
                        if unwoundFlag {
                            cont.resume()
                        } else {
                            unwoundContinuation = cont
                        }
                    }
                }
            }

            private func signalStarted() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    startedFlag = true
                    let c = startedContinuation
                    startedContinuation = nil
                    return c
                }
                cont?.resume()
            }

            private func signalUnwound() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    unwoundFlag = true
                    let c = unwoundContinuation
                    unwoundContinuation = nil
                    return c
                }
                cont?.resume()
            }

            func extract(
                app: PreloadAppDescriptor,
                to destinationDirectory: URL,
                localPackageURL: URL?,
                resumeDirectory: URL?,
                keepResumeSidecarsOnInterruption: Bool,
                onProgress: (@Sendable (PreloadFetchProgress) -> Void)?
            ) async throws -> [URL] {
                #expect(resumeDirectory == nil)
                #expect(keepResumeSidecarsOnInterruption == false)

                let fm = FileManager.default
                try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

                if app.bundle != gatedBundle {
                    let fileURL = destinationDirectory.appendingPathComponent("entry.hap")
                    try payloads[app.bundle]!.write(to: fileURL)
                    return [fileURL]
                }

                defer { signalUnwound() }
                onProgress?(PreloadFetchProgress(phase: .downloading, bytesCompleted: 512, totalBytes: app.loadBytes))
                try Data(repeating: 0x42, count: 4096)
                    .write(to: destinationDirectory.appendingPathComponent("partial.hap"))
                signalStarted()

                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    // Simulate a late write right before throwing cancellation to prove defer cleanup runs post-unwind.
                    try? fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
                    try? Data(repeating: 0x43, count: 1024)
                        .write(to: destinationDirectory.appendingPathComponent("late.tmp"))
                    throw PreloadExtractionError.cancelled
                }
                throw PreloadExtractionError.cancelled
            }
        }

        let extractor = GatedExtractor(
            gatedBundle: bundleFirst,
            payloads: [bundleFirst: hapFirst, bundleSecond: hapSecond]
        )
        let driver = StubDriver(
            status: PreloadGuestStatus(ok: true, bootCompleted: true, bmsReady: true, apiVersion: 26, oobeCompleted: true)
        ) { bundle, _, _ in
            SideloadInstallResult(ok: true, bundleName: bundle, installed: true, verified: true)
        }

        let manager = try PreloadInstallManager(
            containerDirectory: containerDir,
            sideloadDirectory: sideloadDir,
            catalogDocument: doc,
            extractor: extractor,
            readinessPollIntervalSeconds: 0.02
        )
        defer { manager.detachSession() }

        manager.attachDriver(driver)
        _ = await manager.pollGuestStatusNow()

        // 1. Cancel active download while a second app is queued -> cleans first temp dir and installs second!
        extractor.resetGates()
        manager.enqueue(bundles: [bundleFirst, bundleSecond])
        await extractor.waitUntilStarted()
        #expect(manager.state(for: bundleSecond) == .queued)

        manager.cancel(bundle: bundleFirst)
        await extractor.waitUntilUnwound()
        await manager.waitUntilIdle()

        #expect(manager.state(for: bundleFirst) == .notInstalled)
        #expect(manager.state(for: bundleSecond) == .installed(versionName: "1.0.0", versionCode: 100))
        #expect(driver.installs().map(\.bundle) == [bundleSecond])
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))

        // 2. detachSession() mid-download aborts active download, clears pending queue, resets readiness, and deletes temp dir!
        extractor.resetGates()
        manager.enqueue(bundle: bundleFirst)
        await extractor.waitUntilStarted()

        manager.detachSession()
        await extractor.waitUntilUnwound()
        await manager.waitUntilIdle()

        #expect(manager.isVMConnected == false)
        #expect(manager.bootCompleted == false)
        #expect(manager.bmsReady == false)
        #expect(manager.oobeCompleted == nil)
        #expect(manager.isDesktopReady == false)
        #expect(manager.isWorking == false)
        #expect(manager.activeBundle == nil)
        #expect(manager.queuedBundles.isEmpty)
        #expect(manager.failedBundles.isEmpty)
        #expect(manager.state(for: bundleFirst) == .notInstalled)
        #expect(!fm.fileExists(atPath: manager.stagingRootURL.path))

        // Enqueue and retry remain no-ops after detach.
        manager.enqueue(bundle: bundleFirst)
        manager.retry(bundle: bundleFirst)
        await manager.waitUntilIdle()
        #expect(manager.queuedBundles.isEmpty)
    }
}
}
