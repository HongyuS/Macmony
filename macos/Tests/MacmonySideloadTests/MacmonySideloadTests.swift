import Darwin
import Foundation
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
}
