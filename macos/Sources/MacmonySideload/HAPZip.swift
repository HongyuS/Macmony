import Compression
import Foundation

/// Low-level ZIP archive reader used for HarmonyOS `.hap`, `.hsp`, and `.app` packages.
/// Supports raw-deflate decompression via macOS `Compression` (`COMPRESSION_ZLIB`),
/// HAP signature block detection, and 4 KB page-aligned rewriting.
final class HAPZipArchive {
    struct Entry {
        let nameData: Data
        let name: String
        let cdHeader: Data       // 46-byte central directory fixed header
        let dataOffset: UInt64   // file offset where entry payload begins
        let packedSize: UInt64
        let unpackedSize: UInt64
        let method: UInt16

        /// Entries mapped directly from the HAP into guest memory must begin on a 4 KB page boundary.
        var isCode: Bool {
            method == 0 && (
                name.hasPrefix("libs/") ||
                name.hasSuffix(".so") ||
                name.hasSuffix(".abc") ||
                name.hasSuffix(".an") ||
                name.contains(".so.")
            )
        }
    }

    static let hapSigBlockMagicV3 = Data("<hap sign block>".utf8)
    static let hapSigBlockMagicV2 = Data("HAP Sig Block 42".utf8)

    let fileURL: URL
    let fileHandle: FileHandle
    let fileSize: UInt64
    let entries: [Entry]
    let centralDirectoryOffset: UInt64

    init(url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SideloadError.fileNotFound(url.path)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let sizeNumber = attrs[.size] as? NSNumber else {
            throw SideloadError.invalidArchive("Cannot determine file size for \(url.lastPathComponent)")
        }
        let size = sizeNumber.uint64Value
        guard size >= 22 else {
            throw SideloadError.invalidArchive("File too small to be a ZIP/HAP archive")
        }

        let handle = try FileHandle(forReadingFrom: url)
        do {
            self.fileURL = url
            self.fileHandle = handle
            self.fileSize = size

            let tailLen = Int(min(size, 65557))
            let tailStart = size - UInt64(tailLen)
            let tail = try Self.readExact(handle: handle, offset: tailStart, count: tailLen)

            var eocdPos: Int? = nil
            for pos in stride(from: tailLen - 22, through: 0, by: -1) {
                if Self.u32LE(tail, pos) == 0x06054B50 {
                    let commentLen = Int(Self.u16LE(tail, pos + 20))
                    if commentLen == tailLen - 22 - pos {
                        eocdPos = pos
                        break
                    }
                }
            }
            guard let eocd = eocdPos else {
                throw SideloadError.invalidArchive("Missing ZIP End of Central Directory record")
            }

            let count = Int(Self.u16LE(tail, eocd + 10))
            let cdSize = UInt64(Self.u32LE(tail, eocd + 12))
            let cdOffset = UInt64(Self.u32LE(tail, eocd + 16))
            let eocdFileOffset = tailStart + UInt64(eocd)

            if count == 0xFFFF || cdOffset + cdSize != eocdFileOffset || cdSize > (1 << 26) {
                throw SideloadError.invalidArchive("Corrupt or unsupported ZIP64 Central Directory")
            }

            self.centralDirectoryOffset = cdOffset
            let cd = try Self.readExact(handle: handle, offset: cdOffset, count: Int(cdSize))

            var parsed: [Entry] = []
            parsed.reserveCapacity(count)
            var p = 0
            for _ in 0..<count {
                guard p + 46 <= cd.count, Self.u32LE(cd, p) == 0x02014B50 else {
                    throw SideloadError.invalidArchive("Invalid Central Directory entry signature")
                }
                let flags = Self.u16LE(cd, p + 8)
                if (flags & 1) != 0 {
                    throw SideloadError.unsupportedPackage("Encrypted HAP entries are not supported")
                }
                let method = Self.u16LE(cd, p + 10)
                let packed = UInt64(Self.u32LE(cd, p + 20))
                let unpacked = UInt64(Self.u32LE(cd, p + 24))
                let nameLen = Int(Self.u16LE(cd, p + 28))
                let extraLen = Int(Self.u16LE(cd, p + 30))
                let commentLen = Int(Self.u16LE(cd, p + 32))
                let localHeaderOffset = UInt64(Self.u32LE(cd, p + 42))

                let next = p + 46 + nameLen + extraLen + commentLen
                guard next <= cd.count, localHeaderOffset + 30 <= cdOffset else {
                    throw SideloadError.invalidArchive("Central Directory entry out of bounds")
                }

                let localHeader = try Self.readExact(handle: handle, offset: localHeaderOffset, count: 30)
                guard Self.u32LE(localHeader, 0) == 0x04034B50 else {
                    throw SideloadError.invalidArchive("Invalid Local File Header signature")
                }
                let localNameLen = UInt64(Self.u16LE(localHeader, 26))
                let localExtraLen = UInt64(Self.u16LE(localHeader, 28))
                let dataOffset = localHeaderOffset + 30 + localNameLen + localExtraLen
                guard dataOffset + packed <= cdOffset else {
                    throw SideloadError.invalidArchive("ZIP entry payload exceeds Central Directory")
                }

                let nameData = cd.subdata(in: (p + 46)..<(p + 46 + nameLen))
                let name = String(decoding: nameData, as: UTF8.self)
                let cdHeader = cd.subdata(in: p..<(p + 46))
                parsed.append(Entry(
                    nameData: nameData,
                    name: name,
                    cdHeader: cdHeader,
                    dataOffset: dataOffset,
                    packedSize: packed,
                    unpackedSize: unpacked,
                    method: method
                ))
                p = next
            }
            self.entries = parsed
        } catch {
            try? handle.close()
            throw error
        }
    }

