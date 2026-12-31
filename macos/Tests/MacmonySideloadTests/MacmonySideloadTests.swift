import Darwin
import Foundation
import MacmonyImageUnpacker
import Testing
@testable import MacmonySideload

@Suite("MacmonySideload HAP Signer & Session Tests")
struct MacmonySideloadTests {
    /// Minimal uncompressed ZIP builder for creating synthetic unsigned `.hap` test fixtures.
    private static func makeSyntheticHAP(
        at url: URL,
        bundleName: String = "dev.macmony.testapp",
        mainElement: String = "EntryAbility",
        deviceTypes: [String] = ["2in1"],
        includeLargeNativeLib: Bool = true
    ) throws {
        let moduleJSON = """
        {
          "app": {
            "bundleName": "\(bundleName)",
            "versionName": "1.0.0",
            "versionCode": 1000000
          },
          "module": {
            "name": "entry",
            "type": "entry",
            "mainElement": "\(mainElement)",
            "deviceTypes": \(try String(decoding: JSONSerialization.data(withJSONObject: deviceTypes), as: UTF8.self)),
            "requestPermissions": [
              {"name": "ohos.permission.INTERNET"}
            ]
          }
        }
        """

        var files: [(String, Data)] = [
            ("module.json", Data(moduleJSON.utf8)),
            ("resources/base/media/icon.png", Data((0..<3001).map { UInt8($0 & 0xFF) })),
            ("ets/modules.abc", Data(repeating: 0x03, count: 5000)),
        ]
        if includeLargeNativeLib {
            // 2.5 MB native library exercises a multi-level fs-verity Merkle tree (> 128 pages).
            var lib = Data(count: 2_500_000)
            lib.withUnsafeMutableBytes { buf in
                let p = buf.bindMemory(to: UInt8.self)
                for i in 0..<p.count {
                    p[i] = UInt8((i &* 7) & 0xFF)
                }
            }
            files.append(("libs/arm64-v8a/libsample.so", lib))
        }

        try writeStoredZip(files: files, to: url)
    }

