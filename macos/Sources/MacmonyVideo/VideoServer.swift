import CoreVideo
import Darwin
import Foundation
import Metal
import Virtualization

/// Direct host GPU blit handler for zero-copy decoded NV12/P010 video frames.
/// Receives `(yResID, uvResID, srcYTextureOpaque, srcUVTextureOpaque, width, height, is10Bit)`
/// where texture pointers are unretained `id<MTLTexture>` valid for the duration of the call.
/// Returns `true` if blitted directly into host GPU memory (allowing 0-byte AF_VSOCK reply).
public typealias DirectNV12BlitHandler = @Sendable (
    _ yResID: UInt32,
    _ uvResID: UInt32,
    _ srcYTexture: UnsafeMutableRawPointer,
    _ srcUVTexture: UnsafeMutableRawPointer,
    _ width: UInt32,
    _ height: UInt32,
    _ is10Bit: Bool
) -> Bool

/// Extended direct host GPU blit handler supporting NV12/NV21/P010/YCRCB_P010 (`swapUV == true`
/// when guest requested NV21 / YCRCB_P010 chroma order).
public typealias DirectYUVBlitHandler = @Sendable (
    _ yResID: UInt32,
    _ uvResID: UInt32,
    _ srcYTexture: UnsafeMutableRawPointer,
    _ srcUVTexture: UnsafeMutableRawPointer,
    _ width: UInt32,
    _ height: UInt32,
    _ is10Bit: Bool,
    _ swapUV: Bool
) -> Bool

/// Asynchronous direct host GPU blit handler for NV12/NV21/P010/YCRCB_P010 frames.
/// Returns `true` if the Metal command buffer was committed asynchronously (in which
/// case `completion(succeeded)` MUST be invoked exactly once after GPU completion);
/// returns `false` if submission failed synchronously (in which case `completion`
/// will NOT be invoked and the session falls back immediately to CPU plane delivery).
public typealias DirectYUVBlitAsyncHandler = @Sendable (
    _ yResID: UInt32,
    _ uvResID: UInt32,
    _ srcYTexture: UnsafeMutableRawPointer,
    _ srcUVTexture: UnsafeMutableRawPointer,
    _ width: UInt32,
    _ height: UInt32,
    _ is10Bit: Bool,
    _ swapUV: Bool,
    _ completion: @escaping @Sendable (Bool) -> Void
) -> Bool

/// Cumulative diagnostic telemetry for the host VideoToolbox AF_VSOCK service.
public struct VideoDecoderStats: Sendable, Equatable {
    public var sessionsOpened: UInt64 = 0
    public var sessionsActive: UInt64 = 0
    public var peakConcurrentSessions: UInt64 = 0
    public var h264Sessions: UInt64 = 0
    public var hevcSessions: UInt64 = 0
    public var packetsReceived: UInt64 = 0
    public var framesDecoded: UInt64 = 0
    public var framesDelivered: UInt64 = 0
    public var directFramesDelivered: UInt64 = 0
    public var decodeErrors: UInt64 = 0
    public var hardwareAcceleratedSessions: UInt64 = 0
    public var encoderSessions: UInt64 = 0
    public var framesEncoded: UInt64 = 0
    public var directScanoutFramesEncoded: UInt64 = 0

    // Opt-in latency & bandwidth profiling (enabled via MACMONY_FRAME_PROFILE=1
    // or VideoSocketService.profilingEnabled = true).
    public var profilingEnabled: Bool = false
    public var decodeSampleCount: UInt64 = 0
    public var decodeTotalNs: UInt64 = 0
    public var decodeMaxNs: UInt64 = 0
    public var pixelExtractSampleCount: UInt64 = 0
    public var pixelExtractTotalNs: UInt64 = 0
    public var pixelExtractMaxNs: UInt64 = 0
    public var directBlitSampleCount: UInt64 = 0
    public var directBlitTotalNs: UInt64 = 0
    public var directBlitMaxNs: UInt64 = 0
    public var vsockSendSampleCount: UInt64 = 0
    public var vsockSendBytes: UInt64 = 0
    public var vsockSendTotalNs: UInt64 = 0
    public var vsockSendMaxNs: UInt64 = 0
    public var decodeP50Ms: Double = 0
    public var decodeP95Ms: Double = 0
    public var decodeP99Ms: Double = 0
    public var pixelExtractP50Ms: Double = 0
    public var pixelExtractP95Ms: Double = 0
    public var pixelExtractP99Ms: Double = 0
    public var directBlitP50Ms: Double = 0
    public var directBlitP95Ms: Double = 0
    public var directBlitP99Ms: Double = 0
    public var vsockSendP50Ms: Double = 0
    public var vsockSendP95Ms: Double = 0
    public var vsockSendP99Ms: Double = 0

    public init() {}
}

private struct BoundedLatencyRing {
    private let capacity: Int
    private var samples: [UInt64] = []
    private var writeIndex: Int = 0

    init(capacity: Int = 2048) {
        self.capacity = capacity
        self.samples.reserveCapacity(capacity)
    }

    mutating func append(_ valueNs: UInt64) {
        if samples.count < capacity {
            samples.append(valueNs)
        } else {
            samples[writeIndex] = valueNs
            writeIndex = (writeIndex + 1) % capacity
        }
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        writeIndex = 0
    }

    func percentilesMs() -> (p50: Double, p95: Double, p99: Double) {
        guard !samples.isEmpty else { return (0, 0, 0) }
        let sorted = samples.sorted()
        func at(_ pct: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * pct))
            return Double(sorted[idx]) / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99))
    }
}

private func frameProfileEnvEnabled() -> Bool {
    guard let raw = ProcessInfo.processInfo.environment["MACMONY_FRAME_PROFILE"] else {
        return false
    }
    return raw == "1" || raw.lowercased() == "true" || raw.lowercased() == "yes"
}

