import Darwin
import Foundation
import MacmonyDisplay

/// Binary wire protocol for lazy on-demand host -> guest camera streaming over AF_VSOCK
/// (`SOCK_STREAM`, default port 5006, `MACMONY_CAM_VSOCK_PORT` override).
public enum CameraWireProtocol {
    public static let defaultVsockPort: UInt32 = 5006
    public static let portEnvironmentVariable = "MACMONY_CAM_VSOCK_PORT"
    /// Magic `"MCAM"` (`0x4D43414D`) little-endian.
    public static let magic: UInt32 = 0x4D43_414D
    public static let version: UInt16 = 1
    public static let headerSize = 24
    public static let deviceInfoSize = 64
    public static let openRequestSize = 24
    public static let openResponseSize = 24
    public static let frameHeaderSize = 24
    public static let shotRequestSize = 16
    public static let shotResponseHeaderSize = 24
    public static let maxPayloadBytes: UInt32 = 16 * 1024 * 1024

    public static func resolvedVsockPort(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UInt32 {
        if let raw = environment[portEnvironmentVariable], let port = UInt32(raw), port > 0 {
            return port
        }
        return defaultVsockPort
    }
}

public enum CameraMessageType: UInt16, Sendable, Equatable {
    case listReq = 1
    case listResp = 2
    case open = 3
    case openResp = 4
    case start = 5
    case stop = 6
    case close = 7
    case frame = 8
    case shot = 9
    case shotResp = 10
    case ack = 11
}

public enum CameraFacing: UInt32, Sendable, Equatable {
    case front = 0
    case back = 1
    case external = 2
}

public enum CameraPixelFormat: UInt32, Sendable, Equatable {
    case nv12 = 0
    case nv21 = 1
    case jpeg = 2
}

public enum CameraProtocolError: Error, LocalizedError, Equatable, Sendable {
    case truncatedHeader(actual: Int)
    case invalidMagic(UInt32)
    case unsupportedVersion(UInt16)
    case unknownType(UInt16)
    case payloadTooLarge(UInt32)
    case truncatedPayload(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader(let actual): return "Truncated camera header: \(actual) bytes"
        case .invalidMagic(let magic): return String(format: "Invalid camera magic: 0x%08X", magic)
        case .unsupportedVersion(let ver): return "Unsupported camera protocol version: \(ver)"
        case .unknownType(let raw): return "Unknown camera message type: \(raw)"
        case .payloadTooLarge(let len): return "Camera payload exceeds 16 MiB limit: \(len)"
        case .truncatedPayload(let exp, let act): return "Truncated camera payload: expected \(exp), got \(act)"
        }
    }
}

/// 24-byte little-endian `MCAM` packet header.
public struct CameraPacketHeader: Sendable, Equatable {
    public var magic: UInt32
    public var version: UInt16
    public var type: CameraMessageType
    public var payloadLength: UInt32
    public var flags: UInt32
    public var seq: UInt64

    public init(type: CameraMessageType, payloadLength: UInt32 = 0, flags: UInt32 = 0, seq: UInt64 = 0) {
        self.magic = CameraWireProtocol.magic
        self.version = CameraWireProtocol.version
        self.type = type
        self.payloadLength = payloadLength
        self.flags = flags
        self.seq = seq
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.headerSize)
        d.appendCamLE(magic)
        d.appendCamLE(version)
        d.appendCamLE(type.rawValue)
        d.appendCamLE(payloadLength)
        d.appendCamLE(flags)
        d.appendCamLE(seq)
        return d
    }

    public static func decode(from data: Data) throws -> CameraPacketHeader {
        guard data.count == CameraWireProtocol.headerSize else {
            throw CameraProtocolError.truncatedHeader(actual: data.count)
        }
        let magic = data.readCamLEUInt32(at: 0)
        guard magic == CameraWireProtocol.magic else {
            throw CameraProtocolError.invalidMagic(magic)
        }
        let version = data.readCamLEUInt16(at: 4)
        guard version == CameraWireProtocol.version else {
            throw CameraProtocolError.unsupportedVersion(version)
        }
        let rawType = data.readCamLEUInt16(at: 6)
        guard let type = CameraMessageType(rawValue: rawType) else {
            throw CameraProtocolError.unknownType(rawType)
        }
        let len = data.readCamLEUInt32(at: 8)
        guard len <= CameraWireProtocol.maxPayloadBytes else {
            throw CameraProtocolError.payloadTooLarge(len)
        }
        let flags = data.readCamLEUInt32(at: 12)
        let seq = data.readCamLEUInt64(at: 16)
        return CameraPacketHeader(type: type, payloadLength: len, flags: flags, seq: seq)
    }
}

