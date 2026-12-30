import Darwin
import Foundation

/// Binary wire protocol for host-to-guest input events over AF_VSOCK (SOCK_STREAM, default port 5001).
///
/// Each packet is a fixed 16-byte little-endian record forwarded by the guest input daemon
/// directly into HarmonyOS `/dev/input/event{0..3}` virtual evdev pipes.
public enum InputWireProtocol {
    public static let defaultVsockPort: UInt32 = 5001
    public static let portEnvironmentVariable = "MACMONY_INPUT_VSOCK_PORT"
    /// Magic value `"MINP"` (`0x4D494E50`) encoded little-endian.
    public static let magic: UInt32 = 0x4D49_4E50
    public static let packetSize = 16

    public static func resolvedVsockPort(environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt32 {
        if let raw = environment[portEnvironmentVariable], let port = UInt32(raw), port > 0 {
            return port
        }
        return defaultVsockPort
    }
}

/// Target virtual input device matching `runtime/dev.cc` FIFO permission bits.
public enum InputDeviceKind: UInt16, Sendable, Equatable {
    case touch = 0    // /dev/input/event0 (absolute pointer / touchscreen)
    case keys = 1     // /dev/input/event1 (power, volume, back)
    case keyboard = 2 // /dev/input/event2 (full Linux evdev keyboard)
    case mouse = 3    // /dev/input/event3 (PC pointer, buttons, scroll wheel)
    case touchpad = 4 // /dev/input/event4 (indirect multi-finger PC touchpad)
}

/// Linux evdev event types (`<linux/input-event-codes.h>`).
public enum LinuxInputEventType: UInt16, Sendable {
    case syn = 0x00
    case key = 0x01
    case rel = 0x02
    case abs = 0x03
}

/// Linux evdev event codes used by pointer, touch, and keyboard translation.
public enum LinuxInputCode {
    public static let synReport: UInt16 = 0x00
    public static let btnLeft: UInt16 = 0x110
    public static let btnRight: UInt16 = 0x111
    public static let btnMiddle: UInt16 = 0x112
    public static let btnSide: UInt16 = 0x113
    public static let btnExtra: UInt16 = 0x114
    public static let btnToolFinger: UInt16 = 0x145
    public static let btnToolQuinttap: UInt16 = 0x148
    public static let btnTouch: UInt16 = 0x14A
    public static let btnToolDoubletap: UInt16 = 0x14D
    public static let btnToolTripletap: UInt16 = 0x14E
    public static let btnToolQuadtap: UInt16 = 0x14F

    /// Virtual PC touchpad coordinate range matching `runtime/dev.cc` `event4` (120mm × 80mm @ 40 units/mm).
    public static let touchpadMaxX: Int32 = 4800
    public static let touchpadMaxY: Int32 = 3200
    public static let touchpadMaxSlots: Int32 = 10

    public static let relX: UInt16 = 0x00
    public static let relY: UInt16 = 0x01
    public static let relHWheel: UInt16 = 0x06
    public static let relWheel: UInt16 = 0x08
    public static let relWheelHiRes: UInt16 = 0x0B
    public static let relHWheelHiRes: UInt16 = 0x0C

    public static let absX: UInt16 = 0x00
    public static let absY: UInt16 = 0x01
    public static let absMTSlot: UInt16 = 0x2F
    public static let absMTPositionX: UInt16 = 0x35
    public static let absMTPositionY: UInt16 = 0x36
    public static let absMTTrackingID: UInt16 = 0x39
}

/// Fixed 16-byte little-endian input packet (`struct MacmonyInputPacket`).
public struct InputPacket: Sendable, Equatable {
    public var magic: UInt32
    public var device: InputDeviceKind
    public var evType: UInt16
    public var evCode: UInt16
    public var reserved: UInt16
    public var evValue: Int32

    public init(
        device: InputDeviceKind,
        evType: UInt16,
        evCode: UInt16,
        evValue: Int32,
        reserved: UInt16 = 0
    ) {
        self.magic = InputWireProtocol.magic
        self.device = device
        self.evType = evType
        self.evCode = evCode
        self.reserved = reserved
        self.evValue = evValue
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(InputWireProtocol.packetSize)
        data.appendLittleEndian(magic)
        data.appendLittleEndian(device.rawValue)
        data.appendLittleEndian(evType)
        data.appendLittleEndian(evCode)
        data.appendLittleEndian(reserved)
        data.appendLittleEndian(UInt32(bitPattern: evValue))
        return data
    }

