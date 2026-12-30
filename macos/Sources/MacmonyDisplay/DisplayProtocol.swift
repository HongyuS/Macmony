import Foundation

/// Binary wire protocol for streaming guest display frames to the macOS host over AF_VSOCK (SOCK_STREAM).
///
/// All integer fields are little-endian and naturally aligned with zero implicit padding.
public enum DisplayWireProtocol {
    public static let defaultVsockPort: UInt32 = 5000
    public static let portEnvironmentVariable = "MACMONY_DISP_VSOCK_PORT"

    /// Magic value `"MDSP"` (`0x4D445350`) encoded as a little-endian `UInt32`.
    public static let magic: UInt32 = 0x4D44_5350
    public static let version: UInt16 = 1

    public static let headerSize = 24
    public static let helloPayloadSize = 16
    public static let frameHeaderSize = 32
    public static let resourceFrameHeaderSize = 32
    public static let vsyncPayloadSize = 8
    public static let powerPayloadSize = 4
    public static let displayCapsPayloadSize = 48
    public static let cursorHeaderSize = 32
    public static let maxCursorDimension: UInt32 = 512

    public static let maxPayloadBytes: UInt32 = 64 * 1024 * 1024
    public static let maxDimension: UInt32 = 8192

    /// Frame flag bit 0: surface is opaque (alpha treated as 1.0).
    public static let frameFlagOpaque: UInt32 = 1 << 0
    /// Frame flag bit 1: `reserved` / `reserved0` carries IEEE-754 float32 EDR brightness multiplier (`1 / SDRBrightnessRatio`).
    public static let frameFlagHasEDRGain: UInt32 = 1 << 1
    /// Frame flag bits 2..4: 3-bit input color space & transfer function (`DisplayColorSpace`).
    public static let frameFlagColorSpaceShift: UInt32 = 2
    public static let frameFlagColorSpaceMask: UInt32 = 0x7 << frameFlagColorSpaceShift
    /// Frame flag bit 5: packet header `flags` encodes logical presentation size `(w | (h << 16))`
    /// when a backing ROG physical client framebuffer differs from the active logical scene dimensions.
    public static let frameFlagHasLogicalSize: UInt32 = 1 << 5

    /// Decodes logical presentation dimensions from packet header `flags` when `frameFlagHasLogicalSize`
    /// is set, falling back to `(fallbackWidth, fallbackHeight)` when unset or invalid.
    public static func decodeLogicalSize(
        headerFlags: UInt32,
        frameFlags: UInt32,
        fallbackWidth: UInt32,
        fallbackHeight: UInt32
    ) -> (width: UInt32, height: UInt32) {
        guard (frameFlags & frameFlagHasLogicalSize) != 0 else {
            return (fallbackWidth, fallbackHeight)
        }
        let lw = headerFlags & 0xFFFF
        let lh = (headerFlags >> 16) & 0xFFFF
        guard lw > 0, lh > 0, lw <= maxDimension, lh <= maxDimension else {
            return (fallbackWidth, fallbackHeight)
        }
        return (lw, lh)
    }

    /// Packs logical presentation dimensions into packet header `flags` and sets `frameFlagHasLogicalSize`
    /// when logical dimensions differ from backing texture dimensions.
    public static func encodeLogicalSize(
        width: UInt32,
        height: UInt32,
        backingWidth: UInt32,
        backingHeight: UInt32,
        baseFrameFlags: UInt32
    ) -> (headerFlags: UInt32, frameFlags: UInt32) {
        if width > 0 && height > 0
            && width <= maxDimension && height <= maxDimension
            && (width != backingWidth || height != backingHeight)
        {
            let packed = (width & 0xFFFF) | ((height & 0xFFFF) << 16)
            return (packed, baseFrameFlags | frameFlagHasLogicalSize)
        }
        return (0, baseFrameFlags & ~frameFlagHasLogicalSize)
    }

    /// Decodes a validated EDR gain multiplier from wire flags + reserved IEEE-754 bit pattern.
    public static func decodeEDRGain(flags: UInt32, bits: UInt32) -> Float {
        guard (flags & frameFlagHasEDRGain) != 0, bits != 0 else { return 1.0 }
        let raw = Float(bitPattern: bits)
        guard raw.isFinite, raw > 1.001 else { return 1.0 }
        return min(raw, 16.0)
    }

    /// Encodes an EDR gain multiplier into wire flags + reserved IEEE-754 bit pattern.
    public static func encodeEDRGain(_ gain: Float, baseFlags: UInt32) -> (flags: UInt32, bits: UInt32) {
        if gain.isFinite && gain > 1.001 {
            let clamped = min(gain, 16.0)
            return (baseFlags | frameFlagHasEDRGain, clamped.bitPattern)
        }
        return (baseFlags & ~frameFlagHasEDRGain, 0)
    }

    /// Decodes input color space & transfer function from frame flags bits `2..4`.
    public static func decodeColorSpace(flags: UInt32) -> DisplayColorSpace {
        let raw = (flags & frameFlagColorSpaceMask) >> frameFlagColorSpaceShift
        return DisplayColorSpace(rawValue: raw) ?? .sRGB
    }