/// 64-byte camera metadata entry returned in `MCAM_LIST_RESP`.
public struct CameraDeviceInfo: Sendable, Equatable {
    public var id: UInt32
    public var facing: CameraFacing
    public var maxWidth: UInt32
    public var maxHeight: UInt32
    public var maxFps: UInt32
    public var rotationDeg: UInt32
    public var flags: UInt32
    public var reserved: UInt32
    public var name: String

    public init(
        id: UInt32,
        facing: CameraFacing,
        maxWidth: UInt32,
        maxHeight: UInt32,
        maxFps: UInt32 = 30,
        rotationDeg: UInt32 = 0,
        flags: UInt32 = 1,
        reserved: UInt32 = 0,
        name: String
    ) {
        self.id = id
        self.facing = facing
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.maxFps = maxFps
        self.rotationDeg = rotationDeg
        self.flags = flags
        self.reserved = reserved
        self.name = name
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.deviceInfoSize)
        d.appendCamLE(id)
        d.appendCamLE(facing.rawValue)
        d.appendCamLE(maxWidth)
        d.appendCamLE(maxHeight)
        d.appendCamLE(maxFps)
        d.appendCamLE(rotationDeg)
        d.appendCamLE(flags)
        d.appendCamLE(reserved)
        var nameBytes = Array(name.utf8.prefix(31))
        nameBytes.append(contentsOf: repeatElement(UInt8(0), count: 32 - nameBytes.count))
        d.append(contentsOf: nameBytes)
        return d
    }

    public static func decode(from data: Data) throws -> CameraDeviceInfo {
        let buf = data.startIndex == 0 ? data : Data(data)
        guard buf.count >= CameraWireProtocol.deviceInfoSize else {
            throw CameraProtocolError.truncatedPayload(expected: CameraWireProtocol.deviceInfoSize, actual: buf.count)
        }
        let id = buf.readCamLEUInt32(at: 0)
        let facing = CameraFacing(rawValue: buf.readCamLEUInt32(at: 4)) ?? .front
        let maxW = buf.readCamLEUInt32(at: 8)
        let maxH = buf.readCamLEUInt32(at: 12)
        let maxFps = buf.readCamLEUInt32(at: 16)
        let rot = buf.readCamLEUInt32(at: 20)
        let flags = buf.readCamLEUInt32(at: 24)
        let res = buf.readCamLEUInt32(at: 28)
        let nameSlice = buf.subdata(in: 32..<64)
        let nulEnd = nameSlice.firstIndex(of: 0) ?? nameSlice.endIndex
        let name = String(decoding: nameSlice[nameSlice.startIndex..<nulEnd], as: UTF8.self)
        return CameraDeviceInfo(
            id: id,
            facing: facing,
            maxWidth: maxW,
            maxHeight: maxH,
            maxFps: maxFps,
            rotationDeg: rot,
            flags: flags,
            reserved: res,
            name: name
        )
    }
}

/// 24-byte `MCAM_OPEN` request payload.
public struct CameraOpenRequest: Sendable, Equatable {
    public var camId: UInt32
    public var width: UInt32
    public var height: UInt32
    public var fps: UInt32
    public var pixelFormat: CameraPixelFormat
    public var flags: UInt32

    public init(
        camId: UInt32,
        width: UInt32,
        height: UInt32,
        fps: UInt32 = 30,
        pixelFormat: CameraPixelFormat = .nv12,
        flags: UInt32 = 0
    ) {
        self.camId = camId
        self.width = width
        self.height = height
        self.fps = fps
        self.pixelFormat = pixelFormat
        self.flags = flags
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.openRequestSize)
        d.appendCamLE(camId)
        d.appendCamLE(width)
        d.appendCamLE(height)
        d.appendCamLE(fps)
        d.appendCamLE(pixelFormat.rawValue)
        d.appendCamLE(flags)
        return d
    }

    public static func decode(from data: Data) throws -> CameraOpenRequest {
        guard data.count >= CameraWireProtocol.openRequestSize else {
            throw CameraProtocolError.truncatedPayload(expected: CameraWireProtocol.openRequestSize, actual: data.count)
        }
        return CameraOpenRequest(
            camId: data.readCamLEUInt32(at: 0),
            width: data.readCamLEUInt32(at: 4),
            height: data.readCamLEUInt32(at: 8),
            fps: data.readCamLEUInt32(at: 12),
            pixelFormat: CameraPixelFormat(rawValue: data.readCamLEUInt32(at: 16)) ?? .nv12,
            flags: data.readCamLEUInt32(at: 20)
        )
    }
}

