import Darwin
import Foundation

/// Handles a single framed `SOCK_STREAM` display connection from the guest.
///
/// Works over any connected stream file descriptor (including `VZVirtioSocketConnection.fileDescriptor`
/// and Unix domain socketpairs used by automated tests).
public final class DisplaySession: @unchecked Sendable {
    public private(set) var geometry: DisplayGeometry
    public let enableVsyncTimer: Bool

    private let fd: Int32
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let externalVsyncQueue = DispatchQueue(label: "org.macmony.display.vsync.ext", qos: .userInteractive)
    private let doneQueue = DispatchQueue(label: "org.macmony.display.done", qos: .userInteractive)
    private var pendingDoneOrder: [UInt64] = []
    private var readyDoneSeqs: Set<UInt64> = []
    private var stopped = false
    private var externalVsyncDriven = false
    private var pendingExternalVsyncNs: UInt64?
    private var externalVsyncScheduled = false
    private var handshakeCompleted = false
    private var displayCapabilities: DisplayCapabilities?
    private var vsyncTimer: DispatchSourceTimer?

    public var onHandshake: (@Sendable (DisplayGeometry) -> Void)?
    public var onFrame: (@Sendable (DisplayFrame) -> Void)?
    public var onResourceFrame: (@Sendable (UInt64, DisplayResourceFrameHeader) -> Void)?
    /// Optional async handler for zero-copy `MDISP_SHOW_RESOURCE` frames. When set, the session
    /// invokes this callback instead of `onResourceFrame` and transmits `MDISP_DONE(seq)` only
    /// when the supplied completion closure runs (allowing non-blocking GPU snapshot blits while
    /// strictly guarding guest swapchain reuse).
    public var onResourceFrameAsync: (@Sendable (UInt64, DisplayResourceFrameHeader, @escaping @Sendable () -> Void) -> Void)?
    public var onFrameDoneSent: (@Sendable (UInt64) -> Void)?
    public var onVsyncSent: (@Sendable (UInt64) -> Void)?
    public var onPowerStateChanged: (@Sendable (Bool) -> Void)?
    public var onCursorUpdate: (@Sendable (DisplayCursorUpdate) -> Void)?
    public var onDisconnect: (@Sendable (Error?) -> Void)?

    /// Initializes a display session for an already-connected stream file descriptor.
    ///
    /// - Parameters:
    ///   - fileDescriptor: Connected `SOCK_STREAM` file descriptor.
    ///   - geometry: Host display geometry returned in `HELLO`.
    ///   - ownerRetention: Optional object (such as `VZVirtioSocketConnection`) retained for the lifetime of the session.
    ///   - closeFileDescriptorOnStop: Set `false` when `ownerRetention` owns and closes the descriptor.
    ///   - enableVsyncTimer: Emits periodic `VSYNC` notifications at `geometry.refreshHz` after `DISPLAY` handshake.
    public init(
        fileDescriptor: Int32,
        geometry: DisplayGeometry = DisplayGeometry(),
        displayCapabilities: DisplayCapabilities? = nil,
        ownerRetention: AnyObject? = nil,
        closeFileDescriptorOnStop: Bool = true,
        enableVsyncTimer: Bool = true
    ) {
        self.fd = fileDescriptor
        self.geometry = geometry
        self.displayCapabilities = displayCapabilities
        self.ownerRetention = ownerRetention
        self.closeFileDescriptorOnStop = closeFileDescriptorOnStop
        self.enableVsyncTimer = enableVsyncTimer

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        stop()
    }

