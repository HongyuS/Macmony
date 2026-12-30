import Foundation

/// Binary wire protocol constants and structs for the guest-to-host AF_VSOCK
/// hardware video decoder bridge (`drivers/video/vsock_video.h`).
public enum VideoWire {
    public static let magic: UInt32 = 0x4D56_4944 // "MVID"
    public static let version: UInt16 = 1
    public static let defaultPort: UInt32 = 5003
    public static let maxPayloadBytes: UInt32 = 128 * 1024 * 1024 // 128 MiB (fits 8K P010 / 48MP HEIC)

    public static let headerSize = 16
    public static let openReqSize = 16
    public static let setReqSize = 32
    public static let inReqSize = 32
    public static let outReqSize = 32
    public static let replySize = 48

    public static let openFlagScanoutEncode: UInt32 = 1
    public static let encFlagSync: UInt32 = 1
    public static let encFlagConfig: UInt32 = 2

    public static let statusNone: Int32 = 0
    public static let statusPicture: Int32 = 1
    public static let statusEnd: Int32 = 2
    public static let statusBusy: Int32 = 3
    public static let statusDirect: Int32 = 4
    public static let statusError: Int32 = -1

    public static let omxFlagEOS: UInt32 = 0x01
    public static let omxFlagSync: UInt32 = 0x20
    public static let omxFlagConfig: UInt32 = 0x80
}

public enum VideoOp: UInt16, Sendable, Equatable {
    case open = 1
    case input = 2
    case output = 3
    case flush = 4
    case close = 5
    case configure = 6
}

public enum VideoCodec: UInt32, Sendable, Equatable {
    case h264 = 0
    case hevc = 1
}

public enum VideoPixelFormat: UInt32, Sendable, Equatable {
    case nv12 = 0 // 8-bit 4:2:0 semi-planar
    case p010 = 1 // 10-bit 4:2:0 semi-planar
}

public struct VideoPacketHeader: Sendable, Equatable {
    public var magic: UInt32
    public var version: UInt16
    public var op: UInt16
    public var payloadLength: UInt32
    public var reserved: UInt32

    public init(op: VideoOp, payloadLength: UInt32) {
        self.magic = VideoWire.magic
        self.version = VideoWire.version
        self.op = op.rawValue
        self.payloadLength = payloadLength
        self.reserved = 0
    }

    public init?(decoding data: Data) {
        guard data.count >= VideoWire.headerSize else { return nil }
        self.magic = readUInt32LE(data, at: 0)
        self.version = readUInt16LE(data, at: 4)
        self.op = readUInt16LE(data, at: 6)
        self.payloadLength = readUInt32LE(data, at: 8)
        self.reserved = readUInt32LE(data, at: 12)
    }

    public var isValid: Bool {
        magic == VideoWire.magic &&
            version == VideoWire.version &&
            payloadLength <= VideoWire.maxPayloadBytes
    }

    public func encode() -> Data {
        var out = Data(count: VideoWire.headerSize)
        writeUInt32LE(&out, magic, at: 0)
        writeUInt16LE(&out, version, at: 4)
        writeUInt16LE(&out, op, at: 6)
        writeUInt32LE(&out, payloadLength, at: 8)
        writeUInt32LE(&out, reserved, at: 12)
        return out
    }
}

public struct VideoOpenRequest: Sendable, Equatable {
    public var codec: UInt32
    public var isEncoder: UInt32
    public var width: UInt32
    public var height: UInt32

    public init(codec: VideoCodec, isEncoder: Bool = false, width: UInt32 = 1920, height: UInt32 = 1080) {
        self.codec = codec.rawValue
        self.isEncoder = isEncoder ? 1 : 0
        self.width = width
        self.height = height
    }

    public init?(decoding data: Data) {
        guard data.count >= VideoWire.openReqSize else { return nil }
        self.codec = readUInt32LE(data, at: 0)
        self.isEncoder = readUInt32LE(data, at: 4)
        self.width = readUInt32LE(data, at: 8)
        self.height = readUInt32LE(data, at: 12)
    }

    public func encode() -> Data {
        var out = Data(count: VideoWire.openReqSize)
        writeUInt32LE(&out, codec, at: 0)
        writeUInt32LE(&out, isEncoder, at: 4)
        writeUInt32LE(&out, width, at: 8)
        writeUInt32LE(&out, height, at: 12)
        return out
    }
}

public struct VideoSetRequest: Sendable, Equatable {
    public var width: UInt32
    public var height: UInt32
    public var color: UInt32
    public var bitrate: UInt32
    public var framerate: UInt32
    public var gop: UInt32
    public var bitrateMode: UInt32
    public var forceKey: UInt32