    /// Encodes input color space & transfer function into frame flags bits `2..4`.
    public static func encodeColorSpace(_ colorSpace: DisplayColorSpace, baseFlags: UInt32) -> UInt32 {
        (baseFlags & ~frameFlagColorSpaceMask) | ((colorSpace.rawValue & 0x7) << frameFlagColorSpaceShift)
    }

    /// Resolves the configured vsock display port from `MACMONY_DISP_VSOCK_PORT`, falling back to `5000`.
    public static func resolvedVsockPort(environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt32 {
        if let raw = environment[portEnvironmentVariable], let port = UInt32(raw), port > 0 {
            return port
        }
        return defaultVsockPort
    }
}

/// Message types exchanged over the display vsock channel.
public enum DisplayMessageType: UInt16, Sendable, Equatable {
    /// Guest -> Host handshake requesting display geometry (0-byte payload).
    case display = 3
    /// Guest -> Host frame presentation (32-byte `DisplayFrameHeader` + linear pixel bytes).
    case show = 4
    /// Host -> Guest geometry reply (16-byte `DisplayGeometry`).
    case hello = 5
    /// Host -> Guest vsync notification (8-byte monotonic timestamp in nanoseconds).
    case vsync = 6
    /// Host -> Guest frame completion acknowledgement (0-byte payload, echoes `seq`).
    case done = 7
    /// Guest -> Host screen power notification (4-byte `UInt32`: `0` = on, non-zero = off).
    case power = 10
    /// Guest -> Host zero-copy Virtio-GPU resource presentation (32-byte `DisplayResourceFrameHeader`, 0 pixel bytes).
    case showResource = 11
    /// Host -> Guest dynamic geometry resize (16-byte `DisplayGeometry`).
    case resize = 12
    /// Host -> Guest live physical display & EDR/HDR capabilities (48-byte `DisplayCapabilities`).
    case displayCaps = 13
    /// Guest -> Host hardware cursor overlay update (32-byte header + optional RGBA/BGRA pixels, fire-and-forget).
    case cursor = 14
}

/// Input color space and electro-optical transfer function encoded in frame `flags` bits `2..4`.
public enum DisplayColorSpace: UInt32, Sendable, Equatable {
    /// Standard sRGB gamut and transfer (default when flags bits `2..4` are 0).
    case sRGB = 0
    /// Display-P3 gamut with sRGB transfer curve.
    case displayP3 = 1
    /// ITU-R BT.2020 gamut with Hybrid Log-Gamma (`arib-std-b67` / HLG) transfer.
    case bt2020HLG = 2
    /// ITU-R BT.2020 gamut with Perceptual Quantizer (`smpte2084` / HDR10 PQ) transfer.
    case bt2020PQ = 3
    /// ITU-R BT.2020 gamut with extended linear values.
    case bt2020Linear = 4
}

/// HarmonyOS pixel formats supported by the display transport.
public enum DisplayPixelFormat: UInt32, Sendable, Equatable {
    case rgb565 = 3
    case rgbx8888 = 11
    case rgba8888 = 12
    case bgrx8888 = 19
    case bgra8888 = 20
    case rgba1010102 = 34
    case rgba16Float = 39

    public var bytesPerPixel: Int {
        switch self {
        case .rgb565: return 2
        case .rgbx8888, .rgba8888, .bgrx8888, .bgra8888, .rgba1010102: return 4
        case .rgba16Float: return 8
        }
    }

    public var isOpaqueFormat: Bool {
        switch self {
        case .rgb565, .rgbx8888, .bgrx8888: return true
        case .rgba8888, .bgra8888, .rgba1010102, .rgba16Float: return false
        }
    }
}

public enum DisplayProtocolError: Error, LocalizedError, Equatable, Sendable {
    case truncatedHeader(actual: Int)
    case invalidMagic(UInt32)
    case unsupportedVersion(UInt16)
    case unknownMessageType(UInt16)
    case payloadTooLarge(UInt32)
    case invalidPayloadLength(expected: Int, actual: Int)
    case unknownPixelFormat(UInt32)
    case invalidDimensions(width: UInt32, height: UInt32)
    case invalidStride(stride: UInt32, minimum: UInt64)
    case pixelByteCountMismatch(expected: UInt64, actual: UInt32)
    case truncatedPayload(expected: Int, actual: Int)
    case ioError(code: Int32, message: String)
    case unexpectedEOF

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader(let actual):
            return "Truncated display header: expected \(DisplayWireProtocol.headerSize) bytes, got \(actual)"
        case .invalidMagic(let magic):
            return String(format: "Invalid display magic: 0x%08X", magic)
        case .unsupportedVersion(let version):
            return "Unsupported display protocol version: \(version)"
        case .unknownMessageType(let raw):
            return "Unknown display message type: \(raw)"
        case .payloadTooLarge(let length):
            return "Display payload too large: \(length) bytes (max \(DisplayWireProtocol.maxPayloadBytes))"
        case .invalidPayloadLength(let expected, let actual):
            return "Invalid payload length: expected \(expected), got \(actual)"
        case .unknownPixelFormat(let raw):
            return "Unsupported pixel format: \(raw)"
        case .invalidDimensions(let width, let height):
            return "Invalid frame dimensions: \(width)x\(height)"
        case .invalidStride(let stride, let minimum):
            return "Invalid frame stride: \(stride) < minimum \(minimum)"
        case .pixelByteCountMismatch(let expected, let actual):
            return "Frame pixel byte count mismatch: stride*height=\(expected), pixelBytes=\(actual)"
        case .truncatedPayload(let expected, let actual):
            return "Truncated display payload: expected \(expected) bytes, got \(actual)"
        case .ioError(let code, let message):
            return "Display socket I/O error (\(code)): \(message)"
        case .unexpectedEOF:
            return "Display peer closed connection"
        }
    }
}

