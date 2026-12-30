import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// Encoded H.264 / HEVC Annex-B packet emitted by `VideoToolboxEncoder`.
public struct EncodedVideoPacket: Sendable {
    public let data: Data
    public let pts: Int64
    /// Bit 0 (`VideoWire.encFlagSync`) = IDR keyframe, bit 1 (`VideoWire.encFlagConfig`) = SPS/PPS(/VPS) CSD.
    public let flags: UInt32
}

/// Result of polling `VideoToolboxEncoder.dequeueOutput`.
public enum EncoderOutputResult: Sendable {
    case packet(EncodedVideoPacket)
    case none
    case endOfStream
    case error(Int32)
}

/// Callback supplying a host `MTLTexture` for a zero-copy guest Virtio-GPU scanout resource.
public typealias DirectScanoutTextureProvider = @Sendable (
    _ resID: UInt32,
    _ width: UInt32,
    _ height: UInt32,
    _ colorFormat: UInt32,
    _ device: MTLDevice?
) -> MTLTexture?

private let kScanoutCopyMetalSource = """
#include <metal_stdlib>
using namespace metal;

kernel void macmony_encode_copy_rgba_to_bgra(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) {
        return;
    }
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float4 c = src.sample(s, uv);
    // Destination CVMetalTexture is .bgra8Unorm; Metal handles RGBA->BGRA channel order automatically.
    dst.write(float4(saturate(c.rgb), 1.0f), gid);
}
"""

/// Hardware-accelerated Apple Silicon H.264 / HEVC encoder backed by `VTCompressionSession`.
/// Supports CPU-uploaded NV12/NV21/P010/RGBA/BGRA frames (Camera / byte-buffer callers) and
/// zero-copy GPU `MTLTexture` scanout inputs (Screen Recorder virtual screens).
public final class VideoToolboxEncoder: @unchecked Sendable {
    public let codec: VideoCodec

    private let lock = NSCondition()
    private var session: VTCompressionSession?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: UInt32 = 0
    private var poolHeight: UInt32 = 0
    private var poolPixelFormat: OSType = 0

    private var width: UInt32
    private var height: UInt32
    private var colorFormat: UInt32 = 24
    private var bitrate: UInt32 = 10_000_000
    private var framerate: Double = 30.0
    private var gop: UInt32 = 60
    private var bitrateMode: UInt32 = 1
    private var pendingForceKey = false
    private var is10BitSession = false

    private var emittedConfigKey: Data?
    private var outputQueue: [EncodedVideoPacket] = []
    private var eosCompleted = false
    private var closed = false
    private var sessionFailedStatus: OSStatus = noErr
    private var hardwareAccel = false
    private var framesSubmitted: UInt64 = 0
    private var framesEncoded: UInt64 = 0

    // Lazy Metal resources for zero-copy MTLTexture -> IOSurface CVPixelBuffer copy.
    private var metalDevice: MTLDevice?
    private var metalQueue: MTLCommandQueue?
    private var metalCache: CVMetalTextureCache?
    private var copyPipeline: MTLComputePipelineState?

    private static let annexBStartCode = Data([0x00, 0x00, 0x00, 0x01])

    public init(codec: VideoCodec, initialWidth: UInt32 = 1920, initialHeight: UInt32 = 1080) {
        self.codec = codec
        self.width = max(2, initialWidth & ~1)
        self.height = max(2, initialHeight & ~1)
    }

    deinit {
        close()
    }

    public var dimensions: (width: UInt32, height: UInt32) {
        lock.lock(); defer { lock.unlock() }
        return (width, height)
    }

    public var hardwareAccelerated: Bool {
        lock.lock(); defer { lock.unlock() }
        return hardwareAccel
    }

    public var lastOSStatus: Int32 {
        lock.lock(); defer { lock.unlock() }
        return Int32(sessionFailedStatus)
    }

    public var readyCount: Int32 {
        lock.lock(); defer { lock.unlock() }
        return Int32(min(outputQueue.count, Int(Int32.max)))
    }