    /// Starts the background reader loop for this display connection.
    public func start() {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.runLoop()
        }
    }

    /// Stops vsync delivery and closes the connection.
    public func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        pendingExternalVsyncNs = nil
        pendingDoneOrder.removeAll(keepingCapacity: false)
        readyDoneSeqs.removeAll(keepingCapacity: false)
        let timer = vsyncTimer
        vsyncTimer = nil
        stateLock.unlock()

        timer?.cancel()
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if closeFileDescriptorOnStop {
            _ = Darwin.close(fd)
        }
    }

    /// Switches between internal `DispatchSourceTimer` vsync and an external hardware display link
    /// (such as `CAMetalDisplayLink`) to eliminate beat-frequency judder.
    public func setExternalVsyncEnabled(_ external: Bool) {
        stateLock.lock()
        let changed = (externalVsyncDriven != external)
        externalVsyncDriven = external
        let running = !stopped
        let didHandshake = handshakeCompleted
        let oldTimer = external ? vsyncTimer : nil
        if external { vsyncTimer = nil }
        stateLock.unlock()

        oldTimer?.cancel()
        if changed && !external && running && didHandshake && enableVsyncTimer {
            startVsyncTimer()
        }
    }

    /// Emits a single `MDISP_VSYNC` tick driven by an external `CAMetalDisplayLink`.
    /// Coalesces overlapping ticks latest-wins so backpressure never bursts stale vsync timestamps.
    public func sendExternalVsync(timestampNs: UInt64) {
        var shouldSchedule = false
        stateLock.lock()
        let active = !stopped && externalVsyncDriven && handshakeCompleted
        if active {
            pendingExternalVsyncNs = timestampNs
            if !externalVsyncScheduled {
                externalVsyncScheduled = true
                shouldSchedule = true
            }
        }
        stateLock.unlock()
        guard shouldSchedule else { return }
        externalVsyncQueue.async { [weak self] in
            self?.drainExternalVsyncs()
        }
    }

    private func drainExternalVsyncs() {
        while true {
            stateLock.lock()
            guard !stopped, externalVsyncDriven, let ts = pendingExternalVsyncNs else {
                pendingExternalVsyncNs = nil
                externalVsyncScheduled = false
                stateLock.unlock()
                return
            }
            pendingExternalVsyncNs = nil
            stateLock.unlock()

            do {
                try send(.vsync(timestampNs: ts))
                onVsyncSent?(ts)
            } catch {
                stop()
                return
            }
        }
    }

    /// Sends a dynamic geometry update (`MDISP_RESIZE`) to the connected guest display composer.
    public func sendResize(_ newGeometry: DisplayGeometry) throws {
        stateLock.lock()
        geometry = newGeometry
        stateLock.unlock()
        try send(.resize(newGeometry))
    }

    /// Updates cached host display capabilities and transmits `MDISP_DISPLAY_CAPS` live if the handshake is complete.
    public func sendDisplayCapabilities(_ caps: DisplayCapabilities) throws {
        stateLock.lock()
        let unchanged = (displayCapabilities == caps)
        displayCapabilities = caps
        let active = !stopped && handshakeCompleted
        stateLock.unlock()
        guard active && !unchanged else { return }
        try send(.displayCaps(caps))
    }

    /// Sends a protocol message atomically to the connected guest.
    public func send(_ message: DisplayMessage) throws {
        let packet = message.encodePacket()
        writeLock.lock()
        defer { writeLock.unlock() }
        try Self.writeFully(fd: fd, data: packet)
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
                let headerBytes = try Self.readFully(fd: fd, count: DisplayWireProtocol.headerSize)
                let header = try DisplayPacketHeader.decode(from: headerBytes)
                let payloadBytes: Data
                if header.payloadLength > 0 {
                    payloadBytes = try Self.readFully(fd: fd, count: Int(header.payloadLength))
                } else {
                    payloadBytes = Data()
                }
                let message = try DisplayMessage.decode(header: header, payload: payloadBytes)
                try handle(message)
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

    private func handle(_ message: DisplayMessage) throws {
        switch message {
        case .display:
            try send(.hello(geometry))
            stateLock.lock()
            handshakeCompleted = true
            let useExternal = externalVsyncDriven
            let initialCaps = displayCapabilities
            stateLock.unlock()
            if let initialCaps {
                try send(.displayCaps(initialCaps))
            }
            onHandshake?(geometry)
            if enableVsyncTimer && !useExternal {
                startVsyncTimer()
            }

        case .show(let seq, let frame):
            onFrame?(frame)
            enqueueOrderedDone(seq: seq)
            if onResourceFrameAsync != nil {
                doneQueue.async { [weak self] in
                    self?.markDoneReadyAndFlush(seq: seq)
                }
            } else {
                markDoneReadyAndFlush(seq: seq)
            }

        case .showResource(let seq, let resource):
            if let asyncHandler = onResourceFrameAsync {
                enqueueOrderedDone(seq: seq)
                asyncHandler(seq, resource) { [weak self] in
                    guard let self else { return }
                    // Never execute blocking socket writes on Metal's internal completion thread pool.
                    self.doneQueue.async { [weak self] in
                        self?.markDoneReadyAndFlush(seq: seq)
                    }
                }
            } else {
                onResourceFrame?(seq, resource)
                enqueueOrderedDone(seq: seq)
                markDoneReadyAndFlush(seq: seq)
            }

        case .power(let state):
            onPowerStateChanged?(state == 0)

        case .cursor(let update):
            onCursorUpdate?(update)

        case .hello, .done, .vsync, .resize, .displayCaps:
            // Host-originated message types are ignored if echoed back.
            break
        }
    }

    private func enqueueOrderedDone(seq: UInt64) {
        stateLock.lock()
        pendingDoneOrder.append(seq)
        stateLock.unlock()
    }

    private func markDoneReadyAndFlush(seq: UInt64) {
        var toSend: [UInt64] = []
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        readyDoneSeqs.insert(seq)
        while let head = pendingDoneOrder.first, readyDoneSeqs.contains(head) {
            pendingDoneOrder.removeFirst()
            readyDoneSeqs.remove(head)
            toSend.append(head)
        }
        stateLock.unlock()

        for doneSeq in toSend {
            do {
                try send(.done(seq: doneSeq))
                onFrameDoneSent?(doneSeq)
            } catch {
                stop()
                return
            }
        }
    }

    private func startVsyncTimer() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !stopped, !externalVsyncDriven, vsyncTimer == nil else { return }

        let hz = max(1, Int(geometry.refreshHz))
        let intervalNs = UInt64(1_000_000_000 / hz)
        let vsyncQueue = DispatchQueue(label: "org.macmony.display.vsync", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: vsyncQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(intervalNs)),
            repeating: .nanoseconds(Int(intervalNs)),
            leeway: .microseconds(200)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let ts = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            do {
                try self.send(.vsync(timestampNs: ts))
                self.onVsyncSent?(ts)
            } catch {
                self.stop()
            }
        }
        vsyncTimer = timer
        timer.resume()
    }

    public static func readFully(fd: Int32, count: Int) throws -> Data {
        var buffer = Data(count: count)
        var total = 0
        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < count {
                let n = Darwin.read(fd, base.advanced(by: total), count - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    throw DisplayProtocolError.unexpectedEOF
                } else {
                    if errno == EINTR { continue }
                    let err = errno
                    throw DisplayProtocolError.ioError(code: err, message: String(cString: strerror(err)))
                }
            }
        }
        return buffer
    }

    public static func writeFully(fd: Int32, data: Data) throws {
        var total = 0
        let count = data.count
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < count {
                let n = Darwin.write(fd, base.advanced(by: total), count - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    throw DisplayProtocolError.unexpectedEOF
                } else {
                    if errno == EINTR { continue }
                    let err = errno
                    throw DisplayProtocolError.ioError(code: err, message: String(cString: strerror(err)))
                }
            }
        }
    }
}
