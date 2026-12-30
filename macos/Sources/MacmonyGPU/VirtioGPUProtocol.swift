import Foundation

/// Virtio-GPU 1.3 specification constants, feature flags, and wire structures (little-endian).
public enum VirtioGPUWire {
    /// Virtio PCI device ID for GPU (`VIRTIO_ID_GPU`).
    public static let deviceID: UInt16 = 16
    /// PCI display controller class (`0x03`) / other display controller subclass (`0x80`).
    public static let pciClassID: UInt8 = 0x03
    public static let pciSubclassID: UInt8 = 0x80
    /// Control queue (`0`) + cursor queue (`1`).
    public static let queueCount: UInt16 = 2
    public static let controlQueueIndex: UInt16 = 0
    public static let cursorQueueIndex: UInt16 = 1

    /// Shared memory region ID for host-visible blob mappings (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE = 1`).
    public static let shmRegionIDHostVisible: UInt8 = 1
    /// Default host-visible BAR size (1 GiB).
    public static let defaultSharedMemoryBytes: UInt64 = 1024 * 1024 * 1024

    /// Feature bits in `subset0` (bits 0..31).
    public static let featureVirgl: UInt32 = 1 << 0
    public static let featureEDID: UInt32 = 1 << 1
    public static let featureResourceUUID: UInt32 = 1 << 2
    public static let featureResourceBlob: UInt32 = 1 << 3
    public static let featureContextInit: UInt32 = 1 << 4

    /// Control header flags.
    public static let flagFence: UInt32 = 1 << 0
    public static let flagInfoRingIdx: UInt32 = 1 << 1

    /// Blob memory types.
    public static let blobMemGuest: UInt32 = 0x0001
    public static let blobMemHost3D: UInt32 = 0x0002
    public static let blobMemHost3DGuest: UInt32 = 0x0003

    /// Blob flags.
    public static let blobFlagUseMappable: UInt32 = 1 << 0
    public static let blobFlagUseShareable: UInt32 = 1 << 1
    public static let blobFlagUseCrossDevice: UInt32 = 1 << 2

    /// `VIRTIO_GPU_RESP_OK_MAP_INFO` cache attributes.
    /// `0x01` (`MAP_CACHE_CACHED`) maps guest pages as ARM64 `MT_NORMAL` (coherent, unaligned/atomic safe).
    public static let mapCacheCached: UInt32 = 0x01
    public static let mapCacheUncached: UInt32 = 0x02
    public static let mapCacheWriteCombine: UInt32 = 0x03

    /// Maximum Virtio-GPU scanouts in `GET_DISPLAY_INFO`.
    public static let maxScanouts = 16
    /// Size of `virtio_gpu_config` device-specific PCI configuration space.
    public static let deviceConfigSize = 16
    /// Size of `virtio_gpu_ctrl_hdr`.
    public static let ctrlHeaderSize = 24
    /// Size of `virtio_gpu_mem_entry`.
    public static let memEntrySize = 16
    /// Maximum sane `nr_entries` accepted in a single guest command to guard against corrupt descriptors.
    public static let maxMemEntries: UInt32 = 65536
    /// Maximum sane `SUBMIT_3D` command buffer size (16 MiB).
    public static let maxSubmit3DBytes: UInt32 = 16 * 1024 * 1024
}

/// Virtio-GPU control command and response type codes.
public enum VirtioGPUCtrlType: UInt32, Sendable, Equatable {
    // 2D commands
    case cmdGetDisplayInfo = 0x0100
    case cmdResourceCreate2D = 0x0101
    case cmdResourceUnref = 0x0102
    case cmdSetScanout = 0x0103
    case cmdResourceFlush = 0x0104
    case cmdTransferToHost2D = 0x0105
    case cmdResourceAttachBacking = 0x0106
    case cmdResourceDetachBacking = 0x0107
    case cmdGetCapsetInfo = 0x0108
    case cmdGetCapset = 0x0109
    case cmdGetEDID = 0x010A
    case cmdResourceAssignUUID = 0x010B
    case cmdResourceCreateBlob = 0x010C
    case cmdSetScanoutBlob = 0x010D