    public init(
        width: UInt32,
        height: UInt32,
        color: UInt32 = 24,
        bitrate: UInt32 = 10_000_000,
        framerate: UInt32 = 30 << 16,
        gop: UInt32 = 60,
        bitrateMode: UInt32 = 1,
        forceKey: UInt32 = 0
    ) {
        self.width = width
        self.height = height
        self.color = color
        self.bitrate = bitrate
        self.framerate = framerate
        self.gop = gop
        self.bitrateMode = bitrateMode
        self.forceKey = forceKey
    }

    public init?(decoding data: Data) {
        guard data.count >= VideoWire.setReqSize else { return nil }
        self.width = readUInt32LE(data, at: 0)
        self.height = readUInt32LE(data, at: 4)
        self.color = readUInt32LE(data, at: 8)
        self.bitrate = readUInt32LE(data, at: 12)
        self.framerate = readUInt32LE(data, at: 16)
        self.gop = readUInt32LE(data, at: 20)
        self.bitrateMode = readUInt32LE(data, at: 24)
        self.forceKey = readUInt32LE(data, at: 28)
    }

    public func encode() -> Data {
        var out = Data(count: VideoWire.setReqSize)
        writeUInt32LE(&out, width, at: 0)
        writeUInt32LE(&out, height, at: 4)
        writeUInt32LE(&out, color, at: 8)
        writeUInt32LE(&out, bitrate, at: 12)
        writeUInt32LE(&out, framerate, at: 16)
        writeUInt32LE(&out, gop, at: 20)
        writeUInt32LE(&out, bitrateMode, at: 24)
        writeUInt32LE(&out, forceKey, at: 28)
        return out
    }
}

public struct VideoInRequest: Sendable, Equatable {
    public var pts: Int64
    public var flags: UInt32
    public var color: UInt32
    public var width: UInt32
    public var height: UInt32
    public var dataLength: UInt32
    public var reserved: UInt32

    public init(
        pts: Int64,
        flags: UInt32,
        color: UInt32 = 24,
        width: UInt32 = 0,
        height: UInt32 = 0,
        dataLength: UInt32
    ) {
        self.pts = pts
        self.flags = flags
        self.color = color
        self.width = width
        self.height = height
        self.dataLength = dataLength
        self.reserved = 0
    }

    public init?(decoding data: Data) {
        guard data.count >= VideoWire.inReqSize else { return nil }
        self.pts = readInt64LE(data, at: 0)
        self.flags = readUInt32LE(data, at: 8)
        self.color = readUInt32LE(data, at: 12)
        self.width = readUInt32LE(data, at: 16)
        self.height = readUInt32LE(data, at: 20)
        self.dataLength = readUInt32LE(data, at: 24)
        self.reserved = readUInt32LE(data, at: 28)
    }

    public func encode() -> Data {
        var out = Data(count: VideoWire.inReqSize)
        writeInt64LE(&out, pts, at: 0)
        writeUInt32LE(&out, flags, at: 8)
        writeUInt32LE(&out, color, at: 12)
        writeUInt32LE(&out, width, at: 16)
        writeUInt32LE(&out, height, at: 20)
        writeUInt32LE(&out, dataLength, at: 24)
        writeUInt32LE(&out, reserved, at: 28)
        return out
    }
}

public struct VideoOutRequest: Sendable, Equatable {
    public var color: UInt32
    public var eos: UInt32
    public var wait: UInt32
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var yResID: UInt32
    public var uvResID: UInt32

    public init(
        color: UInt32 = 24,
        eos: Bool = false,
        wait: Bool = false,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        yResID: UInt32 = 0,
        uvResID: UInt32 = 0
    ) {
        self.color = color
        self.eos = eos ? 1 : 0
        self.wait = wait ? 1 : 0
        self.width = width
        self.height = height
        self.stride = stride
        self.yResID = yResID
        self.uvResID = uvResID
    }

    public init?(decoding data: Data) {
        guard data.count >= VideoWire.outReqSize else { return nil }
        self.color = readUInt32LE(data, at: 0)
        self.eos = readUInt32LE(data, at: 4)
        self.wait = readUInt32LE(data, at: 8)
        self.width = readUInt32LE(data, at: 12)
        self.height = readUInt32LE(data, at: 16)
        self.stride = readUInt32LE(data, at: 20)
        self.yResID = readUInt32LE(data, at: 24)
        self.uvResID = readUInt32LE(data, at: 28)
    }

    public func encode() -> Data {
        var out = Data(count: VideoWire.outReqSize)
        writeUInt32LE(&out, color, at: 0)
        writeUInt32LE(&out, eos, at: 4)
        writeUInt32LE(&out, wait, at: 8)
        writeUInt32LE(&out, width, at: 12)
        writeUInt32LE(&out, height, at: 16)
        writeUInt32LE(&out, stride, at: 20)
        writeUInt32LE(&out, yResID, at: 24)
        writeUInt32LE(&out, uvResID, at: 28)
        return out
    }
}

