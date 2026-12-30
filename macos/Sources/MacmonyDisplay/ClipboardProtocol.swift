import AppKit
import Darwin
import Foundation

/// Binary wire protocol for bidirectional host <-> guest clipboard sync and IME UTF-8 text commit
/// over AF_VSOCK (SOCK_STREAM, default port 5002).
public enum ClipboardWireProtocol {
    public static let defaultVsockPort: UInt32 = 5002
    public static let portEnvironmentVariable = "MACMONY_CLIP_VSOCK_PORT"
    /// Magic value `"MCLP"` (`0x4D434C50`) encoded little-endian.
    public static let magic: UInt32 = 0x4D43_4C50
    public static let version: UInt16 = 1
    public static let headerSize = 16
    public static let maxPayloadBytes: UInt32 = 1024 * 1024 // 1 MiB UTF-8 text cap

    public static func resolvedVsockPort(environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt32 {
        if let raw = environment[portEnvironmentVariable], let port = UInt32(raw), port > 0 {
            return port
        }
        return defaultVsockPort
    }
}

public enum ClipboardMessageType: UInt16, Sendable, Equatable {
    case setText = 1
    case getText = 2
    case commitText = 3
    case ack = 4
}

public enum ClipboardProtocolError: Error, LocalizedError, Equatable, Sendable {
    case truncatedHeader(actual: Int)
    case invalidMagic(UInt32)
    case unsupportedVersion(UInt16)
    case unknownType(UInt16)
    case payloadTooLarge(UInt32)
    case invalidUTF8

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader(let actual): return "Truncated clipboard header: \(actual) bytes"
        case .invalidMagic(let magic): return String(format: "Invalid clipboard magic: 0x%08X", magic)
        case .unsupportedVersion(let ver): return "Unsupported clipboard protocol version: \(ver)"
        case .unknownType(let raw): return "Unknown clipboard message type: \(raw)"
        case .payloadTooLarge(let len): return "Clipboard payload exceeds 1 MiB limit: \(len)"
        case .invalidUTF8: return "Clipboard payload is not valid UTF-8"
        }
    }
}

/// 16-byte little-endian clipboard frame header (`struct MacmonyClipHeader`).
public struct ClipboardPacketHeader: Sendable, Equatable {
    public var magic: UInt32
    public var version: UInt16
    public var type: ClipboardMessageType
    public var payloadLength: UInt32
    public var flags: UInt32

    public init(type: ClipboardMessageType, payloadLength: UInt32 = 0, flags: UInt32 = 0) {
        self.magic = ClipboardWireProtocol.magic
        self.version = ClipboardWireProtocol.version
        self.type = type
        self.payloadLength = payloadLength
        self.flags = flags
    }

    public func encode() -> Data {
        var d = Data()
        d.reserveCapacity(ClipboardWireProtocol.headerSize)
        d.appendLittleEndian(magic)
        d.appendLittleEndian(version)
        d.appendLittleEndian(type.rawValue)
        d.appendLittleEndian(payloadLength)
        d.appendLittleEndian(flags)
        return d
    }

    public static func decode(from data: Data) throws -> ClipboardPacketHeader {
        guard data.count == ClipboardWireProtocol.headerSize else {
            throw ClipboardProtocolError.truncatedHeader(actual: data.count)
        }
        let magic = data.readLittleEndianUInt32(at: 0)
        guard magic == ClipboardWireProtocol.magic else {
            throw ClipboardProtocolError.invalidMagic(magic)
        }
        let version = data.readLittleEndianUInt16(at: 4)
        guard version == ClipboardWireProtocol.version else {
            throw ClipboardProtocolError.unsupportedVersion(version)
        }
        let rawType = data.readLittleEndianUInt16(at: 6)
        guard let type = ClipboardMessageType(rawValue: rawType) else {
            throw ClipboardProtocolError.unknownType(rawType)
        }
        let payloadLen = data.readLittleEndianUInt32(at: 8)
        guard payloadLen <= ClipboardWireProtocol.maxPayloadBytes else {
            throw ClipboardProtocolError.payloadTooLarge(payloadLen)
        }
        let flags = data.readLittleEndianUInt32(at: 12)
        return ClipboardPacketHeader(type: type, payloadLength: payloadLen, flags: flags)
    }
}

public enum ClipboardMessage: Sendable, Equatable {
    case setText(String)
    case getText
    case commitText(String)
    case ack(flags: UInt32 = 0)

