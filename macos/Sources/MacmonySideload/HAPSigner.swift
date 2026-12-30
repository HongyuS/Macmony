import CryptoKit
import Foundation

/// Per-host local HarmonyOS sideloading certificate chain and P-256 signing key.
/// The root private key is discarded immediately after signing the leaf certificate.
public struct SideloadKeys: Sendable {
    public let rootDER: Data
    public let leafDER: Data
    public let privateKey: P256.Signing.PrivateKey
    public let leafSerial: Data

    public init(rootDER: Data, leafDER: Data, privateKey: P256.Signing.PrivateKey, leafSerial: Data) {
        self.rootDER = rootDER
        self.leafDER = leafDER
        self.privateKey = privateKey
        self.leafSerial = leafSerial
    }

    public var rootPEM: String {
        HAPSigner.pemEncode(rootDER)
    }

    public var leafPEM: String {
        HAPSigner.pemEncode(leafDER)
    }
}

/// Pure-Swift HarmonyOS HAP v3 signer and package inspector using Apple `CryptoKit`
/// (ECDSA P-256 + SHA-256) and OpenHarmony HAP Sig Block v3 format (`<hap sign block>`).
///
/// Mirrors Droidmony's `Signer.kt` (based on OpenHarmony `developtools_hapsigner`,
/// Apache 2.0): generates a per-host Root CA + Leaf app signing certificate, exports a
/// trust bundle for `/system/etc/security/trusted_{root_ca,apps_sources}.json`, and
/// rewrites `.hap`/`.hsp` archives with 4 KB page-aligned code entries, fs-verity
/// Merkle trees, PKCS#7 profile, and PKCS#7 package signature.
public enum HAPSigner {
    public static let subjectPrefix = "C=ZZ, O=msh, OU=Macmony, CN="
    public static let rootCN = "Macmony Sideload Root"
    public static let leafCN = "Macmony Sideload Application"
    public static let trustSourceName = "macmony sideload"

    private static let ecdsaWithSHA256Alg = DEREncoder.sequence(DEREncoder.oid("1.2.840.10045.4.3.2"))
    private static let sha256Alg = DEREncoder.sequence(DEREncoder.oid("2.16.840.1.101.3.4.2.1"), DEREncoder.null())
    private static let idDataOID = DEREncoder.oid("1.2.840.113549.1.7.1")
    private static let idSignedDataOID = DEREncoder.oid("1.2.840.113549.1.7.2")

    // MARK: - Keys & Trust Bundle

    /// Loads existing sideload keys from `directory` or creates a fresh P-256 CA + leaf pair atomically.
    public static func loadOrCreateKeys(in directory: URL) throws -> SideloadKeys {
        let fm = FileManager.default
        let rootURL = directory.appendingPathComponent("root.der")
        let leafURL = directory.appendingPathComponent("app.der")
        let keyURL = directory.appendingPathComponent("app.key")

        if !fm.fileExists(atPath: rootURL.path) || !fm.fileExists(atPath: leafURL.path) || !fm.fileExists(atPath: keyURL.path) {
            let parent = directory.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(directory.lastPathComponent + ".new-\(UUID().uuidString)")
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }

            let rootKey = P256.Signing.PrivateKey()
            let leafKey = P256.Signing.PrivateKey()
            let now = Date()
            let notBefore = now.addingTimeInterval(-86_400 * 3650)
            let notAfter = now.addingTimeInterval(86_400 * 7300)

            let rootCert = try buildCertificate(
                commonName: rootCN,
                publicKeySPKI: rootKey.publicKey.derRepresentation,
                isCA: true,
                issuerKey: rootKey,
                notBefore: notBefore,
                notAfter: notAfter
            )
            let leafCert = try buildCertificate(
                commonName: leafCN,
                publicKeySPKI: leafKey.publicKey.derRepresentation,
                isCA: false,
                issuerKey: rootKey,
                notBefore: notBefore,
                notAfter: notAfter
            )

            try rootCert.write(to: staging.appendingPathComponent("root.der"), options: .atomic)
            try leafCert.write(to: staging.appendingPathComponent("app.der"), options: .atomic)
            try leafKey.derRepresentation.write(to: staging.appendingPathComponent("app.key"), options: .atomic)

            if fm.fileExists(atPath: directory.path) {
                try fm.removeItem(at: directory)
            }
            try fm.moveItem(at: staging, to: directory)
        }