/// 24-byte `MCAM_OPEN_RESP` response payload.
public struct CameraOpenResponse: Sendable, Equatable {
    public var status: Int32
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var fps: UInt32
    public var pixelFormat: CameraPixelFormat

    public init(
        status: Int32,
        width: UInt32 = 0,
        height: UInt32 = 0,
        stride: UInt32 = 0,
        fps: UInt32 = 0,
        pixelFormat: CameraPixelFormat = .nv12
    ) {
        self.status = status
        self.width = width
        self.height = height
        self.stride = stride
        self.fps = fps
        self.pixelFormat = pixelFormat
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.openResponseSize)
        d.appendCamLE(UInt32(bitPattern: status))
        d.appendCamLE(width)
        d.appendCamLE(height)
        d.appendCamLE(stride)
        d.appendCamLE(fps)
        d.appendCamLE(pixelFormat.rawValue)
        return d
    }

    public static func decode(from data: Data) throws -> CameraOpenResponse {
        guard data.count >= CameraWireProtocol.openResponseSize else {
            throw CameraProtocolError.truncatedPayload(expected: CameraWireProtocol.openResponseSize, actual: data.count)
        }
        return CameraOpenResponse(
            status: Int32(bitPattern: data.readCamLEUInt32(at: 0)),
            width: data.readCamLEUInt32(at: 4),
            height: data.readCamLEUInt32(at: 8),
            stride: data.readCamLEUInt32(at: 12),
            fps: data.readCamLEUInt32(at: 16),
            pixelFormat: CameraPixelFormat(rawValue: data.readCamLEUInt32(at: 20)) ?? .nv12
        )
    }
}

/// 24-byte `MCAM_FRAME` payload header preceding tightly-packed Y + interleaved UV/VU planes.
public struct CameraFrameHeader: Sendable, Equatable {
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var pixelFormat: CameraPixelFormat
    public var timestampNs: UInt64

    public init(
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        pixelFormat: CameraPixelFormat = .nv12,
        timestampNs: UInt64
    ) {
        self.width = width
        self.height = height
        self.stride = stride
        self.pixelFormat = pixelFormat
        self.timestampNs = timestampNs
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.frameHeaderSize)
        d.appendCamLE(width)
        d.appendCamLE(height)
        d.appendCamLE(stride)
        d.appendCamLE(pixelFormat.rawValue)
        d.appendCamLE(timestampNs)
        return d
    }

    public static func decode(from data: Data) throws -> CameraFrameHeader {
        guard data.count >= CameraWireProtocol.frameHeaderSize else {
            throw CameraProtocolError.truncatedPayload(expected: CameraWireProtocol.frameHeaderSize, actual: data.count)
        }
        return CameraFrameHeader(
            width: data.readCamLEUInt32(at: 0),
            height: data.readCamLEUInt32(at: 4),
            stride: data.readCamLEUInt32(at: 8),
            pixelFormat: CameraPixelFormat(rawValue: data.readCamLEUInt32(at: 12)) ?? .nv12,
            timestampNs: data.readCamLEUInt64(at: 16)
        )
    }
}

/// 16-byte `MCAM_SHOT` request payload.
public struct CameraShotRequest: Sendable, Equatable {
    public var shotId: UInt32
    public var width: UInt32
    public var height: UInt32
    public var quality: UInt32

    public init(shotId: UInt32, width: UInt32 = 0, height: UInt32 = 0, quality: UInt32 = 90) {
        self.shotId = shotId
        self.width = width
        self.height = height
        self.quality = quality
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.shotRequestSize)
        d.appendCamLE(shotId)
        d.appendCamLE(width)
        d.appendCamLE(height)
        d.appendCamLE(quality)
        return d
    }

    public static func decode(from data: Data) throws -> CameraShotRequest {
        guard data.count >= CameraWireProtocol.shotRequestSize else {
            throw CameraProtocolError.truncatedPayload(expected: CameraWireProtocol.shotRequestSize, actual: data.count)
        }
        return CameraShotRequest(
            shotId: data.readCamLEUInt32(at: 0),
            width: data.readCamLEUInt32(at: 4),
            height: data.readCamLEUInt32(at: 8),
            quality: data.readCamLEUInt32(at: 12)
        )
    }
}