/// 24-byte wire header framing every message.
public struct DisplayPacketHeader: Sendable, Equatable {
    public var magic: UInt32
    public var version: UInt16
    public var type: DisplayMessageType
    public var payloadLength: UInt32
    public var flags: UInt32
    public var seq: UInt64

    public init(
        type: DisplayMessageType,
        payloadLength: UInt32 = 0,
        flags: UInt32 = 0,
        seq: UInt64 = 0
    ) {
        self.magic = DisplayWireProtocol.magic
        self.version = DisplayWireProtocol.version
        self.type = type
        self.payloadLength = payloadLength
        self.flags = flags
        self.seq = seq
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(DisplayWireProtocol.headerSize)
        data.appendLittleEndian(magic)
        data.appendLittleEndian(version)
        data.appendLittleEndian(type.rawValue)
        data.appendLittleEndian(payloadLength)
        data.appendLittleEndian(flags)
        data.appendLittleEndian(seq)
        return data
    }

    public static func decode(from data: Data) throws -> DisplayPacketHeader {
        guard data.count == DisplayWireProtocol.headerSize else {
            throw DisplayProtocolError.truncatedHeader(actual: data.count)
        }
        let magic = data.readLittleEndianUInt32(at: 0)
        guard magic == DisplayWireProtocol.magic else {
            throw DisplayProtocolError.invalidMagic(magic)
        }
        let version = data.readLittleEndianUInt16(at: 4)
        guard version == DisplayWireProtocol.version else {
            throw DisplayProtocolError.unsupportedVersion(version)
        }
        let rawType = data.readLittleEndianUInt16(at: 6)
        guard let type = DisplayMessageType(rawValue: rawType) else {
            throw DisplayProtocolError.unknownMessageType(rawType)
        }
        let payloadLength = data.readLittleEndianUInt32(at: 8)
        guard payloadLength <= DisplayWireProtocol.maxPayloadBytes else {
            throw DisplayProtocolError.payloadTooLarge(payloadLength)
        }
        let flags = data.readLittleEndianUInt32(at: 12)
        let seq = data.readLittleEndianUInt64(at: 16)
        return DisplayPacketHeader(type: type, payloadLength: payloadLength, flags: flags, seq: seq)
    }
}

/// 16-byte `HELLO` payload describing the host virtual display.
public struct DisplayGeometry: Sendable, Equatable {
    public var width: UInt32
    public var height: UInt32
    public var refreshHz: UInt32
    public var dpi: UInt32

    public init(width: UInt32 = 1280, height: UInt32 = 800, refreshHz: UInt32 = 60, dpi: UInt32 = 160) {
        self.width = width
        self.height = height
        self.refreshHz = refreshHz
        self.dpi = dpi
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(DisplayWireProtocol.helloPayloadSize)
        data.appendLittleEndian(width)
        data.appendLittleEndian(height)
        data.appendLittleEndian(refreshHz)
        data.appendLittleEndian(dpi)
        return data
    }

    public static func decode(from data: Data) throws -> DisplayGeometry {
        guard data.count == DisplayWireProtocol.helloPayloadSize else {
            throw DisplayProtocolError.invalidPayloadLength(expected: DisplayWireProtocol.helloPayloadSize, actual: data.count)
        }
        return DisplayGeometry(
            width: data.readLittleEndianUInt32(at: 0),
            height: data.readLittleEndianUInt32(at: 4),
            refreshHz: data.readLittleEndianUInt32(at: 8),
            dpi: data.readLittleEndianUInt32(at: 12)
        )
    }
}

/// 32-byte `SHOW` frame descriptor preceding linear pixel bytes.
public struct DisplayFrameHeader: Sendable, Equatable {
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var format: DisplayPixelFormat
    public var flags: UInt32
    public var pixelBytes: UInt32
    public var reserved0: UInt32
    public var reserved1: UInt32

    /// Linear EDR brightness headroom multiplier (`1.0` for SDR, `> 1.0` when HarmonyOS sends `SDRBrightnessRatio`).
    public var edrGain: Float {
        DisplayWireProtocol.decodeEDRGain(flags: flags, bits: reserved0)
    }