/// Handles one guest-to-host video decoder stream connection (either backed by a
/// `VZVirtioSocketConnection` or a raw POSIX fd for unit testing).
public final class VideoSession: @unchecked Sendable {
    private let fd: Int32
    private let connectionHolder: AnyObject?
    private let closeFDOnFinish: Bool
    private let queue: DispatchQueue
    private let isProfilingEnabled: @Sendable () -> Bool
    private let directBlitHandler: DirectNV12BlitHandler?
    private let directYUVBlitHandler: DirectYUVBlitHandler?
    private let directYUVBlitAsyncHandler: DirectYUVBlitAsyncHandler?
    private let directScanoutTextureProvider: DirectScanoutTextureProvider?
    private let onStatsEvent: (@Sendable (StatsEvent) -> Void)?
    private let onFinished: (@Sendable (VideoSession) -> Void)?

    private var decoder: VideoToolboxDecoder?
    private var encoder: VideoToolboxEncoder?
    private var metalTextureCache: CVMetalTextureCache?
    private var countedHWAccel = false
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let cacheLock = NSLock()
    private let inFlightBlitGroup = DispatchGroup()
    private var stopped = false

    public enum StatsEvent: Sendable {
        case opened(VideoCodec, isEncoder: Bool)
        case hwAccelerated
        case packetIn(decoded: UInt64, errors: UInt64, decodeNs: UInt64, extractNs: UInt64, profiled: Bool)
        case frameEncoded(directScanout: Bool)
        case frameDelivered(bytes: UInt64, sendNs: UInt64, extractNs: UInt64, profiled: Bool)
        case directFrameDelivered(blitNs: UInt64, sendNs: UInt64, profiled: Bool)
        case closed
    }

    public init(
        connection: VZVirtioSocketConnection,
        isProfilingEnabled: (@Sendable () -> Bool)? = nil,
        directBlitHandler: DirectNV12BlitHandler? = nil,
        directYUVBlitHandler: DirectYUVBlitHandler? = nil,
        directYUVBlitAsyncHandler: DirectYUVBlitAsyncHandler? = nil,
        directScanoutTextureProvider: DirectScanoutTextureProvider? = nil,
        onStatsEvent: (@Sendable (StatsEvent) -> Void)? = nil,
        onFinished: (@Sendable (VideoSession) -> Void)? = nil
    ) {
        self.fd = connection.fileDescriptor
        self.connectionHolder = connection
        self.closeFDOnFinish = false
        self.queue = DispatchQueue(label: "org.macmony.video.session.\(connection.fileDescriptor)", qos: .userInitiated)
        self.isProfilingEnabled = isProfilingEnabled ?? { frameProfileEnvEnabled() }
        self.directBlitHandler = directBlitHandler
        self.directYUVBlitHandler = directYUVBlitHandler
        self.directYUVBlitAsyncHandler = directYUVBlitAsyncHandler
        self.directScanoutTextureProvider = directScanoutTextureProvider
        self.onStatsEvent = onStatsEvent
        self.onFinished = onFinished
    }

    /// Initializes a session over a raw POSIX stream socket fd (for unit tests).
    public init(
        fileDescriptor: Int32,
        closeOnFinish: Bool = true,
        isProfilingEnabled: (@Sendable () -> Bool)? = nil,
        directBlitHandler: DirectNV12BlitHandler? = nil,
        directYUVBlitHandler: DirectYUVBlitHandler? = nil,
        directYUVBlitAsyncHandler: DirectYUVBlitAsyncHandler? = nil,
        directScanoutTextureProvider: DirectScanoutTextureProvider? = nil,
        onStatsEvent: (@Sendable (StatsEvent) -> Void)? = nil,
        onFinished: (@Sendable (VideoSession) -> Void)? = nil
    ) {
        self.fd = fileDescriptor
        self.connectionHolder = nil
        self.closeFDOnFinish = closeOnFinish
        self.queue = DispatchQueue(label: "org.macmony.video.session.fd.\(fileDescriptor)", qos: .userInitiated)
        self.isProfilingEnabled = isProfilingEnabled ?? { frameProfileEnvEnabled() }
        self.directBlitHandler = directBlitHandler
        self.directYUVBlitHandler = directYUVBlitHandler
        self.directYUVBlitAsyncHandler = directYUVBlitAsyncHandler
        self.directScanoutTextureProvider = directScanoutTextureProvider
        self.onStatsEvent = onStatsEvent
        self.onFinished = onFinished
    }

    public func start() {
        queue.async { [weak self] in
            self?.runLoop()
        }
    }

    public func stop() {
        stateLock.lock()
        let wasStopped = stopped
        stopped = true
        stateLock.unlock()
        if !wasStopped {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    private func isStopped() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return stopped
    }

    private func runLoop() {
        defer {
            inFlightBlitGroup.wait()
            decoder?.close()
            decoder = nil
            encoder?.close()
            encoder = nil
            cacheLock.lock()
            if let cache = metalTextureCache {
                CVMetalTextureCacheFlush(cache, 0)
                metalTextureCache = nil
            }
            cacheLock.unlock()
            if closeFDOnFinish {
                Darwin.close(fd)
            } else if let conn = connectionHolder as? VZVirtioSocketConnection {
                conn.close()
            }
            onStatsEvent?(.closed)
            onFinished?(self)
        }

        // Disable SIGPIPE on this socket so unexpected guest disconnects never crash the host.
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // Best-effort 4 MiB socket buffers to accelerate cold-revolution NV12/P010 transfers.
        var sockBufSize: Int32 = 4 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sockBufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sockBufSize, socklen_t(MemoryLayout<Int32>.size))

        while !isStopped() {
            guard let hdrData = recvExact(VideoWire.headerSize),
                  let hdr = VideoPacketHeader(decoding: hdrData),
                  hdr.isValid,
                  let op = VideoOp(rawValue: hdr.op) else {
                break
            }

            let payloadLen = Int(hdr.payloadLength)
            let payload: Data
            if payloadLen > 0 {
                guard let body = recvExact(payloadLen) else { break }
                payload = body
            } else {
                payload = Data()
            }

            if !handleMessage(op: op, payload: payload) {
                break
            }
            if op == .close {
                break
            }
        }
    }

