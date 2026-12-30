import AppKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Binary wire protocol for bidirectional host <-> guest clipboard sync (plain text, HTML, PNG images)
/// and IME UTF-8 text commit over AF_VSOCK (SOCK_STREAM, default port 5002).
public enum ClipboardWireProtocol {
    public static let defaultVsockPort: UInt32 = 5002
    public static let portEnvironmentVariable = "MACMONY_CLIP_VSOCK_PORT"
    /// Magic value `"MCLP"` (`0x4D434C50`) encoded little-endian.
    public static let magic: UInt32 = 0x4D43_4C50
    public static let version: UInt16 = 1
    public static let headerSize = 16
    /// Maximum payload size (16 MiB) supporting high-resolution PNG clipboard images and HTML.
    public static let maxPayloadBytes: UInt32 = 16 * 1024 * 1024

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
    case setImage = 5
    case getImage = 6
    case setHTML = 7
    case getHTML = 8
}

/// Atomic HTML + optional plain-text fallback payload carried in `MCLP_SET_HTML` (`u32 html_len + u32 plain_len + html + plain`).
public struct ClipboardHTMLPayload: Sendable, Equatable {
    public var html: String
    public var plainText: String

    public init(html: String, plainText: String = "") {
        self.html = html
        self.plainText = plainText
    }

    public var isEmpty: Bool {
        html.isEmpty && plainText.isEmpty
    }

    public func encode() throws -> Data {
        if html.isEmpty && plainText.isEmpty {
            return Data()
        }
        let htmlBytes = Data(html.utf8)
        let plainBytes = Data(plainText.utf8)
        let total = 8 + htmlBytes.count + plainBytes.count
        guard total <= Int(ClipboardWireProtocol.maxPayloadBytes) else {
            throw ClipboardProtocolError.payloadTooLarge(UInt32(min(total, Int(UInt32.max))))
        }
        var d = Data()
        d.reserveCapacity(total)
        d.appendLittleEndian(UInt32(htmlBytes.count))
        d.appendLittleEndian(UInt32(plainBytes.count))
        d.append(htmlBytes)
        d.append(plainBytes)
        return d
    }

    public static func decode(from data: Data) throws -> ClipboardHTMLPayload {
        let buf = data.startIndex == 0 ? data : Data(data)
        if buf.isEmpty {
            return ClipboardHTMLPayload(html: "", plainText: "")
        }
        guard buf.count >= 8 else {
            throw ClipboardProtocolError.invalidHTMLPayload
        }
        let htmlLen = Int(buf.readLittleEndianUInt32(at: 0))
        let plainLen = Int(buf.readLittleEndianUInt32(at: 4))
        guard htmlLen >= 0, plainLen >= 0, 8 + htmlLen + plainLen == buf.count else {
            throw ClipboardProtocolError.invalidHTMLPayload
        }
        let htmlSlice = buf.subdata(in: 8..<(8 + htmlLen))
        let plainSlice = buf.subdata(in: (8 + htmlLen)..<buf.count)
        guard let html = String(data: htmlSlice, encoding: .utf8),
              let plain = String(data: plainSlice, encoding: .utf8)
        else {
            throw ClipboardProtocolError.invalidUTF8
        }
        return ClipboardHTMLPayload(html: html, plainText: plain)
    }
}

/// Typed clipboard content synchronized bidirectionally between macOS `NSPasteboard` and HarmonyOS `OH_Pasteboard`.
public enum ClipboardContent: Sendable, Equatable {
    case text(String)
    case imagePNG(Data)
    case html(ClipboardHTMLPayload)
}

/// Compact `(kind, byteCount, fnv1a64)` fingerprint preventing host <-> guest clipboard echo loops.
public struct ClipboardContentFingerprint: Sendable, Equatable {
    public enum Kind: UInt8, Sendable, Equatable {
        case text = 1
        case imagePNG = 2
        case html = 3
    }

    public let kind: Kind
    public let byteCount: Int
    public let fnv1a64: UInt64

    public static func compute(for content: ClipboardContent) -> ClipboardContentFingerprint {
        switch content {
        case .text(let s):
            let bytes = Data(s.utf8)
            return ClipboardContentFingerprint(kind: .text, byteCount: bytes.count, fnv1a64: fnv1a(bytes))
        case .imagePNG(let png):
            return ClipboardContentFingerprint(kind: .imagePNG, byteCount: png.count, fnv1a64: fnv1a(png))
        case .html(let payload):
            let h = Data(payload.html.utf8)
            let p = Data(payload.plainText.utf8)
            var hash: UInt64 = 0xcbf29ce484222325
            hash = fnv1aStep(h, seed: hash)
            hash = fnv1aStep(Data([0]), seed: hash)
            hash = fnv1aStep(p, seed: hash)
            return ClipboardContentFingerprint(kind: .html, byteCount: h.count + p.count, fnv1a64: hash)
        }
    }