        let rootDER = try Data(contentsOf: rootURL)
        let leafDER = try Data(contentsOf: leafURL)
        let keyDER = try Data(contentsOf: keyURL)
        let privateKey: P256.Signing.PrivateKey
        do {
            privateKey = try P256.Signing.PrivateKey(derRepresentation: keyDER)
        } catch {
            throw SideloadError.signingFailed("Failed to load sideload private key: \(error.localizedDescription)")
        }
        let serial = try DEREncoder.extractCertificateSerial(from: leafDER)
        return SideloadKeys(rootDER: rootDER, leafDER: leafDER, privateKey: privateKey, leafSerial: serial)
    }

    public static func makeTrustBundle(keys: SideloadKeys) -> SideloadTrustBundle {
        let rootFull = subjectPrefix + rootCN
        let leafFull = subjectPrefix + leafCN
        return SideloadTrustBundle(
            rootSubject: rootFull,
            rootPEM: keys.rootPEM,
            sourceEntry: .init(
                name: trustSourceName,
                appSigningCert: leafFull,
                profileSigningCert: leafFull,
                profileDebugSigningCert: leafFull,
                issuerCA: rootFull,
                rootCA: rootFull,
                maxCertsPath: 2,
                criticalCertExtension: ["keyusage"]
            )
        )
    }

    /// Writes `<sideloadDirectory>/trust/sideload_trust.json` atomically so the guest VM
    /// can register this host's sideload CA before HarmonyOS `init` boots.
    @discardableResult
    public static func writeTrustBundle(keys: SideloadKeys, toSideloadDirectory dir: URL) throws -> URL {
        let fm = FileManager.default
        let target = dir.appendingPathComponent(SideloadWire.trustRelativePath)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(makeTrustBundle(keys: keys))
        try payload.write(to: target, options: .atomic)
        return target
    }

    // MARK: - Package Inspection

    public static func isSigned(hapURL: URL) throws -> Bool {
        let zip = try HAPZipArchive(url: hapURL)
        return zip.hasHAPSignatureBlock
    }

    public static func inspect(hapURL: URL) throws -> HAPMetadata {
        let zip = try HAPZipArchive(url: hapURL)
        return try inspectArchive(zip)
    }

    private static func inspectArchive(_ zip: HAPZipArchive) throws -> HAPMetadata {
        guard let rawJSON = try zip.readEntryUTF8(named: "module.json") ?? zip.readEntryUTF8(named: "config.json") else {
            throw SideloadError.invalidMetadata("Archive has neither module.json nor config.json")
        }
        guard let jsonData = rawJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        else {
            throw SideloadError.invalidMetadata("module.json is not valid JSON")
        }

        guard let app = root["app"] as? [String: Any],
              let bundleName = app["bundleName"] as? String,
              !bundleName.isEmpty
        else {
            throw SideloadError.invalidMetadata("module.json is missing app.bundleName")
        }

        let validBundle = bundleName.range(of: #"^[A-Za-z][A-Za-z0-9_.]{0,127}$"#, options: .regularExpression) != nil
        guard validBundle else {
            throw SideloadError.invalidMetadata("Invalid bundleName '\(bundleName)'")
        }

        let versionName = app["versionName"] as? String ?? ""
        let versionCode = (app["versionCode"] as? NSNumber)?.intValue ?? 0

        let mod = root["module"] as? [String: Any]
        let moduleName = mod?["name"] as? String ?? ""
        let moduleType = mod?["type"] as? String ?? "entry"
        let deviceTypes = mod?["deviceTypes"] as? [String] ?? []

        let permList = (mod?["requestPermissions"] ?? mod?["reqPermissions"]) as? [[String: Any]] ?? []
        var seenPerms = Set<String>()
        var permissions: [String] = []
        for entry in permList {
            if let name = entry["name"] as? String, !name.isEmpty, seenPerms.insert(name).inserted {
                permissions.append(name)
            }
        }

        var mainAbility = (mod?["mainElement"] as? String) ?? (mod?["mainAbility"] as? String)
        if mainAbility == nil || mainAbility?.isEmpty == true,
           let abilities = mod?["abilities"] as? [[String: Any]] {
            // Prefer an ability declaring action.system.home, else the first exported ability.
            for ab in abilities {
                if let skills = ab["skills"] as? [[String: Any]] {
                    let isHome = skills.contains { skill in
                        (skill["actions"] as? [String])?.contains("action.system.home") == true
                    }
                    if isHome, let name = ab["name"] as? String, !name.isEmpty {
                        mainAbility = name
                        break
                    }
                }
            }
            if mainAbility == nil {
                mainAbility = abilities.first(where: { ($0["name"] as? String)?.isEmpty == false })?["name"] as? String
            }
        }

        return HAPMetadata(
            bundleName: bundleName,
            versionName: versionName,
            versionCode: versionCode,
            moduleName: moduleName,
            moduleType: moduleType,
            mainAbility: mainAbility,
            deviceTypes: deviceTypes,
            requestPermissions: permissions,
            isSigned: zip.hasHAPSignatureBlock
        )
    }

    // MARK: - HAP v3 Signing

    /// Rewrites `inputURL` to `outputURL` with 4 KB page-aligned code entries, strips any prior
    /// signature block, and attaches a freshly signed HarmonyOS HAP v3 signature block.
    @discardableResult
    public static func sign(
        inputURL: URL,
        outputURL: URL,
        keys: SideloadKeys,
        extraPermissions: [String] = [],
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> HAPMetadata {
        let zip = try HAPZipArchive(url: inputURL)
        let own = try inspectArchive(zip)

        var mergedPerms: [String] = []
        var seen = Set<String>()
        for perm in own.requestPermissions + extraPermissions where seen.insert(perm).inserted {
            mergedPerms.append(perm)
        }
        let meta = HAPMetadata(
            bundleName: own.bundleName,
            versionName: own.versionName,
            versionCode: own.versionCode,
            moduleName: own.moduleName,
            moduleType: own.moduleType,
            mainAbility: own.mainAbility,
            deviceTypes: own.deviceTypes,
            requestPermissions: mergedPerms,
            isSigned: true
        )

        let fm = FileManager.default
        try? fm.removeItem(at: outputURL)
        fm.createFile(atPath: outputURL.path, contents: nil)
        let out = try FileHandle(forUpdating: outputURL)
        defer { try? out.close() }

        // Sort: STORED code entries first, then other STORED entries, then DEFLATED entries.
        let ordered = zip.entries.sorted { a, b in
            let rankA = a.isCode ? 0 : (a.method == 0 ? 1 : 2)
            let rankB = b.isCode ? 0 : (b.method == 0 ? 1 : 2)
            return rankA < rankB
        }

        let totalPacked = max(UInt64(1), ordered.reduce(0) { $0 + $1.packedSize })
        var at: UInt64 = 0
        var firstNonCode = true
        var codeRunEnd: UInt64 = 0
        var rewrittenCD = Data()
        rewrittenCD.reserveCapacity(ordered.count * 96)

        for entry in ordered {
            let alignPage = entry.isCode || firstNonCode
            if !entry.isCode {
                firstNonCode = false
            }
            let step: UInt64
            if alignPage || (entry.method == 0 && entry.packedSize >= (1 << 20) && entry.name.hasPrefix("resources/resfile/")) {
                step = 4096
            } else if entry.method == 0 {
                step = 4
            } else {
                step = 1
            }

            let headerFixed = 30 + UInt64(entry.nameData.count)
            let pad = Int((step - ((at + headerFixed) % step)) % step)
            let entryLocalOffset = at

            var cd = entry.cdHeader
            // Clear data-descriptor flag (bit 3), clear extra/comment lengths, update local offset.
            let clearedFlags = HAPZipArchive.u16LE(cd, 8) & ~UInt16(8)
            HAPZipArchive.putU16LE(clearedFlags, into: &cd, at: 8)
            HAPZipArchive.putU16LE(0, into: &cd, at: 30)
            HAPZipArchive.putU16LE(0, into: &cd, at: 32)
            HAPZipArchive.putU32LE(UInt32(entryLocalOffset), into: &cd, at: 42)
            rewrittenCD.append(cd)
            rewrittenCD.append(entry.nameData)

            var localHeader = Data(count: 30 + entry.nameData.count + pad)
            HAPZipArchive.putU32LE(0x04034B50, into: &localHeader, at: 0)
            localHeader.replaceSubrange(4..<26, with: cd.subdata(in: 6..<28))
            HAPZipArchive.putU16LE(UInt16(entry.nameData.count), into: &localHeader, at: 26)
            HAPZipArchive.putU16LE(UInt16(pad), into: &localHeader, at: 28)
            localHeader.replaceSubrange(30..<(30 + entry.nameData.count), with: entry.nameData)
            try out.write(contentsOf: localHeader)
            at += UInt64(localHeader.count)

            // Transition from code entries to first non-code entry marks the page-aligned code run boundary.
            if alignPage && !entry.isCode && entryLocalOffset > 0 {
                codeRunEnd = at
            }

            try zip.fileHandle.seek(toOffset: entry.dataOffset)
            var left = entry.packedSize
            while left > 0 {
                let toRead = Int(min(left, 262_144))
                let chunk = try HAPZipArchive.readUpTo(handle: zip.fileHandle, count: toRead)
                guard chunk.count == toRead else {
                    throw SideloadError.invalidArchive("Unexpected EOF copying \(entry.name)")
                }
                try out.write(contentsOf: chunk)
                left -= UInt64(chunk.count)
                at += UInt64(chunk.count)
                progress?(min(0.7, Double(at) / Double(totalPacked) * 0.7))
            }

            if at > 0xF000_0000 {
                throw SideloadError.unsupportedPackage("HAP exceeds 3.75 GiB ZIP32 signing limit")
            }
        }

        if firstNonCode {
            codeRunEnd = at
        }
        guard codeRunEnd % 4096 == 0 else {
            throw SideloadError.signingFailed("HAP code section end (\(codeRunEnd)) is not 4 KB aligned")
        }

        // 1. fs-verity seal for the page-aligned code section [0 ..< codeRunEnd).
        let wholeCodeSeal = FSVeritySeal()
        if codeRunEnd > 0 {
            try out.seek(toOffset: 0)
            var rem = codeRunEnd
            while rem > 0 {
                let toRead = Int(min(rem, 1 << 20))
                let chunk = try HAPZipArchive.readUpTo(handle: out, count: toRead)
                guard chunk.count == toRead else {
                    throw SideloadError.signingFailed("Short read hashing code section")
                }
                wholeCodeSeal.update(chunk)
                rem -= UInt64(chunk.count)
            }
        }

        // 2. fs-verity seals for native libraries and AOT (.an) binaries extracted by HarmonyOS.
        var libSeals: [(String, FSVeritySeal)] = []
        for entry in ordered where (entry.name.hasPrefix("libs/") || entry.name.hasSuffix(".an")) && !entry.name.hasSuffix("/") {
            let seal = FSVeritySeal()
            try zip.streamUnpacked(entry) { chunk in
                seal.update(chunk)
            }
            libSeals.append((entry.name, seal))
        }

        // 3. Provisioning profile (PKCS#7) and code-sign property block (0x30000001).
        let ownerID = appIdentifier(keys: keys, bundleName: meta.bundleName)
        let profileJSON = try buildProfileJSON(keys: keys, metadata: meta, appIdentifier: ownerID)
        let profilePKCS7 = try buildPKCS7(keys: keys, content: profileJSON, ownerID: nil)

        let codeBlock = try buildCodeSignBlock(
            keys: keys,
            ownerID: ownerID,
            fileOffset: at + 48,
            wholeSeal: wholeCodeSeal,
            libraries: libSeals
        )
        var propertyBlock = Data()
        propertyBlock.reserveCapacity(12 + codeBlock.count)
        HAPZipArchive.appendU32LE(0x3000_0001, to: &propertyBlock)
        HAPZipArchive.appendU32LE(UInt32(codeBlock.count), to: &propertyBlock)
        HAPZipArchive.appendU32LE(UInt32(at + 48), to: &propertyBlock)
        propertyBlock.append(codeBlock)

        // 4. Chunked SHA-256 over [0..<at], Central Directory, and EOCD (as if unsigned).
        func makeEOCD(cdOffset: UInt64) -> Data {
            var eocd = Data(count: 22)
            HAPZipArchive.putU32LE(0x0605_4B50, into: &eocd, at: 0)
            HAPZipArchive.putU16LE(UInt16(ordered.count), into: &eocd, at: 8)
            HAPZipArchive.putU16LE(UInt16(ordered.count), into: &eocd, at: 10)
            HAPZipArchive.putU32LE(UInt32(rewrittenCD.count), into: &eocd, at: 12)
            HAPZipArchive.putU32LE(UInt32(cdOffset), into: &eocd, at: 16)
            return eocd
        }

        var chunkSums = Data()
        var chunkCount: UInt32 = 0

        func hashPiece(_ data: Data) {
            var hasher = SHA256()
            hasher.update(data: Data([0xA5]))
            var lenBytes = Data()
            HAPZipArchive.appendU32LE(UInt32(data.count), to: &lenBytes)
            hasher.update(data: lenBytes)
            hasher.update(data: data)
            chunkSums.append(contentsOf: hasher.finalize())
            chunkCount += 1
        }

        func hashAllIn1MBChunks(_ data: Data) {
            var pos = 0
            while pos < data.count {
                let end = min(data.count, pos + (1 << 20))
                hashPiece(data.subdata(in: pos..<end))
                pos = end
            }
        }

        try out.seek(toOffset: 0)
        var remDigest = at
        while remDigest > 0 {
            let toRead = Int(min(remDigest, 1 << 20))
            let chunk = try HAPZipArchive.readUpTo(handle: out, count: toRead)
            guard chunk.count == toRead else {
                throw SideloadError.signingFailed("Short read computing package digest")
            }
            hashPiece(chunk)
            remDigest -= UInt64(chunk.count)
            progress?(0.7 + 0.3 * Double(at - remDigest) / Double(max(at, 1)))
        }
        hashAllIn1MBChunks(rewrittenCD)
        hashAllIn1MBChunks(makeEOCD(cdOffset: at))

        var rootHasher = SHA256()
        rootHasher.update(data: Data([0x5A]))
        var countBytes = Data()
        HAPZipArchive.appendU32LE(chunkCount, to: &countBytes)
        rootHasher.update(data: countBytes)
        rootHasher.update(data: chunkSums)
        rootHasher.update(data: propertyBlock)
        rootHasher.update(data: profilePKCS7)
        let rootDigest = Data(rootHasher.finalize())

        var signedDigestPayload = Data()
        HAPZipArchive.appendU32LE(2, to: &signedDigestPayload)
        HAPZipArchive.appendU32LE(1, to: &signedDigestPayload)
        HAPZipArchive.appendU32LE(40, to: &signedDigestPayload)
        HAPZipArchive.appendU32LE(0x201, to: &signedDigestPayload)
        HAPZipArchive.appendU32LE(32, to: &signedDigestPayload)
        signedDigestPayload.append(rootDigest)

        let signaturePKCS7 = try buildPKCS7(keys: keys, content: signedDigestPayload, ownerID: nil)

        // 5. Assemble HAP Signing Block v3 + 32-byte footer + Central Directory + EOCD.
        let headerBytes: UInt32 = 36
        let profileOffset = headerBytes + UInt32(propertyBlock.count)
        let sigOffset = profileOffset + UInt32(profilePKCS7.count)

        var signingBlock = Data()
        signingBlock.reserveCapacity(Int(headerBytes) + propertyBlock.count + profilePKCS7.count + signaturePKCS7.count + 32)
        // Property block (0x20000003)
        HAPZipArchive.appendU32LE(0x2000_0003, to: &signingBlock)
        HAPZipArchive.appendU32LE(UInt32(propertyBlock.count), to: &signingBlock)
        HAPZipArchive.appendU32LE(headerBytes, to: &signingBlock)
        // Profile block (0x20000002)
        HAPZipArchive.appendU32LE(0x2000_0002, to: &signingBlock)
        HAPZipArchive.appendU32LE(UInt32(profilePKCS7.count), to: &signingBlock)
        HAPZipArchive.appendU32LE(profileOffset, to: &signingBlock)
        // Signature block (0x20000000)
        HAPZipArchive.appendU32LE(0x2000_0000, to: &signingBlock)
        HAPZipArchive.appendU32LE(UInt32(signaturePKCS7.count), to: &signingBlock)
        HAPZipArchive.appendU32LE(sigOffset, to: &signingBlock)

        signingBlock.append(propertyBlock)
        signingBlock.append(profilePKCS7)
        signingBlock.append(signaturePKCS7)

        let totalSigBlockSize = UInt64(signingBlock.count + 32)
        HAPZipArchive.appendU32LE(3, to: &signingBlock)               // sub-block count
        HAPZipArchive.appendU64LE(totalSigBlockSize, to: &signingBlock)
        signingBlock.append(HAPZipArchive.hapSigBlockMagicV3)         // 16 bytes
        HAPZipArchive.appendU32LE(3, to: &signingBlock)               // HAP sign version 3

        try out.seek(toOffset: at)
        try out.write(contentsOf: signingBlock)
        try out.write(contentsOf: rewrittenCD)
        try out.write(contentsOf: makeEOCD(cdOffset: at + totalSigBlockSize))
        try out.synchronize()

        progress?(1.0)
        return meta
    }

    // MARK: - X.509 & PKCS#7 Builders

    static func pemEncode(_ der: Data) -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(b64)\n-----END CERTIFICATE-----\n"
    }

    private static func distinguishedName(commonName: String) -> Data {
        DEREncoder.sequence(
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.6"), DEREncoder.printableString("ZZ"))),
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.10"), DEREncoder.utf8String("msh"))),
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.11"), DEREncoder.utf8String("Macmony"))),
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.3"), DEREncoder.utf8String(commonName)))
        )
    }

    private static func randomSerial119Bit() -> Data {
        var bytes = [UInt8](repeating: 0, count: 15)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        bytes[0] = (bytes[0] & 0x3F) | 0x40
        return Data(bytes)
    }

    private static func buildCertificate(
        commonName: String,
        publicKeySPKI: Data,
        isCA: Bool,
        issuerKey: P256.Signing.PrivateKey,
        notBefore: Date,
        notAfter: Date
    ) throws -> Data {
        let yes = DEREncoder.boolean(true)
        let extensions: Data
        if isCA {
            extensions = DEREncoder.sequence(
                DEREncoder.sequence(DEREncoder.oid("2.5.29.19"), yes, DEREncoder.octetString(DEREncoder.sequence(yes))),
                DEREncoder.sequence(DEREncoder.oid("2.5.29.15"), yes, DEREncoder.octetString(DEREncoder.bitString(Data([0x06]), unusedBits: 1)))
            )
        } else {
            extensions = DEREncoder.sequence(
                DEREncoder.sequence(DEREncoder.oid("2.5.29.15"), yes, DEREncoder.octetString(DEREncoder.bitString(Data([0x80]), unusedBits: 7)))
            )
        }

        let tbs = DEREncoder.sequence(
            DEREncoder.tlv(0xA0, DEREncoder.integer(2)), // v3
            DEREncoder.positiveInteger(unsignedBigEndian: randomSerial119Bit()),
            ecdsaWithSHA256Alg,
            distinguishedName(commonName: rootCN),
            DEREncoder.sequence(DEREncoder.time(notBefore), DEREncoder.time(notAfter)),
            distinguishedName(commonName: commonName),
            publicKeySPKI,
            DEREncoder.tlv(0xA3, extensions)
        )

        let sig = try signECDSA(key: issuerKey, payload: tbs)
        return DEREncoder.sequence(tbs, ecdsaWithSHA256Alg, DEREncoder.bitString(sig))
    }

    private static func signECDSA(key: P256.Signing.PrivateKey, payload: Data) throws -> Data {
        do {
            return try key.signature(for: payload).derRepresentation
        } catch {
            throw SideloadError.signingFailed("ECDSA signing failed: \(error.localizedDescription)")
        }
    }

    private static func sha256(_ parts: Data...) -> Data {
        var hasher = SHA256()
        for p in parts {
            hasher.update(data: p)
        }
        return Data(hasher.finalize())
    }

    /// 18-digit positive decimal identifier derived from SHA-256(leafDER || bundleName).
    private static func appIdentifier(keys: SideloadKeys, bundleName: String) -> String {
        let digest = sha256(keys.leafDER, Data(bundleName.utf8))
        return bigEndianDecimalString(digest).prefix(18).description
    }

    /// Converts an unsigned big-endian byte buffer into a decimal string without Foundation BigInt deps.
    private static func bigEndianDecimalString(_ bytes: Data) -> String {
        var digits: [UInt8] = [0]
        for byte in bytes {
            var carry = Int(byte)
            for i in 0..<digits.count {
                let val = Int(digits[i]) * 256 + carry
                digits[i] = UInt8(val % 10)
                carry = val / 10
            }
            while carry > 0 {
                digits.append(UInt8(carry % 10))
                carry /= 10
            }
        }
        return String(digits.reversed().map { Character(UnicodeScalar($0 + 48)) })
    }

    /// Deterministic UUIDv3 matching Java's `UUID.nameUUIDFromBytes(bundle.toByteArray())`.
    private static func nameUUIDFromBytes(_ data: Data) -> String {
        var bytes = Array(Insecure.MD5.hash(data: data))
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let i1 = hex.index(hex.startIndex, offsetBy: 8)
        let i2 = hex.index(i1, offsetBy: 4)
        let i3 = hex.index(i2, offsetBy: 4)
        let i4 = hex.index(i3, offsetBy: 4)
        return "\(hex[..<i1])-\(hex[i1..<i2])-\(hex[i2..<i3])-\(hex[i3..<i4])-\(hex[i4...])"
    }

    private static func buildProfileJSON(keys: SideloadKeys, metadata: HAPMetadata, appIdentifier: String) throws -> Data {
        let profile: [String: Any] = [
            "version-name": "2.0.0",
            "version-code": 2,
            "app-distribution-type": "os_integration",
            "uuid": nameUUIDFromBytes(Data(metadata.bundleName.utf8)),
            "validity": [
                "not-before": 1_577_836_800,
                "not-after": 2_524_608_000,
            ],
            "type": "release",
            "bundle-info": [
                "developer-id": "Macmony",
                "distribution-certificate": keys.leafPEM,
                "bundle-name": metadata.bundleName,
                "apl": "normal",
                "app-feature": "hos_normal_app",
                "app-identifier": appIdentifier,
            ],
            "acls": [
                "allowed-acls": metadata.requestPermissions,
            ],
            "permissions": [
                "restricted-permissions": [String](),
            ],
            "issuer": "macmony",
        ]
        return try JSONSerialization.data(withJSONObject: profile, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func buildPKCS7(keys: SideloadKeys, content: Data, ownerID: String?) throws -> Data {
        func attr(_ oid: String, _ value: Data) -> Data {
            DEREncoder.sequence(DEREncoder.oid(oid), DEREncoder.set(value))
        }

        var attrs: [Data] = [
            attr("1.2.840.113549.1.9.3", idDataOID),
            attr("1.2.840.113549.1.9.5", DEREncoder.time(Date())),
            attr("1.2.840.113549.1.9.4", DEREncoder.octetString(sha256(content))),
        ]
        if let owner = ownerID {
            attrs.append(attr("1.3.6.1.4.1.2011.2.376.1.4.1", DEREncoder.utf8String(owner)))
        }
        let sortedAttrs = DEREncoder.sortDER(attrs)
        let signature = try signECDSA(key: keys.privateKey, payload: DEREncoder.set(sortedAttrs))

        let signerInfo = DEREncoder.sequence(
            DEREncoder.integer(1),
            DEREncoder.sequence(
                distinguishedName(commonName: rootCN),
                DEREncoder.positiveInteger(unsignedBigEndian: keys.leafSerial)
            ),
            sha256Alg,
            DEREncoder.tlv(0xA0, sortedAttrs),
            ecdsaWithSHA256Alg,
            DEREncoder.octetString(signature)
        )

        let encapContentInfo: Data
        if ownerID == nil {
            encapContentInfo = DEREncoder.sequence(idDataOID, DEREncoder.tlv(0xA0, DEREncoder.octetString(content)))
        } else {
            encapContentInfo = DEREncoder.sequence(idDataOID)
        }

        let signedData = DEREncoder.sequence(
            DEREncoder.integer(1),
            DEREncoder.set(sha256Alg),
            encapContentInfo,
            DEREncoder.tlv(0xA0, keys.leafDER),
            DEREncoder.set(signerInfo)
        )

        return DEREncoder.sequence(idSignedDataOID, DEREncoder.tlv(0xA0, signedData))
    }

    // MARK: - fs-verity Merkle Tree & Code Sign Block

    private final class FSVeritySeal {
        private var page = Data(count: 4096)
        private var buffered = 0
        private var level0 = Data()
        private(set) var totalBytes: UInt64 = 0

        func update(_ chunk: Data) {
            totalBytes += UInt64(chunk.count)
            var offset = 0
            while offset < chunk.count {
                let take = min(4096 - buffered, chunk.count - offset)
                page.replaceSubrange(buffered..<(buffered + take), with: chunk[offset..<(offset + take)])
                buffered += take
                offset += take
                if buffered == 4096 {
                    flushPage()
                }
            }
        }

        private func flushPage() {
            if buffered < 4096 {
                page.resetBytes(in: buffered..<4096)
            }
            level0.append(contentsOf: SHA256.hash(data: page))
            buffered = 0
        }

        func finish() -> (tree: Data, root: Data) {
            if buffered > 0 {
                flushPage()
            }
            if totalBytes == 0 {
                return (Data(), Data())
            }
            if totalBytes <= 4096 {
                return (Data(), level0)
            }

            func padToPage(_ d: Data) -> Data {
                let rem = d.count % 4096
                if rem == 0 { return d }
                var out = d
                out.append(Data(count: 4096 - rem))
                return out
            }

            var levels: [Data] = [padToPage(level0)]
            while levels.last!.count > 4096 {
                let prev = levels.last!
                var next = Data()
                next.reserveCapacity((prev.count / 4096) * 32)
                var pos = 0
                while pos < prev.count {
                    next.append(contentsOf: SHA256.hash(data: prev.subdata(in: pos..<(pos + 4096))))
                    pos += 4096
                }
                levels.append(padToPage(next))
            }

            var tree = Data()
            for level in levels.reversed() {
                tree.append(level)
            }
            let root = Data(SHA256.hash(data: levels.last!))
            return (tree, root)
        }
    }

    private static func buildSealedInfo(
        keys: SideloadKeys,
        ownerID: String,
        size: UInt64,
        tree: Data,
        root: Data,
        treeOffset: UInt64
    ) throws -> Data {
        let hasTree: UInt32 = treeOffset > 0 ? 1 : 0

        // 256-byte fs-verity descriptor
        var desc = Data(count: 256)
        desc[0] = 1     // version
        desc[1] = 1     // hash_algorithm = SHA-256
        desc[2] = 12    // log_blocksize = 12 (4096)
        desc[3] = 0     // salt_size
        // bytes 4..7 = sig_size (0)
        for i in 0..<8 {
            desc[8 + i] = UInt8((size >> (i * 8)) & 0xFF)
        }
        let rootCopy = min(root.count, 64)
        if rootCopy > 0 {
            desc.replaceSubrange(16..<(16 + rootCopy), with: root.prefix(rootCopy))
        }
        HAPZipArchive.putU32LE(hasTree, into: &desc, at: 112)
        HAPZipArchive.putU32LE(0, into: &desc, at: 116)
        for i in 0..<8 {
            desc[120 + i] = UInt8((treeOffset >> (i * 8)) & 0xFF)
        }

        let descDigest = Data(SHA256.hash(data: desc))
        var formatted = Data("FSVerity".utf8)
        HAPZipArchive.appendU16LE(1, to: &formatted)
        HAPZipArchive.appendU16LE(32, to: &formatted)
        formatted.append(descDigest)

        let sig = try buildPKCS7(keys: keys, content: formatted, ownerID: ownerID)
        let pad = (4 - (sig.count % 4)) % 4
        let extOffset = 60 + sig.count + pad
        let total = extOffset + Int(hasTree) * 88

        var out = Data(count: total)
        HAPZipArchive.putU32LE(0, into: &out, at: 0)              // saltSize
        HAPZipArchive.putU32LE(UInt32(sig.count), into: &out, at: 4)
        HAPZipArchive.putU32LE(hasTree, into: &out, at: 8)        // flags
        for i in 0..<8 {
            out[12 + i] = UInt8((size >> (i * 8)) & 0xFF)
        }
        HAPZipArchive.putU32LE(hasTree, into: &out, at: 52)       // extensionNum
        HAPZipArchive.putU32LE(UInt32(extOffset), into: &out, at: 56)
        out.replaceSubrange(60..<(60 + sig.count), with: sig)

        if hasTree > 0 {
            HAPZipArchive.putU32LE(1, into: &out, at: extOffset)
            HAPZipArchive.putU32LE(80, into: &out, at: extOffset + 4)
            let treeSize = UInt64(tree.count)
            for i in 0..<8 {
                out[extOffset + 8 + i] = UInt8((treeSize >> (i * 8)) & 0xFF)
                out[extOffset + 16 + i] = UInt8((treeOffset >> (i * 8)) & 0xFF)
            }
            if rootCopy > 0 {
                out.replaceSubrange((extOffset + 24)..<(extOffset + 24 + rootCopy), with: root.prefix(rootCopy))
            }
        }
        return out
    }

    private static func buildCodeSignBlock(
        keys: SideloadKeys,
        ownerID: String,
        fileOffset: UInt64,
        wholeSeal: FSVeritySeal,
        libraries: [(String, FSVeritySeal)]
    ) throws -> Data {
        let head = 32 + 3 * 12 // 68 bytes
        let gap = Int((4096 - ((fileOffset + UInt64(head)) % 4096)) % 4096)
        let (wholeTree, wholeRoot) = wholeSeal.finish()

        var wholeSeg = Data()
        HAPZipArchive.appendU32LE(0xC1B5_CC66, to: &wholeSeg)
        wholeSeg.append(try buildSealedInfo(
            keys: keys,
            ownerID: ownerID,
            size: wholeSeal.totalBytes,
            tree: wholeTree,
            root: wholeRoot,
            treeOffset: fileOffset + UInt64(head + gap)
        ))

        let libNameDatas = libraries.map { Data($0.0.utf8) }
        var libInfos: [Data] = []
        libInfos.reserveCapacity(libraries.count)
        for (_, seal) in libraries {
            let (_, root) = seal.finish()
            libInfos.append(try buildSealedInfo(
                keys: keys,
                ownerID: ownerID,
                size: seal.totalBytes,
                tree: Data(),
                root: root,
                treeOffset: 0
            ))
        }

        let nameBytesTotal = libNameDatas.reduce(0) { $0 + $1.count }
        let base = 12 + 16 * libNameDatas.count
        let infoStart = base + ((nameBytesTotal + 3) / 4) * 4
        let nativeSize = infoStart + libInfos.reduce(0) { $0 + $1.count }

        var nativeSeg = Data(count: nativeSize)
        HAPZipArchive.putU32LE(0x0ED2_E720, into: &nativeSeg, at: 0)
        HAPZipArchive.putU32LE(UInt32(nativeSize), into: &nativeSeg, at: 4)
        HAPZipArchive.putU32LE(UInt32(libNameDatas.count), into: &nativeSeg, at: 8)
        var nameOff = base
        var infoOff = infoStart
        for i in 0..<libNameDatas.count {
            let entryPos = 12 + i * 16
            HAPZipArchive.putU32LE(UInt32(nameOff), into: &nativeSeg, at: entryPos)
            HAPZipArchive.putU32LE(UInt32(libNameDatas[i].count), into: &nativeSeg, at: entryPos + 4)
            HAPZipArchive.putU32LE(UInt32(infoOff), into: &nativeSeg, at: entryPos + 8)
            HAPZipArchive.putU32LE(UInt32(libInfos[i].count), into: &nativeSeg, at: entryPos + 12)
            nativeSeg.replaceSubrange(nameOff..<(nameOff + libNameDatas[i].count), with: libNameDatas[i])
            nativeSeg.replaceSubrange(infoOff..<(infoOff + libInfos[i].count), with: libInfos[i])
            nameOff += libNameDatas[i].count
            infoOff += libInfos[i].count
        }

        let segStart = head + gap + wholeTree.count
        let totalCap = segStart + 64 + wholeSeg.count + nativeSeg.count
        var out = Data(count: totalCap)

        // Header (32 bytes): magic = 0xE046C8C65389FCCD (-0x1fb93739ac760333)
        let magic: UInt64 = 0xE046_C8C6_5389_FCCD
        for i in 0..<8 {
            out[i] = UInt8((magic >> (i * 8)) & 0xFF)
        }
        HAPZipArchive.putU32LE(1, into: &out, at: 8)                           // version
        HAPZipArchive.putU32LE(UInt32(totalCap), into: &out, at: 12)           // blockSize
        HAPZipArchive.putU32LE(3, into: &out, at: 16)                          // segmentNum
        HAPZipArchive.putU32LE(libNameDatas.isEmpty ? 1 : 3, into: &out, at: 20) // flags

        // Segment headers (3 * 12 bytes at offset 32)
        let segSizes = [64, wholeSeg.count, nativeSeg.count]
        var cursor = segStart
        for (idx, segLen) in segSizes.enumerated() {
            let pos = 32 + idx * 12
            HAPZipArchive.putU32LE(UInt32(idx + 1), into: &out, at: pos)
            HAPZipArchive.putU32LE(UInt32(cursor), into: &out, at: pos + 4)
            HAPZipArchive.putU32LE(UInt32(segLen), into: &out, at: pos + 8)
            cursor += segLen
        }

        // Merkle tree
        if !wholeTree.isEmpty {
            out.replaceSubrange((head + gap)..<(head + gap + wholeTree.count), with: wholeTree)
        }

        // Segment 1: fs-verity info (64 bytes)
        HAPZipArchive.putU32LE(0x1E38_31AB, into: &out, at: segStart)
        out[segStart + 4] = 1   // version
        out[segStart + 5] = 1   // hash_alg SHA-256
        out[segStart + 6] = 12  // log2(4096)

        // Segment 2: HAP whole-code signature
        out.replaceSubrange((segStart + 64)..<(segStart + 64 + wholeSeg.count), with: wholeSeg)
        // Segment 3: Native library signatures
        out.replaceSubrange((segStart + 64 + wholeSeg.count)..<totalCap, with: nativeSeg)

        return out
    }
}