    public var encodedFrameCount: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return framesEncoded
    }

    public func configure(_ req: VideoSetRequest) -> Int32 {
        lock.lock()
        let newW = req.width >= 2 ? (req.width & ~1) : width
        let newH = req.height >= 2 ? (req.height & ~1) : height
        let new10Bit = (req.color == 35 || req.color == 36) && codec == .hevc
        let dimsChanged = (newW != width || newH != height || new10Bit != is10BitSession)
        width = newW
        height = newH
        if req.color != 0 { colorFormat = req.color }
        if req.bitrate > 0 {
            bitrate = min(max(req.bitrate, 256_000), 100_000_000)
        }
        if req.framerate > 0 {
            let fpsVal: Double = req.framerate > 240 ? (Double(req.framerate) / 65536.0) : Double(req.framerate)
            framerate = min(max(fpsVal, 1.0), 120.0)
        }
        if req.gop > 0 {
            gop = min(max(req.gop, 1), 600)
        }
        if req.bitrateMode > 0 {
            bitrateMode = req.bitrateMode
        }
        if req.forceKey != 0 {
            pendingForceKey = true
        }
        let existingSession = session
        lock.unlock()

        if existingSession == nil || dimsChanged {
            return recreateSession(want10Bit: new10Bit)
        }
        if let s = existingSession {
            applyDynamicProperties(to: s)
        }
        return VideoWire.statusNone
    }

    public func submitCPUFrame(
        data: Data,
        pts: Int64,
        flags: UInt32,
        ohosColorFormat: UInt32,
        frameWidth: UInt32,
        frameHeight: UInt32
    ) -> (status: Int32, encodedNow: UInt64) {
        if (flags & VideoWire.omxFlagEOS) != 0 && data.isEmpty {
            completeFramesLocked()
            return (VideoWire.statusNone, 0)
        }

        let targetW = frameWidth >= 2 ? (frameWidth & ~1) : dimensions.width
        let targetH = frameHeight >= 2 ? (frameHeight & ~1) : dimensions.height
        let fmt = ohosColorFormat != 0 ? ohosColorFormat : colorFormat
        let want10Bit = (fmt == 35 || fmt == 36) && codec == .hevc

        if ensureSession(width: targetW, height: targetH, want10Bit: want10Bit) != VideoWire.statusNone {
            return (VideoWire.statusError, 0)
        }

        let cvFmt = cvPixelFormat(forOHOSFormat: fmt)
        guard let pb = allocatePixelBuffer(width: targetW, height: targetH, pixelFormat: cvFmt) else {
            recordError(kCVReturnAllocationFailed)
            return (VideoWire.statusError, 0)
        }

        guard fillPixelBuffer(pb, from: data, ohosColorFormat: fmt, width: Int(targetW), height: Int(targetH)) else {
            recordError(kVTParameterErr)
            return (VideoWire.statusError, 0)
        }

        return encodePixelBuffer(pb, pts: pts, flags: flags)
    }

    public func submitScanoutTexture(
        resID: UInt32,
        pts: Int64,
        flags: UInt32,
        ohosColorFormat: UInt32,
        frameWidth: UInt32,
        frameHeight: UInt32,
        provider: DirectScanoutTextureProvider
    ) -> (status: Int32, encodedNow: UInt64) {
        let srcW = frameWidth >= 2 ? frameWidth : dimensions.width
        let srcH = frameHeight >= 2 ? frameHeight : dimensions.height
        let encDims = dimensions
        let targetW = encDims.width >= 2 ? encDims.width : (srcW & ~1)
        let targetH = encDims.height >= 2 ? encDims.height : (srcH & ~1)

        if ensureSession(width: targetW, height: targetH, want10Bit: false) != VideoWire.statusNone {
            return (VideoWire.statusError, 0)
        }
        guard ensureMetalResources(),
              let dev = metalDevice,
              let queue = metalQueue,
              let cache = metalCache,
              let pipe = copyPipeline else {
            recordError(kVTAllocationFailedErr)
            return (VideoWire.statusError, 0)
        }
        guard let srcTex = provider(resID, srcW, srcH, ohosColorFormat, dev) else {
            recordError(kVTInvalidSessionErr)
            return (VideoWire.statusError, 0)
        }
        guard let pb = allocatePixelBuffer(width: targetW, height: targetH, pixelFormat: kCVPixelFormatType_32BGRA) else {
            recordError(kCVReturnAllocationFailed)
            return (VideoWire.statusError, 0)
        }

        var cvTexRef: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pb,
            nil,
            .bgra8Unorm,
            Int(targetW),
            Int(targetH),
            0,
            &cvTexRef
        )
        guard rc == kCVReturnSuccess,
              let cvTex = cvTexRef,
              let dstTex = CVMetalTextureGetTexture(cvTex),
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            recordError(kVTAllocationFailedErr)
            return (VideoWire.statusError, 0)
        }

        enc.setComputePipelineState(pipe)
        enc.setTexture(srcTex, index: 0)
        enc.setTexture(dstTex, index: 1)
        let tgW = max(1, min(pipe.threadExecutionWidth, 16))
        let tgH = max(1, min(pipe.maxTotalThreadsPerThreadgroup / tgW, 16))
        let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
        let gridSize = MTLSize(width: Int(targetW), height: Int(targetH), depth: 1)
        enc.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if cb.status != .completed {
            recordError(kVTVideoEncoderMalfunctionErr)
            return (VideoWire.statusError, 0)
        }

        return encodePixelBuffer(pb, pts: pts, flags: flags)
    }

    public func dequeueOutput(eos: Bool, wait: Bool) -> EncoderOutputResult {
        if eos {
            completeFramesLocked()
        }

        lock.lock()
        defer { lock.unlock() }

        if outputQueue.isEmpty && !eos && wait && !closed && sessionFailedStatus == noErr {
            let deadline = Date(timeIntervalSinceNow: 0.015)
            _ = lock.wait(until: deadline)
        }

        if !outputQueue.isEmpty {
            return .packet(outputQueue.removeFirst())
        }
        if sessionFailedStatus != noErr {
            return .error(Int32(sessionFailedStatus))
        }
        if eos && eosCompleted {
            return .endOfStream
        }
        return .none
    }

    public func flush() {
        lock.lock()
        let activeSession = session
        outputQueue.removeAll(keepingCapacity: true)
        eosCompleted = false
        emittedConfigKey = nil
        pendingForceKey = true
        sessionFailedStatus = noErr
        lock.unlock()

        if let s = activeSession {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            lock.lock()
            outputQueue.removeAll(keepingCapacity: true)
            eosCompleted = false
            lock.unlock()
        }
    }

    public func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let activeSession = session
        session = nil
        pixelBufferPool = nil
        outputQueue.removeAll()
        if let cache = metalCache {
            CVMetalTextureCacheFlush(cache, 0)
            metalCache = nil
        }
        copyPipeline = nil
        metalQueue = nil
        metalDevice = nil
        lock.broadcast()
        lock.unlock()

        if let s = activeSession {
            VTCompressionSessionInvalidate(s)
        }
    }

    // MARK: - Session Management

    private func ensureSession(width w: UInt32, height h: UInt32, want10Bit: Bool) -> Int32 {
        lock.lock()
        let needCreate = (session == nil || width != w || height != h || is10BitSession != want10Bit)
        if needCreate {
            width = w
            height = h
        }
        lock.unlock()
        if needCreate {
            return recreateSession(want10Bit: want10Bit)
        }
        return VideoWire.statusNone
    }

    private func recreateSession(want10Bit: Bool) -> Int32 {
        lock.lock()
        let oldSession = session
        session = nil
        emittedConfigKey = nil
        eosCompleted = false
        is10BitSession = want10Bit
        let w = width
        let h = height
        lock.unlock()

        if let old = oldSession {
            VTCompressionSessionInvalidate(old)
        }

        let cmCodec: CMVideoCodecType = (codec == .h264) ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        let encSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(w),
            height: Int32(h),
            codecType: cmCodec,
            encoderSpecification: encSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let s = created else {
            recordError(status)
            return VideoWire.statusError
        }

        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        if codec == .h264 {
            _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        } else {
            let prof = want10Bit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
            _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: prof)
        }
        applyDynamicProperties(to: s)
        _ = VTCompressionSessionPrepareToEncodeFrames(s)

        var rawHW: UnsafeMutableRawPointer?
        var isHW = false
        let hwCopyStatus = withUnsafeMutablePointer(to: &rawHW) { ptr in
            VTSessionCopyProperty(
                s,
                key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                allocator: kCFAllocatorDefault,
                valueOut: UnsafeMutableRawPointer(ptr)
            )
        }
        if hwCopyStatus == noErr, let ptr = rawHW {
            let cfVal = Unmanaged<CFTypeRef>.fromOpaque(ptr).takeRetainedValue()
            isHW = (cfVal as? Bool) ?? false
        }

        lock.lock()
        session = s
        hardwareAccel = isHW
        sessionFailedStatus = noErr
        lock.unlock()
        return VideoWire.statusNone
    }

    private func applyDynamicProperties(to s: VTCompressionSession) {
        lock.lock()
        let br = bitrate
        let fps = framerate
        let g = gop
        let mode = bitrateMode
        lock.unlock()

        let brNum = NSNumber(value: Int(br))
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: brNum)
        let fpsNum = NSNumber(value: fps)
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fpsNum)
        let gopNum = NSNumber(value: Int(g))
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: gopNum)
        let gopSec = NSNumber(value: max(0.5, Double(g) / max(1.0, fps)))
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: gopSec)
        if mode == 2 {
            // CBR ceiling: bytes per second cap.
            let bytesPerSec = NSNumber(value: max(32_000, Int(br / 8)))
            let oneSec = NSNumber(value: 1.0)
            let limits = [bytesPerSec, oneSec] as CFArray
            _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
        }
    }

    private func completeFramesLocked() {
        lock.lock()
        let activeSession = session
        let alreadyDone = eosCompleted
        lock.unlock()

        if !alreadyDone, let s = activeSession {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        }
        lock.lock()
        eosCompleted = true
        lock.broadcast()
        lock.unlock()
    }

    private func encodePixelBuffer(_ pb: CVPixelBuffer, pts: Int64, flags: UInt32) -> (status: Int32, encodedNow: UInt64) {
        lock.lock()
        guard let s = session, !closed else {
            lock.unlock()
            return (VideoWire.statusError, 0)
        }
        let forceKey = pendingForceKey || ((flags & VideoWire.omxFlagSync) != 0)
        pendingForceKey = false
        let fps = framerate
        let prevEncoded = framesEncoded
        framesSubmitted &+= 1
        lock.unlock()

        let cmPts = CMTime(value: pts, timescale: 1_000_000)
        let cmDur = CMTime(value: Int64(1_000_000.0 / max(1.0, fps)), timescale: 1_000_000)
        let frameProps: CFDictionary? = forceKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue as Any] as CFDictionary)
            : nil

        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pb,
            presentationTimeStamp: cmPts,
            duration: cmDur,
            frameProperties: frameProps,
            infoFlagsOut: &infoFlags
        ) { [weak self] cbStatus, _, sampleBuffer in
            self?.handleEncodedSample(status: cbStatus, sampleBuffer: sampleBuffer, fallbackPts: pts)
        }

        if status != noErr {
            recordError(status)
            return (VideoWire.statusError, 0)
        }

        if (flags & VideoWire.omxFlagEOS) != 0 {
            completeFramesLocked()
        }

        lock.lock()
        let delta = framesEncoded &- prevEncoded
        lock.unlock()
        return (VideoWire.statusNone, delta)
    }

    private func handleEncodedSample(status: OSStatus, sampleBuffer: CMSampleBuffer?, fallbackPts: Int64) {
        if status != noErr {
            recordError(status)
            return
        }
        guard let sb = sampleBuffer else { return }

        var isSync = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isSync = !notSync
        }

        let csdData = extractParameterSetsAnnexB(from: sb)
        guard let payload = extractVideoNALUsAnnexB(from: sb), !payload.isEmpty else {
            return
        }

        let cmPts = CMSampleBufferGetPresentationTimeStamp(sb)
        let outPts: Int64
        if cmPts.isValid && cmPts.isNumeric && cmPts.timescale > 0 {
            let scaled = CMTimeConvertScale(cmPts, timescale: 1_000_000, method: .default)
            outPts = scaled.value
        } else {
            outPts = fallbackPts
        }

        lock.lock()
        if !closed {
            if let csd = csdData, !csd.isEmpty, csd != emittedConfigKey {
                emittedConfigKey = csd
                outputQueue.append(EncodedVideoPacket(data: csd, pts: 0, flags: VideoWire.encFlagConfig))
            }
            var frameBytes = Data()
            if isSync, let csd = csdData, !csd.isEmpty {
                frameBytes.reserveCapacity(csd.count + payload.count)
                frameBytes.append(csd)
                frameBytes.append(payload)
            } else {
                frameBytes = payload
            }
            outputQueue.append(
                EncodedVideoPacket(
                    data: frameBytes,
                    pts: outPts,
                    flags: isSync ? VideoWire.encFlagSync : 0
                )
            )
            framesEncoded &+= 1
            lock.broadcast()
        }
        lock.unlock()
    }

    private func extractParameterSetsAnnexB(from sb: CMSampleBuffer) -> Data? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sb) else { return nil }
        var out = Data()
        if codec == .h264 {
            var count = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr, count > 0 {
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        fmtDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let p = ptr, size > 0 {
                        out.append(Self.annexBStartCode)
                        out.append(p, count: size)
                    }
                }
            }
        } else {
            var count = 0
            if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr, count > 0 {
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        fmtDesc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let p = ptr, size > 0 {
                        out.append(Self.annexBStartCode)
                        out.append(p, count: size)
                    }
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    private func extractVideoNALUsAnnexB(from sb: CMSampleBuffer) -> Data? {
        guard let dataBuf = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuf,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        ) == noErr, let base = dataPtr, totalLen > 0 else {
            return nil
        }

        var nalHeaderLen: Int32 = 4
        if let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
            if codec == .h264 {
                _ = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmtDesc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &nalHeaderLen
                )
            } else {
                _ = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmtDesc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &nalHeaderLen
                )
            }
        }
        let lenBytes = max(1, min(4, Int(nalHeaderLen)))
        let u8 = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
        var out = Data()
        out.reserveCapacity(totalLen + 16)
        var off = 0
        while off + lenBytes <= totalLen {
            var nalLen = 0
            for b in 0..<lenBytes {
                nalLen = (nalLen << 8) | Int(u8[off + b])
            }
            off += lenBytes
            guard nalLen > 0, off + nalLen <= totalLen else { break }
            out.append(Self.annexBStartCode)
            out.append(u8.advanced(by: off), count: nalLen)
            off += nalLen
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - Pixel Buffer Pool & Format Packing

    private func cvPixelFormat(forOHOSFormat fmt: UInt32) -> OSType {
        switch fmt {
        case 35, 36:
            return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case 12, 13, 20, 34:
            return kCVPixelFormatType_32BGRA
        default:
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
    }

    private func allocatePixelBuffer(width w: UInt32, height h: UInt32, pixelFormat: OSType) -> CVPixelBuffer? {
        lock.lock()
        var pool = pixelBufferPool
        let needNewPool = (pool == nil || poolWidth != w || poolHeight != h || poolPixelFormat != pixelFormat)
        lock.unlock()

        if needNewPool {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                kCVPixelBufferWidthKey: Int(w),
                kCVPixelBufferHeightKey: Int(h),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
                kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue as Any,
            ]
            var newPool: CVPixelBufferPool?
            let st = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool)
            guard st == kCVReturnSuccess, let created = newPool else { return nil }
            lock.lock()
            pixelBufferPool = created
            poolWidth = w
            poolHeight = h
            poolPixelFormat = pixelFormat
            lock.unlock()
            pool = created
        }

        guard let activePool = pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, activePool, &pb) == kCVReturnSuccess else {
            return nil
        }
        return pb
    }

    private func fillPixelBuffer(
        _ pb: CVPixelBuffer,
        from data: Data,
        ohosColorFormat fmt: UInt32,
        width w: Int,
        height h: Int
    ) -> Bool {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        switch fmt {
        case 24, 25, 35, 36:
            let bpc = (fmt == 35 || fmt == 36) ? 2 : 1
            let swapUV = (fmt == 25 || fmt == 36)
            let yRow = w * bpc
            let uvRow = ((w + 1) & ~1) * bpc
            let uvH = (h + 1) / 2
            let yTotal = yRow * h
            let uvTotal = uvRow * uvH
            guard data.count >= yTotal + uvTotal,
                  let yDst = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                  let uvDst = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
                return false
            }
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            guard yStride >= yRow, uvStride >= uvRow else { return false }

            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let yOut = yDst.assumingMemoryBound(to: UInt8.self)
                for row in 0..<h {
                    memcpy(yOut.advanced(by: row * yStride), base.advanced(by: row * yRow), yRow)
                }
                let uvSrc = base.advanced(by: yTotal)
                let uvOut = uvDst.assumingMemoryBound(to: UInt8.self)
                for row in 0..<uvH {
                    let sRow = uvSrc.advanced(by: row * uvRow)
                    let dRow = uvOut.advanced(by: row * uvStride)
                    if !swapUV {
                        memcpy(dRow, sRow, uvRow)
                    } else if bpc == 1 {
                        var x = 0
                        while x + 1 < uvRow {
                            dRow[x] = sRow[x + 1]
                            dRow[x + 1] = sRow[x]
                            x += 2
                        }
                    } else {
                        var x = 0
                        while x + 3 < uvRow {
                            dRow[x] = sRow[x + 2]
                            dRow[x + 1] = sRow[x + 3]
                            dRow[x + 2] = sRow[x]
                            dRow[x + 3] = sRow[x + 1]
                            x += 4
                        }
                    }
                }
            }
            return true

        case 12, 13, 20, 34:
            let rowBytes = w * 4
            guard data.count >= rowBytes * h,
                  let dstBase = CVPixelBufferGetBaseAddress(pb) else {
                return false
            }
            let dstStride = CVPixelBufferGetBytesPerRow(pb)
            guard dstStride >= rowBytes else { return false }
            let isBGRA = (fmt == 20)
            let is1010102 = (fmt == 34)
            data.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let dst = dstBase.assumingMemoryBound(to: UInt8.self)
                for row in 0..<h {
                    let sRow = srcBase.advanced(by: row * rowBytes)
                    let dRow = dst.advanced(by: row * dstStride)
                    if isBGRA {
                        memcpy(dRow, sRow, rowBytes)
                    } else if is1010102 {
                        let s32 = UnsafeRawPointer(sRow).assumingMemoryBound(to: UInt32.self)
                        for x in 0..<w {
                            let v = s32[x]
                            let r = UInt8((v & 0x3FF) >> 2)
                            let g = UInt8(((v >> 10) & 0x3FF) >> 2)
                            let b = UInt8(((v >> 20) & 0x3FF) >> 2)
                            dRow[x * 4] = b
                            dRow[x * 4 + 1] = g
                            dRow[x * 4 + 2] = r
                            dRow[x * 4 + 3] = 255
                        }
                    } else {
                        for x in 0..<w {
                            dRow[x * 4] = sRow[x * 4 + 2]
                            dRow[x * 4 + 1] = sRow[x * 4 + 1]
                            dRow[x * 4 + 2] = sRow[x * 4]
                            dRow[x * 4 + 3] = 255
                        }
                    }
                }
            }
            return true

        default:
            return false
        }
    }

    private func ensureMetalResources() -> Bool {
        lock.lock()
        if metalDevice != nil && metalQueue != nil && metalCache != nil && copyPipeline != nil {
            lock.unlock()
            return true
        }
        lock.unlock()

        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return false
        }
        var cacheRef: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cacheRef) == kCVReturnSuccess,
              let cache = cacheRef else {
            return false
        }
        guard let lib = try? dev.makeLibrary(source: kScanoutCopyMetalSource, options: nil),
              let fn = lib.makeFunction(name: "macmony_encode_copy_rgba_to_bgra"),
              let pipe = try? dev.makeComputePipelineState(function: fn) else {
            return false
        }

        lock.lock()
        metalDevice = dev
        metalQueue = queue
        metalCache = cache
        copyPipeline = pipe
        lock.unlock()
        return true
    }

    private func recordError(_ status: OSStatus) {
        lock.lock()
        sessionFailedStatus = status
        lock.broadcast()
        lock.unlock()
    }
}