    /// Input color space and transfer function decoded from `flags` bits `2..4`.
    public var colorSpace: DisplayColorSpace {
        DisplayWireProtocol.decodeColorSpace(flags: flags)
    }

    public init(
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        format: DisplayPixelFormat,
        flags: UInt32 = 0,
        pixelBytes: UInt32,
        reserved0: UInt32 = 0,
        reserved1: UInt32 = 0
    ) {
        self.width = width
        self.height = height
        self.stride = stride
        self.format = format
        self.flags = flags
        self.pixelBytes = pixelBytes
        self.reserved0 = reserved0
        self.reserved1 = reserved1
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(DisplayWireProtocol.frameHeaderSize)
        data.appendLittleEndian(width)
        data.appendLittleEndian(height)
        data.appendLittleEndian(stride)
        data.appendLittleEndian(format.rawValue)
        data.appendLittleEndian(flags)
        data.appendLittleEndian(pixelBytes)
        data.appendLittleEndian(reserved0)
        data.appendLittleEndian(reserved1)
        return data
    }

    public static func decode(from data: Data, totalPayloadLength: UInt32) throws -> DisplayFrameHeader {
        guard data.count >= DisplayWireProtocol.frameHeaderSize else {
            throw DisplayProtocolError.truncatedPayload(expected: DisplayWireProtocol.frameHeaderSize, actual: data.count)
        }
        let width = data.readLittleEndianUInt32(at: 0)
        let height = data.readLittleEndianUInt32(at: 4)
        let stride = data.readLittleEndianUInt32(at: 8)
        let rawFormat = data.readLittleEndianUInt32(at: 12)
        let flags = data.readLittleEndianUInt32(at: 16)
        let pixelBytes = data.readLittleEndianUInt32(at: 20)
        let reserved0 = data.readLittleEndianUInt32(at: 24)
        let reserved1 = data.readLittleEndianUInt32(at: 28)

        guard width > 0, height > 0, width <= DisplayWireProtocol.maxDimension, height <= DisplayWireProtocol.maxDimension else {
            throw DisplayProtocolError.invalidDimensions(width: width, height: height)
        }
        guard let format = DisplayPixelFormat(rawValue: rawFormat) else {
            throw DisplayProtocolError.unknownPixelFormat(rawFormat)
        }
        let minStride = UInt64(width) * UInt64(format.bytesPerPixel)
        guard UInt64(stride) >= minStride else {
            throw DisplayProtocolError.invalidStride(stride: stride, minimum: minStride)
        }
        let expectedPixelBytes = UInt64(stride) * UInt64(height)
        guard expectedPixelBytes == UInt64(pixelBytes) else {
            throw DisplayProtocolError.pixelByteCountMismatch(expected: expectedPixelBytes, actual: pixelBytes)
        }
        let expectedTotal = UInt64(DisplayWireProtocol.frameHeaderSize) + UInt64(pixelBytes)
        guard expectedTotal == UInt64(totalPayloadLength) else {
            throw DisplayProtocolError.invalidPayloadLength(expected: Int(expectedTotal), actual: Int(totalPayloadLength))
        }
        return DisplayFrameHeader(
            width: width,
            height: height,
            stride: stride,
            format: format,
            flags: flags,
            pixelBytes: pixelBytes,
            reserved0: reserved0,
            reserved1: reserved1
        )
    }
}

/// 32-byte `SHOW_RESOURCE` descriptor referencing an existing Virtio-GPU resource ID (0 pixel bytes over vsock).
public struct DisplayResourceFrameHeader: Sendable, Equatable {
    public var resourceID: UInt32
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var format: DisplayPixelFormat
    public var offset: UInt32
    public var flags: UInt32
    public var reserved: UInt32
    /// Logical presentation width in pixels (defaults to `width` unless `frameFlagHasLogicalSize` is set).
    public var logicalWidth: UInt32
    /// Logical presentation height in pixels (defaults to `height` unless `frameFlagHasLogicalSize` is set).
    public var logicalHeight: UInt32

    /// Linear EDR brightness headroom multiplier (`1.0` for SDR, `> 1.0` when HarmonyOS sends `SDRBrightnessRatio`).
    public var edrGain: Float {
        DisplayWireProtocol.decodeEDRGain(flags: flags, bits: reserved)
    }

    /// Input color space and transfer function decoded from `flags` bits `2..4`.
    public var colorSpace: DisplayColorSpace {
        DisplayWireProtocol.decodeColorSpace(flags: flags)
    }

    public init(
        resourceID: UInt32,
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        format: DisplayPixelFormat,
        offset: UInt32 = 0,
        flags: UInt32 = 0,
        reserved: UInt32 = 0,
        logicalWidth: UInt32? = nil,
        logicalHeight: UInt32? = nil
    ) {
        self.resourceID = resourceID
        self.width = width
        self.height = height
        self.stride = stride
        self.format = format
        self.offset = offset
        self.flags = flags
        self.reserved = reserved
        self.logicalWidth = (logicalWidth ?? 0) > 0 ? logicalWidth! : width
        self.logicalHeight = (logicalHeight ?? 0) > 0 ? logicalHeight! : height
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(DisplayWireProtocol.resourceFrameHeaderSize)
        data.appendLittleEndian(resourceID)
        data.appendLittleEndian(width)
        data.appendLittleEndian(height)
        data.appendLittleEndian(stride)
        data.appendLittleEndian(format.rawValue)
        data.appendLittleEndian(offset)
        data.appendLittleEndian(flags)
        data.appendLittleEndian(reserved)
        return data
    }