    deinit {
        try? fileHandle.close()
    }

    /// Checks whether a HarmonyOS HAP signature block precedes the ZIP Central Directory.
    var hasHAPSignatureBlock: Bool {
        guard centralDirectoryOffset >= 32 else { return false }
        guard let magic = try? Self.readExact(
            handle: fileHandle,
            offset: centralDirectoryOffset - 20,
            count: 16
        ) else {
            return false
        }
        return magic == Self.hapSigBlockMagicV3 || magic == Self.hapSigBlockMagicV2
    }

    func readRawBytes(at offset: UInt64, count: Int) throws -> Data {
        try Self.readExact(handle: fileHandle, offset: offset, count: count)
    }

    /// Reads an entry's full decompressed content into memory (bounded by `maxBytes`).
    func readEntryData(named name: String, maxBytes: Int = 16 * 1024 * 1024) throws -> Data? {
        guard let entry = entries.first(where: { $0.name == name }) else { return nil }
        guard entry.packedSize <= UInt64(maxBytes) else {
            throw SideloadError.invalidArchive("Entry \(name) exceeds \(maxBytes) bytes")
        }
        var output = Data()
        output.reserveCapacity(Int(min(entry.unpackedSize, UInt64(maxBytes))))
        try streamUnpacked(entry) { chunk in
            if output.count + chunk.count > maxBytes {
                throw SideloadError.invalidArchive("Decompressed entry \(name) exceeds \(maxBytes) bytes")
            }
            output.append(chunk)
        }
        return output
    }

    func readEntryUTF8(named name: String) throws -> String? {
        guard let data = try readEntryData(named: name) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Streams an entry's decompressed bytes (STORED or raw DEFLATE) in 64 KiB chunks.
    func streamUnpacked(_ entry: Entry, consumer: (Data) throws -> Void) throws {
        if entry.packedSize == 0 {
            return
        }
        try fileHandle.seek(toOffset: entry.dataOffset)

        if entry.method == 0 {
            var remaining = entry.packedSize
            while remaining > 0 {
                let toRead = Int(min(remaining, 65536))
                let chunk = try Self.readUpTo(handle: fileHandle, count: toRead)
                guard chunk.count == toRead else {
                    throw SideloadError.invalidArchive("Unexpected EOF reading \(entry.name)")
                }
                try consumer(chunk)
                remaining -= UInt64(chunk.count)
            }
            return
        }

        guard entry.method == 8 else {
            throw SideloadError.unsupportedPackage("Unsupported ZIP compression method \(entry.method) for \(entry.name)")
        }

        let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyPtr.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummyPtr,
            dst_size: 0,
            src_ptr: UnsafePointer(dummyPtr),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw SideloadError.invalidArchive("Failed to initialize deflate decoder for \(entry.name)")
        }
        defer { compression_stream_destroy(&stream) }

        let outCap = 65536
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
        defer { outBuf.deallocate() }

        var remaining = entry.packedSize
        var done = false
        while !done {
            let chunk: Data
            if remaining > 0 {
                let toRead = Int(min(remaining, 65536))
                chunk = try Self.readUpTo(handle: fileHandle, count: toRead)
                guard chunk.count == toRead else {
                    throw SideloadError.invalidArchive("Unexpected EOF inflating \(entry.name)")
                }
                remaining -= UInt64(chunk.count)
            } else {
                chunk = Data()
            }

            let flags: Int32 = (remaining == 0) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try chunk.withUnsafeBytes { rawBuf in
                let base = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummyPtr)
                stream.src_ptr = base
                stream.src_size = chunk.count

                while true {
                    stream.dst_ptr = outBuf
                    stream.dst_size = outCap
                    let status = compression_stream_process(&stream, flags)
                    let produced = outCap - stream.dst_size
                    if produced > 0 {
                        try consumer(Data(bytes: outBuf, count: produced))
                    }
                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if stream.src_size == 0 && produced == 0 {
                            return
                        }
                        if stream.src_size == 0 && flags == 0 {
                            return
                        }
                    case COMPRESSION_STATUS_END:
                        done = true
                        return
                    default:
                        throw SideloadError.invalidArchive("Deflate stream corrupted in \(entry.name)")
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    static func readExact(handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let data = try readUpTo(handle: handle, count: count)
        guard data.count == count else {
            throw SideloadError.invalidArchive("Unexpected EOF at offset \(offset) (wanted \(count), got \(data.count))")
        }
        return data
    }

    static func readUpTo(handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var accumulated = Data()
        accumulated.reserveCapacity(count)
        while accumulated.count < count {
            guard let piece = try handle.read(upToCount: count - accumulated.count), !piece.isEmpty else {
                break
            }
            accumulated.append(piece)
        }
        return accumulated
    }

    static func u16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    static func u32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    static func putU16LE(_ value: UInt16, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    static func putU32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    static func appendU16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    static func appendU32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    static func appendU64LE(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 0, through: 56, by: 8) {
            data.append(UInt8((value >> shift) & 0xFF))
        }
    }
}