    public static func decode(from data: Data) -> InputPacket? {
        guard data.count == InputWireProtocol.packetSize else { return nil }
        let magic = data.readLittleEndianUInt32(at: 0)
        guard magic == InputWireProtocol.magic else { return nil }
        guard let device = InputDeviceKind(rawValue: data.readLittleEndianUInt16(at: 4)) else { return nil }
        let evType = data.readLittleEndianUInt16(at: 6)
        let evCode = data.readLittleEndianUInt16(at: 8)
        let reserved = data.readLittleEndianUInt16(at: 10)
        let evValue = Int32(bitPattern: data.readLittleEndianUInt32(at: 12))
        return InputPacket(device: device, evType: evType, evCode: evCode, evValue: evValue, reserved: reserved)
    }
}

/// Generates standard Linux evdev sequences for touch/click, scroll, and keyboard events.
public enum InputEventBuilder {
    public static func touchDown(x: Int32, y: Int32, trackingID: Int32) -> [InputPacket] {
        [
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTSlot, evValue: 0),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTTrackingID, evValue: trackingID),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTPositionX, evValue: x),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTPositionY, evValue: y),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absX, evValue: x),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absY, evValue: y),
            InputPacket(device: .touch, evType: LinuxInputEventType.key.rawValue, evCode: LinuxInputCode.btnTouch, evValue: 1),
            InputPacket(device: .touch, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    public static func touchMove(x: Int32, y: Int32) -> [InputPacket] {
        [
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTSlot, evValue: 0),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTPositionX, evValue: x),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTPositionY, evValue: y),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absX, evValue: x),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absY, evValue: y),
            InputPacket(device: .touch, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    public static func touchUp() -> [InputPacket] {
        [
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTSlot, evValue: 0),
            InputPacket(device: .touch, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTTrackingID, evValue: -1),
            InputPacket(device: .touch, evType: LinuxInputEventType.key.rawValue, evCode: LinuxInputCode.btnTouch, evValue: 0),
            InputPacket(device: .touch, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    public static func mouseScroll(deltaY: Int32, deltaX: Int32 = 0, hiResY: Int32 = 0, hiResX: Int32 = 0) -> [InputPacket] {
        var out: [InputPacket] = []
        if deltaY != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relWheel, evValue: deltaY))
        }
        if hiResY != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relWheelHiRes, evValue: hiResY))
        }
        if deltaX != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relHWheel, evValue: deltaX))
        }
        if hiResX != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relHWheelHiRes, evValue: hiResX))
        }
        if !out.isEmpty {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0))
        }
        return out
    }

    public static func mouseButton(code: UInt16, pressed: Bool) -> [InputPacket] {
        [
            InputPacket(device: .mouse, evType: LinuxInputEventType.key.rawValue, evCode: code, evValue: pressed ? 1 : 0),
            InputPacket(device: .mouse, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    /// Emits an absolute PC pointer move/hover/drag in active framebuffer pixel coordinates on `MINPUT_DEV_MOUSE`.
    public static func pointerMove(x: Int32, y: Int32) -> [InputPacket] {
        [
            InputPacket(device: .mouse, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absX, evValue: x),
            InputPacket(device: .mouse, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absY, evValue: y),
            InputPacket(device: .mouse, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    /// Emits an absolute PC pointer button press/release at `(x, y)` on `MINPUT_DEV_MOUSE`.
    public static func pointerButton(x: Int32, y: Int32, code: UInt16, pressed: Bool) -> [InputPacket] {
        [
            InputPacket(device: .mouse, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absX, evValue: x),
            InputPacket(device: .mouse, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absY, evValue: y),
            InputPacket(device: .mouse, evType: LinuxInputEventType.key.rawValue, evCode: code, evValue: pressed ? 1 : 0),
            InputPacket(device: .mouse, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    /// Emits a scroll wheel event anchored at `(x, y)` on `MINPUT_DEV_MOUSE`.
    public static func pointerScroll(
        x: Int32,
        y: Int32,
        deltaY: Int32,
        deltaX: Int32 = 0,
        hiResY: Int32 = 0,
        hiResX: Int32 = 0
    ) -> [InputPacket] {
        var out: [InputPacket] = []
        if deltaY != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relWheel, evValue: deltaY))
        }
        if hiResY != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relWheelHiRes, evValue: hiResY))
        }
        if deltaX != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relHWheel, evValue: deltaX))
        }
        if hiResX != 0 {
            out.append(InputPacket(device: .mouse, evType: LinuxInputEventType.rel.rawValue, evCode: LinuxInputCode.relHWheelHiRes, evValue: hiResX))
        }
        guard !out.isEmpty else { return [] }
        var full: [InputPacket] = [
            InputPacket(device: .mouse, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absX, evValue: x),
            InputPacket(device: .mouse, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absY, evValue: y),
        ]
        full.append(contentsOf: out)
        full.append(InputPacket(device: .mouse, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0))
        return full
    }

    public static func key(linuxCode: UInt16, pressed: Bool, device: InputDeviceKind = .keyboard) -> [InputPacket] {
        [
            InputPacket(device: device, evType: LinuxInputEventType.key.rawValue, evCode: linuxCode, evValue: pressed ? 1 : 0),
            InputPacket(device: device, evType: LinuxInputEventType.syn.rawValue, evCode: LinuxInputCode.synReport, evValue: 0),
        ]
    }

    /// Active contact point on the indirect virtual PC touchpad (`event4`, `0..1200 x 0..800`).
    public struct TouchpadContact: Sendable, Equatable {
        public let slot: Int32
        public let trackingID: Int32
        public let x: Int32
        public let y: Int32
        public let isNew: Bool

        public init(slot: Int32, trackingID: Int32, x: Int32, y: Int32, isNew: Bool) {
            self.slot = slot
            self.trackingID = trackingID
            self.x = x
            self.y = y
            self.isNew = isNew
        }
    }

    /// Maps an AppKit `NSTouch.normalizedPosition` (`[0, 1]`, bottom-left origin) into Linux evdev
    /// touchpad coordinates (`[0, 1200] x [0, 800]`, top-left origin).
    public static func normalizedToTouchpad(x normX: Double, y normY: Double) -> (x: Int32, y: Int32) {
        let cx = min(max(normX, 0.0), 1.0)
        let cy = min(max(1.0 - normY, 0.0), 1.0)
        let tx = Int32((cx * Double(LinuxInputCode.touchpadMaxX)).rounded())
        let ty = Int32((cy * Double(LinuxInputCode.touchpadMaxY)).rounded())
        return (tx, ty)
    }

    private static func touchpadToolCode(forFingerCount count: Int) -> UInt16? {
        switch count {
        case 1: return LinuxInputCode.btnToolFinger
        case 2: return LinuxInputCode.btnToolDoubletap
        case 3: return LinuxInputCode.btnToolTripletap
        case 4: return LinuxInputCode.btnToolQuadtap
        case 5...: return LinuxInputCode.btnToolQuinttap
        default: return nil
        }
    }

    /// Encodes a host inter-event delta in seconds into `0.1 ms` (`100 µs`) units for the
    /// `SYN_REPORT.reserved` field (`1..65535`, or `0` on gesture start / > 250 ms gap).
    public static func encodeDeltaTenthsMs(_ deltaSeconds: Double?) -> UInt16 {
        guard let dt = deltaSeconds, dt.isFinite, dt > 0.0, dt <= 0.25 else {
            return 0
        }
        let units = Int((dt * 10_000.0).rounded())
        return UInt16(min(65_535, max(1, units)))
    }

    /// Builds a Linux evdev MT Type-B frame for `MINPUT_DEV_TOUCHPAD` (`/dev/input/event4`).
    /// When `deltaTenthsMs > 0`, packs the true host `NSEvent.timestamp` inter-frame interval
    /// into `SYN_REPORT.reserved` so guest `macmony_inputd` preserves jitter-free `libinput` velocity.
    public static func touchpadFrame(
        activeContacts: [TouchpadContact],
        releasedSlots: [Int32],
        previousFingerCount: Int,
        buttonLeft: Bool? = nil,
        deltaTenthsMs: UInt16 = 0
    ) -> [InputPacket] {
        var out: [InputPacket] = []
        out.reserveCapacity(activeContacts.count * 4 + releasedSlots.count * 2 + 8)

        for slot in releasedSlots {
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTSlot, evValue: slot))
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTTrackingID, evValue: -1))
        }

        for contact in activeContacts {
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTSlot, evValue: contact.slot))
            if contact.isNew {
                out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTTrackingID, evValue: contact.trackingID))
            }
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTPositionX, evValue: contact.x))
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absMTPositionY, evValue: contact.y))
        }

        if let primary = activeContacts.first {
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absX, evValue: primary.x))
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.abs.rawValue, evCode: LinuxInputCode.absY, evValue: primary.y))
        }

        let newCount = activeContacts.count
        let oldTool = touchpadToolCode(forFingerCount: previousFingerCount)
        let newTool = touchpadToolCode(forFingerCount: newCount)
        if oldTool != newTool {
            if let oldTool {
                out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.key.rawValue, evCode: oldTool, evValue: 0))
            }
            if let newTool {
                out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.key.rawValue, evCode: newTool, evValue: 1))
            }
        }
        if (previousFingerCount == 0) != (newCount == 0) {
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.key.rawValue, evCode: LinuxInputCode.btnTouch, evValue: newCount > 0 ? 1 : 0))
        }
        if let buttonLeft {
            out.append(InputPacket(device: .touchpad, evType: LinuxInputEventType.key.rawValue, evCode: LinuxInputCode.btnLeft, evValue: buttonLeft ? 1 : 0))
        }

        guard !out.isEmpty else { return [] }
        out.append(InputPacket(
            device: .touchpad,
            evType: LinuxInputEventType.syn.rawValue,
            evCode: LinuxInputCode.synReport,
            evValue: 0,
            reserved: deltaTenthsMs
        ))
        return out
    }

    /// Maps macOS virtual key codes (`NSEvent.keyCode`) to Linux `KEY_*` codes (`<linux/input-event-codes.h>`).
    public static func linuxKeyCode(forMacKeyCode code: UInt16) -> UInt16? {
        macToLinuxKeyMap[code]
    }

    private static let macToLinuxKeyMap: [UInt16: UInt16] = [
        0x00: 30,  // A
        0x01: 31,  // S
        0x02: 32,  // D
        0x03: 33,  // F
        0x04: 35,  // H
        0x05: 34,  // G
        0x06: 44,  // Z
        0x07: 45,  // X
        0x08: 46,  // C
        0x09: 47,  // V
        0x0B: 48,  // B
        0x0C: 16,  // Q
        0x0D: 17,  // W
        0x0E: 18,  // E
        0x0F: 19,  // R
        0x10: 21,  // Y
        0x11: 20,  // T
        0x12: 2,   // 1
        0x13: 3,   // 2
        0x14: 4,   // 3
        0x15: 5,   // 4
        0x16: 7,   // 6
        0x17: 6,   // 5
        0x18: 13,  // =
        0x19: 10,  // 9
        0x1A: 8,   // 7
        0x1B: 12,  // -
        0x1C: 9,   // 8
        0x1D: 11,  // 0
        0x1E: 27,  // ]
        0x1F: 24,  // O
        0x20: 22,  // U
        0x21: 26,  // [
        0x22: 23,  // I
        0x23: 25,  // P
        0x24: 28,  // Return -> KEY_ENTER
        0x25: 38,  // L
        0x26: 36,  // J
        0x27: 40,  // '
        0x28: 37,  // K
        0x29: 39,  // ;
        0x2A: 43,  // backslash
        0x2B: 51,  // ,
        0x2C: 53,  // /
        0x2D: 49,  // N
        0x2E: 50,  // M
        0x2F: 52,  // .
        0x30: 15,  // Tab
        0x31: 57,  // Space
        0x32: 41,  // `
        0x33: 14,  // Backspace
        0x35: 1,   // Escape
        0x36: 126, // Right Command -> KEY_RIGHTMETA
        0x37: 125, // Left Command -> KEY_LEFTMETA
        0x38: 42,  // Left Shift
        0x39: 58,  // Caps Lock
        0x3A: 56,  // Left Option -> KEY_LEFTALT
        0x3B: 29,  // Left Control
        0x3C: 54,  // Right Shift
        0x3D: 100, // Right Option
        0x3E: 97,  // Right Control
        0x41: 83,  // Keypad .
        0x43: 55,  // Keypad *
        0x45: 78,  // Keypad +
        0x4B: 98,  // Keypad /
        0x4C: 96,  // Keypad Enter
        0x4E: 74,  // Keypad -
        0x52: 82,  // Keypad 0
        0x53: 79,  // Keypad 1
        0x54: 80,  // Keypad 2
        0x55: 81,  // Keypad 3
        0x56: 75,  // Keypad 4
        0x57: 76,  // Keypad 5
        0x58: 77,  // Keypad 6
        0x59: 71,  // Keypad 7
        0x5B: 72,  // Keypad 8
        0x5C: 73,  // Keypad 9
        0x60: 63,  // F5
        0x61: 64,  // F6
        0x62: 65,  // F7
        0x63: 61,  // F3
        0x64: 66,  // F8
        0x65: 67,  // F9
        0x67: 87,  // F11
        0x6D: 68,  // F10
        0x6F: 88,  // F12
        0x72: 110, // Help / Insert
        0x73: 102, // Home
        0x74: 104, // Page Up
        0x75: 111, // Forward Delete
        0x76: 62,  // F4
        0x77: 107, // End
        0x78: 60,  // F2
        0x79: 109, // Page Down
        0x7A: 59,  // F1
        0x7B: 105, // Left Arrow
        0x7C: 106, // Right Arrow
        0x7D: 108, // Down Arrow
        0x7E: 103, // Up Arrow
    ]
}