public struct VideoReply: Sendable, Equatable {
    public var status: Int32
    public var err: Int32
    public var ready: Int32
    public var inflight: Int32
    public var width: UInt32
    public var height: UInt32
    public var pixelFormat: UInt32
    public var yBytes: UInt32
    public var uvBytes: UInt32
    public var reserved: UInt32
    public var pts: Int64

    public init(
        status: Int32 = VideoWire.statusNone,
        err: Int32 = 0,
        ready: Int32 = 0,
        inflight: Int32 = 0,
        width: UInt32 = 0,
        height: UInt32 = 0,
        pixelFormat: VideoPixelFormat = .nv12,
        yBytes: UInt32 = 0,
        uvBytes: UInt32 = 0,
        reserved: UInt32 = 0,
        pts: Int64 = 0
    ) {
        self.status = status
        self.err = err
        self.ready = ready
        self.inflight = inflight
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat.rawValue
        self.yBytes = yBytes
        self.uvBytes = uvBytes
        self.reserved = reserved
        self.pts = pts
    }

    public init?(decoding data: Data) {
        guard data.count >= VideoWire.replySize else { return nil }
        self.status = readInt32LE(data, at: 0)
        self.err = readInt32LE(data, at: 4)
        self.ready = readInt32LE(data, at: 8)
        self.inflight = readInt32LE(data, at: 12)
        self.width = readUInt32LE(data, at: 16)
        self.height = readUInt32LE(data, at: 20)
        self.pixelFormat = readUInt32LE(data, at: 24)
        self.yBytes = readUInt32LE(data, at: 28)
        self.uvBytes = readUInt32LE(data, at: 32)
        self.reserved = readUInt32LE(data, at: 36)
        self.pts = readInt64LE(data, at: 40)
    }

    public func encode() -> Data {
        var out = Data(count: VideoWire.replySize)
        writeInt32LE(&out, status, at: 0)
        writeInt32LE(&out, err, at: 4)
        writeInt32LE(&out, ready, at: 8)
        writeInt32LE(&out, inflight, at: 12)
        writeUInt32LE(&out, width, at: 16)
        writeUInt32LE(&out, height, at: 20)
        writeUInt32LE(&out, pixelFormat, at: 24)
        writeUInt32LE(&out, yBytes, at: 28)
        writeUInt32LE(&out, uvBytes, at: 32)
        writeUInt32LE(&out, reserved, at: 36)
        writeInt64LE(&out, pts, at: 40)
        return out
    }
}

// MARK: - Little-Endian Helpers

private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
    let b0 = UInt16(data[data.startIndex + offset])
    let b1 = UInt16(data[data.startIndex + offset + 1])
    return b0 | (b1 << 8)
}

private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
    let b0 = UInt32(data[data.startIndex + offset])
    let b1 = UInt32(data[data.startIndex + offset + 1])
    let b2 = UInt32(data[data.startIndex + offset + 2])
    let b3 = UInt32(data[data.startIndex + offset + 3])
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
}

private func readInt32LE(_ data: Data, at offset: Int) -> Int32 {
    Int32(bitPattern: readUInt32LE(data, at: offset))
}

private func readInt64LE(_ data: Data, at offset: Int) -> Int64 {
    let lo = UInt64(readUInt32LE(data, at: offset))
    let hi = UInt64(readUInt32LE(data, at: offset + 4))
    return Int64(bitPattern: lo | (hi << 32))
}

private func writeUInt16LE(_ data: inout Data, _ v: UInt16, at offset: Int) {
    data[offset] = UInt8(truncatingIfNeeded: v)
    data[offset + 1] = UInt8(truncatingIfNeeded: v >> 8)
}

private func writeUInt32LE(_ data: inout Data, _ v: UInt32, at offset: Int) {
    data[offset] = UInt8(truncatingIfNeeded: v)
    data[offset + 1] = UInt8(truncatingIfNeeded: v >> 8)
    data[offset + 2] = UInt8(truncatingIfNeeded: v >> 16)
    data[offset + 3] = UInt8(truncatingIfNeeded: v >> 24)
}

private func writeInt32LE(_ data: inout Data, _ v: Int32, at offset: Int) {
    writeUInt32LE(&data, UInt32(bitPattern: v), at: offset)
}

private func writeInt64LE(_ data: inout Data, _ v: Int64, at offset: Int) {
    let bits = UInt64(bitPattern: v)
    writeUInt32LE(&data, UInt32(truncatingIfNeeded: bits), at: offset)
    writeUInt32LE(&data, UInt32(truncatingIfNeeded: bits >> 32), at: offset + 4)
}