    public static func decode(from data: Data, headerFlags: UInt32 = 0) throws -> DisplayResourceFrameHeader {
        guard data.count == DisplayWireProtocol.resourceFrameHeaderSize else {
            throw DisplayProtocolError.invalidPayloadLength(
                expected: DisplayWireProtocol.resourceFrameHeaderSize,
                actual: data.count
            )
        }
        let resourceID = data.readLittleEndianUInt32(at: 0)
        let width = data.readLittleEndianUInt32(at: 4)
        let height = data.readLittleEndianUInt32(at: 8)
        let stride = data.readLittleEndianUInt32(at: 12)
        let rawFormat = data.readLittleEndianUInt32(at: 16)
        let offset = data.readLittleEndianUInt32(at: 20)
        let flags = data.readLittleEndianUInt32(at: 24)
        let reserved = data.readLittleEndianUInt32(at: 28)

        guard resourceID != 0,
              width > 0, height > 0,
              width <= DisplayWireProtocol.maxDimension,
              height <= DisplayWireProtocol.maxDimension
        else {
            throw DisplayProtocolError.invalidDimensions(width: width, height: height)
        }
        guard let format = DisplayPixelFormat(rawValue: rawFormat) else {
            throw DisplayProtocolError.unknownPixelFormat(rawFormat)
        }
        let minStride = UInt64(width) * UInt64(format.bytesPerPixel)
        guard UInt64(stride) >= minStride else {
            throw DisplayProtocolError.invalidStride(stride: stride, minimum: minStride)
        }
        let logical = DisplayWireProtocol.decodeLogicalSize(
            headerFlags: headerFlags,
            frameFlags: flags,
            fallbackWidth: width,
            fallbackHeight: height
        )
        return DisplayResourceFrameHeader(
            resourceID: resourceID,
            width: width,
            height: height,
            stride: stride,
            format: format,
            offset: offset,
            flags: flags,
            reserved: reserved,
            logicalWidth: logical.width,
            logicalHeight: logical.height
        )
    }
}

/// 48-byte host display capability snapshot (`MDISP_DISPLAY_CAPS = 13`) sent after `HELLO`
/// and on live screen, brightness/EDR headroom, backing-scale, or `enableEDR` changes.
public struct DisplayCapabilities: Sendable, Equatable {
    public static let flagEDREnabled: UInt32    = 1 << 0
    public static let flagP3Supported: UInt32   = 1 << 1
    public static let flagEDRSupported: UInt32  = 1 << 2
    public static let flagReferenceMode: UInt32 = 1 << 3
    public static let flagBuiltin: UInt32       = 1 << 4

    public var flags: UInt32
    public var maxRefreshHz: UInt32
    public var physicalWidthMM: UInt32
    public var physicalHeightMM: UInt32
    public var currentEDRHeadroom: Float
    public var potentialEDRHeadroom: Float
    public var referenceEDRHeadroom: Float
    public var sdrWhiteNits: Float
    public var peakLuminanceNits: Float
    public var maxAverageNits: Float
    public var minLuminanceNits: Float
    public var backingScale: Float

    public init(
        flags: UInt32 = flagP3Supported,
        maxRefreshHz: UInt32 = 60,
        physicalWidthMM: UInt32 = 344,
        physicalHeightMM: UInt32 = 215,
        currentEDRHeadroom: Float = 1.0,
        potentialEDRHeadroom: Float = 1.0,
        referenceEDRHeadroom: Float = 0.0,
        sdrWhiteNits: Float = 203.0,
        peakLuminanceNits: Float = 203.0,
        maxAverageNits: Float = 203.0,
        minLuminanceNits: Float = 0.05,
        backingScale: Float = 2.0
    ) {
        self.flags = flags
        self.maxRefreshHz = maxRefreshHz
        self.physicalWidthMM = physicalWidthMM
        self.physicalHeightMM = physicalHeightMM
        self.currentEDRHeadroom = currentEDRHeadroom
        self.potentialEDRHeadroom = potentialEDRHeadroom
        self.referenceEDRHeadroom = referenceEDRHeadroom
        self.sdrWhiteNits = sdrWhiteNits
        self.peakLuminanceNits = peakLuminanceNits
        self.maxAverageNits = maxAverageNits
        self.minLuminanceNits = minLuminanceNits
        self.backingScale = backingScale
    }

    public var edrEnabled: Bool { (flags & Self.flagEDREnabled) != 0 }
    public var supportsP3: Bool { (flags & Self.flagP3Supported) != 0 }
    public var supportsEDR: Bool { (flags & Self.flagEDRSupported) != 0 }
    public var isReferenceMode: Bool { (flags & Self.flagReferenceMode) != 0 }
    public var isBuiltin: Bool { (flags & Self.flagBuiltin) != 0 }