    public static func fnv1a(_ data: Data) -> UInt64 {
        fnv1aStep(data, seed: 0xcbf29ce484222325)
    }

    private static func fnv1aStep(_ data: Data, seed: UInt64) -> UInt64 {
        var h = seed
        data.withUnsafeBytes { raw in
            for b in raw {
                h ^= UInt64(b)
                h &*= 0x100000001b3
            }
        }
        return h
    }
}

public enum ClipboardProtocolError: Error, LocalizedError, Equatable, Sendable {
    case truncatedHeader(actual: Int)
    case invalidMagic(UInt32)
    case unsupportedVersion(UInt16)
    case unknownType(UInt16)
    case payloadTooLarge(UInt32)
    case invalidUTF8
    case invalidHTMLPayload

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader(let actual): return "Truncated clipboard header: \(actual) bytes"
        case .invalidMagic(let magic): return String(format: "Invalid clipboard magic: 0x%08X", magic)
        case .unsupportedVersion(let ver): return "Unsupported clipboard protocol version: \(ver)"
        case .unknownType(let raw): return "Unknown clipboard message type: \(raw)"
        case .payloadTooLarge(let len): return "Clipboard payload exceeds 16 MiB limit: \(len)"
        case .invalidUTF8: return "Clipboard payload is not valid UTF-8"
        case .invalidHTMLPayload: return "Malformed MCLP_SET_HTML payload"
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
        let buf = data.startIndex == 0 ? data : Data(data)
        guard buf.count == ClipboardWireProtocol.headerSize else {
            throw ClipboardProtocolError.truncatedHeader(actual: buf.count)
        }
        let magic = buf.readLittleEndianUInt32(at: 0)
        guard magic == ClipboardWireProtocol.magic else {
            throw ClipboardProtocolError.invalidMagic(magic)
        }
        let version = buf.readLittleEndianUInt16(at: 4)
        guard version == ClipboardWireProtocol.version else {
            throw ClipboardProtocolError.unsupportedVersion(version)
        }
        let rawType = buf.readLittleEndianUInt16(at: 6)
        guard let type = ClipboardMessageType(rawValue: rawType) else {
            throw ClipboardProtocolError.unknownType(rawType)
        }
        let payloadLen = buf.readLittleEndianUInt32(at: 8)
        guard payloadLen <= ClipboardWireProtocol.maxPayloadBytes else {
            throw ClipboardProtocolError.payloadTooLarge(payloadLen)
        }
        let flags = buf.readLittleEndianUInt32(at: 12)
        return ClipboardPacketHeader(type: type, payloadLength: payloadLen, flags: flags)
    }
}

public enum ClipboardMessage: Sendable, Equatable {
    case setText(String)
    case getText
    case commitText(String)
    case ack(flags: UInt32 = 0)
    case setImage(Data)
    case getImage
    case setHTML(ClipboardHTMLPayload)
    case getHTML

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

        case .setImage(let pngData):
            guard pngData.count <= Int(ClipboardWireProtocol.maxPayloadBytes) else {
                throw ClipboardProtocolError.payloadTooLarge(UInt32(pngData.count))
            }
            var out = ClipboardPacketHeader(type: .setImage, payloadLength: UInt32(pngData.count)).encode()
            out.append(pngData)
            return out

        case .getImage:
            return ClipboardPacketHeader(type: .getImage, payloadLength: 0).encode()

        case .setHTML(let htmlPayload):
            let body = try htmlPayload.encode()
            var out = ClipboardPacketHeader(type: .setHTML, payloadLength: UInt32(body.count)).encode()
            out.append(body)
            return out

        case .getHTML:
            return ClipboardPacketHeader(type: .getHTML, payloadLength: 0).encode()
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

        case .setImage:
            return .setImage(payload)

        case .getImage:
            return .getImage

        case .setHTML:
            return .setHTML(try ClipboardHTMLPayload.decode(from: payload))

        case .getHTML:
            return .getHTML
        }
    }
}

/// Manages a bidirectional AF_VSOCK clipboard session with guest `macmony_clipd`
/// (plain text, HTML, PNG images, and IME commit).
public final class ClipboardSession: @unchecked Sendable {
    private let fd: Int32
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stopped = false