/// Manages a single connected guest input daemon (`AF_VSOCK` port 5001) and serializes outgoing packets.
///
/// Coalesces consecutive back-to-back pure pointer/touch moves while draining so high-rate host
/// mouse/trackpad streams never build up stale coordinate lag behind a busy guest socket, while
/// preserving strict ordering barriers around every button, scroll, key, and touchpad event.
public final class InputSession: @unchecked Sendable {
    private let fd: Int32
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let writeLock = NSLock()
    private let writeQueue = DispatchQueue(label: "org.macmony.input.write", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stopped = false
    private var pendingBatches: [(packets: [InputPacket], enqueuedAtNs: UInt64)] = []
    private var pendingErrorHandlers: [@Sendable () -> Void] = []
    private var drainScheduled = false
    private var _coalescedMoveCount: UInt64 = 0
    private var _batchesWritten: UInt64 = 0

    public var onDisconnect: (@Sendable () -> Void)?
    public var frameProfiler: FrameProfiler?

    /// Total number of redundant pending pointer/touch moves folded into a newer move before transmission.
    public var coalescedMoveCount: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _coalescedMoveCount
    }

    /// Total number of socket `write()` flushes performed by `sendAsync`.
    public var batchesWritten: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _batchesWritten
    }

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

    /// Watches the socket for peer EOF so dead sessions are cleaned up promptly.
    public func startMonitoring() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var scratch = [UInt8](repeating: 0, count: 64)
            while true {
                let n = Darwin.read(self.fd, &scratch, scratch.count)
                if n > 0 { continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
            self.stop()
            _ = self.ownerRetention
            self.onDisconnect?()
        }
    }

    public func send(_ packets: [InputPacket]) throws {
        guard !packets.isEmpty else { return }
        var payload = Data()
        payload.reserveCapacity(packets.count * InputWireProtocol.packetSize)
        for pkt in packets {
            payload.append(pkt.encode())
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        try DisplaySession.writeFully(fd: fd, data: payload)
    }

    /// Returns `true` iff `packets` is a pure absolute PC mouse pointer move (`ABS_X`, `ABS_Y`, `SYN_REPORT`)
    /// containing no button, scroll, or key events.
    static func isPurePointerMove(_ packets: [InputPacket]) -> Bool {
        guard packets.count == 3 else { return false }
        return packets[0].device == .mouse
            && packets[0].evType == LinuxInputEventType.abs.rawValue
            && packets[0].evCode == LinuxInputCode.absX
            && packets[1].device == .mouse
            && packets[1].evType == LinuxInputEventType.abs.rawValue
            && packets[1].evCode == LinuxInputCode.absY
            && packets[2].device == .mouse
            && packets[2].evType == LinuxInputEventType.syn.rawValue
            && packets[2].evCode == LinuxInputCode.synReport
    }

    /// Returns `true` iff `packets` is a pure single-finger touch move containing no down/up transitions.
    static func isPureTouchMove(_ packets: [InputPacket]) -> Bool {
        guard packets.count == 6 else { return false }
        for pkt in packets {
            guard pkt.device == .touch else { return false }
            if pkt.evType == LinuxInputEventType.key.rawValue { return false }
            if pkt.evType == LinuxInputEventType.abs.rawValue && pkt.evCode == LinuxInputCode.absMTTrackingID {
                return false
            }
        }
        return packets.last?.evType == LinuxInputEventType.syn.rawValue
            && packets.last?.evCode == LinuxInputCode.synReport
    }

    /// Enqueues input packets onto a dedicated `.userInteractive` serial queue so AppKit
    /// `keyDown`/`mouseDown`/`mouseMoved` handlers never block the main thread.
    ///
    /// Consecutive pending pure pointer/touch moves are coalesced latest-wins so high-frequency
    /// mouse streams never accumulate stale coordinates while non-move events preserve strict FIFO order.
    public func sendAsync(_ packets: [InputPacket], onError: (@Sendable () -> Void)? = nil) {
        guard !packets.isEmpty else { return }
        let enqNs = (frameProfiler?.isEnabled == true) ? FrameProfiler.nowNs() : 0
        var shouldSchedule = false
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        if let last = pendingBatches.last,
           (Self.isPurePointerMove(packets) && Self.isPurePointerMove(last.packets))
            || (Self.isPureTouchMove(packets) && Self.isPureTouchMove(last.packets))
        {
            pendingBatches[pendingBatches.count - 1] = (packets, enqNs)
            _coalescedMoveCount += 1
        } else {
            pendingBatches.append((packets, enqNs))
        }
        if let onError {
            pendingErrorHandlers.append(onError)
        }
        if !drainScheduled {
            drainScheduled = true
            shouldSchedule = true
        }
        stateLock.unlock()

        if shouldSchedule {
            writeQueue.async { [weak self] in
                self?.drainPendingBatches()
            }
        }
    }

    private func drainPendingBatches() {
        while true {
            stateLock.lock()
            if stopped || pendingBatches.isEmpty {
                pendingBatches.removeAll(keepingCapacity: false)
                pendingErrorHandlers.removeAll(keepingCapacity: false)
                drainScheduled = false
                stateLock.unlock()
                return
            }
            let batches = pendingBatches
            let errorHandlers = pendingErrorHandlers
            pendingBatches.removeAll(keepingCapacity: true)
            pendingErrorHandlers.removeAll(keepingCapacity: true)
            stateLock.unlock()

            var totalPackets = 0
            for b in batches { totalPackets += b.packets.count }
            var payload = Data()
            payload.reserveCapacity(totalPackets * InputWireProtocol.packetSize)
            for b in batches {
                for pkt in b.packets {
                    payload.append(pkt.encode())
                }
            }
            do {
                writeLock.lock()
                defer { writeLock.unlock() }
                try DisplaySession.writeFully(fd: fd, data: payload)
                stateLock.lock()
                _batchesWritten += 1
                stateLock.unlock()
                if let prof = frameProfiler, prof.isEnabled, let firstEnq = batches.first?.enqueuedAtNs, firstEnq > 0 {
                    let doneNs = FrameProfiler.nowNs()
                    if doneNs >= firstEnq {
                        prof.recordStage("inputVsockSend", ms: Double(doneNs - firstEnq) / 1_000_000.0)
                    }
                }
            } catch {
                stop()
                for handler in errorHandlers {
                    handler()
                }
                return
            }
        }
    }

    public func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        pendingBatches.removeAll(keepingCapacity: false)
        pendingErrorHandlers.removeAll(keepingCapacity: false)
        stateLock.unlock()

        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if closeFileDescriptorOnStop {
            _ = Darwin.close(fd)
        }
    }
}