    // 3D commands
    case cmdCtxCreate = 0x0200
    case cmdCtxDestroy = 0x0201
    case cmdCtxAttachResource = 0x0202
    case cmdCtxDetachResource = 0x0203
    case cmdResourceCreate3D = 0x0204
    case cmdTransferToHost3D = 0x0205
    case cmdTransferFromHost3D = 0x0206
    case cmdSubmit3D = 0x0207
    case cmdResourceMapBlob = 0x0208
    case cmdResourceUnmapBlob = 0x0209

    // Cursor commands
    case cmdUpdateCursor = 0x0300
    case cmdMoveCursor = 0x0301

    // Success responses
    case respOkNoData = 0x1100
    case respOkDisplayInfo = 0x1101
    case respOkCapsetInfo = 0x1102
    case respOkCapset = 0x1103
    case respOkEDID = 0x1104
    case respOkResourceUUID = 0x1105
    case respOkMapInfo = 0x1106

    // Error responses
    case respErrUnspec = 0x1200
    case respErrOutOfMemory = 0x1201
    case respErrInvalidScanoutID = 0x1202
    case respErrInvalidResourceID = 0x1203
    case respErrInvalidContextID = 0x1204
    case respErrInvalidParameter = 0x1205
}

/// 16-byte Virtio-GPU device-specific PCI configuration (`struct virtio_gpu_config`).
public struct VirtioGPUDeviceConfig: Sendable, Equatable {
    public var eventsRead: UInt32
    public var eventsClear: UInt32
    public var numScanouts: UInt32
    public var numCapsets: UInt32

    public init(eventsRead: UInt32 = 0, eventsClear: UInt32 = 0, numScanouts: UInt32 = 1, numCapsets: UInt32 = 0) {
        self.eventsRead = eventsRead
        self.eventsClear = eventsClear
        self.numScanouts = numScanouts
        self.numCapsets = numCapsets
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(VirtioGPUWire.deviceConfigSize)
        d.appendLE(eventsRead)
        d.appendLE(eventsClear)
        d.appendLE(numScanouts)
        d.appendLE(numCapsets)
        return d
    }
}

/// 24-byte `struct virtio_gpu_ctrl_hdr`.
public struct VirtioGPUCtrlHeader: Sendable, Equatable {
    public var type: UInt32
    public var flags: UInt32
    public var fenceID: UInt64
    public var ctxID: UInt32
    public var ringIdx: UInt8

    public init(type: UInt32, flags: UInt32 = 0, fenceID: UInt64 = 0, ctxID: UInt32 = 0, ringIdx: UInt8 = 0) {
        self.type = type
        self.flags = flags
        self.fenceID = fenceID
        self.ctxID = ctxID
        self.ringIdx = ringIdx
    }

    public var hasFence: Bool { (flags & VirtioGPUWire.flagFence) != 0 }
    public var hasRingIdx: Bool { (flags & VirtioGPUWire.flagInfoRingIdx) != 0 }

    public static func decode(from data: Data, at offset: Int = 0) -> VirtioGPUCtrlHeader? {
        guard data.count >= offset + VirtioGPUWire.ctrlHeaderSize else { return nil }
        return VirtioGPUCtrlHeader(
            type: data.readLEUInt32(at: offset + 0),
            flags: data.readLEUInt32(at: offset + 4),
            fenceID: data.readLEUInt64(at: offset + 8),
            ctxID: data.readLEUInt32(at: offset + 16),
            ringIdx: data[data.startIndex.advanced(by: offset + 20)]
        )
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(VirtioGPUWire.ctrlHeaderSize)
        d.appendLE(type)
        d.appendLE(flags)
        d.appendLE(fenceID)
        d.appendLE(ctxID)
        d.append(ringIdx)
        d.append(contentsOf: [0, 0, 0])
        return d
    }