    public func encodePacket() throws -> Data {
        switch self {
        case .setText(let text):
            let body = Data(text.utf8)
            guard body.count <= Int(ClipboardWireProtocol.maxPayloadBytes) else {
                throw ClipboardProtocolError.payloadTooLarge(UInt32(body.count))
            }
            var out = ClipboardPacketHeader(type: .setText, payloadLength: UInt32(body.count)).encode()
            out.append(body)
            return out

        case .getText:
            return ClipboardPacketHeader(type: .getText, payloadLength: 0).encode()

        case .commitText(let text):
            let body = Data(text.utf8)
            guard body.count <= Int(ClipboardWireProtocol.maxPayloadBytes) else {
                throw ClipboardProtocolError.payloadTooLarge(UInt32(body.count))
            }
            var out = ClipboardPacketHeader(type: .commitText, payloadLength: UInt32(body.count)).encode()
            out.append(body)
            return out

        case .ack(let flags):
            return ClipboardPacketHeader(type: .ack, payloadLength: 0, flags: flags).encode()
        }
    }

    public static func decode(header: ClipboardPacketHeader, payload: Data) throws -> ClipboardMessage {
        switch header.type {
        case .setText:
            guard let text = String(data: payload, encoding: .utf8) else {
                throw ClipboardProtocolError.invalidUTF8
            }
            return .setText(text)

        case .getText:
            return .getText

        case .commitText:
            guard let text = String(data: payload, encoding: .utf8) else {
                throw ClipboardProtocolError.invalidUTF8
            }
            return .commitText(text)

        case .ack:
            return .ack(flags: header.flags)
        }
    }
}

/// Manages a bidirectional AF_VSOCK clipboard session with guest `macmony_clipd`.
public final class ClipboardSession: @unchecked Sendable {
    private let fd: Int32
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stopped = false

    public var onGuestTextReceived: (@Sendable (String) -> Void)?
    public var onHostTextRequested: (@Sendable () -> String?)?
    public var onAckReceived: (@Sendable (UInt32) -> Void)?
    public var onDisconnect: (@Sendable (Error?) -> Void)?

    public init(
        fileDescriptor: Int32,
        ownerRetention: AnyObject? = nil,
        closeFileDescriptorOnStop: Bool = true
    ) {
        self.fd = fileDescriptor
        self.ownerRetention = ownerRetention
        self.closeFileDescriptorOnStop = closeFileDescriptorOnStop

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        stop()
    }

    public func start() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runLoop()
        }
    }

    public func send(_ message: ClipboardMessage) throws {
        let packet = try message.encodePacket()
        writeLock.lock()
        defer { writeLock.unlock() }
        try DisplaySession.writeFully(fd: fd, data: packet)
    }

    public func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        stateLock.unlock()

        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if closeFileDescriptorOnStop {
            _ = Darwin.close(fd)
        }
    }

    private func runLoop() {
        var disconnectError: Error? = nil
        defer {
            stop()
            _ = ownerRetention
            onDisconnect?(disconnectError)
        }

        while true {
            do {
                let hdrData = try DisplaySession.readFully(fd: fd, count: ClipboardWireProtocol.headerSize)
                let hdr = try ClipboardPacketHeader.decode(from: hdrData)
                let payload = hdr.payloadLength > 0
                    ? try DisplaySession.readFully(fd: fd, count: Int(hdr.payloadLength))
                    : Data()
                let msg = try ClipboardMessage.decode(header: hdr, payload: payload)
                switch msg {
                case .setText(let text):
                    onGuestTextReceived?(text)
                    try send(.ack(flags: 0))
                case .getText:
                    let text = onHostTextRequested?() ?? ""
                    try send(.setText(text))
                case .commitText(let text):
                    onGuestTextReceived?(text)
                    try send(.ack(flags: 0))
                case .ack(let flags):
                    onAckReceived?(flags)
                }
            } catch DisplayProtocolError.unexpectedEOF {
                disconnectError = nil
                break
            } catch {
                stateLock.lock()
                let wasStopped = stopped
                stateLock.unlock()
                disconnectError = wasStopped ? nil : error
                break
            }
        }
    }
}

/// Bridges macOS `NSPasteboard.general` with a guest VM clipboard callback without echo loops.
@MainActor
public final class HostPasteboardSynchronizer {
    private var timer: Timer?
    private var lastChangeCount: Int
    private var lastSyncedText: String?
    private let onHostPasteboardChanged: (String) -> Void

    public init(onHostPasteboardChanged: @escaping (String) -> Void) {
        self.lastChangeCount = NSPasteboard.general.changeCount
        self.lastSyncedText = NSPasteboard.general.string(forType: .string)
        self.onHostPasteboardChanged = onHostPasteboardChanged
    }

    public func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollPasteboard()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    public func applyGuestText(_ text: String) {
        guard text != lastSyncedText else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChangeCount = pb.changeCount
        lastSyncedText = text
    }

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        guard let text = pb.string(forType: .string), text != lastSyncedText else { return }
        lastSyncedText = text
        onHostPasteboardChanged(text)
    }
}