    /// Effective EDR headroom multiplier (`1.0` when EDR is disabled or unsupported).
    public var effectiveEDRHeadroom: Float {
        guard edrEnabled && supportsEDR && currentEDRHeadroom.isFinite && currentEDRHeadroom > 1.0 else {
            return 1.0
        }
        return min(currentEDRHeadroom, 16.0)
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(DisplayWireProtocol.displayCapsPayloadSize)
        data.appendLittleEndian(flags)
        data.appendLittleEndian(maxRefreshHz)
        data.appendLittleEndian(physicalWidthMM)
        data.appendLittleEndian(physicalHeightMM)
        data.appendLittleEndian(currentEDRHeadroom.bitPattern)
        data.appendLittleEndian(potentialEDRHeadroom.bitPattern)
        data.appendLittleEndian(referenceEDRHeadroom.bitPattern)
        data.appendLittleEndian(sdrWhiteNits.bitPattern)
        data.appendLittleEndian(peakLuminanceNits.bitPattern)
        data.appendLittleEndian(maxAverageNits.bitPattern)
        data.appendLittleEndian(minLuminanceNits.bitPattern)
        data.appendLittleEndian(backingScale.bitPattern)
        return data
    }

    public static func decode(from data: Data) throws -> DisplayCapabilities {
        guard data.count == DisplayWireProtocol.displayCapsPayloadSize else {
            throw DisplayProtocolError.invalidPayloadLength(
                expected: DisplayWireProtocol.displayCapsPayloadSize,
                actual: data.count
            )
        }
        return DisplayCapabilities(
            flags: data.readLittleEndianUInt32(at: 0),
            maxRefreshHz: data.readLittleEndianUInt32(at: 4),
            physicalWidthMM: data.readLittleEndianUInt32(at: 8),
            physicalHeightMM: data.readLittleEndianUInt32(at: 12),
            currentEDRHeadroom: Float(bitPattern: data.readLittleEndianUInt32(at: 16)),
            potentialEDRHeadroom: Float(bitPattern: data.readLittleEndianUInt32(at: 20)),
            referenceEDRHeadroom: Float(bitPattern: data.readLittleEndianUInt32(at: 24)),
            sdrWhiteNits: Float(bitPattern: data.readLittleEndianUInt32(at: 28)),
            peakLuminanceNits: Float(bitPattern: data.readLittleEndianUInt32(at: 32)),
            maxAverageNits: Float(bitPattern: data.readLittleEndianUInt32(at: 36)),
            minLuminanceNits: Float(bitPattern: data.readLittleEndianUInt32(at: 40)),
            backingScale: Float(bitPattern: data.readLittleEndianUInt32(at: 44))
        )
    }
}

/// 32-byte header + optional pixel bitmap for `MDISP_CURSOR` (type 14) hardware cursor overlay updates.
public struct DisplayCursorUpdate: Sendable, Equatable {
    public static let flagVisible: UInt32 = 1 << 0
    public static let flagHasPixels: UInt32 = 1 << 1
    public static let flagPremultiplied: UInt32 = 1 << 2

    public var x: Int32
    public var y: Int32
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var format: DisplayPixelFormat
    public var flags: UInt32
    public var pixels: Data

    public init(
        x: Int32,
        y: Int32,
        width: UInt32 = 0,
        height: UInt32 = 0,
        stride: UInt32 = 0,
        format: DisplayPixelFormat = .rgba8888,
        flags: UInt32 = flagVisible,
        pixels: Data = Data()
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.stride = stride
        self.format = format
        self.flags = flags
        self.pixels = pixels
    }

    public var isVisible: Bool { (flags & Self.flagVisible) != 0 }
    public var hasPixels: Bool { (flags & Self.flagHasPixels) != 0 && !pixels.isEmpty }
    public var isPremultiplied: Bool { (flags & Self.flagPremultiplied) != 0 }

    public func encode() -> Data {
        let pixelCount = UInt32(pixels.count)
        var data = Data()
        data.reserveCapacity(DisplayWireProtocol.cursorHeaderSize + pixels.count)
        data.appendLittleEndian(UInt32(bitPattern: x))
        data.appendLittleEndian(UInt32(bitPattern: y))
        data.appendLittleEndian(width)
        data.appendLittleEndian(height)
        data.appendLittleEndian(stride)
        data.appendLittleEndian(format.rawValue)
        data.appendLittleEndian(flags)
        data.appendLittleEndian(pixelCount)
        if !pixels.isEmpty {
            data.append(pixels)
        }
        return data
    }