    /// Builds a response header echoing fence metadata when requested.
    public func makeResponse(type respType: VirtioGPUCtrlType) -> VirtioGPUCtrlHeader {
        if hasFence {
            return VirtioGPUCtrlHeader(
                type: respType.rawValue,
                flags: flags & (VirtioGPUWire.flagFence | VirtioGPUWire.flagInfoRingIdx),
                fenceID: fenceID,
                ctxID: hasRingIdx ? ctxID : 0,
                ringIdx: hasRingIdx ? ringIdx : 0
            )
        }
        return VirtioGPUCtrlHeader(type: respType.rawValue)
    }
}

public struct VirtioGPURect: Sendable, Equatable {
    public var x: UInt32
    public var y: UInt32
    public var width: UInt32
    public var height: UInt32

    public init(x: UInt32 = 0, y: UInt32 = 0, width: UInt32 = 0, height: UInt32 = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static func decode(from data: Data, at offset: Int) -> VirtioGPURect? {
        guard data.count >= offset + 16 else { return nil }
        return VirtioGPURect(
            x: data.readLEUInt32(at: offset + 0),
            y: data.readLEUInt32(at: offset + 4),
            width: data.readLEUInt32(at: offset + 8),
            height: data.readLEUInt32(at: offset + 12)
        )
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(16)
        d.appendLE(x)
        d.appendLE(y)
        d.appendLE(width)
        d.appendLE(height)
        return d
    }
}

public struct VirtioGPUBox: Sendable, Equatable {
    public var x: UInt32
    public var y: UInt32
    public var z: UInt32
    public var width: UInt32
    public var height: UInt32
    public var depth: UInt32

    public init(x: UInt32, y: UInt32, z: UInt32, width: UInt32, height: UInt32, depth: UInt32) {
        self.x = x
        self.y = y
        self.z = z
        self.width = width
        self.height = height
        self.depth = depth
    }

    public static func decode(from data: Data, at offset: Int) -> VirtioGPUBox? {
        guard data.count >= offset + 24 else { return nil }
        return VirtioGPUBox(
            x: data.readLEUInt32(at: offset + 0),
            y: data.readLEUInt32(at: offset + 4),
            z: data.readLEUInt32(at: offset + 8),
            width: data.readLEUInt32(at: offset + 12),
            height: data.readLEUInt32(at: offset + 16),
            depth: data.readLEUInt32(at: offset + 20)
        )
    }
}

public struct VirtioGPUMemEntry: Sendable, Equatable {
    public var address: UInt64
    public var length: UInt32

    public init(address: UInt64, length: UInt32) {
        self.address = address
        self.length = length
    }

