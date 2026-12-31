import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Metal
import Testing
@testable import MacmonyDisplay

@Suite("Display Wire Protocol & Session Tests")
struct DisplayTests {
    @Test("Header encodes to exact 24-byte little-endian layout")
    func headerByteLayout() throws {
        let header = DisplayPacketHeader(type: .show, payloadLength: 0x0102_0304, flags: 0, seq: 0x1122_3344_5566_7788)
        let bytes = Array(header.encode())
        #expect(bytes.count == 24)
        // magic = 0x4D445350 -> LE bytes: 50 53 44 4D
        #expect(bytes[0..<4] == [0x50, 0x53, 0x44, 0x4D])
        // version = 1 -> LE: 01 00
        #expect(bytes[4..<6] == [0x01, 0x00])
        // type = 4 (SHOW) -> LE: 04 00
        #expect(bytes[6..<8] == [0x04, 0x00])
        // payload_len = 0x01020304 -> LE: 04 03 02 01
        #expect(bytes[8..<12] == [0x04, 0x03, 0x02, 0x01])
        // flags = 0
        #expect(bytes[12..<16] == [0x00, 0x00, 0x00, 0x00])
        // seq = 0x1122334455667788 -> LE
        #expect(bytes[16..<24] == [0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11])

        let decoded = try DisplayPacketHeader.decode(from: Data(bytes))
        #expect(decoded == header)
    }

    @Test("All protocol messages round-trip accurately")
    func messageRoundTrips() throws {
        let pixels = Data([
            0xFF, 0x00, 0x00, 0xFF,  0x00, 0xFF, 0x00, 0xFF,
            0x00, 0x00, 0xFF, 0xFF,  0xFF, 0xFF, 0xFF, 0xFF,
        ])
        let frame = DisplayFrame(seq: 42, width: 2, height: 2, stride: 8, format: .rgba8888, flags: 0, pixels: pixels)
        let cases: [DisplayMessage] = [
            .display,
            .hello(DisplayGeometry(width: 2880, height: 1920, refreshHz: 120, dpi: 264)),
            .show(seq: 42, frame: frame),
            .done(seq: 42),
            .vsync(timestampNs: 987_654_321_000),
            .power(state: 0),
            .power(state: 1),
        ]

        for msg in cases {
            let wire = msg.encodePacket()
            let header = try DisplayPacketHeader.decode(from: wire.subdata(in: 0..<24))
            let payload = wire.subdata(in: 24..<wire.count)
            let decoded = try DisplayMessage.decode(header: header, payload: payload)
            #expect(decoded == msg)
        }
    }

    @Test("Rejects malformed headers and invalid SHOW frames")
    func rejectsMalformedInputs() throws {
        // Bad magic
        var badMagic = DisplayPacketHeader(type: .display).encode()
        badMagic[0] = 0x00
        #expect(throws: DisplayProtocolError.invalidMagic(0x4D44_5300)) {
            _ = try DisplayPacketHeader.decode(from: badMagic)
        }