/// 24-byte `MCAM_SHOT_RESP` payload header (`stride == 0` for JPEG, row stride for NV12/NV21).
public struct CameraShotResponseHeader: Sendable, Equatable {
    public var shotId: UInt32
    public var status: Int32
    public var width: UInt32
    public var height: UInt32
    public var format: CameraPixelFormat
    public var stride: UInt32

    public init(
        shotId: UInt32,
        status: Int32,
        width: UInt32 = 0,
        height: UInt32 = 0,
        format: CameraPixelFormat = .jpeg,
        stride: UInt32 = 0
    ) {
        self.shotId = shotId
        self.status = status
        self.width = width
        self.height = height
        self.format = format
        self.stride = stride
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(CameraWireProtocol.shotResponseHeaderSize)
        d.appendCamLE(shotId)
        d.appendCamLE(UInt32(bitPattern: status))
        d.appendCamLE(width)
        d.appendCamLE(height)
        d.appendCamLE(format.rawValue)
        d.appendCamLE(stride)
        return d
    }

    public static func decode(from data: Data) throws -> CameraShotResponseHeader {
        guard data.count >= CameraWireProtocol.shotResponseHeaderSize else {
            throw CameraProtocolError.truncatedPayload(expected: CameraWireProtocol.shotResponseHeaderSize, actual: data.count)
        }
        return CameraShotResponseHeader(
            shotId: data.readCamLEUInt32(at: 0),
            status: Int32(bitPattern: data.readCamLEUInt32(at: 4)),
            width: data.readCamLEUInt32(at: 8),
            height: data.readCamLEUInt32(at: 12),
            format: CameraPixelFormat(rawValue: data.readCamLEUInt32(at: 16)) ?? .jpeg,
            stride: data.readCamLEUInt32(at: 20)
        )
    }
}

/// Captured camera frame in tightly-packed biplanar NV12 or NV21 layout.
public struct CameraCapturedFrame: Sendable {
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    public var pixelFormat: CameraPixelFormat
    public var timestampNs: UInt64
    public var data: Data

    public init(
        width: UInt32,
        height: UInt32,
        stride: UInt32,
        pixelFormat: CameraPixelFormat = .nv12,
        timestampNs: UInt64,
        data: Data
    ) {
        self.width = width
        self.height = height
        self.stride = stride
        self.pixelFormat = pixelFormat
        self.timestampNs = timestampNs
        self.data = data
    }
}

/// Backend abstraction for lazy on-demand camera discovery and capture.
public protocol CameraCaptureBackend: AnyObject, Sendable {
    /// Lists available cameras WITHOUT opening hardware or turning on the camera indicator LED.
    func listDevices() -> [CameraDeviceInfo]
    /// Prepares a camera stream without starting capture yet.
    func open(request: CameraOpenRequest) -> CameraOpenResponse
    /// Starts live frame capture (hardware LED activates ONLY here).
    func startCapture(onFrame: @escaping @Sendable (CameraCapturedFrame) -> Void) -> Bool
    /// Immediately stops live frame capture (hardware LED turns OFF immediately).
    func stopCapture()
    /// Stops capture and releases all capture device resources.
    func close()
    /// Encodes a still photo (JPEG or NV12 fallback) from the latest captured frame.
    func captureStillShot(request: CameraShotRequest, latestFrame: CameraCapturedFrame?) -> (CameraShotResponseHeader, Data)
}

private extension Data {
    mutating func appendCamLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendCamLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendCamLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readCamLEUInt16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        var v: UInt16 = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { dst in
            copyBytes(to: dst, from: base..<(base + 2))
        }
        return UInt16(littleEndian: v)
    }

    func readCamLEUInt32(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        var v: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { dst in
            copyBytes(to: dst, from: base..<(base + 4))
        }
        return UInt32(littleEndian: v)
    }

    func readCamLEUInt64(at offset: Int) -> UInt64 {
        let base = startIndex + offset
        var v: UInt64 = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { dst in
            copyBytes(to: dst, from: base..<(base + 8))
        }
        return UInt64(littleEndian: v)
    }
}