    private func handleMessage(op: VideoOp, payload: Data) -> Bool {
        switch op {
        case .open:
            inFlightBlitGroup.wait()
            guard let req = VideoOpenRequest(decoding: payload),
                  let codec = VideoCodec(rawValue: req.codec) else {
                return sendReply(op: .open, VideoReply(status: VideoWire.statusError, err: -1))
            }
            decoder?.close()
            decoder = nil
            encoder?.close()
            encoder = nil
            countedHWAccel = false
            if req.isEncoder != 0 {
                encoder = VideoToolboxEncoder(
                    codec: codec,
                    initialWidth: req.width,
                    initialHeight: req.height
                )
                onStatsEvent?(.opened(codec, isEncoder: true))
                let caps: UInt32 = (directScanoutTextureProvider != nil) ? VideoWire.openFlagScanoutEncode : 0
                return sendReply(
                    op: .open,
                    VideoReply(status: VideoWire.statusNone, width: req.width, height: req.height, reserved: caps)
                )
            }
            decoder = VideoToolboxDecoder(
                codec: codec,
                initialWidth: req.width,
                initialHeight: req.height,
                preferLazyPixelBuffer: directYUVBlitAsyncHandler != nil || directYUVBlitHandler != nil || directBlitHandler != nil
            )
            onStatsEvent?(.opened(codec, isEncoder: false))
            return sendReply(
                op: .open,
                VideoReply(status: VideoWire.statusNone, width: req.width, height: req.height)
            )

        case .configure:
            guard let enc = encoder,
                  let req = VideoSetRequest(decoding: payload) else {
                return sendReply(op: .configure, VideoReply(status: VideoWire.statusError, err: -22))
            }
            let st = enc.configure(req)
            if !countedHWAccel && enc.hardwareAccelerated {
                countedHWAccel = true
                onStatsEvent?(.hwAccelerated)
            }
            let dims = enc.dimensions
            return sendReply(
                op: .configure,
                VideoReply(status: st, err: enc.lastOSStatus, ready: enc.readyCount, width: dims.width, height: dims.height)
            )

        case .input:
            if let enc = encoder {
                guard let req = VideoInRequest(decoding: payload),
                      payload.count >= VideoWire.inReqSize + Int(req.dataLength) else {
                    return sendReply(op: .input, VideoReply(status: VideoWire.statusError, err: -22))
                }
                let res: (status: Int32, encodedNow: UInt64)
                let usedScanout: Bool
                if req.reserved != 0, let provider = directScanoutTextureProvider {
                    usedScanout = true
                    res = enc.submitScanoutTexture(
                        resID: req.reserved,
                        pts: req.pts,
                        flags: req.flags,
                        ohosColorFormat: req.color,
                        frameWidth: req.width,
                        frameHeight: req.height,
                        provider: provider
                    )
                } else {
                    usedScanout = false
                    let sliceStart = payload.startIndex + VideoWire.inReqSize
                    let sliceEnd = sliceStart + Int(req.dataLength)
                    let rawPixels = Data(payload[sliceStart..<sliceEnd])
                    res = enc.submitCPUFrame(
                        data: rawPixels,
                        pts: req.pts,
                        flags: req.flags,
                        ohosColorFormat: req.color,
                        frameWidth: req.width,
                        frameHeight: req.height
                    )
                }
                if !countedHWAccel && enc.hardwareAccelerated {
                    countedHWAccel = true
                    onStatsEvent?(.hwAccelerated)
                }
                if res.status == VideoWire.statusNone {
                    onStatsEvent?(.frameEncoded(directScanout: usedScanout))
                }
                let dims = enc.dimensions
                return sendReply(
                    op: .input,
                    VideoReply(
                        status: res.status,
                        err: enc.lastOSStatus,
                        ready: enc.readyCount,
                        inflight: 0,
                        width: dims.width,
                        height: dims.height
                    )
                )
            }
            guard let dec = decoder,
                  let req = VideoInRequest(decoding: payload),
                  payload.count >= VideoWire.inReqSize + Int(req.dataLength) else {
                return sendReply(op: .input, VideoReply(status: VideoWire.statusError, err: -22))
            }
            let sliceStart = payload.startIndex + VideoWire.inReqSize
            let sliceEnd = sliceStart + Int(req.dataLength)
            let annexB = payload[sliceStart..<sliceEnd]
            let profile = isProfilingEnabled()
            let res = dec.submitAccessUnitWithTiming(
                Data(annexB),
                pts: req.pts,
                flags: req.flags,
                ohosColorFormat: req.color,
                measureTiming: profile
            )
            if !countedHWAccel && dec.hardwareAccelerated && res.decodedNow > 0 {
                countedHWAccel = true
                onStatsEvent?(.hwAccelerated)
            }
            onStatsEvent?(.packetIn(
                decoded: res.decodedNow,
                errors: res.errorsNow,
                decodeNs: res.decodeDurationNs,
                extractNs: res.pixelExtractDurationNs,
                profiled: profile
            ))
            let dims = dec.dimensions
            return sendReply(
                op: .input,
                VideoReply(
                    status: res.status,
                    err: dec.lastOSStatus,
                    ready: dec.readyCount,
                    inflight: 0,
                    width: dims.width,
                    height: dims.height,
                    pixelFormat: dec.activePixelFormat,
                    reserved: dec.colorAspectsCICP
                )
            )

        case .output:
            if let enc = encoder {
                guard let req = VideoOutRequest(decoding: payload) else {
                    return sendReply(op: .output, VideoReply(status: VideoWire.statusError, err: -22))
                }
                let dims = enc.dimensions
                switch enc.dequeueOutput(eos: req.eos != 0, wait: req.wait != 0) {
                case .packet(let pkt):
                    let reply = VideoReply(
                        status: VideoWire.statusPicture,
                        err: 0,
                        ready: enc.readyCount,
                        inflight: 0,
                        width: dims.width,
                        height: dims.height,
                        pixelFormat: .nv12,
                        yBytes: UInt32(pkt.data.count),
                        uvBytes: 0,
                        reserved: pkt.flags,
                        pts: pkt.pts
                    )
                    return sendReply(op: .output, reply, extra1: pkt.data)
                case .endOfStream:
                    return sendReply(
                        op: .output,
                        VideoReply(status: VideoWire.statusEnd, err: 0, ready: 0, width: dims.width, height: dims.height)
                    )
                case .none:
                    return sendReply(
                        op: .output,
                        VideoReply(status: VideoWire.statusNone, err: 0, ready: enc.readyCount, width: dims.width, height: dims.height)
                    )
                case .error(let err):
                    return sendReply(
                        op: .output,
                        VideoReply(status: VideoWire.statusError, err: err, ready: enc.readyCount, width: dims.width, height: dims.height)
                    )
                }
            }
            guard let dec = decoder,
                  let req = VideoOutRequest(decoding: payload) else {
                return sendReply(op: .output, VideoReply(status: VideoWire.statusError, err: -22))
            }
            let outRes = dec.dequeueOutput(
                eos: req.eos != 0,
                guestWidth: req.width,
                guestHeight: req.height
            )
            let dims = dec.dimensions
            switch outRes {
            case .picture(let frame):
                let profile = isProfilingEnabled()
                let swapUV = (req.color == 25 || req.color == 36)
                let activeBlitHandler: DirectYUVBlitHandler?
                if let yuvHandler = directYUVBlitHandler {
                    activeBlitHandler = yuvHandler
                } else if !swapUV, let nv12Handler = directBlitHandler {
                    activeBlitHandler = { yRes, uvRes, yTex, uvTex, w, h, is10, _ in
                        nv12Handler(yRes, uvRes, yTex, uvTex, w, h, is10)
                    }
                } else {
                    activeBlitHandler = nil
                }

                let want10Bit = (req.color == 35 || req.color == 36)
                if req.yResID != 0,
                   req.uvResID != 0,
                   want10Bit == (frame.pixelFormat == .p010),
                   let asyncHandler = directYUVBlitAsyncHandler,
                   let pb = frame.pixelBufferBox?.buffer {
                    let readyCount = dec.readyCount
                    let colorCICP = dec.colorAspectsCICP
                    let blitStart = profile ? DispatchTime.now().uptimeNanoseconds : 0
                    if submitDirectYUVBlitAsync(
                        pixelBuffer: pb,
                        width: frame.width,
                        height: frame.height,
                        is10Bit: frame.pixelFormat == .p010,
                        swapUV: swapUV,
                        yResID: req.yResID,
                        uvResID: req.uvResID,
                        handler: asyncHandler,
                        onComplete: { [self] blitted in
                            guard !self.isStopped() else { return }
                            if blitted {
                                let blitNs = profile ? (DispatchTime.now().uptimeNanoseconds &- blitStart) : 0
                                let reply = VideoReply(
                                    status: VideoWire.statusDirect,
                                    err: 0,
                                    ready: readyCount,
                                    inflight: 0,
                                    width: frame.width,
                                    height: frame.height,
                                    pixelFormat: frame.pixelFormat,
                                    yBytes: 0,
                                    uvBytes: 0,
                                    reserved: colorCICP,
                                    pts: frame.pts
                                )
                                let sendStart = profile ? DispatchTime.now().uptimeNanoseconds : 0
                                let ok = self.sendReply(op: .output, reply)
                                let sendNs = profile ? (DispatchTime.now().uptimeNanoseconds &- sendStart) : 0
                                if ok {
                                    self.onStatsEvent?(.directFrameDelivered(blitNs: blitNs, sendNs: sendNs, profiled: profile))
                                } else {
                                    self.stop()
                                }
                                return
                            }
                            if !self.deliverCPUFallbackFrame(
                                frame: frame,
                                want10Bit: want10Bit,
                                readyCount: readyCount,
                                colorCICP: colorCICP,
                                profile: profile
                            ) {
                                self.stop()
                            }
                        }
                    ) {
                        return true
                    }
                }

                if req.yResID != 0,
                   req.uvResID != 0,
                   want10Bit == (frame.pixelFormat == .p010),
                   let blitHandler = activeBlitHandler,
                   let pb = frame.pixelBufferBox?.buffer {
                    let blitStart = profile ? DispatchTime.now().uptimeNanoseconds : 0
                    let blitted = performDirectYUVBlit(
                        pixelBuffer: pb,
                        width: frame.width,
                        height: frame.height,
                        is10Bit: frame.pixelFormat == .p010,
                        swapUV: swapUV,
                        yResID: req.yResID,
                        uvResID: req.uvResID,
                        handler: blitHandler
                    )
                    let blitNs = profile ? (DispatchTime.now().uptimeNanoseconds &- blitStart) : 0
                    if blitted {
                        let reply = VideoReply(
                            status: VideoWire.statusDirect,
                            err: 0,
                            ready: dec.readyCount,
                            inflight: 0,
                            width: frame.width,
                            height: frame.height,
                            pixelFormat: frame.pixelFormat,
                            yBytes: 0,
                            uvBytes: 0,
                            reserved: dec.colorAspectsCICP,
                            pts: frame.pts
                        )
                        let sendStart = profile ? DispatchTime.now().uptimeNanoseconds : 0
                        let ok = sendReply(op: .output, reply)
                        let sendNs = profile ? (DispatchTime.now().uptimeNanoseconds &- sendStart) : 0
                        if ok {
                            onStatsEvent?(.directFrameDelivered(blitNs: blitNs, sendNs: sendNs, profiled: profile))
                        }
                        return ok
                    }
                }

                return deliverCPUFallbackFrame(
                    frame: frame,
                    want10Bit: want10Bit,
                    readyCount: dec.readyCount,
                    colorCICP: dec.colorAspectsCICP,
                    profile: profile
                )
            case .needsResize(let w, let h):
                return sendReply(
                    op: .output,
                    VideoReply(
                        status: VideoWire.statusNone,
                        err: 0,
                        ready: dec.readyCount,
                        inflight: 0,
                        width: w,
                        height: h,
                        pixelFormat: dec.activePixelFormat,
                        reserved: dec.colorAspectsCICP
                    )
                )
            case .endOfStream:
                return sendReply(
                    op: .output,
                    VideoReply(
                        status: VideoWire.statusEnd,
                        err: 0,
                        ready: 0,
                        inflight: 0,
                        width: dims.width,
                        height: dims.height,
                        pixelFormat: dec.activePixelFormat,
                        reserved: dec.colorAspectsCICP
                    )
                )
            case .none:
                return sendReply(
                    op: .output,
                    VideoReply(
                        status: VideoWire.statusNone,
                        err: 0,
                        ready: dec.readyCount,
                        inflight: 0,
                        width: dims.width,
                        height: dims.height,
                        pixelFormat: dec.activePixelFormat,
                        reserved: dec.colorAspectsCICP
                    )
                )
            }

        case .flush:
            inFlightBlitGroup.wait()
            decoder?.flush()
            encoder?.flush()
            let dims: (width: UInt32, height: UInt32) = decoder?.dimensions ?? encoder?.dimensions ?? (width: 0, height: 0)
            return sendReply(
                op: .flush,
                VideoReply(
                    status: VideoWire.statusNone,
                    width: dims.width,
                    height: dims.height,
                    pixelFormat: decoder?.activePixelFormat ?? .nv12,
                    reserved: decoder?.colorAspectsCICP ?? 0
                )
            )

        case .close:
            inFlightBlitGroup.wait()
            decoder?.close()
            decoder = nil
            encoder?.close()
            encoder = nil
            return sendReply(op: .close, VideoReply(status: VideoWire.statusNone))
        }
    }