        // Oversized payload (> 64 MiB)
        let hugeHeader = DisplayPacketHeader(type: .show, payloadLength: DisplayWireProtocol.maxPayloadBytes + 1).encode()
        #expect(throws: DisplayProtocolError.payloadTooLarge(DisplayWireProtocol.maxPayloadBytes + 1)) {
            _ = try DisplayPacketHeader.decode(from: hugeHeader)
        }

        // Zero width
        let badDims = DisplayFrameHeader(width: 0, height: 10, stride: 40, format: .rgba8888, pixelBytes: 400).encode()
        #expect(throws: DisplayProtocolError.invalidDimensions(width: 0, height: 10)) {
            _ = try DisplayFrameHeader.decode(from: badDims, totalPayloadLength: 432)
        }

        // Stride smaller than width * bpp
        let badStride = DisplayFrameHeader(width: 10, height: 2, stride: 20, format: .rgba8888, pixelBytes: 40).encode()
        #expect(throws: DisplayProtocolError.invalidStride(stride: 20, minimum: 40)) {
            _ = try DisplayFrameHeader.decode(from: badStride, totalPayloadLength: 72)
        }

        // pixelBytes mismatch
        let badPixelBytes = DisplayFrameHeader(width: 4, height: 4, stride: 16, format: .rgba8888, pixelBytes: 32).encode()
        #expect(throws: DisplayProtocolError.pixelByteCountMismatch(expected: 64, actual: 32)) {
            _ = try DisplayFrameHeader.decode(from: badPixelBytes, totalPayloadLength: 64)
        }
    }

    @Test("Pixel format conversions and non-blank detection work across formats and padded strides")
    func pixelFormatsAndBlankDetection() throws {
        // RGBX8888 with padded stride (width=2 -> 8 bytes used, stride=16 bytes) and alpha=0 in source
        var rgbx = Data(repeating: 0, count: 16 * 2)
        // Row 0: red (alpha 0) and green (alpha 0)
        rgbx[0] = 0xAA; rgbx[1] = 0x11; rgbx[2] = 0x22; rgbx[3] = 0x00
        rgbx[4] = 0x33; rgbx[5] = 0xBB; rgbx[6] = 0x44; rgbx[7] = 0x00
        // Row 1: blue and white
        rgbx[16] = 0x00; rgbx[17] = 0x00; rgbx[18] = 0xFF; rgbx[19] = 0x00
        rgbx[20] = 0xFF; rgbx[21] = 0xFF; rgbx[22] = 0xFF; rgbx[23] = 0x00

        let rgbxFrame = DisplayFrame(seq: 1, width: 2, height: 2, stride: 16, format: .rgbx8888, pixels: rgbx)
        let tight = Array(rgbxFrame.toTightRGBA8888())
        #expect(tight.count == 16)
        #expect(tight[0..<4] == [0xAA, 0x11, 0x22, 0xFF])
        #expect(tight[4..<8] == [0x33, 0xBB, 0x44, 0xFF])
        #expect(tight[8..<12] == [0x00, 0x00, 0xFF, 0xFF])
        #expect(tight[12..<16] == [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(rgbxFrame.isNonBlankAndNonUniform == true)

        // BGRA8888 -> RGBA8888 swizzle
        let bgra = Data([0x10, 0x20, 0x30, 0xFF])
        let bgraFrame = DisplayFrame(seq: 2, width: 1, height: 1, stride: 4, format: .bgra8888, pixels: bgra)
        #expect(Array(bgraFrame.toTightRGBA8888()) == [0x30, 0x20, 0x10, 0xFF])
        // Single uniform pixel is NOT non-uniform
        #expect(bgraFrame.isNonBlankAndNonUniform == false)

        // RGB565 pure red (0xF800) and pure green (0x07E0)
        let rgb565 = Data([0x00, 0xF8, 0xE0, 0x07])
        let rgb565Frame = DisplayFrame(seq: 3, width: 2, height: 1, stride: 4, format: .rgb565, pixels: rgb565)
        #expect(Array(rgb565Frame.toTightRGBA8888()) == [0xFF, 0x00, 0x00, 0xFF, 0x00, 0xFF, 0x00, 0xFF])
        #expect(rgb565Frame.isNonBlankAndNonUniform == true)

        // Pure black 2x2 frame
        let blackFrame = DisplayFrame(seq: 4, width: 2, height: 2, stride: 8, format: .rgba8888, pixels: Data(repeating: 0, count: 16))
        #expect(blackFrame.isNonBlankAndNonUniform == false)
        let blackStats = blackFrame.analyze()
        #expect(blackStats.nonBlackPixels == 0)
        #expect(blackStats.uniqueColors == 1)
        #expect(blackStats.isNonBlankAndNonUniform == false)

        // Uniform red 2x2 frame (non-black, but single uniform color -> rejected)
        let redPixels = Data([0xFF, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0xFF])
        let redFrame = DisplayFrame(seq: 5, width: 2, height: 2, stride: 8, format: .rgba8888, pixels: redPixels)
        let redStats = redFrame.analyze()
        #expect(redStats.nonBlackPixels == 4)
        #expect(redStats.uniqueColors == 1)
        #expect(redStats.isNonBlankAndNonUniform == false)
        #expect(rgbxFrame.analyze().uniqueColors == 4)
    }

    @Test("DisplaySession drives VSYNC ticks and handles sequential client reconnects")
    func sessionVsyncAndReconnect() throws {
        for attempt in 1...2 {
            var fds: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            let serverFD = fds[0]
            let clientFD = fds[1]
            defer { Darwin.close(clientFD) }

            let geo = DisplayGeometry(width: 1280, height: 800, refreshHz: 60, dpi: 160)
            let session = DisplaySession(
                fileDescriptor: serverFD,
                geometry: geo,
                closeFileDescriptorOnStop: true,
                enableVsyncTimer: true
            )
            let handshakeSem = DispatchSemaphore(value: 0)
            let vsyncSem = DispatchSemaphore(value: 0)
            session.onHandshake = { _ in handshakeSem.signal() }
            session.onVsyncSent = { _ in vsyncSem.signal() }
            session.start()
            defer { session.stop() }

            try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.display.encodePacket())
            let hHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
            let hPay = try DisplaySession.readFully(fd: clientFD, count: Int(hHdr.payloadLength))
            #expect(try DisplayMessage.decode(header: hHdr, payload: hPay) == .hello(geo))
            #expect(handshakeSem.wait(timeout: .now() + 2.0) == .success)

            // Wait for at least one periodic VSYNC message
            let vHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
            let vPay = try DisplaySession.readFully(fd: clientFD, count: Int(vHdr.payloadLength))
            if case .vsync(let ts) = try DisplayMessage.decode(header: vHdr, payload: vPay) {
                #expect(ts > 0)
            } else {
                Issue.record("Expected VSYNC message on attempt \(attempt)")
            }
            #expect(vsyncSem.wait(timeout: .now() + 2.0) == .success)
        }
    }

    @Test("Live socketpair DisplaySession handles DISPLAY -> HELLO -> SHOW -> DONE -> POWER and writes valid PNG")
    func liveSocketpairSessionEndToEnd() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let expectedGeo = DisplayGeometry(width: 1280, height: 800, refreshHz: 60, dpi: 200)
        let session = DisplaySession(
            fileDescriptor: serverFD,
            geometry: expectedGeo,
            closeFileDescriptorOnStop: true,
            enableVsyncTimer: false
        )

        let frameSem = DispatchSemaphore(value: 0)
        let powerSem = DispatchSemaphore(value: 0)
        let box = LockedBox<DisplayFrame>()
        let powerBox = LockedBox<Bool>()

        session.onFrame = { frame in
            box.set(frame)
            frameSem.signal()
        }
        session.onPowerStateChanged = { isOn in
            powerBox.set(isOn)
            powerSem.signal()
        }
        session.start()
        defer { session.stop() }

        // 1. Client sends DISPLAY, expects HELLO
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.display.encodePacket())
        let helloHdrData = try DisplaySession.readFully(fd: clientFD, count: 24)
        let helloHdr = try DisplayPacketHeader.decode(from: helloHdrData)
        let helloPayload = try DisplaySession.readFully(fd: clientFD, count: Int(helloHdr.payloadLength))
        let helloMsg = try DisplayMessage.decode(header: helloHdr, payload: helloPayload)
        #expect(helloMsg == .hello(expectedGeo))

        // 2. Client sends SHOW with 4x4 gradient frame, expects DONE(seq: 7)
        let width = 4
        let height = 4
        var pixels = Data(capacity: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                pixels.append(contentsOf: [UInt8(x * 60), UInt8(y * 60), 0x80, 0xFF])
            }
        }
        let sentFrame = DisplayFrame(seq: 7, width: width, height: height, stride: width * 4, format: .rgba8888, pixels: pixels)
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.show(seq: 7, frame: sentFrame).encodePacket())

        let doneHdrData = try DisplaySession.readFully(fd: clientFD, count: 24)
        let doneHdr = try DisplayPacketHeader.decode(from: doneHdrData)
        let doneMsg = try DisplayMessage.decode(header: doneHdr, payload: Data())
        #expect(doneMsg == .done(seq: 7))

        #expect(frameSem.wait(timeout: .now() + 2.0) == .success)
        let received = try #require(box.get())
        #expect(received == sentFrame)
        #expect(received.isNonBlankAndNonUniform == true)

        // Write received frame as PNG and verify via ImageIO
        let tmpPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-display-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpPNG) }
        try received.writePNG(to: tmpPNG)
        let src = try #require(CGImageSourceCreateWithURL(tmpPNG as CFURL, nil))
        let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(img.width == width)
        #expect(img.height == height)

        // 3. Client sends POWER(state: 1 -> off)
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.power(state: 1).encodePacket())
        #expect(powerSem.wait(timeout: .now() + 2.0) == .success)
        #expect(powerBox.get() == false)
    }

    @Test("MDISP_SHOW_RESOURCE zero-copy message round-trips and works over live socketpair")
    func showResourceZeroCopyRoundTrip() throws {
        let res = DisplayResourceFrameHeader(
            resourceID: 77,
            width: 1280,
            height: 800,
            stride: 5120,
            format: .rgba8888,
            offset: 0,
            flags: 1,
            reserved: 0
        )
        let msg = DisplayMessage.showResource(seq: 123, resource: res)
        let wire = msg.encodePacket()
        #expect(wire.count == 24 + 32)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(fileDescriptor: serverFD, enableVsyncTimer: false)
        let sem = DispatchSemaphore(value: 0)
        let box = LockedBox<DisplayResourceFrameHeader>()
        session.onResourceFrame = { seq, header in
            if seq == 123 {
                box.set(header)
                sem.signal()
            }
        }
        session.start()
        defer { session.stop() }

        try DisplaySession.writeFully(fd: clientFD, data: wire)
        let doneHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        #expect(try DisplayMessage.decode(header: doneHdr, payload: Data()) == .done(seq: 123))
        #expect(sem.wait(timeout: .now() + 2.0) == .success)
        #expect(box.get() == res)
    }

    @Test("MINP 16-byte input packets and InputSession stream cleanly over socketpair")
    func inputProtocolAndSession() throws {
        let tap = InputEventBuilder.touchDown(x: 640, y: 680, trackingID: 1) + InputEventBuilder.touchUp()
        #expect(tap.count == 12)
        for pkt in tap {
            let encoded = pkt.encode()
            #expect(encoded.count == 16)
            #expect(Array(encoded[0..<4]) == [0x50, 0x4E, 0x49, 0x4D]) // "MINP" LE
            #expect(InputPacket.decode(from: encoded) == pkt)
        }
        #expect(InputEventBuilder.linuxKeyCode(forMacKeyCode: 0x24) == 28) // Return -> KEY_ENTER

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        defer { Darwin.close(guestFD) }

        let session = InputSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        session.startMonitoring()
        defer { session.stop() }

        try session.send(tap)
        let raw = try DisplaySession.readFully(fd: guestFD, count: tap.count * 16)
        for i in 0..<tap.count {
            let slice = raw.subdata(in: (i * 16)..<((i + 1) * 16))
            #expect(InputPacket.decode(from: slice) == tap[i])
        }
    }

    @Test("MDISP_RESIZE (12) round-trips and DisplaySession.sendResize transmits new geometry")
    func dynamicResizeProtocol() throws {
        let resized = DisplayGeometry(width: 1440, height: 900, refreshHz: 120, dpi: 220)
        let msg = DisplayMessage.resize(resized)
        let wire = msg.encodePacket()
        #expect(wire.count == 24 + 16)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(fileDescriptor: serverFD, enableVsyncTimer: false)
        session.start()
        defer { session.stop() }

        try session.sendResize(resized)
        let hdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        let payload = try DisplaySession.readFully(fd: clientFD, count: Int(hdr.payloadLength))
        #expect(try DisplayMessage.decode(header: hdr, payload: payload) == .resize(resized))
        #expect(session.geometry == resized)
    }

    @Test("MCLP 16-byte clipboard protocol and ClipboardSession handle bidirectional UTF-8 sync and IME commit")
    func clipboardProtocolAndSession() throws {
        let sample = "Hello HarmonyOS 你好 2026"
        let encoded = try ClipboardMessage.commitText(sample).encodePacket()
        #expect(Array(encoded[0..<4]) == [0x50, 0x4C, 0x43, 0x4D]) // "MCLP" LE

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        defer { Darwin.close(guestFD) }

        let session = ClipboardSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        let recvSem = DispatchSemaphore(value: 0)
        let textBox = LockedBox<String>()
        session.onGuestTextReceived = { text in
            textBox.set(text)
            recvSem.signal()
        }
        session.onHostTextRequested = { "host-clip-value" }
        session.start()
        defer { session.stop() }

        // Guest sends SET_TEXT -> host receives text and replies ACK
        try DisplaySession.writeFully(fd: guestFD, data: try ClipboardMessage.setText(sample).encodePacket())
        #expect(recvSem.wait(timeout: .now() + 2.0) == .success)
        #expect(textBox.get() == sample)
        let ackHdr = try ClipboardPacketHeader.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16))
        #expect(ackHdr.type == .ack && ackHdr.flags == 0)

        // Guest sends GET_TEXT -> host replies SET_TEXT("host-clip-value")
        try DisplaySession.writeFully(fd: guestFD, data: try ClipboardMessage.getText.encodePacket())
        let getHdr = try ClipboardPacketHeader.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16))
        let getPay = try DisplaySession.readFully(fd: guestFD, count: Int(getHdr.payloadLength))
        #expect(try ClipboardMessage.decode(header: getHdr, payload: getPay) == .setText("host-clip-value"))
    }

    @Test("DisplayMetalView aspect-fit coordinate projection and landscape resize guard")
    func aspectFitCoordinateProjectionAndResizeGuard() throws {
        // Portrait cramped canvas must be rejected so HarmonyOS PC never resizes to portrait
        #expect(DisplayMetalView.guardedLandscapeGeometry(viewPoints: CGSize(width: 370, height: 600), refreshHz: 120, backingScale: 2.0) == nil)
        #expect(DisplayMetalView.guardedLandscapeGeometry(viewPoints: CGSize(width: 740, height: 1200), refreshHz: 120, backingScale: 2.0) == nil)

        // Landscape fullscreen MacBook Pro 16" (1728 x 1117 pt) clamps & 8-pixel aligns
        let guarded = try #require(
            DisplayMetalView.guardedLandscapeGeometry(viewPoints: CGSize(width: 1728, height: 1117), refreshHz: 120, backingScale: 2.0)
        )
        #expect(guarded.width == 1728)
        #expect(guarded.height == 1112)
        #expect(guarded.dpi == 160)
        #expect(guarded.width % 8 == 0 && guarded.height % 8 == 0)

        // Retina HiDPI mode scales up to 2x clamped to 2560x1600 @ 320 DPI
        let retinaGuarded = try #require(
            DisplayMetalView.guardedLandscapeGeometry(viewPoints: CGSize(width: 1280, height: 800), refreshHz: 120, backingScale: 2.0, retinaHiDPI: true)
        )
        #expect(retinaGuarded.width == 2560)
        #expect(retinaGuarded.height == 1600)
        #expect(retinaGuarded.dpi == 320)

        // Pillarboxed/letterboxed 1280x800 frame inside 1728x1117 fullscreen bounds
        let bounds = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let frameSize = CGSize(width: 1280, height: 800)
        let contentRect = DisplayMetalView.aspectFitRect(contentSize: frameSize, in: bounds)
        #expect(abs(contentRect.width - 1728.0) < 0.5)
        #expect(abs(contentRect.height - 1080.0) < 0.5)
        #expect(abs(contentRect.minY - 18.5) < 0.5)

        // Center click maps to exact center of inputRange
        let center = DisplayMetalView.mapViewPointToGuest(
            point: CGPoint(x: 864.0, y: 558.5),
            viewBounds: bounds,
            frameSize: frameSize,
            inputRange: frameSize
        )
        #expect(center.insideContent)
        #expect(abs(Int(center.x) - 640) <= 1)
        #expect(abs(Int(center.y) - 400) <= 1)

        // Top-left of content rect (AppKit maxY) maps to guest (0, 0)
        let topLeft = DisplayMetalView.mapViewPointToGuest(
            point: CGPoint(x: contentRect.minX + 0.1, y: contentRect.maxY - 0.1),
            viewBounds: bounds,
            frameSize: frameSize,
            inputRange: frameSize
        )
        #expect(topLeft.insideContent)
        #expect(topLeft.x <= 1 && topLeft.y <= 1)

        // Click inside top/bottom letterbox bar is flagged outside content
        let barClick = DisplayMetalView.mapViewPointToGuest(
            point: CGPoint(x: 864.0, y: 2.0),
            viewBounds: bounds,
            frameSize: frameSize,
            inputRange: frameSize
        )
        #expect(!barClick.insideContent)

        // Post-resize fullscreen (1728x1116 rendered frame) still maps clicks into boot EVIOCGABS (1280x800)
        // Clicking 50% X, 92% down from top (8% from bottom in AppKit Y) hits (640, 736) in boot space
        let resizedBounds = CGRect(x: 0, y: 0, width: 1728, height: 1116)
        let resizedFrame = CGSize(width: 1728, height: 1116)
        let bootInputRange = CGSize(width: 1280, height: 800)
        let postResizeClick = DisplayMetalView.mapViewPointToGuest(
            point: CGPoint(x: 864.0, y: 1116.0 * 0.08),
            viewBounds: resizedBounds,
            frameSize: resizedFrame,
            inputRange: bootInputRange
        )
        #expect(postResizeClick.insideContent)
        #expect(abs(Int(postResizeClick.x) - 640) <= 1)
        #expect(abs(Int(postResizeClick.y) - 735) <= 2)

        // Async single-keystroke send arrives immediately over socketpair
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        defer { Darwin.close(guestFD) }

        let session = InputSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        session.startMonitoring()
        defer { session.stop() }

        let t0 = Date()
        let keyDown = InputEventBuilder.key(linuxCode: 30, pressed: true) // KEY_A
        session.sendAsync(keyDown)
        let raw = try DisplaySession.readFully(fd: guestFD, count: keyDown.count * 16)
        let dtMs = Date().timeIntervalSince(t0) * 1000.0
        #expect(dtMs < 200.0)
        #expect(InputPacket.decode(from: raw.subdata(in: 0..<16)) == keyDown[0])
        #expect(InputPacket.decode(from: raw.subdata(in: 16..<32)) == keyDown[1])
    }

    @Test("DisplayMetalView chrome-aware window sizing yields exact 16:10 canvas with zero black bars")
    func chromeAwareWindowSizing() throws {
        let desired = CGSize(width: 1440, height: 900)
        let chrome = CGSize(width: 0, height: 52) // macOS unified toolbar height

        // Unclamped fit on 1728x1050 screen: canvas stays exact 1440x900, window is 1440x952
        let spacious = DisplayMetalView.chromeAwareWindowFrame(
            desiredCanvasSize: desired,
            chromeSize: chrome,
            visibleScreenFrame: CGRect(x: 0, y: 0, width: 1728, height: 1050)
        )
        #expect(spacious.canvasSize == CGSize(width: 1440, height: 900))
        #expect(spacious.windowFrame.size == CGSize(width: 1440, height: 952))
        let fitRect1 = DisplayMetalView.aspectFitRect(contentSize: CGSize(width: 2880, height: 1800), in: CGRect(origin: .zero, size: spacious.canvasSize))
        #expect(abs(fitRect1.width - spacious.canvasSize.width) < 0.5)
        #expect(abs(fitRect1.height - spacious.canvasSize.height) < 0.5)

        // Vertically clamped on shorter 1512x920 screen: preserves exact 16:10 aspect ratio -> 0 pillarbox
        let clamped = DisplayMetalView.chromeAwareWindowFrame(
            desiredCanvasSize: desired,
            chromeSize: chrome,
            visibleScreenFrame: CGRect(x: 0, y: 0, width: 1512, height: 920)
        )
        #expect(clamped.windowFrame.height <= 920)
        #expect(clamped.windowFrame.width <= 1512)
        let aspectDelta = abs((clamped.canvasSize.width / clamped.canvasSize.height) - (1440.0 / 900.0))
        #expect(aspectDelta < 0.002)
        let fitRect2 = DisplayMetalView.aspectFitRect(contentSize: CGSize(width: 2880, height: 1800), in: CGRect(origin: .zero, size: clamped.canvasSize))
        #expect(abs(fitRect2.width - clamped.canvasSize.width) < 1.0)
        #expect(abs(fitRect2.height - clamped.canvasSize.height) < 1.0)
    }

    @Test("FrameProfiler computes accurate P50/P95/P99 latency percentiles and drop rates")
    func frameProfilerStats() {
        let profiler = FrameProfiler(enabled: true)
        var t: UInt64 = 1_000_000_000
        profiler.recordFrame(atNs: t)
        // 90 frames at 8.33 ms (120 Hz), 7 frames at 25 ms (>20 ms drop), 3 frames at 40 ms (>33 ms drop)
        for _ in 0..<90 {
            t += 8_330_000
            profiler.recordFrame(atNs: t)
            profiler.recordPresentDelay(ms: 1.5)
        }
        for _ in 0..<7 {
            t += 25_000_000
            profiler.recordFrame(atNs: t)
            profiler.recordPresentDelay(ms: 4.0)
        }
        for _ in 0..<3 {
            t += 40_000_000
            profiler.recordFrame(atNs: t)
            profiler.recordPresentDelay(ms: 12.0)
        }
        let s = profiler.snapshot()
        #expect(s.sampleCount == 101)
        #expect(s.intervalCount == 100)
        #expect(abs(s.p50IntervalMs - 8.33) < 0.05)
        #expect(abs(s.p95IntervalMs - 25.0) < 0.1)
        #expect(abs(s.p99IntervalMs - 40.0) < 0.1)
        #expect(s.dropGt20MsCount == 10)
        #expect(abs(s.dropGt20MsPct - 10.0) < 0.05)
        #expect(s.dropGt33MsCount == 3)
        #expect(abs(s.dropGt33MsPct - 3.0) < 0.05)
        #expect(s.presentDelaySampleCount == 100)
        #expect(abs(s.p50PresentDelayMs - 1.5) < 0.05)
        #expect(abs(s.p99PresentDelayMs - 12.0) < 0.05)
    }

    @Test("MINPUT_DEV_MOUSE absolute PC pointer packets encode hover, right-click, and anchored scroll")
    func pcMousePointerPackets() {
        let move = InputEventBuilder.pointerMove(x: 1440, y: 900)
        #expect(move.count == 3)
        #expect(move.allSatisfy { $0.device == .mouse })
        #expect(move[0].evType == LinuxInputEventType.abs.rawValue && move[0].evCode == LinuxInputCode.absX && move[0].evValue == 1440)
        #expect(move[1].evType == LinuxInputEventType.abs.rawValue && move[1].evCode == LinuxInputCode.absY && move[1].evValue == 900)
        #expect(move[2].evType == LinuxInputEventType.syn.rawValue && move[2].evCode == LinuxInputCode.synReport)

        let rightDown = InputEventBuilder.pointerButton(x: 500, y: 300, code: LinuxInputCode.btnRight, pressed: true)
        #expect(rightDown.count == 4)
        #expect(rightDown[2].evType == LinuxInputEventType.key.rawValue && rightDown[2].evCode == LinuxInputCode.btnRight && rightDown[2].evValue == 1)
        #expect(rightDown[3].evType == LinuxInputEventType.syn.rawValue)

        let scroll = InputEventBuilder.pointerScroll(x: 640, y: 400, deltaY: -1, hiResY: -120)
        #expect(scroll.count == 5)
        #expect(scroll[0].evCode == LinuxInputCode.absX && scroll[0].evValue == 640)
        #expect(scroll[1].evCode == LinuxInputCode.absY && scroll[1].evValue == 400)
        #expect(scroll[2].evCode == LinuxInputCode.relWheel && scroll[2].evValue == -1)
        #expect(scroll[3].evCode == LinuxInputCode.relWheelHiRes && scroll[3].evValue == -120)
        #expect(scroll[4].evType == LinuxInputEventType.syn.rawValue)
    }

    @Test("DisplaySession external VSYNC mode delivers CAMetalDisplayLink-driven VSYNC ticks")
    func externalDisplayLinkVsyncMode() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(fileDescriptor: serverFD, geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160), enableVsyncTimer: true)
        session.setExternalVsyncEnabled(true)
        let vsyncSem = DispatchSemaphore(value: 0)
        session.onVsyncSent = { _ in vsyncSem.signal() }
        session.start()
        defer { session.stop() }

        // Guest sends DISPLAY -> receives HELLO
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.display.encodePacket())
        let helloHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        let helloPay = try DisplaySession.readFully(fd: clientFD, count: Int(helloHdr.payloadLength))
        guard case .hello = try DisplayMessage.decode(header: helloHdr, payload: helloPay) else {
            Issue.record("Expected HELLO")
            return
        }

        // Trigger external display-link VSYNC
        let targetTs: UInt64 = 123_456_789_000
        session.sendExternalVsync(timestampNs: targetTs)
        #expect(vsyncSem.wait(timeout: .now() + 2.0) == .success)

        let vsyncHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        let vsyncPay = try DisplaySession.readFully(fd: clientFD, count: Int(vsyncHdr.payloadLength))
        #expect(try DisplayMessage.decode(header: vsyncHdr, payload: vsyncPay) == .vsync(timestampNs: targetTs))
    }

    @Test("DisplayMetalView initializes CAMetalDisplayLink off-main-thread and accepts background texture submits")
    @MainActor
    func displayMetalViewOffMainThreadSubmission() throws {
        let view = try DisplayMetalView(
            frameRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        defer { view.stopDisplayLink() }

        #expect(view.device != nil)
        let frame = DisplayFrame(
            seq: 1,
            width: 64,
            height: 64,
            stride: 64 * 4,
            format: .rgba8888,
            pixels: Data(repeating: 0x7F, count: 64 * 64 * 4)
        )
        let bgDone = DispatchSemaphore(value: 0)
        let submitRef = UncheckedViewRef(view: view)
        DispatchQueue.global(qos: .userInteractive).async {
            submitRef.view.submitCPUFrame(frame)
            bgDone.signal()
        }
        #expect(bgDone.wait(timeout: .now() + 2.0) == .success)
        view.preferredFramesPerSecond = 60
        #expect(view.preferredFramesPerSecond == 60)

        // Verify .rgba16Float EDR configuration toggles cleanly with SDR .bgra8Unorm
        #expect(view.backingPixelFormat == .rgba16Float)
        view.enableEDR = false
        #expect(view.backingPixelFormat == .bgra8Unorm)
        view.enableEDR = true
        #expect(view.backingPixelFormat == .rgba16Float)

        // Verify synchronous host-private GPU snapshot blit ring accepts rapid multi-frame MTLTexture submits
        if let dev = view.device {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: 64,
                height: 64,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            if let tex = dev.makeTexture(descriptor: desc) {
                for seq in 0..<8 {
                    let gain: Float = (seq % 2 == 0) ? 1.0 : 2.5
                    view.submitTexture(tex, forceOpaqueAlpha: true, edrGain: gain)
                }
            }
        }
    }

    @Test("EDR gain wire encoding and 10-bit/16-bit HDR display formats round-trip cleanly")
    func edrGainAndHDRFormatsRoundTrip() throws {
        let encoded = DisplayWireProtocol.encodeEDRGain(3.25, baseFlags: DisplayWireProtocol.frameFlagOpaque)
        #expect((encoded.flags & DisplayWireProtocol.frameFlagOpaque) != 0)
        #expect((encoded.flags & DisplayWireProtocol.frameFlagHasEDRGain) != 0)
        #expect(abs(DisplayWireProtocol.decodeEDRGain(flags: encoded.flags, bits: encoded.bits) - 3.25) < 0.001)

        // Default SDR (gain <= 1.0) clears EDR flag
        let sdrEncoded = DisplayWireProtocol.encodeEDRGain(1.0, baseFlags: DisplayWireProtocol.frameFlagOpaque)
        #expect((sdrEncoded.flags & DisplayWireProtocol.frameFlagHasEDRGain) == 0)
        #expect(DisplayWireProtocol.decodeEDRGain(flags: sdrEncoded.flags, bits: sdrEncoded.bits) == 1.0)

        let resFlags = DisplayWireProtocol.encodeColorSpace(.bt2020HLG, baseFlags: encoded.flags)
        let resHdr = DisplayResourceFrameHeader(
            resourceID: 11,
            width: 2880,
            height: 1800,
            stride: 2880 * 4,
            format: .rgba1010102,
            offset: 0,
            flags: resFlags,
            reserved: encoded.bits
        )
        let resDecoded = try DisplayResourceFrameHeader.decode(from: resHdr.encode())
        #expect(resDecoded.format == .rgba1010102)
        #expect(resDecoded.colorSpace == .bt2020HLG)
        #expect(abs(resDecoded.edrGain - 3.25) < 0.001)

        // Verify PQ and DisplayP3 color space flags round-trip without clobbering opaque/EDR bits
        let pqFlags = DisplayWireProtocol.encodeColorSpace(.bt2020PQ, baseFlags: encoded.flags)
        #expect(DisplayWireProtocol.decodeColorSpace(flags: pqFlags) == .bt2020PQ)
        #expect((pqFlags & DisplayWireProtocol.frameFlagOpaque) != 0)
        #expect((pqFlags & DisplayWireProtocol.frameFlagHasEDRGain) != 0)
        let p3Flags = DisplayWireProtocol.encodeColorSpace(.displayP3, baseFlags: 0)
        #expect(DisplayWireProtocol.decodeColorSpace(flags: p3Flags) == .displayP3)

        // RGBA16Float frame round-trips through DisplayMessage.show with edrGain preserved
        let floatPixels = Data(count: 4 * 4 * 8)
        let f16Frame = DisplayFrame(
            seq: 9,
            width: 4,
            height: 4,
            stride: 4 * 8,
            format: .rgba16Float,
            flags: DisplayWireProtocol.frameFlagOpaque,
            edrGain: 2.0,
            pixels: floatPixels
        )
        let wire = DisplayMessage.show(seq: 9, frame: f16Frame).encodePacket()
        let hdr = try DisplayPacketHeader.decode(from: wire.prefix(24))
        let decoded = try DisplayMessage.decode(header: hdr, payload: wire.dropFirst(24))
        guard case .show(let seq, let outFrame) = decoded else {
            Issue.record("Expected show frame")
            return
        }
        #expect(seq == 9)
        #expect(outFrame.format == .rgba16Float)
        #expect(abs(outFrame.edrGain - 2.0) < 0.001)
    }

    @Test("MINPUT_DEV_TOUCHPAD encodes MT Type-B multi-finger gestures with top-left Y inversion")
    func touchpadMultiFingerProtocol() {
        let topLeft = InputEventBuilder.normalizedToTouchpad(x: 0.0, y: 1.0)
        #expect(topLeft.x == 0 && topLeft.y == 0)
        let bottomRight = InputEventBuilder.normalizedToTouchpad(x: 1.0, y: 0.0)
        #expect(bottomRight.x == 4800 && bottomRight.y == 3200)

        // 2-finger gesture begin
        let twoFinger = InputEventBuilder.touchpadFrame(
            activeContacts: [
                .init(slot: 0, trackingID: 1, x: 400, y: 400, isNew: true),
                .init(slot: 1, trackingID: 2, x: 600, y: 400, isNew: true),
            ],
            releasedSlots: [],
            previousFingerCount: 0
        )
        #expect(twoFinger.allSatisfy { $0.device == .touchpad })
        #expect(twoFinger.contains { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnTouch && $0.evValue == 1 })
        #expect(twoFinger.contains { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnToolDoubletap && $0.evValue == 1 })
        #expect(twoFinger.last?.evType == LinuxInputEventType.syn.rawValue)

        // Transition to 3-finger gesture
        let threeFinger = InputEventBuilder.touchpadFrame(
            activeContacts: [
                .init(slot: 0, trackingID: 1, x: 420, y: 380, isNew: false),
                .init(slot: 1, trackingID: 2, x: 620, y: 380, isNew: false),
                .init(slot: 2, trackingID: 3, x: 820, y: 380, isNew: true),
            ],
            releasedSlots: [],
            previousFingerCount: 2
        )
        #expect(threeFinger.contains { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnToolDoubletap && $0.evValue == 0 })
        #expect(threeFinger.contains { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnToolTripletap && $0.evValue == 1 })

        // Release all 3 fingers
        let releaseAll = InputEventBuilder.touchpadFrame(
            activeContacts: [],
            releasedSlots: [0, 1, 2],
            previousFingerCount: 3
        )
        let releasedIDs = releaseAll.filter {
            $0.evType == LinuxInputEventType.abs.rawValue && $0.evCode == LinuxInputCode.absMTTrackingID && $0.evValue == -1
        }
        #expect(releasedIDs.count == 3)
        #expect(releaseAll.contains { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnToolTripletap && $0.evValue == 0 })
        #expect(releaseAll.contains { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnTouch && $0.evValue == 0 })
    }

    @Test("TrackpadScrollFilter suppresses full AppKit momentum tail without leaking onto mouse while allowing discrete scroll wheels")
    func trackpadScrollFilterSuppressesDoubleMomentum() {
        var filter = TrackpadScrollFilter()
        let began: UInt = 1 << 0
        let changed: UInt = 1 << 2
        let ended: UInt = 1 << 3

        // 1. Before any trackpad touch, discrete wheel mouse forwards cleanly
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: false, phaseRaw: 0, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)

        // 2. 2-finger indirect trackpad flick engages event4 and suppresses scrollWheel
        filter.noteIndirectTouches(activeCount: 2, gestureActive: true)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: began, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: changed, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)

        // 3. Staggered 2->1 finger lift ends event4 multi-finger gesture immediately (preventing
        //    1-finger BTN_TOOL_FINGER cursor drift) while continuing to suppress AppKit scroll/momentum.
        filter.noteIndirectTouches(activeCount: 1, gestureActive: false)
        #expect(filter.touchpadGestureActive == false)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: changed, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)

        // 4. All fingers lift (touchesEnded) -> HarmonyOS libinput decelerates on event4, while AppKit
        //    emits a long momentumPhase tail (e.g. 120 ticks over 1.5s): ZERO packets may leak!
        filter.cancelGesture()
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: ended, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: 0, momentumPhaseRaw: began, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)
        for _ in 0..<120 {
            #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: 0, momentumPhaseRaw: changed, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)
        }
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: 0, momentumPhaseRaw: ended, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == false)

        // 5. Even after trackpad use, physical discrete scroll-wheel mouse STILL works cleanly
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: false, phaseRaw: 0, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)

        // 6. Smooth/hi-res physical mice (e.g. Logitech MX / Logi Options+ / MOS) with
        //    hasPreciseDeltas=true and phase=0 MUST forward even after trackpad use on a MacBook!
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: 0, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)

        // 7. Apple Magic Mouse / phased smooth mouse with activeTouchCount==0 MUST forward
        //    its own began/changed/ended + momentum phases after trackpad momentum finished!
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: began, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: changed, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: ended, momentumPhaseRaw: 0, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: 0, momentumPhaseRaw: began, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)
        #expect(filter.shouldForwardScrollWheelToMouse(hasPreciseDeltas: true, phaseRaw: 0, momentumPhaseRaw: ended, phaseBeganMask: began, phaseEndedOrCancelledMask: ended) == true)

        // 8. Verify discrete slow-notch (deltaY = -0.1) & smooth delta accumulation emit exact
        //    matched (REL_WHEEL = d, REL_WHEEL_HI_RES = d * 120) pairs and zero bare hi-res frames
        let slowNotch = filter.resolveMouseScrollDeltas(
            scrollingDeltaY: -0.1, scrollingDeltaX: 0.0, fallbackDeltaY: -0.1, fallbackDeltaX: 0.0, hasPreciseDeltas: false
        )
        #expect(slowNotch.deltaY == -1 && slowNotch.hiResY == -120)

        let smooth1 = filter.resolveMouseScrollDeltas(
            scrollingDeltaY: -4.0, scrollingDeltaX: 0.0, fallbackDeltaY: 0.0, fallbackDeltaX: 0.0, hasPreciseDeltas: true, nowNs: 1_000_000_000
        )
        #expect(smooth1.deltaY == 0 && smooth1.hiResY == 0)
        let smooth2 = filter.resolveMouseScrollDeltas(
            scrollingDeltaY: -4.0, scrollingDeltaX: 0.0, fallbackDeltaY: 0.0, fallbackDeltaX: 0.0, hasPreciseDeltas: true, nowNs: 1_016_000_000
        )
        #expect(smooth2.deltaY == -1 && smooth2.hiResY == -120)
    }

    @Test("MDISP_DISPLAY_CAPS (13) encodes to exact 48 bytes and streams on handshake + live update")
    func displayCapabilitiesProtocolAndSession() throws {
        let caps = DisplayCapabilities(
            flags: DisplayCapabilities.flagEDREnabled | DisplayCapabilities.flagP3Supported
                | DisplayCapabilities.flagEDRSupported | DisplayCapabilities.flagBuiltin,
            maxRefreshHz: 120,
            physicalWidthMM: 344,
            physicalHeightMM: 215,
            currentEDRHeadroom: 4.0,
            potentialEDRHeadroom: 16.0,
            referenceEDRHeadroom: 0.0,
            sdrWhiteNits: 400.0,
            peakLuminanceNits: 1600.0,
            maxAverageNits: 1000.0,
            minLuminanceNits: 0.001,
            backingScale: 2.0
        )
        let encodedPayload = caps.encode()
        #expect(encodedPayload.count == 48)
        let decoded = try DisplayCapabilities.decode(from: encodedPayload)
        #expect(decoded == caps)
        #expect(decoded.edrEnabled && decoded.supportsP3 && decoded.supportsEDR && decoded.isBuiltin && !decoded.isReferenceMode)

        // Verify live socketpair sends HELLO -> DISPLAY_CAPS on handshake + live update
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(
            fileDescriptor: hostFD,
            geometry: DisplayGeometry(width: 2880, height: 1800, refreshHz: 120, dpi: 240),
            displayCapabilities: caps,
            enableVsyncTimer: false
        )
        session.start()
        defer { session.stop() }

        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.display.encodePacket())
        let helloHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        _ = try DisplaySession.readFully(fd: clientFD, count: Int(helloHdr.payloadLength))
        #expect(helloHdr.type == .hello)

        let capsHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        let capsPay = try DisplaySession.readFully(fd: clientFD, count: Int(capsHdr.payloadLength))
        #expect(capsHdr.type == .displayCaps)
        #expect(try DisplayMessage.decode(header: capsHdr, payload: capsPay) == .displayCaps(caps))

        // Live headroom update transmits a new MDISP_DISPLAY_CAPS packet
        var updated = caps
        updated.currentEDRHeadroom = 2.5
        updated.peakLuminanceNits = 1000.0
        try session.sendDisplayCapabilities(updated)
        let updHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        let updPay = try DisplaySession.readFully(fd: clientFD, count: Int(updHdr.payloadLength))
        #expect(try DisplayMessage.decode(header: updHdr, payload: updPay) == .displayCaps(updated))
    }

    @Test("LinearEDRMetrics recovers gamma-2.2 SDR white to 1.000 and proves > 1.0 HDR luminance headroom")
    func linearEDRMetricsVerifiesSDRWhiteAndHDRHeadroom() {
        // HarmonyOS dims SDR white by r = (1 / edrGain)^(1 / 2.2) in gamma space; HDR highlight sits at 1.0.
        let edrGain: Float = 4.0
        let sdrByte = UInt8((pow(1.0 / Double(edrGain), 1.0 / 2.2) * 255.0).rounded())
        var pixels = Data(count: 4 * 4 * 4)
        for i in 0..<16 {
            let v: UInt8 = (i == 0) ? 255 : sdrByte
            pixels[i * 4 + 0] = v
            pixels[i * 4 + 1] = v
            pixels[i * 4 + 2] = v
            pixels[i * 4 + 3] = 255
        }
        let enc = DisplayWireProtocol.encodeEDRGain(
            edrGain,
            baseFlags: DisplayWireProtocol.encodeColorSpace(.displayP3, baseFlags: DisplayWireProtocol.frameFlagOpaque)
        )
        let frame = DisplayFrame(
            seq: 1,
            width: 4,
            height: 4,
            stride: 16,
            format: .rgba8888,
            flags: enc.flags,
            edrGain: edrGain,
            pixels: pixels
        )
        let metrics = frame.analyzeLinearEDR(maxEDRHeadroom: 6.0, sdrWhiteNits: 266.0)
        #expect(abs(metrics.sdrWhiteReference - 1.0) < 0.01)
        #expect(metrics.maxLinearLuminance > 3.5)
        #expect(metrics.p50LinearLuminance < 1.05)
        #expect(metrics.p90LinearLuminance < 1.05)
        #expect(metrics.pctPixelsAbove1_0 > 0.0)

        // Simulated 1-frame full-screen bright flash: un-dimmed white SDR pixels paired with premature edrGain=4.0
        let flashPixels = Data(repeating: 255, count: 4 * 4 * 4)
        let flashFrame = DisplayFrame(
            seq: 2,
            width: 4,
            height: 4,
            stride: 16,
            format: .rgba8888,
            flags: enc.flags,
            edrGain: edrGain,
            pixels: flashPixels
        )
        let flashMetrics = flashFrame.analyzeLinearEDR(maxEDRHeadroom: 6.0, sdrWhiteNits: 266.0)
        #expect(flashMetrics.p50LinearLuminance > 3.5)
        #expect(flashMetrics.p90LinearLuminance > 3.5)
    }

    @Test("InputSession coalesces back-to-back pointer moves while preserving strict button ordering barriers")
    func inputSessionCoalescesPointerMovesAcrossBarriers() throws {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        defer { Darwin.close(guestFD) }

        // Shrink socket buffer slightly and fire a burst of moves -> button down -> moves -> button up.
        let session = InputSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        session.startMonitoring()
        defer { session.stop() }

        for i in 1...120 {
            session.sendAsync(InputEventBuilder.pointerMove(x: Int32(i * 4), y: Int32(i * 2)))
        }
        session.sendAsync(InputEventBuilder.pointerButton(x: 480, y: 240, code: LinuxInputCode.btnLeft, pressed: true))
        for i in 1...120 {
            session.sendAsync(InputEventBuilder.pointerMove(x: Int32(500 + i), y: Int32(300 + i)))
        }
        session.sendAsync(InputEventBuilder.pointerButton(x: 620, y: 420, code: LinuxInputCode.btnLeft, pressed: false))

        // Read all packets until BTN_LEFT release SYN_REPORT arrives.
        var received: [InputPacket] = []
        var sawDown = false
        var sawUp = false
        while !sawUp {
            let chunk = try DisplaySession.readFully(fd: guestFD, count: 16)
            let pkt = try #require(InputPacket.decode(from: chunk))
            received.append(pkt)
            if pkt.evType == LinuxInputEventType.key.rawValue && pkt.evCode == LinuxInputCode.btnLeft {
                if pkt.evValue == 1 { sawDown = true }
                if pkt.evValue == 0 {
                    // Consume trailing SYN_REPORT
                    let syn = try #require(InputPacket.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16)))
                    received.append(syn)
                    sawUp = true
                }
            }
        }
        #expect(sawDown && sawUp)
        // Verify ordering: BTN_LEFT down precedes BTN_LEFT up and final coordinates precede release.
        let downIdx = try #require(received.firstIndex { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnLeft && $0.evValue == 1 })
        let upIdx = try #require(received.firstIndex { $0.evType == LinuxInputEventType.key.rawValue && $0.evCode == LinuxInputCode.btnLeft && $0.evValue == 0 })
        #expect(downIdx < upIdx)
        // Must have coalesced redundant moves instead of transmitting all 240 * 3 = 720 move packets
        #expect(received.count < 720)
        #expect(session.coalescedMoveCount > 0)
    }

    @Test("DisplaySession onResourceFrameAsync defers MDISP_DONE until completion callback fires")
    func displaySessionAsyncResourceFrameDefersDone() throws {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(fileDescriptor: hostFD, enableVsyncTimer: false)
        let receivedSem = DispatchSemaphore(value: 0)
        let releaseSem = DispatchSemaphore(value: 0)
        session.onResourceFrameAsync = { seq, _, done in
            #expect(seq == 99)
            receivedSem.signal()
            DispatchQueue.global(qos: .userInteractive).async {
                _ = releaseSem.wait(timeout: .now() + 2.0)
                done()
            }
        }
        session.start()
        defer { session.stop() }

        let res = DisplayResourceFrameHeader(
            resourceID: 55,
            width: 1280,
            height: 800,
            stride: 5120,
            format: .rgba8888,
            offset: 0,
            flags: 1,
            reserved: 0
        )
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.showResource(seq: 99, resource: res).encodePacket())
        #expect(receivedSem.wait(timeout: .now() + 2.0) == .success)

        // MDISP_DONE must NOT have been sent yet while blit is pending
        var pfd = pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)
        #expect(Darwin.poll(&pfd, 1, 20) == 0)

        // Release async completion -> MDISP_DONE(99) arrives immediately
        releaseSem.signal()
        let doneHdr = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        #expect(try DisplayMessage.decode(header: doneHdr, payload: Data()) == .done(seq: 99))
    }

    @Test("DisplaySession pipelined onResourceFrameAsync emits MDISP_DONE in strict FIFO seq order")
    func displaySessionPipelinedAsyncDoneStrictFIFO() throws {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(fileDescriptor: hostFD, enableVsyncTimer: false)
        let release100 = DispatchSemaphore(value: 0)
        let got101 = DispatchSemaphore(value: 0)
        session.onResourceFrameAsync = { seq, _, done in
            if seq == 100 {
                DispatchQueue.global(qos: .userInteractive).async {
                    _ = release100.wait(timeout: .now() + 2.0)
                    done()
                }
            } else {
                // Deliberately complete seq=101 BEFORE seq=100!
                done()
                got101.signal()
            }
        }
        session.start()
        defer { session.stop() }

        let res = DisplayResourceFrameHeader(
            resourceID: 55,
            width: 1280,
            height: 800,
            stride: 5120,
            format: .rgba8888,
            offset: 0,
            flags: 1,
            reserved: 0
        )
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.showResource(seq: 100, resource: res).encodePacket())
        try DisplaySession.writeFully(fd: clientFD, data: DisplayMessage.showResource(seq: 101, resource: res).encodePacket())
        #expect(got101.wait(timeout: .now() + 2.0) == .success)

        // Even though seq=101 completed first, neither DONE may arrive before seq=100 finishes
        var pfd = pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)
        #expect(Darwin.poll(&pfd, 1, 20) == 0)

        // Releasing seq=100 flushes DONE(100) followed strictly by DONE(101)
        release100.signal()
        let h1 = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        let h2 = try DisplayPacketHeader.decode(from: try DisplaySession.readFully(fd: clientFD, count: 24))
        #expect(try DisplayMessage.decode(header: h1, payload: Data()) == .done(seq: 100))
        #expect(try DisplayMessage.decode(header: h2, payload: Data()) == .done(seq: 101))
    }

    @Test("DisplayMetalView async snapshot blit invokes completion callbacks across >6-frame ring wraparound")
    @MainActor
    func displayMetalViewAsyncSnapshotRingWraparound() throws {
        let view = try DisplayMetalView(
            frameRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        defer { view.stopDisplayLink() }
        let dev = try #require(view.device)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 64, height: 64, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let tex = try #require(dev.makeTexture(descriptor: desc))

        let count = 16
        let group = DispatchGroup()
        for i in 0..<count {
            group.enter()
            let gain: Float = (i % 3 == 0) ? 3.0 : 1.0
            view.submitTexture(tex, forceOpaqueAlpha: true, edrGain: gain, colorSpace: .displayP3) {
                group.leave()
            }
        }
        #expect(group.wait(timeout: .now() + 5.0) == .success)
    }

    @Test("MDISP_CURSOR (14) encodes 32-byte header + optional pixels, streams fire-and-forget, and drives DisplayMetalView overlay")
    @MainActor
    func hardwareCursorProtocolAndMetalOverlay() throws {
        // 1. Bitmap update (4x4 RGBA8888, negative x for edge clipping, premultiplied)
        let cursorPixels = Data(repeating: 0xFF, count: 4 * 4 * 4)
        let bitmapUpdate = DisplayCursorUpdate(
            x: -2,
            y: 120,
            width: 4,
            height: 4,
            stride: 16,
            format: .rgba8888,
            flags: DisplayCursorUpdate.flagVisible | DisplayCursorUpdate.flagHasPixels | DisplayCursorUpdate.flagPremultiplied,
            pixels: cursorPixels
        )
        let bitmapWire = DisplayMessage.cursor(bitmapUpdate).encodePacket()
        #expect(bitmapWire.count == 24 + 32 + 64)

        // 2. Move-only update (0 pixel bytes, exact 24+32 bytes)
        let moveUpdate = DisplayCursorUpdate(
            x: 1440,
            y: 900,
            width: 0,
            height: 0,
            stride: 0,
            format: .rgba8888,
            flags: DisplayCursorUpdate.flagVisible,
            pixels: Data()
        )
        let moveWire = DisplayMessage.cursor(moveUpdate).encodePacket()
        #expect(moveWire.count == 24 + 32)

        // 3. Hide update (flags = 0)
        let hideUpdate = DisplayCursorUpdate(x: 0, y: 0, flags: 0)
        let hideWire = DisplayMessage.cursor(hideUpdate).encodePacket()
        #expect(hideWire.count == 24 + 32)

        // Verify live fire-and-forget delivery over DisplaySession socketpair
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let clientFD = fds[1]
        defer { Darwin.close(clientFD) }

        let session = DisplaySession(fileDescriptor: hostFD, enableVsyncTimer: false)
        let receivedBox = LockedArrayBox<DisplayCursorUpdate>()
        let allReceivedSem = DispatchSemaphore(value: 0)
        session.onCursorUpdate = { update in
            let count = receivedBox.append(update)
            if count == 3 {
                allReceivedSem.signal()
            }
        }
        session.start()
        defer { session.stop() }

        try DisplaySession.writeFully(fd: clientFD, data: bitmapWire)
        try DisplaySession.writeFully(fd: clientFD, data: moveWire)
        try DisplaySession.writeFully(fd: clientFD, data: hideWire)
        #expect(allReceivedSem.wait(timeout: .now() + 2.0) == .success)

        // Fire-and-forget: host must NOT send MDISP_DONE replies for MDISP_CURSOR
        var pfd = pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)
        #expect(Darwin.poll(&pfd, 1, 20) == 0)

        #expect(receivedBox.snapshot() == [bitmapUpdate, moveUpdate, hideUpdate])

        // Verify DisplayMetalView compiles cursor pipelines (SDR + EDR) and accepts cursor updates cleanly
        let view = try DisplayMetalView(
            frameRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        defer { view.stopDisplayLink() }
        view.submitCursor(bitmapUpdate)
        view.submitCursor(moveUpdate)
        view.submitCursor(hideUpdate)

        // Verify DisplayFrame.compositing renders the cursor bitmap once at exact signed coordinates
        let bgPixels = Data(repeating: 0x00, count: 16 * 16 * 4)
        let bg = DisplayFrame(seq: 1, width: 16, height: 16, stride: 64, format: .rgba8888, pixels: bgPixels)
        let composited = bg.compositing(cursor: moveUpdate, cachedPixels: bitmapUpdate)
        // moveUpdate is out of 16x16 bounds (1440, 900) -> clipped cleanly with 0 pixels touched
        #expect(composited.analyze().nonBlackPixels == 0)
        let inBounds = bg.compositing(cursor: bitmapUpdate)
        // bitmapUpdate is 4x4 white at (-2, 120) -> out of 16x16 Y; test (-2, 4) -> visible 2x4 = 8 white pixels
        let edgeCursor = DisplayCursorUpdate(
            x: -2,
            y: 4,
            width: 4,
            height: 4,
            stride: 16,
            format: .rgba8888,
            flags: DisplayCursorUpdate.flagVisible | DisplayCursorUpdate.flagHasPixels | DisplayCursorUpdate.flagPremultiplied,
            pixels: cursorPixels
        )
        #expect(inBounds.analyze().nonBlackPixels == 0)
        let edgeComposited = bg.compositing(cursor: edgeCursor)
        #expect(edgeComposited.analyze().nonBlackPixels == 8)
    }

    @Test("Auto-resize supports native 16-inch Retina fullscreen 3456x2160 and proportional clamping")
    func autoResizeNativeFullScreenAndProportionalClamp() throws {
        // 16" MacBook Pro native Space Full Screen (1728x1080 pt @ 2x) -> exact 3456x2160
        let mbp16 = try #require(
            DisplayMetalView.guardedLandscapeGeometry(
                viewPoints: CGSize(width: 1728, height: 1080),
                refreshHz: 120,
                backingScale: 2.0,
                retinaHiDPI: true
            )
        )
        #expect(mbp16.width == 3456)
        #expect(mbp16.height == 2160)
        #expect(mbp16.dpi == 320)
        #expect(mbp16.width % 8 == 0 && mbp16.height % 8 == 0)

        // 16" MacBook Pro full panel including notch (1728x1117 pt @ 2x) -> 3456x2232 (8-px aligned)
        let mbp16Tall = try #require(
            DisplayMetalView.guardedLandscapeGeometry(
                viewPoints: CGSize(width: 1728, height: 1117),
                refreshHz: 120,
                backingScale: 2.0,
                retinaHiDPI: true
            )
        )
        #expect(mbp16Tall.width == 3456)
        #expect(mbp16Tall.height == 2232)
        #expect(mbp16Tall.width % 8 == 0 && mbp16Tall.height % 8 == 0)

        // 5K Studio Display (2560x1440 pt @ 2x = 5120x2880) proportionally downscales to 3840x2160 (exact 16:9)
        let display5K = try #require(
            DisplayMetalView.guardedLandscapeGeometry(
                viewPoints: CGSize(width: 2560, height: 1440),
                refreshHz: 60,
                backingScale: 2.0,
                retinaHiDPI: true
            )
        )
        #expect(display5K.width == 3840)
        #expect(display5K.height == 2160)
        let aspectDiff = abs((Double(display5K.width) / Double(display5K.height)) - (16.0 / 9.0))
        #expect(aspectDiff < 0.002)
    }

    @Test("DisplayWindowFrameStore persists, clears, and clamps off-screen frames safely")
    func displayWindowFrameStoreRoundTripAndClamping() throws {
        let suiteName = "org.macmony.tests.windowframe.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(DisplayWindowFrameStore.load(from: defaults) == nil)

        let saved = CGRect(x: 120, y: 80, width: 1440, height: 952)
        DisplayWindowFrameStore.save(saved, to: defaults)
        #expect(DisplayWindowFrameStore.load(from: defaults) == saved)

        // Invalid tiny frame is ignored
        DisplayWindowFrameStore.save(CGRect(x: 0, y: 0, width: 200, height: 100), to: defaults)
        #expect(DisplayWindowFrameStore.load(from: defaults) == saved)

        // On-screen frame stays intact
        let primary = CGRect(x: 0, y: 0, width: 1728, height: 1080)
        let clampedOnScreen = DisplayWindowFrameStore.clampedFrame(saved, visibleScreens: [primary], fallbackScreen: primary)
        #expect(clampedOnScreen == saved)

        // Disconnected external monitor frame at x=3000 is rescued onto primary screen
        let offScreen = CGRect(x: 3000, y: 1500, width: 2000, height: 1300)
        let rescued = DisplayWindowFrameStore.clampedFrame(offScreen, visibleScreens: [primary], fallbackScreen: primary)
        #expect(rescued.width <= primary.width && rescued.height <= primary.height)
        #expect(rescued.minX >= primary.minX && rescued.maxX <= primary.maxX)
        #expect(rescued.minY >= primary.minY && rescued.maxY <= primary.maxY)

        DisplayWindowFrameStore.clear(from: defaults)
        #expect(DisplayWindowFrameStore.load(from: defaults) == nil)
    }

    @Test("DisplayMetalView defaults to live auto-resize, rememberWindowState OFF, and native Space Full Screen")
    @MainActor
    func displayMetalViewFullScreenAndWindowDefaults() throws {
        let controller = try DisplayWindowController(
            title: "HarmonyOS PC",
            geometry: DisplayGeometry(width: 1440, height: 900, refreshHz: 120, dpi: 160)
        )
        let view = controller.metalView
        defer { view.stopDisplayLink() }
        let win = try #require(controller.window)

        #expect(view.autoResizeGuestDisplay == true)
        #expect(view.rememberWindowState == false)
        #expect(win.isRestorable == false)
        #expect(win.styleMask.contains(.resizable))
        #expect(win.collectionBehavior.contains(.fullScreenPrimary))
        #expect(!win.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(!win.collectionBehavior.contains(.fullScreenNone))
        let toggleFSItem = NSMenuItem(
            title: "Enter Full Screen",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        #expect(win.validateUserInterfaceItem(toggleFSItem) == true)

        // Toggling rememberWindowState updates NSWindow.isRestorable live
        view.rememberWindowState = true
        #expect(win.isRestorable == true)
        view.rememberWindowState = false
        #expect(win.isRestorable == false)

        // Verify MacmonyApp uses a value-singleton WindowGroup with .windowFullScreenBehavior(.enabled)
        // so SwiftUI never demotes the Display window to .fullScreenAuxiliary inside Full Screen.
        let testFileURL = URL(fileURLWithPath: #filePath)
        let appSwiftURL = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MacmonyApp/App/MacmonyApp.swift")
        let appSrc = try String(contentsOf: appSwiftURL, encoding: .utf8)
        #expect(appSrc.contains("id: \"display\", for: String.self"))
        #expect(appSrc.contains(".windowFullScreenBehavior(.enabled)"))
        #expect(appSrc.contains(".defaultLaunchBehavior(.suppressed)"))
    }

    @Test("MacmonyApp en and zh-Hans Localizable.strings have 100% key parity, valid format specifiers, and zero dangling L10n keys")
    func localizationKeyAndFormatParity() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let macosRoot = testFileURL
            .deletingLastPathComponent() // MacmonyDisplayTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
        let appRoot = macosRoot.appendingPathComponent("Sources/MacmonyApp")
        let enURL = appRoot.appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let zhURL = appRoot.appendingPathComponent("Resources/zh-Hans.lproj/Localizable.strings")

        func parseStrings(_ url: URL) throws -> [String: String] {
            let data = try Data(contentsOf: url)
            let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            return try #require(obj as? [String: String])
        }

        let enDict = try parseStrings(enURL)
        let zhDict = try parseStrings(zhURL)

        let enKeys = Set(enDict.keys)
        let zhKeys = Set(zhDict.keys)
        #expect(enKeys.count >= 120)
        #expect(enKeys.subtracting(zhKeys).isEmpty, "Missing in zh-Hans: \(enKeys.subtracting(zhKeys).sorted())")
        #expect(zhKeys.subtracting(enKeys).isEmpty, "Extra in zh-Hans: \(zhKeys.subtracting(enKeys).sorted())")

        let specRegex = try NSRegularExpression(pattern: "%(?:\\d+\\$)?(?:\\.\\d+)?(?:ll|l)?[@duf]")
        func formatSpecs(_ s: String) -> [String] {
            let ns = s as NSString
            return specRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
                .map { ns.substring(with: $0.range) }
                .sorted()
        }

        for key in enKeys.sorted() {
            let enVal = try #require(enDict[key])
            let zhVal = try #require(zhDict[key])
            #expect(!enVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en value for \(key)")
            #expect(!zhVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans value for \(key)")
            #expect(formatSpecs(enVal) == formatSpecs(zhVal), "Format specifier mismatch for \(key): en=\(enVal) zh=\(zhVal)")
        }

        // Spot-check key zh-Hans translations (window title may be "MateBook Pro" brand name)
        #expect(zhDict["window.display.title"] == "MateBook Pro" || zhDict["window.display.title"] == "鸿蒙电脑")
        #expect(zhDict["control.action.start"] == "启动")
        #expect(zhDict["settings.display.rememberWindowState"] == "记住上次虚拟机窗口状态")
        #expect(zhDict["menu.vm.title"] == "虚拟机")
        #expect(zhDict["settings.tab.display"] == "显示")

        // Scan every .swift file in Sources/MacmonyApp for L10n.tr("...") / L10n.fmt("...") keys
        let l10nRegex = try NSRegularExpression(pattern: #"L10n\.(?:tr|fmt)\(\s*"([^"]+)""#)
        let enumerator = try #require(FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil))
        var referencedKeys: Set<String> = []
        while let fileURL = enumerator.nextObject() as? URL {
            guard fileURL.pathExtension == "swift" else { continue }
            let src = try String(contentsOf: fileURL, encoding: .utf8)
            let ns = src as NSString
            for match in l10nRegex.matches(in: src, range: NSRange(location: 0, length: ns.length)) {
                referencedKeys.insert(ns.substring(with: match.range(at: 1)))
            }
        }
        #expect(referencedKeys.count >= 100)
        #expect(referencedKeys.subtracting(enKeys).isEmpty, "Dangling L10n keys missing from en: \(referencedKeys.subtracting(enKeys).sorted())")
        #expect(referencedKeys.subtracting(zhKeys).isEmpty, "Dangling L10n keys missing from zh-Hans: \(referencedKeys.subtracting(zhKeys).sorted())")
    }

    @Test("MDISP_FRAME_HAS_LOGICAL_SIZE preserves backing texture dims while decoding logical ROG scene dims")
    @MainActor
    func logicalSizeWireRoundTripAndPresentationDims() throws {
        // 1. MDISP_SHOW_RESOURCE with 3456x2160 backing texture and 3456x2056 logical scene size
        let res = DisplayResourceFrameHeader(
            resourceID: 77,
            width: 3456,
            height: 2160,
            stride: 3456 * 4,
            format: .rgba8888,
            flags: DisplayWireProtocol.frameFlagOpaque,
            logicalWidth: 3456,
            logicalHeight: 2056
        )
        let resPacket = DisplayMessage.showResource(seq: 42, resource: res).encodePacket()
        let resHdr = try DisplayPacketHeader.decode(from: resPacket.subdata(in: 0..<DisplayWireProtocol.headerSize))
        #expect((resHdr.flags & 0xFFFF) == 3456)
        #expect(((resHdr.flags >> 16) & 0xFFFF) == 2056)
        let resPay = resPacket.subdata(in: DisplayWireProtocol.headerSize..<resPacket.count)
        let decodedResMsg = try DisplayMessage.decode(header: resHdr, payload: resPay)
        guard case .showResource(let seq, let decodedRes) = decodedResMsg else {
            Issue.record("Expected showResource")
            return
        }
        #expect(seq == 42)
        #expect(decodedRes.width == 3456 && decodedRes.height == 2160)
        #expect(decodedRes.logicalWidth == 3456 && decodedRes.logicalHeight == 2056)
        #expect((decodedRes.flags & DisplayWireProtocol.frameFlagHasLogicalSize) != 0)

        // 2. Backward compatibility: when flag bit 5 is unset, logical dims fall back to backing dims
        let legacyRes = DisplayResourceFrameHeader(
            resourceID: 78,
            width: 2880,
            height: 1800,
            stride: 2880 * 4,
            format: .rgba8888
        )
        let legacyPkt = DisplayMessage.showResource(seq: 43, resource: legacyRes).encodePacket()
        let legacyHdr = try DisplayPacketHeader.decode(from: legacyPkt.subdata(in: 0..<DisplayWireProtocol.headerSize))
        #expect(legacyHdr.flags == 0)
        let legacyPay = legacyPkt.subdata(in: DisplayWireProtocol.headerSize..<legacyPkt.count)
        if case .showResource(_, let decLegacy) = try DisplayMessage.decode(header: legacyHdr, payload: legacyPay) {
            #expect(decLegacy.logicalWidth == 2880 && decLegacy.logicalHeight == 1800)
        } else {
            Issue.record("Expected legacy showResource")
        }

        // 3. MDISP_SHOW CPU frame logical dims round-trip
        let pixels = Data(repeating: 0xAA, count: 16 * 12 * 4)
        let cpuFrame = DisplayFrame(
            seq: 9,
            width: 16,
            height: 12,
            stride: 64,
            format: .rgba8888,
            pixels: pixels,
            logicalWidth: 16,
            logicalHeight: 10
        )
        let cpuPkt = DisplayMessage.show(seq: 9, frame: cpuFrame).encodePacket()
        let cpuHdr = try DisplayPacketHeader.decode(from: cpuPkt.subdata(in: 0..<DisplayWireProtocol.headerSize))
        let cpuPay = cpuPkt.subdata(in: DisplayWireProtocol.headerSize..<cpuPkt.count)
        if case .show(_, let decCPU) = try DisplayMessage.decode(header: cpuHdr, payload: cpuPay) {
            #expect(decCPU.width == 16 && decCPU.height == 12)
            #expect(decCPU.logicalWidth == 16 && decCPU.logicalHeight == 10)
        } else {
            Issue.record("Expected show frame")
        }

        // 4. DisplayMetalView uses logical presentation dims while keeping backing texture size intact
        let view = try DisplayMetalView(
            frameRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            geometry: DisplayGeometry(width: 2880, height: 1800, refreshHz: 120, dpi: 320)
        )
        defer { view.stopDisplayLink() }
        let dev = try #require(view.device)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 64, height: 48, mipmapped: false)
        td.usage = [.shaderRead]
        let tex = try #require(dev.makeTexture(descriptor: td))
        view.submitTexture(tex, logicalWidth: 64, logicalHeight: 40, forceOpaqueAlpha: true)
        #expect(view.currentFrameDimensions.width == 64)
        #expect(view.currentFrameDimensions.height == 40)
    }

    @Test("DisplayMetalView cursor tracking uses single NSTrackingArea(.cursorUpdate) and recovers cleanly on focus/resize")
    @MainActor
    func displayMetalViewCursorOwnershipRecovery() throws {
        let controller = try DisplayWindowController(
            title: "HarmonyOS PC",
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        let view = controller.metalView
        defer { view.stopDisplayLink() }

        view.updateTrackingAreas()
        let cursorAreas = view.trackingAreas.filter { $0.options.contains(.cursorUpdate) }
        #expect(cursorAreas.count == 1)

        // When no frame is active or window is not key, syncing restores host cursor cleanly.
        view.syncHostCursorForCurrentMouseLocation()
        #expect(view.isHostCursorSuppressed == false)

        // Calling resetCursorRects must discard legacy cursor rects so they cannot fight .cursorUpdate.
        view.resetCursorRects()
        view.restoreHostCursor()
        #expect(view.isHostCursorSuppressed == false)
    }

    @Test("VsyncPhaseScheduler computes exact phase-lead delays for 120 Hz and 60 Hz")
    func vsyncPhaseSchedulerMath() {
        // 120 Hz (8.333 ms) with 3.0 ms lead -> 5.333 ms delay
        let d120 = VsyncPhaseScheduler.computeScheduleDelaySeconds(periodSeconds: 1.0 / 120.0, phaseLeadMs: 3.0)
        #expect(abs(d120 - (1.0 / 120.0 - 0.003)) < 1e-6)

        // 60 Hz (16.667 ms) with 3.0 ms lead -> 13.667 ms delay
        let d60 = VsyncPhaseScheduler.computeScheduleDelaySeconds(periodSeconds: 1.0 / 60.0, phaseLeadMs: 3.0)
        #expect(abs(d60 - (1.0 / 60.0 - 0.003)) < 1e-6)

        // 0 ms lead disables phase shifting (fires immediately)
        #expect(VsyncPhaseScheduler.computeScheduleDelaySeconds(periodSeconds: 1.0 / 120.0, phaseLeadMs: 0.0) == 0.0)

        // Lead covering the full frame period fires immediately instead of negative delay
        #expect(VsyncPhaseScheduler.computeScheduleDelaySeconds(periodSeconds: 1.0 / 120.0, phaseLeadMs: 9.0) == 0.0)
    }

    @Test("MCLP v2 rich clipboard encodes/decodes PNG images, HTML+plain, TIFF->PNG transcoding, and loop suppression")
    @MainActor
    func richMediaClipboardProtocolSessionAndPasteboardTranscode() throws {
        // 1. HTML wire format (u32 html_len + u32 plain_len + html + plain) & empty 0B response
        let htmlPayload = ClipboardHTMLPayload(html: "<b>Hello</b> 鸿蒙", plainText: "Hello 鸿蒙")
        let htmlPkt = try ClipboardMessage.setHTML(htmlPayload).encodePacket()
        let htmlHdr = try ClipboardPacketHeader.decode(from: htmlPkt.prefix(ClipboardWireProtocol.headerSize))
        #expect(htmlHdr.type == .setHTML && htmlHdr.version == 1)
        let decodedHTML = try ClipboardMessage.decode(header: htmlHdr, payload: htmlPkt.dropFirst(ClipboardWireProtocol.headerSize))
        #expect(decodedHTML == .setHTML(htmlPayload))

        let emptyHTMLPkt = try ClipboardMessage.setHTML(ClipboardHTMLPayload(html: "", plainText: "")).encodePacket()
        let emptyHdr = try ClipboardPacketHeader.decode(from: emptyHTMLPkt.prefix(ClipboardWireProtocol.headerSize))
        #expect(emptyHdr.payloadLength == 0)
        #expect(try ClipboardMessage.decode(header: emptyHdr, payload: Data()) == .setHTML(ClipboardHTMLPayload(html: "", plainText: "")))

        // 2. TIFF -> PNG transcoding via ImageIO produces valid PNG header
        let bitmapRep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 8,
            pixelsHigh: 8,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let tiffData = try #require(bitmapRep.tiffRepresentation)
        let pngData = try #require(HostPasteboardSynchronizer.transcodeToPNG(tiffData))
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(pngData.prefix(8)) == pngMagic)

        // 3. Isolated NSPasteboard write & read round-trip + loop suppression fingerprint
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let sync = HostPasteboardSynchronizer(onHostContentChanged: { _ in })
        sync.applyGuestContent(.html(htmlPayload), to: pb)
        #expect(HostPasteboardSynchronizer.readPasteboardHTML(from: pb) == htmlPayload)
        sync.applyGuestContent(.imagePNG(pngData), to: pb)
        #expect(HostPasteboardSynchronizer.readPasteboardPNG(from: pb) == pngData)
        #expect(ClipboardContentFingerprint.compute(for: .imagePNG(pngData)) == ClipboardContentFingerprint.compute(for: .imagePNG(pngData)))
        #expect(ClipboardContentFingerprint.compute(for: .text("a")) != ClipboardContentFingerprint.compute(for: .text("b")))

        // 4. Live socketpair ClipboardSession round-trip for setImage/getImage and setHTML/getHTML
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let hostFD = fds[0]
        let guestFD = fds[1]
        defer { Darwin.close(guestFD) }

        let imgSem = DispatchSemaphore(value: 0)
        let htmlSem = DispatchSemaphore(value: 0)
        let recvImgBox = LockedBox<Data>()
        let recvHTMLBox = LockedBox<ClipboardHTMLPayload>()

        let session = ClipboardSession(fileDescriptor: hostFD, closeFileDescriptorOnStop: true)
        session.onGuestImageReceived = { data in
            recvImgBox.set(data)
            imgSem.signal()
        }
        session.onHostImageRequested = { pngData }
        session.onGuestHTMLReceived = { payload in
            recvHTMLBox.set(payload)
            htmlSem.signal()
        }
        session.onHostHTMLRequested = { htmlPayload }
        session.start()
        defer { session.stop() }

        // Guest sends PNG image -> Host receives & ACKs
        try DisplaySession.writeFully(fd: guestFD, data: try ClipboardMessage.setImage(pngData).encodePacket())
        #expect(imgSem.wait(timeout: .now() + 2.0) == .success)
        #expect(recvImgBox.get() == pngData)
        let ack1 = try ClipboardPacketHeader.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16))
        #expect(ack1.type == .ack && ack1.flags == 0)

        // Guest sends HTML -> Host receives & ACKs
        try DisplaySession.writeFully(fd: guestFD, data: try ClipboardMessage.setHTML(htmlPayload).encodePacket())
        #expect(htmlSem.wait(timeout: .now() + 2.0) == .success)
        #expect(recvHTMLBox.get() == htmlPayload)
        let ack2 = try ClipboardPacketHeader.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16))
        #expect(ack2.type == .ack && ack2.flags == 0)

        // Guest requests host PNG image -> Host responds with MCLP_SET_IMAGE
        try DisplaySession.writeFully(fd: guestFD, data: try ClipboardMessage.getImage.encodePacket())
        let imgHdr = try ClipboardPacketHeader.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16))
        let imgPay = try DisplaySession.readFully(fd: guestFD, count: Int(imgHdr.payloadLength))
        #expect(try ClipboardMessage.decode(header: imgHdr, payload: imgPay) == .setImage(pngData))

        // Guest requests host HTML -> Host responds with MCLP_SET_HTML
        try DisplaySession.writeFully(fd: guestFD, data: try ClipboardMessage.getHTML.encodePacket())
        let gHtmlHdr = try ClipboardPacketHeader.decode(from: try DisplaySession.readFully(fd: guestFD, count: 16))
        let gHtmlPay = try DisplaySession.readFully(fd: guestFD, count: Int(gHtmlHdr.payloadLength))
        #expect(try ClipboardMessage.decode(header: gHtmlHdr, payload: gHtmlPay) == .setHTML(htmlPayload))
    }

    @Test("keyDown IME guard rejects AppKit PUA arrow/function keys while preserving CJK IME commits")
    func imeKeyGuardRejectsAppKitFunctionKeys() {
        // Arrow keys (U+F700..U+F703), Home/End/FwdDel/F1 must NEVER route through IME commitText
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x7B, modifiers: [], characters: "\u{F702}") == false) // Left
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x7C, modifiers: [], characters: "\u{F703}") == false) // Right
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x7E, modifiers: [], characters: "\u{F700}") == false) // Up
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x7D, modifiers: [], characters: "\u{F701}") == false) // Down
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x75, modifiers: [], characters: "\u{F728}") == false) // Fwd Delete
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x73, modifiers: [], characters: "\u{F729}") == false) // Home
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x7A, modifiers: [], characters: "\u{F704}") == false) // F1
        // Even with an arbitrary keyCode, any PUA or control scalar is rejected
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x00, modifiers: [], characters: "\u{F702}") == false)
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x00, modifiers: [], characters: "\u{0008}") == false)
        // Plain ASCII & Space go via EV_KEY, not IME
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x31, modifiers: [], characters: " ") == false)
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x00, modifiers: [], characters: "a") == false)
        // Real CJK / Unicode text commits pass cleanly when no Cmd/Ctrl/Opt modifier is held
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x00, modifiers: [], characters: "你好") == true)
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x00, modifiers: [], characters: "é") == true)
        #expect(DisplayMetalView.shouldCommitCharactersAsIME(keyCode: 0x00, modifiers: [.command], characters: "你好") == false)
    }

    @Test("Touchpad MT-B frames pack host NSEvent.timestamp delta in 0.1 ms units into SYN_REPORT.reserved")
    func touchpadFramePacksTimestampDeltaInReserved() throws {
        // 8.33 ms -> 83 tenths of a ms
        #expect(InputEventBuilder.encodeDeltaTenthsMs(0.00833) == 83)
        #expect(InputEventBuilder.encodeDeltaTenthsMs(nil) == 0)
        #expect(InputEventBuilder.encodeDeltaTenthsMs(0.0) == 0)
        #expect(InputEventBuilder.encodeDeltaTenthsMs(0.5) == 0) // > 250 ms resets to guest wall clock

        let frame = InputEventBuilder.touchpadFrame(
            activeContacts: [
                .init(slot: 0, trackingID: 1, x: 400, y: 400, isNew: false),
                .init(slot: 1, trackingID: 2, x: 600, y: 400, isNew: false),
            ],
            releasedSlots: [],
            previousFingerCount: 2,
            deltaTenthsMs: 83
        )
        let syn = try #require(frame.last)
        #expect(syn.device == .touchpad && syn.evType == 0 && syn.evCode == 0 && syn.reserved == 83)
        let decoded = try #require(InputPacket.decode(from: syn.encode()))
        #expect(decoded == syn && decoded.reserved == 83)
    }

    @Test("Full Screen presentation options auto-hide menu bar, Dock, and toolbar without conflicting flags")
    @MainActor
    func fullScreenPresentationOptionsAutoHidesMenuBarAndToolbar() throws {
        let fromEmpty = DisplayMetalView.fullScreenPresentationOptions(for: [])
        #expect(fromEmpty.isSuperset(of: [.fullScreen, .autoHideMenuBar, .autoHideToolbar]))
        #expect(fromEmpty.contains(.autoHideDock))
        #expect(!fromEmpty.contains(.hideMenuBar))
        #expect(!fromEmpty.contains(.hideDock))

        // Conflicting .hideMenuBar / .hideDock flags are stripped cleanly to avoid AppKit exceptions.
        let fromConflicting = DisplayMetalView.fullScreenPresentationOptions(for: [.fullScreen, .hideMenuBar, .hideDock])
        #expect(fromConflicting.isSuperset(of: [.fullScreen, .autoHideDock, .autoHideMenuBar, .autoHideToolbar]))
        #expect(!fromConflicting.contains(.hideMenuBar))
        #expect(!fromConflicting.contains(.hideDock))

        // Live DisplayWindowController & delegate proxy return the auto-hiding full-screen options.
        let controller = try DisplayWindowController(
            title: "MateBook Pro",
            geometry: DisplayGeometry(width: 1440, height: 900, refreshHz: 120, dpi: 160)
        )
        defer { controller.metalView.stopDisplayLink() }
        let win = try #require(controller.window)

        let viaController = controller.window(win, willUseFullScreenPresentationOptions: [.fullScreen, .autoHideDock])
        #expect(viaController.isSuperset(of: [.fullScreen, .autoHideMenuBar, .autoHideToolbar]))

        let viaWindowDelegate = try #require(
            win.delegate?.window?(win, willUseFullScreenPresentationOptions: [.fullScreen])
        )
        #expect(viaWindowDelegate.isSuperset(of: [.fullScreen, .autoHideMenuBar, .autoHideToolbar]))
    }

    @Test("onWindowShouldClose guards window close cleanly while forwarding SwiftUI/host NSWindowDelegate")
    @MainActor
    func windowShouldCloseGuardAndDelegateForwarding() throws {
        // 1. DisplayWindowController path (CLI & tests): nil -> true, false -> false, true -> true, no double calls.
        let controller = try DisplayWindowController(
            title: "MateBook Pro",
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        let view = controller.metalView
        defer { view.stopDisplayLink() }
        let ctrlWin = try #require(controller.window)

        #expect(view.onWindowShouldClose == nil)
        #expect(ctrlWin.delegate?.windowShouldClose?(ctrlWin) == true)

        var callCount = 0
        view.onWindowShouldClose = {
            callCount += 1
            return false
        }
        #expect(ctrlWin.delegate?.windowShouldClose?(ctrlWin) == false)
        #expect(callCount == 1)

        view.onWindowShouldClose = {
            callCount += 1
            return true
        }
        #expect(ctrlWin.delegate?.windowShouldClose?(ctrlWin) == true)
        #expect(callCount == 2)

        var controllerWillCloseFired = false
        controller.onWindowWillClose = { controllerWillCloseFired = true }
        ctrlWin.close()
        #expect(controllerWillCloseFired == true)

        // 2. Pre-existing NSWindowDelegate path (simulating SwiftUI's AppKitWindowDelegate).
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        let hostDelegate = MockHostWindowDelegate()
        hostWindow.delegate = hostDelegate

        let embeddedView = try DisplayMetalView(
            frameRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        defer { embeddedView.stopDisplayLink() }
        hostWindow.contentView = embeddedView

        // Proxy wraps hostDelegate without losing its selectors or full-screen options.
        #expect(hostWindow.delegate != nil)
        #expect((hostWindow.delegate as AnyObject) !== hostDelegate)
        #expect(hostWindow.delegate?.responds(to: #selector(NSWindowDelegate.windowDidResize(_:))) == true)
        #expect(hostWindow.delegate?.responds(to: #selector(NSWindowDelegate.windowWillClose(_:))) == true)

        let fsOpts = try #require(
            hostWindow.delegate?.window?(hostWindow, willUseFullScreenPresentationOptions: [.fullScreen])
        )
        #expect(fsOpts.isSuperset(of: [.fullScreen, .autoHideMenuBar, .autoHideToolbar]))
        #expect(hostDelegate.fullScreenOptionsCallCount == 1)

        // When onWindowShouldClose returns false, closing is aborted before consulting hostDelegate.
        embeddedView.onWindowShouldClose = { false }
        #expect(hostWindow.delegate?.windowShouldClose?(hostWindow) == false)
        #expect(hostDelegate.shouldCloseCallCount == 0)

        // When onWindowShouldClose returns true, hostDelegate.windowShouldClose is forwarded cleanly.
        embeddedView.onWindowShouldClose = { true }
        hostDelegate.allowClose = false
        #expect(hostWindow.delegate?.windowShouldClose?(hostWindow) == false)
        #expect(hostDelegate.shouldCloseCallCount == 1)

        hostDelegate.allowClose = true
        #expect(hostWindow.delegate?.windowShouldClose?(hostWindow) == true)
        #expect(hostDelegate.shouldCloseCallCount == 2)

        // When onWindowShouldClose is nil, hostDelegate decides (default true).
        embeddedView.onWindowShouldClose = nil
        #expect(hostWindow.delegate?.windowShouldClose?(hostWindow) == true)
        #expect(hostDelegate.shouldCloseCallCount == 3)

        // Removing the view restores the original host delegate cleanly.
        hostWindow.contentView = nil
        #expect((hostWindow.delegate as AnyObject) === hostDelegate)

        // Re-attaching and closing forwards windowWillClose to hostDelegate via NotificationCenter.
        hostWindow.contentView = embeddedView
        hostWindow.close()
        #expect(hostDelegate.willCloseCallCount == 1)

        // 3. Regression: if the underlying forwardedDelegate deallocates while the proxy is still
        //    installed on the NSWindow, cached NSNotificationCenter callbacks (windowDidResize:,
        //    windowWillClose:, etc.) must safely no-op without unrecognized-selector crashes, while
        //    responds(to:) accurately stops reporting those forwarded-only selectors.
        let orphanWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        orphanWindow.isReleasedWhenClosed = false
        let orphanView = try DisplayMetalView(
            frameRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        defer { orphanView.stopDisplayLink() }
        weak var weakEphemeralDelegate: MockHostWindowDelegate?
        autoreleasepool {
            let ephemeralDelegate = MockHostWindowDelegate()
            weakEphemeralDelegate = ephemeralDelegate
            orphanWindow.delegate = ephemeralDelegate
            orphanWindow.contentView = orphanView
            #expect(orphanWindow.delegate?.responds(to: #selector(NSWindowDelegate.windowWillClose(_:))) == true)
            #expect(orphanWindow.delegate?.responds(to: #selector(NSWindowDelegate.windowDidResize(_:))) == true)
        }
        #expect(weakEphemeralDelegate == nil)
        #expect(orphanWindow.delegate?.responds(to: #selector(NSWindowDelegate.windowWillClose(_:))) == false)
        #expect(orphanWindow.delegate?.responds(to: #selector(NSWindowDelegate.windowDidResize(_:))) == false)
        #expect(orphanWindow.delegate?.windowShouldClose?(orphanWindow) == true)
        // Fire both live resize and close notifications after forwardedDelegate has deallocated.
        orphanWindow.setContentSize(NSSize(width: 1320, height: 820))
        orphanWindow.close()
    }

    @Test("Mac editing shortcut mapping converts ⌘C/V/X/A/Z/⌘⇧Z/S/F to Ctrl chords without hijacking system shortcuts")
    @MainActor
    func macEditShortcutsMappingAndEvdevSequence() throws {
        // 1. Pure helper maps all 7 editing shortcuts when enabled with .command (and optional .shift).
        let expectedMapped: [(UInt16, NSEvent.ModifierFlags, UInt16)] = [
            (0x08, [.command], 46),         // ⌘C -> KEY_C
            (0x09, [.command], 47),         // ⌘V -> KEY_V
            (0x07, [.command], 45),         // ⌘X -> KEY_X
            (0x00, [.command], 30),         // ⌘A -> KEY_A
            (0x06, [.command], 44),         // ⌘Z -> KEY_Z (Undo)
            (0x06, [.command, .shift], 44), // ⌘⇧Z -> KEY_Z (Redo)
            (0x01, [.command], 31),         // ⌘S -> KEY_S
            (0x03, [.command], 33),         // ⌘F -> KEY_F
        ]
        for (macCode, mods, linuxCode) in expectedMapped {
            #expect(DisplayMetalView.mappedControlKeyCodeForCommandShortcut(keyCode: macCode, modifiers: mods, enabled: true) == linuxCode)
            // Disabled setting must never map.
            #expect(DisplayMetalView.mappedControlKeyCodeForCommandShortcut(keyCode: macCode, modifiers: mods, enabled: false) == nil)
        }

        // Plain keys or non-Command chords must never map.
        #expect(DisplayMetalView.mappedControlKeyCodeForCommandShortcut(keyCode: 0x08, modifiers: [], enabled: true) == nil)
        #expect(DisplayMetalView.mappedControlKeyCodeForCommandShortcut(keyCode: 0x08, modifiers: [.control], enabled: true) == nil)
        #expect(DisplayMetalView.mappedControlKeyCodeForCommandShortcut(keyCode: 0x08, modifiers: [.option], enabled: true) == nil)

        // Forbidden macOS & VM shortcuts must NEVER be hijacked.
        let forbidden: [(UInt16, NSEvent.ModifierFlags)] = [
            (0x0C, [.command]),                  // ⌘Q
            (0x0D, [.command]),                  // ⌘W
            (0x2B, [.command]),                  // ⌘,
            (0x04, [.command]),                  // ⌘H
            (0x2E, [.command]),                  // ⌘M
            (0x0F, [.command]),                  // ⌘R
            (0x2F, [.command]),                  // ⌘.
            (0x02, [.command, .shift]),          // ⌘⇧D
            (0x22, [.command, .shift]),          // ⌘⇧I
            (0x03, [.command, .control]),        // ⌘⌃F (Full Screen)
            (0x23, [.command, .option]),         // ⌘⌥P (Pause/Resume)
            (0x08, [.command, .option]),         // ⌘⌥C
            (0x08, [.command, .control]),        // ⌘⌃C
        ]
        for (macCode, mods) in forbidden {
            #expect(DisplayMetalView.mappedControlKeyCodeForCommandShortcut(keyCode: macCode, modifiers: mods, enabled: true) == nil)
        }

        // 2. Live performKeyEquivalent emits clean evdev sequence and releases held KEY_LEFTMETA first.
        let controller = try DisplayWindowController(
            title: "MateBook Pro",
            geometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 120, dpi: 160)
        )
        let view = controller.metalView
        defer { view.stopDisplayLink() }
        let win = try #require(controller.window)
        #expect(view.mapMacEditShortcuts == true)
        #expect(win.makeFirstResponder(view) == true)

        let captured = LockedArrayBox<InputPacket>()
        view.onInputPackets = { packets in
            for pkt in packets {
                _ = captured.append(pkt)
            }
        }

        // Press Left Command first so KEY_LEFTMETA (125) is tracked in pressedKeys.
        let cmdDown = try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 1.0,
            windowNumber: win.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 0x37
        ))
        view.flagsChanged(with: cmdDown)
        let beforeCopyCount = captured.snapshot().count

        // Trigger ⌘C while focused -> must release KEY_LEFTMETA (125), then Ctrl+C down/up.
        let cmdC = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 1.1,
            windowNumber: win.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 0x08
        ))
        #expect(view.performKeyEquivalent(with: cmdC) == true)
        let copyKeyEvents = captured.snapshot()
            .dropFirst(beforeCopyCount)
            .filter { $0.evType == LinuxInputEventType.key.rawValue }
            .map { ($0.evCode, $0.evValue) }
        #expect(copyKeyEvents.count == 5)
        #expect(copyKeyEvents[0] == (125, 0)) // KEY_LEFTMETA up
        #expect(copyKeyEvents[1] == (29, 1))  // KEY_LEFTCTRL down
        #expect(copyKeyEvents[2] == (46, 1))  // KEY_C down
        #expect(copyKeyEvents[3] == (46, 0))  // KEY_C up
        #expect(copyKeyEvents[4] == (29, 0))  // KEY_LEFTCTRL up

        // Trigger ⌘⇧Z -> Ctrl down -> Shift down -> Z down -> Z up -> Shift up -> Ctrl up.
        let beforeRedoCount = captured.snapshot().count
        let cmdShiftZ = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 1.2,
            windowNumber: win.windowNumber,
            context: nil,
            characters: "Z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 0x06
        ))
        #expect(view.performKeyEquivalent(with: cmdShiftZ) == true)
        let redoKeyEvents = captured.snapshot()
            .dropFirst(beforeRedoCount)
            .filter { $0.evType == LinuxInputEventType.key.rawValue }
            .map { ($0.evCode, $0.evValue) }
        #expect(redoKeyEvents.count == 6)
        #expect(redoKeyEvents[0] == (29, 1)) // KEY_LEFTCTRL down
        #expect(redoKeyEvents[1] == (42, 1)) // KEY_LEFTSHIFT down
        #expect(redoKeyEvents[2] == (44, 1)) // KEY_Z down
        #expect(redoKeyEvents[3] == (44, 0)) // KEY_Z up
        #expect(redoKeyEvents[4] == (42, 0)) // KEY_LEFTSHIFT up
        #expect(redoKeyEvents[5] == (29, 0)) // KEY_LEFTCTRL up

        // Forbidden shortcuts (⌘Q, ⌘W, ⌘⌃F) pass through untouched with 0 emitted packets.
        let beforeForbiddenCount = captured.snapshot().count
        for (code, mods, ch) in [(UInt16(0x0C), NSEvent.ModifierFlags.command, "q"),
                                 (UInt16(0x0D), NSEvent.ModifierFlags.command, "w"),
                                 (UInt16(0x03), [.command, .control], "f")]
        {
            let ev = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 1.3,
                windowNumber: win.windowNumber,
                context: nil,
                characters: ch,
                charactersIgnoringModifiers: ch,
                isARepeat: false,
                keyCode: code
            ))
            #expect(view.performKeyEquivalent(with: ev) == false)
        }
        #expect(captured.snapshot().count == beforeForbiddenCount)

        // When mapMacEditShortcuts == false, ⌘C is not intercepted.
        view.mapMacEditShortcuts = false
        #expect(view.performKeyEquivalent(with: cmdC) == false)
        #expect(captured.snapshot().count == beforeForbiddenCount)

        // When view is not firstResponder, ⌘C is not intercepted even when enabled.
        view.mapMacEditShortcuts = true
        #expect(win.makeFirstResponder(nil) == true)
        #expect(view.performKeyEquivalent(with: cmdC) == false)
        #expect(captured.snapshot().count == beforeForbiddenCount)
    }

    @Test("DisplayFrame.downscaled preserves aspect ratio, color quadrants, and shrinks PNG size")
    func displayFrameDownscalePreservesAspectAndColors() throws {
        // 640x400 four-quadrant frame -> downscale into 320x200 (exact 16:10) and 160x160 (letterboxed 160x100)
        let w = 640, h = 400
        var px = Data(count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<h {
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    if y < h / 2 && x < w / 2 {
                        p[o] = 220; p[o + 1] = 20; p[o + 2] = 20; p[o + 3] = 255
                    } else if y < h / 2 {
                        p[o] = 20; p[o + 1] = 210; p[o + 2] = 20; p[o + 3] = 255
                    } else if x < w / 2 {
                        p[o] = 20; p[o + 1] = 40; p[o + 2] = 230; p[o + 3] = 255
                    } else {
                        p[o] = 240; p[o + 1] = 230; p[o + 2] = 40; p[o + 3] = 255
                    }
                }
            }
        }
        let frame = DisplayFrame(seq: 7, width: w, height: h, stride: w * 4, format: .rgba8888, pixels: px)

        // Already smaller -> unchanged
        let same = frame.downscaled(maxWidth: 1024, maxHeight: 1024)
        #expect(same.width == w && same.height == h)

        // Fit into 320x200 -> exact 320x200
        let thumb = frame.downscaled(maxWidth: 320, maxHeight: 200)
        #expect(thumb.width == 320 && thumb.height == 200)
        #expect(thumb.seq == 7)
        let tBytes = thumb.toTightRGBA8888()
        // Sample center of top-left (red) and bottom-right (yellow) quadrants
        let tl = (50 * 320 + 80) * 4
        let br = (150 * 320 + 240) * 4
        #expect(tBytes[tl] == 220 && tBytes[tl + 1] == 20 && tBytes[tl + 2] == 20)
        #expect(tBytes[br] == 240 && tBytes[br + 1] == 230 && tBytes[br + 2] == 40)

        // Fit into square 160x160 -> aspect preserved as 160x100
        let aspect = frame.downscaled(maxWidth: 160, maxHeight: 160)
        #expect(aspect.width == 160 && aspect.height == 100)

        // Verify written thumb PNG is valid and smaller than full-res noisy PNG
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("macmony-downscale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fullURL = tmp.appendingPathComponent("full.png")
        let thumbURL = tmp.appendingPathComponent("thumb.png")
        try frame.writePNG(to: fullURL)
        try thumb.writePNG(to: thumbURL)
        let fullSz = (try FileManager.default.attributesOfItem(atPath: fullURL.path)[.size] as? NSNumber)?.intValue ?? 0
        let thumbSz = (try FileManager.default.attributesOfItem(atPath: thumbURL.path)[.size] as? NSNumber)?.intValue ?? 0
        #expect(thumbSz > 0 && thumbSz < fullSz)
    }

    @Test("IndirectTouchpadRouter prevents duplicate 2-finger tap/click BTN_RIGHT while preserving 2-finger scroll and 3-finger gestures")
    func indirectTouchpadRouterPreventsDoubleRightClick() {
        var router = IndirectTouchpadRouter()
        var filter = TrackpadScrollFilter()

        // 1. Stationary 2-finger tap (Tap-to-Click right-click) -> ZERO packets emitted to event4!
        let tapDown = router.processTouches(
            [.init(key: "f1", x: 1000, y: 1000), .init(key: "f2", x: 1400, y: 1000)],
            timestamp: 1.000,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(tapDown.isEmpty)
        #expect(router.gestureEngaged == false)
        // Small sub-threshold micro-jitter (0.5 mm = 20 units < 80 units) stays quiet
        let tapJitter = router.processTouches(
            [.init(key: "f1", x: 1015, y: 1010), .init(key: "f2", x: 1412, y: 1008)],
            timestamp: 1.020,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(tapJitter.isEmpty)
        #expect(router.gestureEngaged == false)
        let tapUp = router.processTouches([], timestamp: 1.050, cancelled: false, hasPressedMouseButton: false, scrollFilter: &filter)
        #expect(tapUp.isEmpty)
        #expect(router.gestureEngaged == false)

        // 2. 1-finger move onto Dock icon followed by 2nd finger landing + physical rightMouseDown click
        //    -> re-anchors finger 1 at 2-finger entry and stays suppressed even if fingers wiggle > 2.0 mm during click!
        _ = router.processTouches([.init(key: "f1", x: 500, y: 500)], timestamp: 2.000, cancelled: false, hasPressedMouseButton: false, scrollFilter: &filter)
        _ = router.processTouches([.init(key: "f1", x: 2400, y: 2000)], timestamp: 2.050, cancelled: false, hasPressedMouseButton: false, scrollFilter: &filter)
        let secondLands = router.processTouches(
            [.init(key: "f1", x: 2400, y: 2000), .init(key: "f2", x: 2800, y: 2000)],
            timestamp: 2.080,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(secondLands.isEmpty)
        #expect(router.gestureEngaged == false)
        let cancelOnClick = router.noteMouseButtonDown(scrollFilter: &filter)
        #expect(cancelOnClick.isEmpty)
        let wiggleWhileClicking = router.processTouches(
            [.init(key: "f1", x: 2400, y: 2120), .init(key: "f2", x: 2800, y: 2120)],
            timestamp: 2.110,
            cancelled: false,
            hasPressedMouseButton: true,
            scrollFilter: &filter
        )
        #expect(wiggleWhileClicking.isEmpty)
        #expect(router.gestureEngaged == false)
        router.noteAllMouseButtonsUp()
        let liftAfterClick = router.processTouches([], timestamp: 2.160, cancelled: false, hasPressedMouseButton: false, scrollFilter: &filter)
        #expect(liftAfterClick.isEmpty)

        // 3. Real 2-finger scroll crossing 2.0 mm (80 units) emits [anchorFrame, moveFrame] immediately
        //    so libinput exits tap state cleanly and streams subsequent frames with hardware dt.
        let scrollStart = router.processTouches(
            [.init(key: "f1", x: 1000, y: 1500), .init(key: "f2", x: 1500, y: 1500)],
            timestamp: 3.000,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(scrollStart.isEmpty)
        let scrollCross = router.processTouches(
            [.init(key: "f1", x: 1000, y: 1420), .init(key: "f2", x: 1500, y: 1420)],
            timestamp: 3.012,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(scrollCross.count == 2)
        #expect(router.gestureEngaged == true)
        #expect(filter.touchpadGestureActive == true)
        // Frame 1 announces anchor positions (1500), Frame 2 moves >= 80 units to 1420 with dt = 120 (12 ms)
        #expect(scrollCross[0].contains { $0.evCode == LinuxInputCode.absMTPositionY && $0.evValue == 1500 })
        #expect(scrollCross[1].contains { $0.evCode == LinuxInputCode.absMTPositionY && $0.evValue == 1420 })
        #expect(scrollCross[1].last?.reserved == 120)

        // Duplicate zero-delta frame while scrolling is skipped
        let scrollDup = router.processTouches(
            [.init(key: "f1", x: 1000, y: 1420), .init(key: "f2", x: 1500, y: 1420)],
            timestamp: 3.020,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(scrollDup.isEmpty)

        // Lifting fingers releases all slots cleanly
        let scrollEnd = router.processTouches([], timestamp: 3.040, cancelled: false, hasPressedMouseButton: false, scrollFilter: &filter)
        #expect(scrollEnd.count == 1)
        #expect(router.gestureEngaged == false)
        #expect(filter.touchpadGestureActive == false)

        // 4. 3-finger gesture engages immediately without waiting for motion threshold
        let threeFinger = router.processTouches(
            [.init(key: "a", x: 800, y: 1000), .init(key: "b", x: 1200, y: 1000), .init(key: "c", x: 1600, y: 1000)],
            timestamp: 4.000,
            cancelled: false,
            hasPressedMouseButton: false,
            scrollFilter: &filter
        )
        #expect(threeFinger.count == 1)
        #expect(router.gestureEngaged == true)
        #expect(threeFinger[0].contains { $0.evCode == LinuxInputCode.btnToolTripletap && $0.evValue == 1 })
    }
}

@MainActor
private final class MockHostWindowDelegate: NSObject, NSWindowDelegate {
    var allowClose: Bool = true
    var shouldCloseCallCount: Int = 0
    var willCloseCallCount: Int = 0
    var fullScreenOptionsCallCount: Int = 0

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldCloseCallCount += 1
        return allowClose
    }

    func windowWillClose(_ notification: Notification) {
        willCloseCallCount += 1
    }

    func windowDidResize(_ notification: Notification) {}

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        fullScreenOptionsCallCount += 1
        return proposedOptions
    }
}

private final class LockedArrayBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) -> Int {
        lock.lock(); defer { lock.unlock() }
        items.append(item)
        return items.count
    }
    func snapshot() -> [T] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

private struct UncheckedViewRef: @unchecked Sendable {
    let view: DisplayMetalView
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ newValue: T) {
        lock.lock(); value = newValue; lock.unlock()
    }
    func get() -> T? {
        lock.lock(); defer { lock.unlock() }; return value
    }
}