    public static func decode(from payload: Data) throws -> DisplayCursorUpdate {
        guard payload.count >= DisplayWireProtocol.cursorHeaderSize else {
            throw DisplayProtocolError.invalidPayloadLength(
                expected: DisplayWireProtocol.cursorHeaderSize,
                actual: payload.count
            )
        }
        let x = Int32(bitPattern: payload.readLittleEndianUInt32(at: 0))
        let y = Int32(bitPattern: payload.readLittleEndianUInt32(at: 4))
        let width = payload.readLittleEndianUInt32(at: 8)
        let height = payload.readLittleEndianUInt32(at: 12)
        let stride = payload.readLittleEndianUInt32(at: 16)
        let rawFormat = payload.readLittleEndianUInt32(at: 20)
        let flags = payload.readLittleEndianUInt32(at: 24)
        let pixelBytes = payload.readLittleEndianUInt32(at: 28)

        let expectedTotal = DisplayWireProtocol.cursorHeaderSize + Int(pixelBytes)
        guard payload.count == expectedTotal else {
            throw DisplayProtocolError.invalidPayloadLength(expected: expectedTotal, actual: payload.count)
        }

        let hasPixelPayload = ((flags & Self.flagHasPixels) != 0) || pixelBytes > 0
        if hasPixelPayload {
            guard width > 0, height > 0,
                  width <= DisplayWireProtocol.maxCursorDimension,
                  height <= DisplayWireProtocol.maxCursorDimension
            else {
                throw DisplayProtocolError.invalidDimensions(width: width, height: height)
            }
            guard let format = DisplayPixelFormat(rawValue: rawFormat) else {
                throw DisplayProtocolError.unknownPixelFormat(rawFormat)
            }
            let minStride = UInt64(width) * UInt64(format.bytesPerPixel)
            guard UInt64(stride) >= minStride else {
                throw DisplayProtocolError.invalidStride(stride: stride, minimum: minStride)
            }
            let minBytes = UInt64(stride) * UInt64(height)
            guard UInt64(pixelBytes) >= minBytes else {
                throw DisplayProtocolError.pixelByteCountMismatch(expected: minBytes, actual: pixelBytes)
            }
            let pixelData = payload.subdata(in: DisplayWireProtocol.cursorHeaderSize..<payload.count)
            return DisplayCursorUpdate(
                x: x,
                y: y,
                width: width,
                height: height,
                stride: stride,
                format: format,
                flags: flags,
                pixels: pixelData
            )
        }

        let resolvedFormat = (rawFormat == 0) ? .rgba8888 : (DisplayPixelFormat(rawValue: rawFormat) ?? .rgba8888)
        return DisplayCursorUpdate(
            x: x,
            y: y,
            width: width,
            height: height,
            stride: stride,
            format: resolvedFormat,
            flags: flags,
            pixels: Data()
        )
    }
}

/// High-level decoded protocol message.
public enum DisplayMessage: Sendable, Equatable {
    case display
    case hello(DisplayGeometry)
    case show(seq: UInt64, frame: DisplayFrame)
    case showResource(seq: UInt64, resource: DisplayResourceFrameHeader)
    case resize(DisplayGeometry)
    case displayCaps(DisplayCapabilities)
    case cursor(DisplayCursorUpdate)
    case done(seq: UInt64)
    case vsync(timestampNs: UInt64)
    case power(state: UInt32)

    public func encodePacket() -> Data {
        switch self {
        case .display:
            return DisplayPacketHeader(type: .display).encode()

        case .hello(let geometry):
            let payload = geometry.encode()
            var out = DisplayPacketHeader(type: .hello, payloadLength: UInt32(payload.count)).encode()
            out.append(payload)
            return out

        case .show(let seq, let frame):
            let encodedEDR = DisplayWireProtocol.encodeEDRGain(frame.edrGain, baseFlags: frame.flags)
            let encodedLogical = DisplayWireProtocol.encodeLogicalSize(
                width: UInt32(frame.logicalWidth),
                height: UInt32(frame.logicalHeight),
                backingWidth: UInt32(frame.width),
                backingHeight: UInt32(frame.height),
                baseFrameFlags: encodedEDR.flags
            )
            let frameHeader = DisplayFrameHeader(
                width: UInt32(frame.width),
                height: UInt32(frame.height),
                stride: UInt32(frame.stride),
                format: frame.format,
                flags: encodedLogical.frameFlags,
                pixelBytes: UInt32(frame.pixels.count),
                reserved0: encodedEDR.bits
            )
            let payloadLen = UInt32(DisplayWireProtocol.frameHeaderSize + frame.pixels.count)
            var out = DisplayPacketHeader(
                type: .show,
                payloadLength: payloadLen,
                flags: encodedLogical.headerFlags,
                seq: seq
            ).encode()
            out.append(frameHeader.encode())
            out.append(frame.pixels)
            return out

        case .showResource(let seq, let resource):
            var wireResource = resource
            let encodedLogical = DisplayWireProtocol.encodeLogicalSize(
                width: resource.logicalWidth,
                height: resource.logicalHeight,
                backingWidth: resource.width,
                backingHeight: resource.height,
                baseFrameFlags: resource.flags
            )
            wireResource.flags = encodedLogical.frameFlags
            let payload = wireResource.encode()
            var out = DisplayPacketHeader(
                type: .showResource,
                payloadLength: UInt32(payload.count),
                flags: encodedLogical.headerFlags,
                seq: seq
            ).encode()
            out.append(payload)
            return out

        case .resize(let geometry):
            let payload = geometry.encode()
            var out = DisplayPacketHeader(type: .resize, payloadLength: UInt32(payload.count)).encode()
            out.append(payload)
            return out

        case .displayCaps(let caps):
            let payload = caps.encode()
            var out = DisplayPacketHeader(type: .displayCaps, payloadLength: UInt32(payload.count)).encode()
            out.append(payload)
            return out

        case .cursor(let update):
            let payload = update.encode()
            var out = DisplayPacketHeader(type: .cursor, payloadLength: UInt32(payload.count)).encode()
            out.append(payload)
            return out

        case .done(let seq):
            return DisplayPacketHeader(type: .done, payloadLength: 0, seq: seq).encode()

        case .vsync(let timestampNs):
            var payload = Data()
            payload.reserveCapacity(DisplayWireProtocol.vsyncPayloadSize)
            payload.appendLittleEndian(timestampNs)
            var out = DisplayPacketHeader(type: .vsync, payloadLength: UInt32(payload.count)).encode()
            out.append(payload)
            return out

        case .power(let state):
            var payload = Data()
            payload.reserveCapacity(DisplayWireProtocol.powerPayloadSize)
            payload.appendLittleEndian(state)
            var out = DisplayPacketHeader(type: .power, payloadLength: UInt32(payload.count)).encode()
            out.append(payload)
            return out
        }
    }