    public static func decodeArray(from data: Data, count: Int, at offset: Int = 0) -> [VirtioGPUMemEntry]? {
        guard count >= 0, data.count >= offset + count * VirtioGPUWire.memEntrySize else { return nil }
        var entries: [VirtioGPUMemEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let base = offset + i * VirtioGPUWire.memEntrySize
            entries.append(VirtioGPUMemEntry(
                address: data.readLEUInt64(at: base),
                length: data.readLEUInt32(at: base + 8)
            ))
        }
        return entries
    }
}

/// Builds a valid 128-byte VESA EDID 1.4 block for a virtual scanout mode.
public enum VirtioGPUEDIDBuilder {
    public static func buildEDID128(width: UInt32, height: UInt32, refreshHz: UInt32 = 60) -> Data {
        let w = max(640, min(width, 4095))
        let h = max(480, min(height, 4095))
        let hz = max(30, min(refreshHz, 120))

        var edid = [UInt8](repeating: 0, count: 128)
        // Header (0..7)
        let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        for i in 0..<8 { edid[i] = header[i] }

        // Manufacturer ID "MCM" (encoded 5-bit ASCII: M=13, C=3, M=13)
        let mfg: UInt16 = (13 << 10) | (3 << 5) | 13
        edid[8] = UInt8((mfg >> 8) & 0xFF)
        edid[9] = UInt8(mfg & 0xFF)
        edid[10] = 0x01; edid[11] = 0x00 // Product code
        edid[16] = 1; edid[17] = 36      // Week 1, year 2026
        edid[18] = 1; edid[19] = 4       // EDID 1.4
        edid[20] = 0xA5                  // Digital, 8-bit, DisplayPort
        edid[21] = 30; edid[22] = 19     // Physical size ~30x19 cm
        edid[23] = 120                   // Gamma 2.2
        edid[24] = 0x06                  // RGB 4:4:4, preferred timing in DTD 1

        // Standard sRGB chromaticity coordinates
        edid[25] = 0xEE; edid[26] = 0x91
        edid[27] = 0xA3; edid[28] = 0x54; edid[29] = 0x4C; edid[30] = 0x99
        edid[31] = 0x26; edid[32] = 0x0F; edid[33] = 0x50; edid[34] = 0x54

        // Standard timings unused -> 0x01 0x01
        for i in stride(from: 38, to: 54, by: 2) {
            edid[i] = 0x01
            edid[i + 1] = 0x01
        }

        // Detailed Timing Descriptor 1 (bytes 54..71)
        let hBlank: UInt32 = 160
        let vBlank: UInt32 = 35
        let hFrontPorch: UInt32 = 48
        let hSyncPulse: UInt32 = 32
        let vFrontPorch: UInt32 = 3
        let vSyncPulse: UInt32 = 6
        let pixelClock10kHz = UInt32(min(UInt64(UInt16.max), (UInt64(w + hBlank) * UInt64(h + vBlank) * UInt64(hz)) / 10_000))

        edid[54] = UInt8(pixelClock10kHz & 0xFF)
        edid[55] = UInt8((pixelClock10kHz >> 8) & 0xFF)
        edid[56] = UInt8(w & 0xFF)
        edid[57] = UInt8(hBlank & 0xFF)
        edid[58] = UInt8(((w >> 8) & 0x0F) << 4 | ((hBlank >> 8) & 0x0F))
        edid[59] = UInt8(h & 0xFF)
        edid[60] = UInt8(vBlank & 0xFF)
        edid[61] = UInt8(((h >> 8) & 0x0F) << 4 | ((vBlank >> 8) & 0x0F))
        edid[62] = UInt8(hFrontPorch & 0xFF)
        edid[63] = UInt8(hSyncPulse & 0xFF)
        edid[64] = UInt8(((vFrontPorch & 0x0F) << 4) | (vSyncPulse & 0x0F))
        edid[65] = UInt8(
            (((hFrontPorch >> 8) & 0x03) << 6)
            | (((hSyncPulse >> 8) & 0x03) << 4)
            | (((vFrontPorch >> 4) & 0x03) << 2)
            | ((vSyncPulse >> 4) & 0x03)
        )
        edid[66] = 0x2C; edid[67] = 0xBE; edid[68] = 0x10 // Physical mm ~300x190
        edid[71] = 0x1E // Non-interlaced, digital separate sync +H/+V

        // Descriptor 2: Monitor name "Macmony"
        edid[72] = 0; edid[73] = 0; edid[74] = 0; edid[75] = 0xFC; edid[76] = 0
        let nameBytes = Array("Macmony\n     ".utf8.prefix(13))
        for (idx, b) in nameBytes.enumerated() { edid[77 + idx] = b }

        // Descriptors 3 & 4: dummy (0x10)
        edid[93] = 0x10
        edid[111] = 0x10

        // Checksum byte 127 so sum(edid[0...127]) mod 256 == 0
        var sum: UInt32 = 0
        for i in 0..<127 { sum += UInt32(edid[i]) }
        edid[127] = UInt8((256 - (sum & 0xFF)) & 0xFF)
        return Data(edid)
    }
}

// MARK: - Little-Endian Data Helpers

extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readLEUInt32(at offset: Int) -> UInt32 {
        let base = startIndex.advanced(by: offset)
        return UInt32(self[base])
            | (UInt32(self[base + 1]) << 8)
            | (UInt32(self[base + 2]) << 16)
            | (UInt32(self[base + 3]) << 24)
    }

    func readLEUInt64(at offset: Int) -> UInt64 {
        let lo = UInt64(readLEUInt32(at: offset))
        let hi = UInt64(readLEUInt32(at: offset + 4))
        return lo | (hi << 32)
    }
}