    private func deliverCPUFallbackFrame(
        frame: DecodedVideoFrame,
        want10Bit: Bool,
        readyCount: Int32,
        colorCICP: UInt32,
        profile: Bool
    ) -> Bool {
        // Fallback (or standard AF_VSOCK path): materialize tightly packed Y/UV planes,
        // converting 8-bit <-> 10-bit cleanly if guest switched output color mid-stream.
        let extStart = (profile && frame.yPlane.isEmpty) ? DispatchTime.now().uptimeNanoseconds : 0
        guard var planes = frame.materializePlanes() else {
            return sendReply(op: .output, VideoReply(status: VideoWire.statusError, err: -12))
        }
        let outPixelFormat: VideoPixelFormat = want10Bit ? .p010 : .nv12
        if outPixelFormat != frame.pixelFormat {
            planes = Self.convertPlaneBitDepth(
                yPlane: planes.yPlane,
                uvPlane: planes.uvPlane,
                from: frame.pixelFormat,
                to: outPixelFormat
            )
        }
        let lazyExtNs = (profile && extStart > 0) ? (DispatchTime.now().uptimeNanoseconds &- extStart) : 0

        let reply = VideoReply(
            status: VideoWire.statusPicture,
            err: 0,
            ready: readyCount,
            inflight: 0,
            width: frame.width,
            height: frame.height,
            pixelFormat: outPixelFormat,
            yBytes: UInt32(planes.yPlane.count),
            uvBytes: UInt32(planes.uvPlane.count),
            reserved: colorCICP,
            pts: frame.pts
        )
        let sendStart = profile ? DispatchTime.now().uptimeNanoseconds : 0
        let ok = sendReply(op: .output, reply, extra1: planes.yPlane, extra2: planes.uvPlane)
        let sendNs = profile ? (DispatchTime.now().uptimeNanoseconds &- sendStart) : 0
        let pixelBytes = UInt64(planes.yPlane.count + planes.uvPlane.count)
        if ok {
            onStatsEvent?(.frameDelivered(bytes: pixelBytes, sendNs: sendNs, extractNs: lazyExtNs, profiled: profile))
        }
        return ok
    }