    public static func decode(header: DisplayPacketHeader, payload: Data) throws -> DisplayMessage {
        guard payload.count == Int(header.payloadLength) else {
            throw DisplayProtocolError.truncatedPayload(expected: Int(header.payloadLength), actual: payload.count)
        }
        switch header.type {
        case .display:
            guard payload.isEmpty else {
                throw DisplayProtocolError.invalidPayloadLength(expected: 0, actual: payload.count)
            }
            return .display

        case .hello:
            return .hello(try DisplayGeometry.decode(from: payload))

        case .show:
            let frameHeader = try DisplayFrameHeader.decode(from: payload, totalPayloadLength: header.payloadLength)
            let pixels = payload.subdata(in: DisplayWireProtocol.frameHeaderSize..<payload.count)
            let logical = DisplayWireProtocol.decodeLogicalSize(
                headerFlags: header.flags,
                frameFlags: frameHeader.flags,
                fallbackWidth: frameHeader.width,
                fallbackHeight: frameHeader.height
            )
            let frame = DisplayFrame(
                seq: header.seq,
                width: Int(frameHeader.width),
                height: Int(frameHeader.height),
                stride: Int(frameHeader.stride),
                format: frameHeader.format,
                flags: frameHeader.flags,
                edrGain: frameHeader.edrGain,
                pixels: pixels,
                logicalWidth: Int(logical.width),
                logicalHeight: Int(logical.height)
            )
            return .show(seq: header.seq, frame: frame)

        case .done:
            guard payload.isEmpty else {
                throw DisplayProtocolError.invalidPayloadLength(expected: 0, actual: payload.count)
            }
            return .done(seq: header.seq)

        case .vsync:
            guard payload.count == DisplayWireProtocol.vsyncPayloadSize else {
                throw DisplayProtocolError.invalidPayloadLength(expected: DisplayWireProtocol.vsyncPayloadSize, actual: payload.count)
            }
            return .vsync(timestampNs: payload.readLittleEndianUInt64(at: 0))

        case .power:
            guard payload.count == DisplayWireProtocol.powerPayloadSize else {
                throw DisplayProtocolError.invalidPayloadLength(expected: DisplayWireProtocol.powerPayloadSize, actual: payload.count)
            }
            return .power(state: payload.readLittleEndianUInt32(at: 0))

        case .showResource:
            return .showResource(
                seq: header.seq,
                resource: try DisplayResourceFrameHeader.decode(from: payload, headerFlags: header.flags)
            )

        case .resize:
            return .resize(try DisplayGeometry.decode(from: payload))

        case .displayCaps:
            return .displayCaps(try DisplayCapabilities.decode(from: payload))

        case .cursor:
            return .cursor(try DisplayCursorUpdate.decode(from: payload))
        }
    }
}

// MARK: - Little-Endian Helpers

extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readLittleEndianUInt16(at offset: Int) -> UInt16 {
        let base = startIndex.advanced(by: offset)
        return UInt16(self[base]) | (UInt16(self[base + 1]) << 8)
    }

    func readLittleEndianUInt32(at offset: Int) -> UInt32 {
        let base = startIndex.advanced(by: offset)
        return UInt32(self[base])
            | (UInt32(self[base + 1]) << 8)
            | (UInt32(self[base + 2]) << 16)
            | (UInt32(self[base + 3]) << 24)
    }

    func readLittleEndianUInt64(at offset: Int) -> UInt64 {
        let lo = UInt64(readLittleEndianUInt32(at: offset))
        let hi = UInt64(readLittleEndianUInt32(at: offset + 4))
        return lo | (hi << 32)
    }
}