    public var onGuestTextReceived: (@Sendable (String) -> Void)?
    public var onHostTextRequested: (@Sendable () -> String?)?
    public var onGuestImageReceived: (@Sendable (Data) -> Void)?
    public var onHostImageRequested: (@Sendable () -> Data?)?
    public var onGuestHTMLReceived: (@Sendable (ClipboardHTMLPayload) -> Void)?
    public var onHostHTMLRequested: (@Sendable () -> ClipboardHTMLPayload?)?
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
                case .setImage(let pngData):
                    onGuestImageReceived?(pngData)
                    try send(.ack(flags: 0))
                case .getImage:
                    let png = onHostImageRequested?() ?? Data()
                    try send(.setImage(png))
                case .setHTML(let htmlPayload):
                    onGuestHTMLReceived?(htmlPayload)
                    try send(.ack(flags: 0))
                case .getHTML:
                    let html = onHostHTMLRequested?() ?? ClipboardHTMLPayload(html: "", plainText: "")
                    try send(.setHTML(html))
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

/// Bridges macOS `NSPasteboard.general` (PNG/TIFF images, HTML rich text, and plain UTF-8 text)
/// with guest clipboard callbacks while suppressing echo loops via `(kind, len, fnv1a64)` + `changeCount`.
@MainActor
public final class HostPasteboardSynchronizer {
    private var timer: Timer?
    private var lastChangeCount: Int
    private var lastFingerprint: ClipboardContentFingerprint?
    private let onHostContentChanged: (ClipboardContent) -> Void

    public init(onHostContentChanged: @escaping (ClipboardContent) -> Void) {
        self.lastChangeCount = NSPasteboard.general.changeCount
        if let initial = Self.readPasteboardContent(from: .general) {
            self.lastFingerprint = ClipboardContentFingerprint.compute(for: initial)
        }
        self.onHostContentChanged = onHostContentChanged
    }

    public convenience init(onHostPasteboardChanged: @escaping (String) -> Void) {
        self.init { content in
            if case .text(let s) = content {
                onHostPasteboardChanged(s)
            }
        }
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
        applyGuestContent(.text(text))
    }

    public func applyGuestImagePNG(_ pngData: Data) {
        guard !pngData.isEmpty else { return }
        applyGuestContent(.imagePNG(pngData))
    }

    public func applyGuestHTML(_ payload: ClipboardHTMLPayload) {
        guard !payload.isEmpty else { return }
        applyGuestContent(.html(payload))
    }

    public func applyGuestContent(_ content: ClipboardContent, to pasteboard: NSPasteboard = .general) {
        let fp = ClipboardContentFingerprint.compute(for: content)
        guard fp != lastFingerprint else { return }

        pasteboard.clearContents()
        switch content {
        case .text(let text):
            pasteboard.setString(text, forType: .string)
        case .imagePNG(let pngData):
            pasteboard.setData(pngData, forType: .png)
            if let img = NSImage(data: pngData), let tiff = img.tiffRepresentation {
                pasteboard.setData(tiff, forType: .tiff)
            }
        case .html(let payload):
            if !payload.html.isEmpty {
                pasteboard.setString(payload.html, forType: .html)
            }
            if !payload.plainText.isEmpty {
                pasteboard.setString(payload.plainText, forType: .string)
            }
        }
        lastChangeCount = pasteboard.changeCount
        lastFingerprint = fp
    }

    /// Reads the richest supported clipboard item from `pasteboard` (Image PNG/TIFF -> HTML -> Plain Text).
    public static func readPasteboardContent(from pasteboard: NSPasteboard = .general) -> ClipboardContent? {
        if let png = readPasteboardPNG(from: pasteboard) {
            return .imagePNG(png)
        }
        if let html = pasteboard.string(forType: .html), !html.isEmpty {
            let plain = pasteboard.string(forType: .string) ?? ""
            let payload = ClipboardHTMLPayload(html: html, plainText: plain)
            if let encoded = try? payload.encode(), encoded.count <= Int(ClipboardWireProtocol.maxPayloadBytes) {
                return .html(payload)
            }
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty,
           text.utf8.count <= Int(ClipboardWireProtocol.maxPayloadBytes)
        {
            return .text(text)
        }
        return nil
    }

    /// Reads PNG data directly from `pasteboard`, or transcodes macOS `.tiff` clipboard images to PNG via ImageIO.
    public static func readPasteboardPNG(from pasteboard: NSPasteboard = .general) -> Data? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty,
           png.count <= Int(ClipboardWireProtocol.maxPayloadBytes)
        {
            return png
        }
        if let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty,
           let png = transcodeToPNG(tiff),
           png.count <= Int(ClipboardWireProtocol.maxPayloadBytes)
        {
            return png
        }
        return nil
    }

    /// Reads HTML + plain fallback from `pasteboard` when HTML is present.
    public static func readPasteboardHTML(from pasteboard: NSPasteboard = .general) -> ClipboardHTMLPayload? {
        guard let html = pasteboard.string(forType: .html), !html.isEmpty else { return nil }
        return ClipboardHTMLPayload(html: html, plainText: pasteboard.string(forType: .string) ?? "")
    }

    /// Transcodes any ImageIO-supported bitmap (e.g. macOS `.tiff`) into lossless PNG bytes.
    public static func transcodeToPNG(_ imageData: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount
        guard let content = Self.readPasteboardContent(from: pb) else { return }
        let fp = ClipboardContentFingerprint.compute(for: content)
        guard fp != lastFingerprint else { return }
        lastFingerprint = fp
        onHostContentChanged(content)
    }
}
