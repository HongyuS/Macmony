import Foundation

/// Minimal ASN.1 DER encoder for X.509 v3 certificates and PKCS#7 / CMS SignedData
/// structures used in OpenHarmony / HarmonyOS HAP v3 signing blocks.
enum DEREncoder {
    static func tlv(_ tag: UInt8, _ parts: [Data]) -> Data {
        let totalLen = parts.reduce(0) { $0 + $1.count }
        var out = Data()
        out.reserveCapacity(1 + 5 + totalLen)
        out.append(tag)
        if totalLen < 128 {
            out.append(UInt8(totalLen))
        } else {
            var lenBytes: [UInt8] = []
            var rem = totalLen
            while rem > 0 {
                lenBytes.insert(UInt8(rem & 0xFF), at: 0)
                rem >>= 8
            }
            out.append(UInt8(0x80 | lenBytes.count))
            out.append(contentsOf: lenBytes)
        }
        for part in parts {
            out.append(part)
        }
        return out
    }

    static func tlv(_ tag: UInt8, _ parts: Data...) -> Data {
        tlv(tag, parts)
    }

    static func sequence(_ parts: Data...) -> Data {
        tlv(0x30, parts)
    }

    static func sequence(_ parts: [Data]) -> Data {
        tlv(0x30, parts)
    }

    static func set(_ parts: Data...) -> Data {
        tlv(0x31, parts)
    }

    static func set(_ parts: [Data]) -> Data {
        tlv(0x31, parts)
    }

    static func null() -> Data {
        tlv(0x05)
    }

    static func boolean(_ value: Bool) -> Data {
        tlv(0x01, Data([value ? 0xFF : 0x00]))
    }

    static func integer(_ value: Int) -> Data {
        precondition(value >= 0, "DEREncoder.integer(Int) expects non-negative value")
        if value == 0 {
            return tlv(0x02, Data([0x00]))
        }
        var bytes: [UInt8] = []
        var rem = value
        while rem > 0 {
            bytes.insert(UInt8(rem & 0xFF), at: 0)
            rem >>= 8
        }
        if (bytes[0] & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return tlv(0x02, Data(bytes))
    }

    /// Encodes a positive unsigned big-endian integer (strips leading zeroes and
    /// prepends 0x00 if the MSB is set so ASN.1 interprets it as positive).
    static func positiveInteger(unsignedBigEndian raw: Data) -> Data {
        let trimmed = raw.drop(while: { $0 == 0 })
        guard !trimmed.isEmpty else {
            return tlv(0x02, Data([0x00]))
        }
        var body = Data()
        if (trimmed.first! & 0x80) != 0 {
            body.append(0x00)
        }
        body.append(contentsOf: trimmed)
        return tlv(0x02, body)
    }

    static func bitString(_ bytes: Data, unusedBits: UInt8 = 0) -> Data {
        var body = Data([unusedBits])
        body.append(bytes)
        return tlv(0x03, body)
    }

    static func octetString(_ bytes: Data) -> Data {
        tlv(0x04, bytes)
    }

    static func oid(_ dotted: String) -> Data {
        let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
        precondition(arcs.count >= 2, "Invalid OID: \(dotted)")
        var out = Data()
        func encodeBase128(_ value: UInt64) {
            if value == 0 {
                out.append(0)
                return
            }
            var chunks: [UInt8] = []
            var v = value
            while v > 0 {
                chunks.insert(UInt8(v & 0x7F), at: 0)
                v >>= 7
            }
            for i in 0..<chunks.count {
                let byte = (i + 1 < chunks.count) ? (chunks[i] | 0x80) : chunks[i]
                out.append(byte)
            }
        }
        encodeBase128(arcs[0] * 40 + arcs[1])
        for arc in arcs.dropFirst(2) {
            encodeBase128(arc)
        }
        return tlv(0x06, out)
    }

    static func utf8String(_ string: String) -> Data {
        tlv(0x0C, Data(string.utf8))
    }

    static func printableString(_ string: String) -> Data {
        tlv(0x13, Data(string.utf8))
    }

    static func time(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let year = calendar.component(.year, from: date)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if year < 2050 {
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Data(formatter.string(from: date).utf8))
        } else {
            formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            return tlv(0x18, Data(formatter.string(from: date).utf8))
        }
    }

    /// DER SET OF ordering: lexicographical comparison of unsigned encoded bytes.
    static func sortDER(_ elements: [Data]) -> [Data] {
        elements.sorted { lhs, rhs in
            let count = min(lhs.count, rhs.count)
            for i in 0..<count {
                if lhs[i] != rhs[i] {
                    return lhs[i] < rhs[i]
                }
            }
            return lhs.count < rhs.count
        }
    }

    /// Parses the serial number bytes from a DER-encoded X.509 certificate.
    static func extractCertificateSerial(from certDER: Data) throws -> Data {
        var idx = 0
        func readTLV() throws -> (tag: UInt8, contentStart: Int, contentLen: Int, next: Int) {
            guard idx < certDER.count else {
                throw SideloadError.signingFailed("Truncated DER certificate")
            }
            let tag = certDER[idx]
            idx += 1
            guard idx < certDER.count else {
                throw SideloadError.signingFailed("Truncated DER length")
            }
            let first = certDER[idx]
            idx += 1
            let length: Int
            if (first & 0x80) == 0 {
                length = Int(first)
            } else {
                let count = Int(first & 0x7F)
                guard count > 0, count <= 4, idx + count <= certDER.count else {
                    throw SideloadError.signingFailed("Invalid DER length encoding")
                }
                var val = 0
                for _ in 0..<count {
                    val = (val << 8) | Int(certDER[idx])
                    idx += 1
                }
                length = val
            }
            guard idx + length <= certDER.count else {
                throw SideloadError.signingFailed("DER element exceeds buffer")
            }
            let start = idx
            return (tag, start, length, start + length)
        }

        // Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { [0] version, serialNumber INTEGER, ... }, ... }
        let outer = try readTLV()
        guard outer.tag == 0x30 else { throw SideloadError.signingFailed("Expected Certificate SEQUENCE") }
        idx = outer.contentStart
        let tbs = try readTLV()
        guard tbs.tag == 0x30 else { throw SideloadError.signingFailed("Expected TBSCertificate SEQUENCE") }
        idx = tbs.contentStart
        var field = try readTLV()
        if field.tag == 0xA0 {
            idx = field.next
            field = try readTLV()
        }
        guard field.tag == 0x02, field.contentLen > 0 else {
            throw SideloadError.signingFailed("Expected INTEGER serialNumber in certificate")
        }
        return certDER.subdata(in: field.contentStart..<(field.contentStart + field.contentLen))
    }
}