    private func ensureMetalTextureCacheLocked() -> CVMetalTextureCache? {
        if let existing = metalTextureCache {
            return existing
        }
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        var created: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &created) == kCVReturnSuccess,
              let cache = created else {
            return nil
        }
        metalTextureCache = cache
        return cache
    }

    private func createCVMetalTextures(
        pixelBuffer: CVPixelBuffer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool
    ) -> (cache: CVMetalTextureCache, texYRef: CVMetalTexture, texUVRef: CVMetalTexture, mtlY: MTLTexture, mtlUV: MTLTexture)? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let cache = ensureMetalTextureCacheLocked() else { return nil }
        let w = Int(width)
        let h = Int(height)
        let uvW = (w + 1) / 2
        let uvH = (h + 1) / 2
        let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        var cvY: CVMetalTexture?
        var cvUV: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, yFmt, w, h, 0, &cvY
        ) == kCVReturnSuccess,
              let texYRef = cvY,
              let mtlY = CVMetalTextureGetTexture(texYRef),
              CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, uvFmt, uvW, uvH, 1, &cvUV
              ) == kCVReturnSuccess,
              let texUVRef = cvUV,
              let mtlUV = CVMetalTextureGetTexture(texUVRef) else {
            return nil
        }
        return (cache, texYRef, texUVRef, mtlY, mtlUV)
    }

    private func submitDirectYUVBlitAsync(
        pixelBuffer: CVPixelBuffer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool,
        yResID: UInt32,
        uvResID: UInt32,
        handler: DirectYUVBlitAsyncHandler,
        onComplete: @escaping @Sendable (Bool) -> Void
    ) -> Bool {
        guard let created = createCVMetalTextures(
            pixelBuffer: pixelBuffer,
            width: width,
            height: height,
            is10Bit: is10Bit
        ) else {
            return false
        }

        // Retain the CVPixelBuffer + CVMetalTextures inside a Sendable box until
        // Metal's addCompletedHandler fires so VideoToolbox cannot recycle the
        // backing IOSurface while the GPU blit is still reading it.
        final class RetainedBlitInputs: @unchecked Sendable {
            var pixelBuffer: CVPixelBuffer?
            var texYRef: CVMetalTexture?
            var texUVRef: CVMetalTexture?
            var mtlY: MTLTexture?
            var mtlUV: MTLTexture?
            init(
                pixelBuffer: CVPixelBuffer,
                texYRef: CVMetalTexture,
                texUVRef: CVMetalTexture,
                mtlY: MTLTexture,
                mtlUV: MTLTexture
            ) {
                self.pixelBuffer = pixelBuffer
                self.texYRef = texYRef
                self.texUVRef = texUVRef
                self.mtlY = mtlY
                self.mtlUV = mtlUV
            }
            func release() {
                mtlY = nil
                mtlUV = nil
                texYRef = nil
                texUVRef = nil
                pixelBuffer = nil
            }
        }
        let retained = RetainedBlitInputs(
            pixelBuffer: pixelBuffer,
            texYRef: created.texYRef,
            texUVRef: created.texUVRef,
            mtlY: created.mtlY,
            mtlUV: created.mtlUV
        )

        let yPtr = Unmanaged.passUnretained(created.mtlY as AnyObject).toOpaque()
        let uvPtr = Unmanaged.passUnretained(created.mtlUV as AnyObject).toOpaque()

        inFlightBlitGroup.enter()
        let submitted = handler(yResID, uvResID, yPtr, uvPtr, width, height, is10Bit, swapUV) { [self, retained] ok in
            retained.release()
            self.cacheLock.lock()
            if let cache = self.metalTextureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
            self.cacheLock.unlock()
            onComplete(ok)
            self.inFlightBlitGroup.leave()
        }
        if !submitted {
            retained.release()
            inFlightBlitGroup.leave()
            cacheLock.lock()
            CVMetalTextureCacheFlush(created.cache, 0)
            cacheLock.unlock()
        }
        return submitted
    }

    private func performDirectYUVBlit(
        pixelBuffer: CVPixelBuffer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool,
        yResID: UInt32,
        uvResID: UInt32,
        handler: DirectYUVBlitHandler
    ) -> Bool {
        guard let created = createCVMetalTextures(
            pixelBuffer: pixelBuffer,
            width: width,
            height: height,
            is10Bit: is10Bit
        ) else {
            return false
        }

        let ok = withExtendedLifetime((created.texYRef, created.texUVRef, created.mtlY, created.mtlUV)) {
            let yPtr = Unmanaged.passUnretained(created.mtlY as AnyObject).toOpaque()
            let uvPtr = Unmanaged.passUnretained(created.mtlUV as AnyObject).toOpaque()
            return handler(yResID, uvResID, yPtr, uvPtr, width, height, is10Bit, swapUV)
        }
        cacheLock.lock()
        CVMetalTextureCacheFlush(created.cache, 0)
        cacheLock.unlock()
        return ok
    }

    private static func convertPlaneBitDepth(
        yPlane: Data,
        uvPlane: Data,
        from: VideoPixelFormat,
        to: VideoPixelFormat
    ) -> (yPlane: Data, uvPlane: Data) {
        guard from != to else { return (yPlane, uvPlane) }
        func convert(_ src: Data) -> Data {
            if from == .nv12 && to == .p010 {
                var out = Data(count: src.count * 2)
                src.withUnsafeBytes { sRaw in
                    out.withUnsafeMutableBytes { dRaw in
                        let sp = sRaw.bindMemory(to: UInt8.self)
                        let dp = dRaw.bindMemory(to: UInt16.self)
                        for i in 0..<sp.count {
                            dp[i] = (UInt16(sp[i]) << 8).littleEndian
                        }
                    }
                }
                return out
            } else {
                let n = src.count / 2
                var out = Data(count: n)
                src.withUnsafeBytes { sRaw in
                    out.withUnsafeMutableBytes { dRaw in
                        let sp = sRaw.bindMemory(to: UInt16.self)
                        let dp = dRaw.bindMemory(to: UInt8.self)
                        for i in 0..<n {
                            dp[i] = UInt8(truncatingIfNeeded: UInt16(littleEndian: sp[i]) >> 8)
                        }
                    }
                }
                return out
            }
        }
        return (convert(yPlane), convert(uvPlane))
    }

    private func sendReply(
        op: VideoOp,
        _ reply: VideoReply,
        extra1: Data? = nil,
        extra2: Data? = nil
    ) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let repBytes = reply.encode()
        let e1Count = extra1?.count ?? 0
        let e2Count = extra2?.count ?? 0
        let totalLen = UInt32(repBytes.count + e1Count + e2Count)
        var head = Data()
        head.reserveCapacity(VideoWire.headerSize + repBytes.count)
        head.append(VideoPacketHeader(op: op, payloadLength: totalLen).encode())
        head.append(repBytes)
        if e1Count == 0 && e2Count == 0 {
            return sendExact(head)
        }
        var chunks: [Data] = [head]
        if let e1 = extra1, !e1.isEmpty { chunks.append(e1) }
        if let e2 = extra2, !e2.isEmpty { chunks.append(e2) }
        return sendExactVectored(chunks)
    }

    private func sendExactVectored(_ chunks: [Data]) -> Bool {
        guard !chunks.isEmpty else { return true }
        if chunks.count == 1 {
            return sendExact(chunks[0])
        }
        // Recursive pinning keeps all chunk backing pointers valid across writev().
        func sendPinned(index: Int, iovs: inout [iovec]) -> Bool {
            if index == chunks.count {
                var curIdx = 0
                while curIdx < iovs.count {
                    let count = Int32(iovs.count - curIdx)
                    let written = iovs.withUnsafeMutableBufferPointer { buf -> ssize_t in
                        Darwin.writev(fd, buf.baseAddress!.advanced(by: curIdx), count)
                    }
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if written == 0 { return false }
                    var remaining = Int(written)
                    while curIdx < iovs.count && remaining > 0 {
                        let segLen = iovs[curIdx].iov_len
                        if remaining >= segLen {
                            remaining -= segLen
                            curIdx += 1
                        } else {
                            iovs[curIdx].iov_base = iovs[curIdx].iov_base!.advanced(by: remaining)
                            iovs[curIdx].iov_len = segLen - remaining
                            remaining = 0
                        }
                    }
                }
                return true
            }
            return chunks[index].withUnsafeBytes { raw in
                if raw.count > 0, let base = raw.baseAddress {
                    iovs.append(iovec(iov_base: UnsafeMutableRawPointer(mutating: base), iov_len: raw.count))
                }
                return sendPinned(index: index + 1, iovs: &iovs)
            }
        }
        var iovs: [iovec] = []
        iovs.reserveCapacity(chunks.count)
        return sendPinned(index: 0, iovs: &iovs)
    }

    private func recvExact(_ count: Int) -> Data? {
        var buf = Data(count: count)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while got < count {
                let n = Darwin.recv(fd, base.advanced(by: got), count - got, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                got += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private func sendExact(_ data: Data) -> Bool {
        var sent = 0
        let total = data.count
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return total == 0 }
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// Manages concurrent guest AF_VSOCK hardware video decoder sessions on port 5003.
public final class VideoSocketService: NSObject, VZVirtioSocketListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var activeSessions: [ObjectIdentifier: VideoSession] = [:]
    private var internalStats = VideoDecoderStats()
    private var profilingFlag = frameProfileEnvEnabled()
    private var directBlitClosure: DirectNV12BlitHandler?
    private var directYUVBlitClosure: DirectYUVBlitHandler?
    private var directYUVBlitAsyncClosure: DirectYUVBlitAsyncHandler?
    private var directScanoutTextureProviderClosure: DirectScanoutTextureProvider?
    private var decodeSamples = BoundedLatencyRing()
    private var extractSamples = BoundedLatencyRing()
    private var directBlitSamples = BoundedLatencyRing()
    private var vsockSendSamples = BoundedLatencyRing()

    public init(
        directNV12BlitHandler: DirectNV12BlitHandler? = nil,
        directYUVBlitHandler: DirectYUVBlitHandler? = nil,
        directYUVBlitAsyncHandler: DirectYUVBlitAsyncHandler? = nil,
        directScanoutTextureProvider: DirectScanoutTextureProvider? = nil
    ) {
        self.directBlitClosure = directNV12BlitHandler
        self.directYUVBlitClosure = directYUVBlitHandler
        self.directYUVBlitAsyncClosure = directYUVBlitAsyncHandler
        self.directScanoutTextureProviderClosure = directScanoutTextureProvider
        super.init()
        internalStats.profilingEnabled = profilingFlag
    }

    /// Sets or clears the host GPU zero-copy NV12/P010 blit handler used by newly accepted sessions.
    public var directNV12BlitHandler: DirectNV12BlitHandler? {
        get {
            lock.lock(); defer { lock.unlock() }
            return directBlitClosure
        }
        set {
            lock.lock()
            directBlitClosure = newValue
            lock.unlock()
        }
    }

    /// Sets or clears the extended host GPU zero-copy NV12/NV21/P010/YCRCB_P010 blit handler.
    public var directYUVBlitHandler: DirectYUVBlitHandler? {
        get {
            lock.lock(); defer { lock.unlock() }
            return directYUVBlitClosure
        }
        set {
            lock.lock()
            directYUVBlitClosure = newValue
            lock.unlock()
        }
    }

    /// Sets or clears the asynchronous host GPU zero-copy NV12/NV21/P010/YCRCB_P010 blit handler.
    public var directYUVBlitAsyncHandler: DirectYUVBlitAsyncHandler? {
        get {
            lock.lock(); defer { lock.unlock() }
            return directYUVBlitAsyncClosure
        }
        set {
            lock.lock()
            directYUVBlitAsyncClosure = newValue
            lock.unlock()
        }
    }

    /// Sets or clears the zero-copy GPU scanout texture provider for hardware video encoding.
    public var directScanoutTextureProvider: DirectScanoutTextureProvider? {
        get {
            lock.lock(); defer { lock.unlock() }
            return directScanoutTextureProviderClosure
        }
        set {
            lock.lock()
            directScanoutTextureProviderClosure = newValue
            lock.unlock()
        }
    }

    public var profilingEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return profilingFlag
        }
        set {
            lock.lock()
            profilingFlag = newValue
            internalStats.profilingEnabled = newValue
            lock.unlock()
        }
    }

    public func resetProfilingStats() {
        lock.lock()
        internalStats.decodeSampleCount = 0
        internalStats.decodeTotalNs = 0
        internalStats.decodeMaxNs = 0
        internalStats.pixelExtractSampleCount = 0
        internalStats.pixelExtractTotalNs = 0
        internalStats.pixelExtractMaxNs = 0
        internalStats.directBlitSampleCount = 0
        internalStats.directBlitTotalNs = 0
        internalStats.directBlitMaxNs = 0
        internalStats.vsockSendSampleCount = 0
        internalStats.vsockSendBytes = 0
        internalStats.vsockSendTotalNs = 0
        internalStats.vsockSendMaxNs = 0
        decodeSamples.reset()
        extractSamples.reset()
        directBlitSamples.reset()
        vsockSendSamples.reset()
        lock.unlock()
    }

    /// Snapshot of cumulative VideoToolbox decode telemetry.
    public var stats: VideoDecoderStats {
        lock.lock(); defer { lock.unlock() }
        var copy = internalStats
        copy.profilingEnabled = profilingFlag
        let decPct = decodeSamples.percentilesMs()
        copy.decodeP50Ms = decPct.p50
        copy.decodeP95Ms = decPct.p95
        copy.decodeP99Ms = decPct.p99
        let extPct = extractSamples.percentilesMs()
        copy.pixelExtractP50Ms = extPct.p50
        copy.pixelExtractP95Ms = extPct.p95
        copy.pixelExtractP99Ms = extPct.p99
        let blitPct = directBlitSamples.percentilesMs()
        copy.directBlitP50Ms = blitPct.p50
        copy.directBlitP95Ms = blitPct.p95
        copy.directBlitP99Ms = blitPct.p99
        let sendPct = vsockSendSamples.percentilesMs()
        copy.vsockSendP50Ms = sendPct.p50
        copy.vsockSendP95Ms = sendPct.p95
        copy.vsockSendP99Ms = sendPct.p99
        return copy
    }

    public func stopAll() {
        lock.lock()
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        lock.unlock()
        for session in sessions {
            session.stop()
        }
    }

    public func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        lock.lock()
        let blitHandler = directBlitClosure
        let yuvBlitHandler = directYUVBlitClosure
        let yuvBlitAsyncHandler = directYUVBlitAsyncClosure
        let scanoutProvider = directScanoutTextureProviderClosure
        lock.unlock()
        let session = VideoSession(
            connection: connection,
            isProfilingEnabled: { [weak self] in
                self?.profilingEnabled ?? false
            },
            directBlitHandler: blitHandler,
            directYUVBlitHandler: yuvBlitHandler,
            directYUVBlitAsyncHandler: yuvBlitAsyncHandler,
            directScanoutTextureProvider: scanoutProvider,
            onStatsEvent: { [weak self] event in
                self?.record(event)
            },
            onFinished: { [weak self] finished in
                self?.remove(finished)
            }
        )
        lock.lock()
        activeSessions[ObjectIdentifier(session)] = session
        let count = UInt64(activeSessions.count)
        internalStats.sessionsActive = count
        if count > internalStats.peakConcurrentSessions {
            internalStats.peakConcurrentSessions = count
        }
        lock.unlock()
        session.start()
        return true
    }

    /// Registers a raw-fd session (primarily for unit testing telemetry aggregation).
    internal func attachTestSession(fileDescriptor: Int32, closeOnFinish: Bool = true) -> VideoSession {
        lock.lock()
        let blitHandler = directBlitClosure
        let yuvBlitHandler = directYUVBlitClosure
        let yuvBlitAsyncHandler = directYUVBlitAsyncClosure
        let scanoutProvider = directScanoutTextureProviderClosure
        lock.unlock()
        let session = VideoSession(
            fileDescriptor: fileDescriptor,
            closeOnFinish: closeOnFinish,
            isProfilingEnabled: { [weak self] in
                self?.profilingEnabled ?? false
            },
            directBlitHandler: blitHandler,
            directYUVBlitHandler: yuvBlitHandler,
            directYUVBlitAsyncHandler: yuvBlitAsyncHandler,
            directScanoutTextureProvider: scanoutProvider,
            onStatsEvent: { [weak self] event in
                self?.record(event)
            },
            onFinished: { [weak self] finished in
                self?.remove(finished)
            }
        )
        lock.lock()
        activeSessions[ObjectIdentifier(session)] = session
        let count = UInt64(activeSessions.count)
        internalStats.sessionsActive = count
        if count > internalStats.peakConcurrentSessions {
            internalStats.peakConcurrentSessions = count
        }
        lock.unlock()
        session.start()
        return session
    }

    private func record(_ event: VideoSession.StatsEvent) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .opened(let codec, let isEncoder):
            internalStats.sessionsOpened += 1
            if isEncoder {
                internalStats.encoderSessions += 1
            }
            if codec == .h264 {
                internalStats.h264Sessions += 1
            } else {
                internalStats.hevcSessions += 1
            }
        case .hwAccelerated:
            internalStats.hardwareAcceleratedSessions += 1
        case .frameEncoded(let directScanout):
            internalStats.framesEncoded += 1
            if directScanout {
                internalStats.directScanoutFramesEncoded += 1
            }
        case .packetIn(let decoded, let errors, let decodeNs, let extractNs, let profiled):
            internalStats.packetsReceived += 1
            internalStats.framesDecoded += decoded
            internalStats.decodeErrors += errors
            if profiled && decodeNs > 0 {
                internalStats.decodeSampleCount += 1
                internalStats.decodeTotalNs += decodeNs
                if decodeNs > internalStats.decodeMaxNs {
                    internalStats.decodeMaxNs = decodeNs
                }
                decodeSamples.append(decodeNs)
            }
            if profiled && extractNs > 0 {
                internalStats.pixelExtractSampleCount += 1
                internalStats.pixelExtractTotalNs += extractNs
                if extractNs > internalStats.pixelExtractMaxNs {
                    internalStats.pixelExtractMaxNs = extractNs
                }
                extractSamples.append(extractNs)
            }
        case .frameDelivered(let bytes, let sendNs, let extractNs, let profiled):
            internalStats.framesDelivered += 1
            internalStats.vsockSendBytes += bytes
            if profiled && extractNs > 0 {
                internalStats.pixelExtractSampleCount += 1
                internalStats.pixelExtractTotalNs += extractNs
                if extractNs > internalStats.pixelExtractMaxNs {
                    internalStats.pixelExtractMaxNs = extractNs
                }
                extractSamples.append(extractNs)
            }
            if profiled {
                internalStats.vsockSendSampleCount += 1
                internalStats.vsockSendTotalNs += sendNs
                if sendNs > internalStats.vsockSendMaxNs {
                    internalStats.vsockSendMaxNs = sendNs
                }
                vsockSendSamples.append(sendNs)
            }
        case .directFrameDelivered(let blitNs, let sendNs, let profiled):
            internalStats.framesDelivered += 1
            internalStats.directFramesDelivered += 1
            if profiled {
                internalStats.directBlitSampleCount += 1
                internalStats.directBlitTotalNs += blitNs
                if blitNs > internalStats.directBlitMaxNs {
                    internalStats.directBlitMaxNs = blitNs
                }
                directBlitSamples.append(blitNs)
                internalStats.vsockSendSampleCount += 1
                internalStats.vsockSendTotalNs += sendNs
                if sendNs > internalStats.vsockSendMaxNs {
                    internalStats.vsockSendMaxNs = sendNs
                }
                vsockSendSamples.append(sendNs)
            }
        case .closed:
            break
        }
    }

    private func remove(_ session: VideoSession) {
        lock.lock()
        activeSessions.removeValue(forKey: ObjectIdentifier(session))
        internalStats.sessionsActive = UInt64(activeSessions.count)
        lock.unlock()
    }
}