    private static func writeStoredZip(files: [(String, Data)], to url: URL) throws {
        var out = Data()
        var cd = Data()

        for (name, content) in files {
            let nameData = Data(name.utf8)
            let crc = crc32(content)
            let localOffset = UInt32(out.count)

            // Local file header (30 bytes)
            appendU32LE(0x0403_4B50, to: &out)
            appendU16LE(20, to: &out)
            appendU16LE(0, to: &out)
            appendU16LE(0, to: &out) // STORED
            appendU16LE(0, to: &out)
            appendU16LE(0, to: &out)
            appendU32LE(crc, to: &out)
            appendU32LE(UInt32(content.count), to: &out)
            appendU32LE(UInt32(content.count), to: &out)
            appendU16LE(UInt16(nameData.count), to: &out)
            appendU16LE(0, to: &out)
            out.append(nameData)
            out.append(content)

            // Central directory header (46 bytes)
            appendU32LE(0x0201_4B50, to: &cd)
            appendU16LE(20, to: &cd)
            appendU16LE(20, to: &cd)
            appendU16LE(0, to: &cd)
            appendU16LE(0, to: &cd)
            appendU16LE(0, to: &cd)
            appendU16LE(0, to: &cd)
            appendU32LE(crc, to: &cd)
            appendU32LE(UInt32(content.count), to: &cd)
            appendU32LE(UInt32(content.count), to: &cd)
            appendU16LE(UInt16(nameData.count), to: &cd)
            appendU16LE(0, to: &cd)
            appendU16LE(0, to: &cd)
            appendU16LE(0, to: &cd)
            appendU16LE(0, to: &cd)
            appendU32LE(0, to: &cd)
            appendU32LE(localOffset, to: &cd)
            cd.append(nameData)
        }

        let cdOffset = UInt32(out.count)
        out.append(cd)

        // End of central directory (22 bytes)
        appendU32LE(0x0605_4B50, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(0, to: &out)
        appendU16LE(UInt16(files.count), to: &out)
        appendU16LE(UInt16(files.count), to: &out)
        appendU32LE(UInt32(cd.count), to: &out)
        appendU32LE(cdOffset, to: &out)
        appendU16LE(0, to: &out)

        try out.write(to: url, options: .atomic)
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? ((crc >> 1) ^ 0xEDB8_8320) : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func appendU16LE(_ v: UInt16, to data: inout Data) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendU32LE(_ v: UInt32, to data: inout Data) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }

    private static func runProcess(_ executable: String, args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test("Generates valid P-256 CA + leaf cert chain verified by OpenSSL and exports trust bundle")
    func keysAndTrustBundle() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-sideload-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let keysDir = tmp.appendingPathComponent("keys")
        let k1 = try HAPSigner.loadOrCreateKeys(in: keysDir)
        let k2 = try HAPSigner.loadOrCreateKeys(in: keysDir)
        #expect(k1.rootDER == k2.rootDER)
        #expect(k1.leafDER == k2.leafDER)
        #expect(k1.leafSerial == k2.leafSerial)

        let rootPEM = tmp.appendingPathComponent("root.pem")
        let leafPEM = tmp.appendingPathComponent("leaf.pem")
        try k1.rootPEM.write(to: rootPEM, atomically: true, encoding: .utf8)
        try k1.leafPEM.write(to: leafPEM, atomically: true, encoding: .utf8)

        let (rc, out) = try Self.runProcess("/usr/bin/openssl", args: [
            "verify", "-CAfile", rootPEM.path, leafPEM.path,
        ])
        #expect(rc == 0, "OpenSSL verify failed: \(out)")

        let shareDir = tmp.appendingPathComponent("share")
        let trustURL = try HAPSigner.writeTrustBundle(keys: k1, toSideloadDirectory: shareDir)
        let decoded = try JSONDecoder().decode(SideloadTrustBundle.self, from: Data(contentsOf: trustURL))
        #expect(decoded.rootSubject == "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Root")
        #expect(decoded.rootPEM == k1.rootPEM)
        #expect(decoded.sourceEntry.name == "macmony sideload")
        #expect(decoded.sourceEntry.maxCertsPath == 2)
    }

    @Test("Signs unsigned HAP with 4 KB aligned code entries, HAP v3 block, and valid re-signing")
    func signsAndAlignsHAP() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-sideload-sign-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let keys = try HAPSigner.loadOrCreateKeys(in: tmp.appendingPathComponent("keys"))
        let unsignedHAP = tmp.appendingPathComponent("unsigned.hap")
        let signedHAP = tmp.appendingPathComponent("signed.hap")
        let resignedHAP = tmp.appendingPathComponent("resigned.hap")

        try Self.makeSyntheticHAP(at: unsignedHAP)
        #expect(try HAPSigner.isSigned(hapURL: unsignedHAP) == false)

        let inspected = try HAPSigner.inspect(hapURL: unsignedHAP)
        #expect(inspected.bundleName == "dev.macmony.testapp")
        #expect(inspected.mainAbility == "EntryAbility")
        #expect(inspected.supportsPCDeviceType)
        #expect(inspected.requestPermissions == ["ohos.permission.INTERNET"])

        let signedMeta = try HAPSigner.sign(
            inputURL: unsignedHAP,
            outputURL: signedHAP,
            keys: keys,
            extraPermissions: ["ohos.permission.CAMERA"]
        )
        #expect(try HAPSigner.isSigned(hapURL: signedHAP) == true)
        #expect(signedMeta.requestPermissions.contains("ohos.permission.INTERNET"))
        #expect(signedMeta.requestPermissions.contains("ohos.permission.CAMERA"))

        // Verify 4 KB page alignment of code entries (.so and .abc) in the signed HAP.
        let signedZip = try HAPZipArchive(url: signedHAP)
        for entry in signedZip.entries where entry.isCode {
            #expect(entry.dataOffset % 4096 == 0, "Code entry \(entry.name) not 4 KB aligned (offset=\(entry.dataOffset))")
        }

        // Verify re-signing an already signed HAP preserves entries and remains signed.
        _ = try HAPSigner.sign(inputURL: signedHAP, outputURL: resignedHAP, keys: keys)
        #expect(try HAPSigner.isSigned(hapURL: resignedHAP) == true)
        let originalZip = try HAPZipArchive(url: unsignedHAP)
        let resignedZip = try HAPZipArchive(url: resignedHAP)
        #expect(originalZip.entries.count == resignedZip.entries.count)
        for entry in originalZip.entries {
            let origBytes = try originalZip.readEntryData(named: entry.name)
            let newBytes = try resignedZip.readEntryData(named: entry.name)
            #expect(origBytes == newBytes, "Payload mismatch for \(entry.name)")
        }

        // Verify truncated/garbage input fails cleanly.
        let bad = tmp.appendingPathComponent("bad.hap")
        try Data(repeating: 0xAA, count: 100).write(to: bad)
        #expect(throws: SideloadError.self) {
            try HAPSigner.sign(inputURL: bad, outputURL: tmp.appendingPathComponent("out.hap"), keys: keys)
        }
    }

    @Test("SideloadSession + SideloadCoordinator round-trip over socketpair with untrusted-signature retry")
    func sessionAndCoordinatorRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-sideload-rpc-\(UUID().uuidString)")
        let shareDir = tmp.appendingPathComponent("share")
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let hapURL = tmp.appendingPathComponent("demo.hap")
        try Self.makeSyntheticHAP(at: hapURL, bundleName: "dev.macmony.demo", includeLargeNativeLib: false)

        // Pre-sign with a DIFFERENT key so the mock guest first returns signature_untrusted=true
        // and verifies SideloadCoordinator automatically re-signs with its own key and retries!
        let foreignKeys = try HAPSigner.loadOrCreateKeys(in: tmp.appendingPathComponent("foreign-keys"))
        let preSignedHAP = tmp.appendingPathComponent("presigned.hap")
        try HAPSigner.sign(inputURL: hapURL, outputURL: preSignedHAP, keys: foreignKeys)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }

        let session = SideloadSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        defer { session.stop() }
        session.start()

        // Spawn mock guest peer thread on peerFD.
        let peerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { peerDone.signal() }
            func sendLine(_ obj: [String: Any]) {
                guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
                d.append(0x0A)
                d.withUnsafeBytes { raw in
                    _ = Darwin.write(peerFD, raw.baseAddress!, raw.count)
                }
            }
            sendLine([
                "type": "ready",
                "version": 1,
                "sideload_dir": "/mnt/sideload",
                "trust_applied": true,
            ])

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            var installAttempts = 0
            while true {
                let n = Darwin.read(peerFD, &chunk, chunk.count)
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: 0..<nl)
                    buf.removeSubrange(0...nl)
                    guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = req["id"] as? String,
                          let op = req["op"] as? String
                    else { continue }

                    if op == "ping" {
                        sendLine(["id": id, "type": "result", "ok": true, "boot_completed": true, "bms_ready": true])
                    } else if op == "install" {
                        installAttempts += 1
                        sendLine(["id": id, "type": "progress", "stage": "installing", "detail": "bm install attempt \(installAttempts)"])
                        if installAttempts == 1 {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": false,
                                "bundle": "dev.macmony.demo",
                                "installed": false,
                                "verified": false,
                                "launched": false,
                                "signature_untrusted": true,
                                "bm_output": "error: 9568258 failed to verify signature",
                                "error": "signature not trusted",
                            ])
                        } else {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": true,
                                "bundle": "dev.macmony.demo",
                                "ability": "EntryAbility",
                                "installed": true,
                                "verified": true,
                                "launched": true,
                                "signature_untrusted": false,
                                "bm_output": "install bundle successfully.",
                                "aa_output": "start ability successfully.",
                                "error": "",
                            ])
                        }
                    } else if op == "list" {
                        sendLine(["id": id, "type": "result", "ok": true, "bundles": ["dev.macmony.demo"]])
                    }
                }
            }
        }

        let info = try session.waitUntilReady(timeoutSeconds: 5.0)
        #expect(info.protocolVersion == 1)
        #expect(info.trustApplied == true)

        let ping = try session.ping(timeoutSeconds: 5.0)
        #expect(ping.ok && ping.bootCompleted && ping.bmsReady)

        let coordinator = SideloadCoordinator(sideloadDirectory: shareDir)
        _ = try coordinator.prepareTrustBeforeBoot()

        let result = try coordinator.installPackages(
            urls: [preSignedHAP],
            session: session,
            autoLaunch: true,
            timeoutSeconds: 10.0
        )
        #expect(result.ok)
        #expect(result.installed)
        #expect(result.verified)
        #expect(result.launched)
        #expect(result.signedLocally)
        #expect(result.bundleName == "dev.macmony.demo")
        #expect(result.abilityName == "EntryAbility")

        let list = try session.listBundles(timeoutSeconds: 5.0)
        #expect(list.ok && list.bundles == ["dev.macmony.demo"])

        // Confirm staged temporary job directory was cleaned up.
        let staged = try FileManager.default.contentsOfDirectory(
            atPath: shareDir.appendingPathComponent(SideloadWire.stagedDirectoryName).path
        )
        #expect(staged.isEmpty)
    }

    @Test("allowLocalResign=false never re-signs, preserves validated filenames, and propagates timeout_sec")
    func allowLocalResignFalsePreservesSignatureAndFilenames() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-sideload-noresign-\(UUID().uuidString)")
        let shareDir = tmp.appendingPathComponent("share")
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let longOriginalName = "official_entry_module_with_a_filename_deliberately_longer_than_eighty_characters_for_verification.hap"
        let hapURL = tmp.appendingPathComponent(longOriginalName)
        try Self.makeSyntheticHAP(at: hapURL, bundleName: "com.huawei.official", includeLargeNativeLib: false)
        let foreignKeys = try HAPSigner.loadOrCreateKeys(in: tmp.appendingPathComponent("foreign"))
        let signedURL = tmp.appendingPathComponent("signed-stage")
        try FileManager.default.createDirectory(at: signedURL, withIntermediateDirectories: true)
        let officialFile = signedURL.appendingPathComponent(longOriginalName)
        try HAPSigner.sign(inputURL: hapURL, outputURL: officialFile, keys: foreignKeys)
        let expectedBytes = try Data(contentsOf: officialFile)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }

        let session = SideloadSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        defer { session.stop() }
        session.start()

        final class Capture: @unchecked Sendable {
            var installAttempts = 0
            var receivedPaths: [String] = []
            var receivedTimeout: Int?
            var stagedBytesMatched = false
        }
        let capture = Capture()

        DispatchQueue.global(qos: .userInitiated).async {
            func sendLine(_ obj: [String: Any]) {
                guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
                d.append(0x0A)
                d.withUnsafeBytes { raw in
                    _ = Darwin.write(peerFD, raw.baseAddress!, raw.count)
                }
            }
            sendLine(["type": "ready", "version": 1, "sideload_dir": "/mnt/sideload", "trust_applied": true])

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(peerFD, &chunk, chunk.count)
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: 0..<nl)
                    buf.removeSubrange(0...nl)
                    guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = req["id"] as? String,
                          let op = req["op"] as? String
                    else { continue }

                    if op == "install" {
                        capture.installAttempts += 1
                        capture.receivedPaths = req["paths"] as? [String] ?? []
                        capture.receivedTimeout = (req["timeout_sec"] as? NSNumber)?.intValue
                        if let rel = capture.receivedPaths.first {
                            let stagedPath = shareDir.appendingPathComponent(rel)
                            if let data = try? Data(contentsOf: stagedPath) {
                                capture.stagedBytesMatched = (data == expectedBytes)
                            }
                        }
                        sendLine([
                            "id": id,
                            "type": "result",
                            "ok": false,
                            "bundle": "com.huawei.official",
                            "installed": false,
                            "verified": false,
                            "launched": false,
                            "signature_untrusted": true,
                            "signature_conflict": false,
                            "bm_output": "error: 9568258 signature not trusted",
                            "error": "signature not trusted",
                        ])
                    }
                }
            }
        }

        _ = try session.waitUntilReady(timeoutSeconds: 5.0)
        let coordinator = SideloadCoordinator(sideloadDirectory: shareDir)

        // forceResign=true + allowLocalResign=false must throw immediately
        #expect(throws: SideloadError.self) {
            try coordinator.installPackages(
                urls: [officialFile],
                session: session,
                autoLaunch: false,
                forceResign: true,
                allowLocalResign: false
            )
        }

        // Invalid filename with allowLocalResign=false must be rejected
        let badNameFile = tmp.appendingPathComponent("bad name with spaces.hap")
        try FileManager.default.copyItem(at: officialFile, to: badNameFile)
        #expect(throws: SideloadError.self) {
            try coordinator.installPackages(
                urls: [badNameFile],
                session: session,
                autoLaunch: false,
                allowLocalResign: false
            )
        }

        // Normal allowLocalResign=false: must NOT retry or re-sign, and must preserve original filename & bytes
        let res = try coordinator.installPackages(
            urls: [officialFile],
            session: session,
            autoLaunch: false,
            forceResign: false,
            allowLocalResign: false,
            timeoutSeconds: 300.0
        )
        #expect(!res.ok)
        #expect(!res.signedLocally)
        #expect(res.signatureUntrusted)
        #expect(!res.signatureConflict)
        #expect(capture.installAttempts == 1)
        #expect(capture.receivedTimeout == 300)
        #expect(capture.receivedPaths.count == 1)
        #expect(capture.receivedPaths[0].hasSuffix("/\(longOriginalName)"))
        #expect(capture.stagedBytesMatched)
    }

    @Test("Classifies signatureConflict (9568332 / sign info inconsistent) separately from signatureUntrusted")
    func signatureConflictClassification() throws {
        #expect(SideloadWire.isSignatureConflict("error: code:9568332 install failed"))
        #expect(SideloadWire.isSignatureConflict("failed: sign info inconsistent"))
        #expect(!SideloadWire.isSignatureConflict("error: 9568258 signature not trusted"))

        let err = SideloadError.signatureConflict(bundle: "cn.wps.office.hap", output: "code:9568332")
        #expect(err.errorDescription?.contains("different signature") == true)

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-sideload-conflict-\(UUID().uuidString)")
        let shareDir = tmp.appendingPathComponent("share")
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let hapURL = tmp.appendingPathComponent("app.hap")
        try Self.makeSyntheticHAP(at: hapURL, bundleName: "cn.wps.office.hap", includeLargeNativeLib: false)
        let keys = try HAPSigner.loadOrCreateKeys(in: tmp.appendingPathComponent("keys"))
        let signedURL = tmp.appendingPathComponent("signed.hap")
        try HAPSigner.sign(inputURL: hapURL, outputURL: signedURL, keys: keys)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }

        let session = SideloadSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        defer { session.stop() }
        session.start()

        final class Counter: @unchecked Sendable { var attempts = 0 }
        let counter = Counter()

        DispatchQueue.global(qos: .userInitiated).async {
            func sendLine(_ obj: [String: Any]) {
                guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
                d.append(0x0A)
                d.withUnsafeBytes { raw in
                    _ = Darwin.write(peerFD, raw.baseAddress!, raw.count)
                }
            }
            sendLine(["type": "ready", "version": 1, "sideload_dir": "/mnt/sideload", "trust_applied": true])

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(peerFD, &chunk, chunk.count)
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: 0..<nl)
                    buf.removeSubrange(0...nl)
                    guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = req["id"] as? String,
                          let op = req["op"] as? String
                    else { continue }

                    if op == "install" {
                        counter.attempts += 1
                        // Even if an older daemon sets signature_untrusted=true on 9568332,
                        // host must classify it as signatureConflict=true and signatureUntrusted=false.
                        sendLine([
                            "id": id,
                            "type": "result",
                            "ok": false,
                            "bundle": "cn.wps.office.hap",
                            "installed": false,
                            "verified": false,
                            "launched": false,
                            "signature_untrusted": true,
                            "signature_conflict": true,
                            "bm_output": "error: failed to install bundle. code:9568332 error: sign info inconsistent",
                            "error": "bm install failed (rc=1): code:9568332 sign info inconsistent",
                        ])
                    }
                }
            }
        }

        _ = try session.waitUntilReady(timeoutSeconds: 5.0)
        let coordinator = SideloadCoordinator(sideloadDirectory: shareDir)

        // Even with allowLocalResign=true, signatureConflict must NOT trigger local re-sign retry
        let res = try coordinator.installPackages(
            urls: [signedURL],
            session: session,
            autoLaunch: false,
            allowLocalResign: true,
            timeoutSeconds: 10.0
        )
        #expect(!res.ok)
        #expect(res.signatureConflict)
        #expect(!res.signatureUntrusted)
        #expect(!res.signedLocally)
        #expect(counter.attempts == 1)
    }

    @Test("Parses ping apiVersion + oobeCompleted and listInstalledVersions RPC")
    func pingNewFieldsAndVersionsRPC() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }

        let session = SideloadSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        defer { session.stop() }
        session.start()

        DispatchQueue.global(qos: .userInitiated).async {
            func sendLine(_ obj: [String: Any]) {
                guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
                d.append(0x0A)
                d.withUnsafeBytes { raw in
                    _ = Darwin.write(peerFD, raw.baseAddress!, raw.count)
                }
            }
            sendLine(["type": "ready", "version": 1, "sideload_dir": "/mnt/sideload", "trust_applied": true])

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            var pingCount = 0
            while true {
                let n = Darwin.read(peerFD, &chunk, chunk.count)
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: 0..<nl)
                    buf.removeSubrange(0...nl)
                    guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let id = req["id"] as? String,
                          let op = req["op"] as? String
                    else { continue }

                    if op == "ping" {
                        pingCount += 1
                        if pingCount == 1 {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": true,
                                "boot_completed": true,
                                "bms_ready": true,
                                "api_version": 26,
                                "oobe_completed": false,
                                "error": "",
                            ])
                        } else if pingCount == 2 {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": true,
                                "boot_completed": true,
                                "bms_ready": true,
                                "api_version": 26,
                                "oobe_completed": true,
                                "error": "",
                            ])
                        } else {
                            // Legacy daemon omitting api_version & oobe_completed
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": true,
                                "boot_completed": true,
                                "bms_ready": true,
                                "error": "",
                            ])
                        }
                    } else if op == "versions" {
                        let filter = req["bundles"] as? [String]
                        if filter == ["fail.me"] {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": false,
                                "installed": [:],
                                "error": "bm dump -a failed",
                            ])
                        } else if let filter, filter == ["cn.wps.office.hap", "com.sankuai.hmeituan"] {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": true,
                                "installed": [
                                    "cn.wps.office.hap": ["version_code": 24046, "version_name": "12.1.3.24046"],
                                    "com.sankuai.hmeituan": ["version_code": 1_200_250_200, "version_name": "12.25.200"],
                                ],
                                "error": "",
                            ])
                        } else {
                            sendLine([
                                "id": id,
                                "type": "result",
                                "ok": true,
                                "installed": [
                                    "com.strato.webprinter": ["version_code": 1_333_000, "version_name": "1.3.33"],
                                ],
                                "error": "",
                            ])
                        }
                    }
                }
            }
        }

        _ = try session.waitUntilReady(timeoutSeconds: 5.0)

        let p1 = try session.ping(timeoutSeconds: 5.0)
        #expect(p1.ok && p1.bootCompleted && p1.bmsReady)
        #expect(p1.apiVersion == 26)
        #expect(p1.oobeCompleted == false)

        let p2 = try session.ping(timeoutSeconds: 5.0)
        #expect(p2.apiVersion == 26)
        #expect(p2.oobeCompleted == true)

        let p3 = try session.ping(timeoutSeconds: 5.0)
        #expect(p3.apiVersion == nil)
        #expect(p3.oobeCompleted == nil)

        let filtered = try session.listInstalledVersions(bundles: ["cn.wps.office.hap", "com.sankuai.hmeituan"], timeout: 5.0)
        #expect(filtered == [
            "cn.wps.office.hap": InstalledBundleVersion(versionCode: 24046, versionName: "12.1.3.24046"),
            "com.sankuai.hmeituan": InstalledBundleVersion(versionCode: 1_200_250_200, versionName: "12.25.200"),
        ])

        let unfiltered = try session.listInstalledVersions(bundles: nil, timeout: 5.0)
        #expect(unfiltered == [
            "com.strato.webprinter": InstalledBundleVersion(versionCode: 1_333_000, versionName: "1.3.33"),
        ])

        #expect(throws: SideloadError.self) {
            _ = try session.listInstalledVersions(bundles: ["fail.me"], timeout: 5.0)
        }
    }

    @Test("MacmonyImageUnpacker rejects invalid inputs and extracts multi-level EROFS app folder")
    func imageUnpackerErrorsAndMultiLevelEROFS() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-unpacker-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func callUnpack(fd: Int32, from: String, out: String) -> (Int32, String) {
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = macmony_erofs_unpack_dir(fd, from, out, &errBuf, errBuf.count)
            let msg = errBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "" }
                return String(cString: base)
            }
            return (rc, msg)
        }

        // 1. Invalid file descriptor
        let (rcBadFD, errBadFD) = callUnpack(fd: -1, from: "app/Demo", out: tmp.path)
        #expect(rcBadFD != 0 && !errBadFD.isEmpty)

        // 2. Output path pointing to a regular file
        let regularFile = tmp.appendingPathComponent("not-a-dir")
        try Data("hello".utf8).write(to: regularFile)
        let dummyImg = tmp.appendingPathComponent("small.img")
        try Data(repeating: 0, count: 512).write(to: dummyImg)
        let smallFD = Darwin.open(dummyImg.path, O_RDONLY)
        defer { if smallFD >= 0 { Darwin.close(smallFD) } }
        let (rcNotDir, errNotDir) = callUnpack(fd: smallFD, from: "app/Demo", out: regularFile.path)
        #expect(rcNotDir != 0 && errNotDir.contains("not a directory"))

        // 3. Truncated image (< 4096 bytes)
        let outDir = tmp.appendingPathComponent("out")
        let (rcSmall, errSmall) = callUnpack(fd: smallFD, from: "app/Demo", out: outDir.path)
        #expect(rcSmall != 0 && errSmall.contains("no image"))

        // 4. Unrecognized filesystem magic (4096 zero bytes)
        let zeroImg = tmp.appendingPathComponent("zero.img")
        try Data(repeating: 0, count: 4096).write(to: zeroImg)
        let zeroFD = Darwin.open(zeroImg.path, O_RDONLY)
        defer { if zeroFD >= 0 { Darwin.close(zeroFD) } }
        let (rcZero, errZero) = callUnpack(fd: zeroFD, from: "app/Demo", out: outDir.path)
        #expect(rcZero != 0 && errZero.contains("not a file system"))

        // 5. Build a valid minimal 4 KB-block EROFS image containing /app/DemoApp/entry.hap
        let payload = Data("HELLO_EROFS_PRELOAD_HAP_PAYLOAD".utf8)
        let erofsData = Self.makeMinimalEROFSImage(folderName: "DemoApp", fileName: "entry.hap", filePayload: payload)
        let erofsURL = tmp.appendingPathComponent("preload.erofs")
        try erofsData.write(to: erofsURL)
        let erofsFD = Darwin.open(erofsURL.path, O_RDONLY)
        defer { if erofsFD >= 0 { Darwin.close(erofsFD) } }

        // Reject traversal and malformed from_dir paths
        for badFrom in ["../escape", "app/../DemoApp", "/app/DemoApp", "app/DemoApp/"] {
            let (rc, err) = callUnpack(fd: erofsFD, from: badFrom, out: outDir.path)
            #expect(rc != 0 && err.contains("invalid folder"), "Expected invalid folder for '\(badFrom)', got rc=\(rc) err='\(err)'")
        }

        // Missing folder returns clear error
        let (rcMissing, errMissing) = callUnpack(fd: erofsFD, from: "app/NoSuchApp", out: outDir.path)
        #expect(rcMissing != 0 && errMissing.contains("no folder app/NoSuchApp"))

        // Successful multi-level EROFS extraction into <outDir>/app/DemoApp/entry.hap
        let extractRoot = tmp.appendingPathComponent("extracted")
        let (rcOK, errOK) = callUnpack(fd: erofsFD, from: "app/DemoApp", out: extractRoot.path)
        #expect(rcOK == 0, "EROFS unpack failed: \(errOK)")
        #expect(errOK.isEmpty)

        let extractedFile = extractRoot
            .appendingPathComponent("app")
            .appendingPathComponent("DemoApp")
            .appendingPathComponent("entry.hap")
        #expect(try Data(contentsOf: extractedFile) == payload)
    }

    /// Constructs a minimal 4 KB-block flat-inline/flat-plain EROFS image with layout:
    ///   block 0 (0..4096): superblock at offset 1024 (magic 0xe0f5e1e2, meta_blkaddr=1, root_nid=0)
    ///   block 1 (4096..8192): metadata inodes (compact 32-byte inodes + inline directory blocks)
    ///     - nid 0 (offset 0): root directory containing "app" -> nid 2
    ///     - nid 2 (offset 64): "app" directory containing `<folderName>` -> nid 4
    ///     - nid 4 (offset 128): `<folderName>` directory containing `<fileName>` -> nid 6
    ///     - nid 6 (offset 192): `<fileName>` regular file (flat plain, raw_blkaddr = 2)
    ///   block 2 (8192..12288): raw payload bytes of `<fileName>`
    private static func makeMinimalEROFSImage(folderName: String, fileName: String, filePayload: Data) -> Data {
        var img = Data(count: 3 * 4096)

        func writeU16(_ v: UInt16, at off: Int) {
            img[off] = UInt8(v & 0xFF)
            img[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        func writeU32(_ v: UInt32, at off: Int) {
            img[off] = UInt8(v & 0xFF)
            img[off + 1] = UInt8((v >> 8) & 0xFF)
            img[off + 2] = UInt8((v >> 16) & 0xFF)
            img[off + 3] = UInt8((v >> 24) & 0xFF)
        }
        func writeU64(_ v: UInt64, at off: Int) {
            writeU32(UInt32(v & 0xFFFF_FFFF), at: off)
            writeU32(UInt32((v >> 32) & 0xFFFF_FFFF), at: off + 4)
        }

        // Superblock at offset 1024
        let sb = 1024
        writeU32(0xE0F5_E1E2, at: sb + 0)  // magic
        img[sb + 12] = 12                  // blkszbits = 12 (4096-byte blocks)
        writeU16(0, at: sb + 14)           // root_nid = 0
        writeU32(1, at: sb + 40)           // meta_blkaddr = 1
        writeU32(0, at: sb + 80)           // feature_incompat = 0

        // Helper: writes a compact 32-byte EROFS inline directory inode at metadata nid `nid`
        // with a single child entry `(childName, childNid)`.
        // Layout 2 (flat_inline): format = (layout << 1) | 0 = 4 (32-byte compact inode).
        func writeInlineDir(nid: Int, childName: String, childNid: UInt64) {
            let base = 4096 + nid * 32
            let nameBytes = Array(childName.utf8)
            let dirSize = 12 + nameBytes.count
            writeU16(4, at: base + 0)          // i_format: compact (bit 0 = 0), layout = 2 (flat_inline)
            writeU16(0, at: base + 2)          // i_xattr_icount = 0
            writeU16(0o040755, at: base + 4)   // i_mode = directory 0755
            writeU16(2, at: base + 6)          // i_nlink = 2
            writeU32(UInt32(dirSize), at: base + 8) // i_size
            writeU32(0, at: base + 16)         // raw_blkaddr = 0 (tail only)

            // Inline directory data starts immediately at base + 32
            let dataOff = base + 32
            writeU64(childNid, at: dataOff + 0) // dirent[0].nid
            writeU16(12, at: dataOff + 8)       // dirent[0].nameoff = 12 (1 entry => 12/12 = 1)
            img[dataOff + 10] = 0               // file_type
            img[dataOff + 11] = 0
            for (i, b) in nameBytes.enumerated() {
                img[dataOff + 12 + i] = b
            }
        }

        // Space each inline dir by 2 nids (64 bytes) so 32-byte inode + up to 32-byte inline dirent never overlap.
        writeInlineDir(nid: 0, childName: "app", childNid: 2)
        writeInlineDir(nid: 2, childName: folderName, childNid: 4)
        writeInlineDir(nid: 4, childName: fileName, childNid: 6)

        // Regular file inode at nid 6 (layout 0 = flat_plain, raw_blkaddr = 2)
        let fileInode = 4096 + 6 * 32
        writeU16(0, at: fileInode + 0)                      // compact, layout 0 (flat_plain)
        writeU16(0, at: fileInode + 2)                      // xattr_icount = 0
        writeU16(0o100644, at: fileInode + 4)               // regular file 0644
        writeU16(1, at: fileInode + 6)                      // nlink = 1
        writeU32(UInt32(filePayload.count), at: fileInode + 8) // i_size
        writeU32(2, at: fileInode + 16)                     // raw_blkaddr = 2 (offset 8192)

        img.replaceSubrange(8192..<(8192 + filePayload.count), with: filePayload)
        return img
    }
}
