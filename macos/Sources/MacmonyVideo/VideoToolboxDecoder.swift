import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Thread-safe ownership box for a decoded IOSurface-backed CVPixelBuffer.
public final class PixelBufferBox: @unchecked Sendable {
    public let buffer: CVPixelBuffer

    public init(_ buffer: CVPixelBuffer) {
        self.buffer = buffer
    }
}

/// A single decoded video frame backed either by a retained IOSurface CVPixelBuffer
/// (for zero-copy Metal GPU blit) or tightly packed semi-planar Y and UV byte buffers.
public struct DecodedVideoFrame: Sendable {
    public let width: UInt32
    public let height: UInt32
    public let pts: Int64
    public let pixelFormat: VideoPixelFormat
    public let yPlane: Data
    public let uvPlane: Data
    public let pixelBufferBox: PixelBufferBox?

    public init(
        width: UInt32,
        height: UInt32,
        pts: Int64,
        pixelFormat: VideoPixelFormat,
        yPlane: Data,
        uvPlane: Data,
        pixelBufferBox: PixelBufferBox? = nil
    ) {
        self.width = width
        self.height = height
        self.pts = pts
        self.pixelFormat = pixelFormat
        self.yPlane = yPlane
        self.uvPlane = uvPlane
        self.pixelBufferBox = pixelBufferBox
    }

    /// Returns tightly packed Y/UV plane bytes, extracting lazily from `pixelBufferBox`
    /// only when needed (e.g. AF_VSOCK pixel copy fallback).
    public func materializePlanes() -> (yPlane: Data, uvPlane: Data)? {
        if !yPlane.isEmpty && !uvPlane.isEmpty {
            return (yPlane, uvPlane)
        }
        guard let pb = pixelBufferBox?.buffer else { return nil }
        return VideoToolboxDecoder.extractPlanes(from: pb, format: pixelFormat)
    }
}

/// Optional per-access-unit decode and plane extraction timing breakdown.
public struct VideoSubmitResult: Sendable {
    public let status: Int32
    public let decodedNow: UInt64
    public let errorsNow: UInt64
    public let decodeDurationNs: UInt64
    public let pixelExtractDurationNs: UInt64
}

/// Result of querying the next decoded output picture.
public enum VideoOutputResult: Sendable {
    case picture(DecodedVideoFrame)
    case needsResize(width: UInt32, height: UInt32)
    case endOfStream
    case none
}

/// Hardware-accelerated Apple Silicon VideoToolbox decoder for one H.264 or HEVC
/// elementary stream (Annex-B input -> NV12 or P010 output frames).
public final class VideoToolboxDecoder: @unchecked Sendable {
    public let codec: VideoCodec

    private let lock = NSLock()
    private let preferLazyPixelBuffer: Bool
    private var outputFormat: VideoPixelFormat = .nv12
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var isHardwareAccelerated = false

    // Cached parameter sets (supports multi-SPS/PPS streams such as x265/HEIC).
    private var vpsList: [Data] = []
    private var spsList: [Data] = []
    private var ppsList: [Data] = []
    private var spsReorderHint: Int?
    private var h264AllowsReordering = false
    private var bitstreamIs10Bit = false

    private var codedWidth: UInt32 = 0
    private var codedHeight: UInt32 = 0
    // Packed ISO 23091-2 CICP color aspects:
    // (range & 0xFF) | ((primaries & 0xFF) << 8) | ((transfer & 0xFF) << 16) | ((matrix & 0xFF) << 24)
    private var packedColorAspects: UInt32 = 0

    // Epoch-isolated decoded frames queue:
    // - Within an epoch, frames are kept sorted by PTS for B-frame reordering.
    // - Across loop wraps or backward seeks without flush, epoch increments so
    //   new-epoch frames never sort ahead of remaining old-epoch tail frames.
    private struct QueuedFrame {
        let epoch: UInt64
        let isEpochInitialKey: Bool
        let frame: DecodedVideoFrame
    }
    private var decodedFrames: [QueuedFrame] = []
    private var currentEpoch: UInt64 = 0
    private var epochFrameCount: UInt64 = 0
    private var hasSeenInputPTS = false
    private var maxInputPTS: Int64 = .min
    private var hasReorderedInput = false
    private var observedReorderDepth = 0
    private var inputEOS = false
    private var lastError: Int32 = 0
    private var totalDecoded: UInt64 = 0
    private var totalErrors: UInt64 = 0

    public init(
        codec: VideoCodec,
        initialWidth: UInt32 = 0,
        initialHeight: UInt32 = 0,
        preferLazyPixelBuffer: Bool = false
    ) {
        self.codec = codec
        self.codedWidth = initialWidth
        self.codedHeight = initialHeight
        self.preferLazyPixelBuffer = preferLazyPixelBuffer
    }

    deinit {
        invalidateSessionLocked()
    }

    public var dimensions: (width: UInt32, height: UInt32) {
        lock.lock(); defer { lock.unlock() }
        return (codedWidth, codedHeight)
    }

    public var activePixelFormat: VideoPixelFormat {
        lock.lock(); defer { lock.unlock() }
        return outputFormat
    }

    public var colorAspectsCICP: UInt32 {
        lock.lock(); defer { lock.unlock() }
        return packedColorAspects
    }

    public var readyCount: Int32 {
        lock.lock(); defer { lock.unlock() }
        return Int32(min(deliverableReadyCountLocked(), Int(Int32.max)))
    }

    public var hardwareAccelerated: Bool {
        lock.lock(); defer { lock.unlock() }
        return isHardwareAccelerated
    }

    public var lastOSStatus: Int32 {
        lock.lock(); defer { lock.unlock() }
        return lastError
    }

    public var decodedFrameCount: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return totalDecoded
    }

    public var errorCount: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return totalErrors
    }

    /// Submits one Annex-B access unit (or codec configuration packet).
    /// Returns `(status, decodedDelta, errorDelta)`.
    @discardableResult
    public func submitAccessUnit(
        _ annexBData: Data,
        pts: Int64,
        flags: UInt32,
        ohosColorFormat: UInt32
    ) -> (status: Int32, decodedNow: UInt64, errorsNow: UInt64) {
        let res = submitAccessUnitWithTiming(
            annexBData,
            pts: pts,
            flags: flags,
            ohosColorFormat: ohosColorFormat,
            measureTiming: false
        )
        return (res.status, res.decodedNow, res.errorsNow)
    }

    /// Submits one Annex-B access unit with optional per-call VideoToolbox decode
    /// and CVPixelBuffer plane extraction timing.
    public func submitAccessUnitWithTiming(
        _ annexBData: Data,
        pts: Int64,
        flags: UInt32,
        ohosColorFormat: UInt32,
        measureTiming: Bool
    ) -> VideoSubmitResult {
        lock.lock(); defer { lock.unlock() }

        if (flags & VideoWire.omxFlagEOS) != 0 {
            inputEOS = true
        }

        let explicit10Bit = (ohosColorFormat == 35 || ohosColorFormat == 36)

        guard !annexBData.isEmpty else {
            let desiredFmt: VideoPixelFormat = (explicit10Bit || bitstreamIs10Bit) ? .p010 : .nv12
            if desiredFmt != outputFormat && session != nil {
                outputFormat = desiredFmt
                invalidateSessionLocked()
            } else {
                outputFormat = desiredFmt
            }
            if inputEOS, let s = session {
                VTDecompressionSessionWaitForAsynchronousFrames(s)
            }
            return VideoSubmitResult(status: VideoWire.statusNone, decodedNow: 0, errorsNow: 0, decodeDurationNs: 0, pixelExtractDurationNs: 0)
        }

        let nals = AnnexBParser.splitNALUnits(annexBData)
        if nals.isEmpty {
            return VideoSubmitResult(status: VideoWire.statusNone, decodedNow: 0, errorsNow: 0, decodeDurationNs: 0, pixelExtractDurationNs: 0)
        }

        var paramsChanged = false
        var sliceNALs: [Data] = []
        sliceNALs.reserveCapacity(nals.count)

        var newVPS: [Data] = []
        var newSPS: [Data] = []
        var newPPS: [Data] = []

        switch codec {
        case .h264:
            for nal in nals {
                guard let t = AnnexBParser.h264NALType(nal) else { continue }
                switch t {
                case 7: // SPS
                    newSPS.append(nal)
                case 8: // PPS
                    newPPS.append(nal)
                case 9, 12: // AUD, Filler
                    continue
                default:
                    sliceNALs.append(nal)
                }
            }
        case .hevc:
            for nal in nals {
                guard let t = AnnexBParser.hevcNALType(nal) else { continue }
                switch t {
                case 32: // VPS
                    newVPS.append(nal)
                case 33: // SPS
                    newSPS.append(nal)
                case 34: // PPS
                    newPPS.append(nal)
                case 35, 38: // AUD, Filler
                    continue
                default:
                    sliceNALs.append(nal)
                }
            }
        }

        if !newVPS.isEmpty {
            let dedup = deduplicateParamSets(newVPS)
            if dedup != vpsList {
                vpsList = dedup
                paramsChanged = true
            }
        }
        if !newSPS.isEmpty {
            let dedup = deduplicateParamSets(newSPS)
            if dedup != spsList {
                spsList = dedup
                paramsChanged = true
                updateSPSReorderHintLocked()
            }
        }
        if !newPPS.isEmpty {
            let dedup = deduplicateParamSets(newPPS)
            if dedup != ppsList {
                ppsList = dedup
                paramsChanged = true
            }
        }

        // Automatically upgrade HEVC Main 10 / 10-bit bitstreams to P010 even when
        // the guest OMX port initially starts in 8-bit NV12 (color=24), allowing the
        // guest decoder to reconfigure its output SurfaceBuffers to 10-bit P010.
        let desiredFmt: VideoPixelFormat = (explicit10Bit || bitstreamIs10Bit) ? .p010 : .nv12
        if desiredFmt != outputFormat {
            outputFormat = desiredFmt
            if session != nil {
                invalidateSessionLocked()
                paramsChanged = true
            }
        }

        if paramsChanged || session == nil {
            if hasAllParameterSetsLocked() {
                if !recreateSessionLocked() {
                    totalErrors += 1
                    return VideoSubmitResult(status: VideoWire.statusError, decodedNow: 0, errorsNow: 1, decodeDurationNs: 0, pixelExtractDurationNs: 0)
                }
            }
        }

        if sliceNALs.isEmpty || (flags & VideoWire.omxFlagConfig) != 0 && sliceNALs.allSatisfy({ isNonVCL($0) }) {
            return VideoSubmitResult(status: VideoWire.statusNone, decodedNow: 0, errorsNow: 0, decodeDurationNs: 0, pixelExtractDurationNs: 0)
        }

        guard let vtSession = session, let fmtDesc = formatDescription else {
            // Parameter sets have not arrived yet; wait for next packet containing SPS/PPS.
            return VideoSubmitResult(status: VideoWire.statusNone, decodedNow: 0, errorsNow: 0, decodeDurationNs: 0, pixelExtractDurationNs: 0)
        }

        let isRandomAccess = ((flags & VideoWire.omxFlagSync) != 0) || sliceNALs.contains(where: { isRandomAccessNAL($0) })
        if hasSeenInputPTS {
            if pts < maxInputPTS {
                let backwardDelta = maxInputPTS &- pts
                // An IDR/CRA frame with backward PTS or a >= 1s backward jump is a loop wrap
                // or seek-without-flush, not B-frame reordering within the same GOP.
                if isRandomAccess || backwardDelta >= 1_000_000 {
                    currentEpoch &+= 1
                    maxInputPTS = pts
                    epochFrameCount = 0
                    observedReorderDepth = 0
                } else {
                    hasReorderedInput = true
                    let aheadInEpoch = decodedFrames.reduce(0) { acc, item in
                        (item.epoch == currentEpoch && item.frame.pts > pts) ? (acc + 1) : acc
                    }
                    observedReorderDepth = max(observedReorderDepth, min(8, aheadInEpoch + 1))
                }
            } else {
                maxInputPTS = pts
            }
        } else {
            hasSeenInputPTS = true
            maxInputPTS = pts
        }
        epochFrameCount += 1

        let isEpochInitialKey = (epochFrameCount == 1 && isRandomAccess)
        let avcc = AnnexBParser.makeLengthPrefixedSample(sliceNALs)
        let beforeDecoded = totalDecoded
        let beforeErrors = totalErrors
        let decodeResult = decodeSampleLocked(
            avcc,
            pts: pts,
            isEpochInitialKey: isEpochInitialKey,
            formatDescription: fmtDesc,
            session: vtSession,
            measureTiming: measureTiming
        )
        if decodeResult.status != noErr {
            lastError = decodeResult.status
            totalErrors += 1
            // On transient bad-frame errors, keep session alive unless session is invalid.
            if decodeResult.status == kVTInvalidSessionErr {
                invalidateSessionLocked()
            }
        }

        if inputEOS {
            VTDecompressionSessionWaitForAsynchronousFrames(vtSession)
        }

        return VideoSubmitResult(
            status: VideoWire.statusNone,
            decodedNow: totalDecoded - beforeDecoded,
            errorsNow: totalErrors - beforeErrors,
            decodeDurationNs: decodeResult.decodeNs,
            pixelExtractDurationNs: decodeResult.extractNs
        )
    }

    /// Dequeues the next decoded picture if ready and compatible with guest buffer dimensions.
    public func dequeueOutput(
        eos: Bool,
        guestWidth: UInt32,
        guestHeight: UInt32
    ) -> VideoOutputResult {
        lock.lock(); defer { lock.unlock() }

        if eos {
            inputEOS = true
            if let vtSession = session {
                VTDecompressionSessionWaitForAsynchronousFrames(vtSession)
            }
        }

        guard let headItem = decodedFrames.first else {
            if inputEOS {
                return .endOfStream
            }
            return .none
        }

        // Drain older epochs (pre-loop / pre-seek tail frames), EOS, and an epoch's
        // initial closed-GOP keyframe (I0) immediately; no subsequent closed-GOP B-frame
        // can reorder before I0, while subsequent P-frames wait for any pending B-frames.
        if !canDeliverHeadLocked(headItem) {
            return .none
        }

        let head = headItem.frame
        if guestWidth < head.width || guestHeight < head.height {
            codedWidth = head.width
            codedHeight = head.height
            return .needsResize(width: head.width, height: head.height)
        }

        decodedFrames.removeFirst()
        return .picture(head)
    }

    /// Flushes queued pictures and resets reorder/EOS state while keeping parameter sets.
    public func flush() {
        lock.lock(); defer { lock.unlock() }
        if let vtSession = session {
            VTDecompressionSessionWaitForAsynchronousFrames(vtSession)
        }
        decodedFrames.removeAll(keepingCapacity: true)
        currentEpoch &+= 1
        epochFrameCount = 0
        hasSeenInputPTS = false
        maxInputPTS = .min
        hasReorderedInput = false
        observedReorderDepth = 0
        inputEOS = false
        lastError = 0
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        decodedFrames.removeAll()
        invalidateSessionLocked()
    }

    // MARK: - Internals (lock held)

    private func requiredReorderDepthLocked() -> Int {
        if let hint = spsReorderHint {
            // Respect the bitstream's explicit SPS max_num_reorder_frames /
            // sps_max_num_reorder_pics guarantee while auto-widening if an encoder
            // ever exceeds its declared depth.
            return max(hint, observedReorderDepth)
        }
        if hasReorderedInput {
            return max(4, observedReorderDepth)
        }
        if h264AllowsReordering && epochFrameCount <= 6 {
            // Hold 2 frames on the opening GOP of H.264 Main/High streams when SPS
            // omits max_num_reorder_frames so P3 waits for B1/B2; relax to 0 if
            // the first 6 frames arrive monotonically.
            return 2
        }
        return 0
    }

    private func canDeliverHeadLocked(_ headItem: QueuedFrame) -> Bool {
        if inputEOS || headItem.epoch != currentEpoch {
            return true
        }
        // Only bypass reorder hold on an epoch's opening keyframe when the SPS did
        // not declare a reorder depth (e.g. H.264 without VUI); streams with an
        // explicit SPS reorder depth (such as HEVC IDR_W_RADL) can carry leading
        // frames with PTS earlier than the opening keyframe.
        if headItem.isEpochInitialKey && spsReorderHint == nil {
            return true
        }
        return decodedFrames.count > requiredReorderDepthLocked()
    }

    private func deliverableReadyCountLocked() -> Int {
        guard !decodedFrames.isEmpty else { return 0 }
        if inputEOS { return decodedFrames.count }
        let depth = requiredReorderDepthLocked()
        let allowInitialKeyBypass = (spsReorderHint == nil)
        var deliverable = 0
        var remaining = decodedFrames.count
        for item in decodedFrames {
            if item.epoch != currentEpoch || (allowInitialKeyBypass && item.isEpochInitialKey) || remaining > depth {
                deliverable += 1
                remaining -= 1
            } else {
                break
            }
        }
        return deliverable
    }

    private func isNonVCL(_ nal: Data) -> Bool {
        switch codec {
        case .h264:
            guard let t = AnnexBParser.h264NALType(nal) else { return true }
            return t < 1 || t > 5
        case .hevc:
            guard let t = AnnexBParser.hevcNALType(nal) else { return true }
            return t >= 32
        }
    }

    private func isRandomAccessNAL(_ nal: Data) -> Bool {
        switch codec {
        case .h264:
            return AnnexBParser.h264NALType(nal) == 5 // IDR
        case .hevc:
            guard let t = AnnexBParser.hevcNALType(nal) else { return false }
            return t >= 16 && t <= 21 // BLA / IDR / CRA
        }
    }

    private func deduplicateParamSets(_ list: [Data]) -> [Data] {
        var out: [Data] = []
        for item in list where !item.isEmpty {
            if !out.contains(item) {
                out.append(item)
                if out.count == 16 { break }
            }
        }
        return out
    }

    private func updateSPSReorderHintLocked() {
        switch codec {
        case .hevc:
            if let sps = spsList.last {
                bitstreamIs10Bit = AnnexBParser.hevcSPSIs10Bit(sps)
                if let maxReorder = AnnexBParser.hevcSPSMaxReorderPics(sps) {
                    spsReorderHint = min(maxReorder, 8)
                } else {
                    spsReorderHint = nil
                }
            } else {
                bitstreamIs10Bit = false
                spsReorderHint = nil
            }
        case .h264:
            bitstreamIs10Bit = false
            if let sps = spsList.last {
                h264AllowsReordering = AnnexBParser.h264SPSAllowsReordering(sps)
                if let maxReorder = AnnexBParser.h264SPSMaxReorderFrames(sps) {
                    spsReorderHint = min(maxReorder, 8)
                } else {
                    spsReorderHint = nil
                }
            } else {
                h264AllowsReordering = false
                spsReorderHint = nil
            }
        }
    }

    private func hasAllParameterSetsLocked() -> Bool {
        switch codec {
        case .h264:
            return !spsList.isEmpty && !ppsList.isEmpty
        case .hevc:
            return !vpsList.isEmpty && !spsList.isEmpty && !ppsList.isEmpty
        }
    }

    private func invalidateSessionLocked() {
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDescription = nil
    }

    private func recreateSessionLocked() -> Bool {
        guard let newFmt = buildFormatDescriptionLocked() else {
            return false
        }

        let dims = CMVideoFormatDescriptionGetDimensions(newFmt)
        if dims.width > 0 && dims.height > 0 {
            codedWidth = UInt32(dims.width)
            codedHeight = UInt32(dims.height)
        }
        packedColorAspects = Self.extractPackedColorAspects(from: newFmt)

        if let existingFmt = formatDescription,
           let existingSession = session,
           CMFormatDescriptionEqual(existingFmt, otherFormatDescription: newFmt),
           VTDecompressionSessionCanAcceptFormatDescription(existingSession, formatDescription: newFmt) {
            formatDescription = newFmt
            return true
        }

        invalidateSessionLocked()

        let cvPixFmt: OSType = (outputFormat == .p010)
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue as Any,
        ]
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: NSNumber(value: cvPixFmt),
            kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue as Any,
        ]

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFmt,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let created = newSession else {
            lastError = status
            return false
        }

        var rawHW: UnsafeMutableRawPointer?
        let hwCopyStatus = withUnsafeMutablePointer(to: &rawHW) { ptr in
            VTSessionCopyProperty(
                created,
                key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                allocator: kCFAllocatorDefault,
                valueOut: UnsafeMutableRawPointer(ptr)
            )
        }
        if hwCopyStatus == noErr, let ptr = rawHW {
            let cfVal = Unmanaged<CFTypeRef>.fromOpaque(ptr).takeRetainedValue()
            isHardwareAccelerated = (cfVal as? Bool) ?? true
        } else {
            isHardwareAccelerated = true
        }

        formatDescription = newFmt
        session = created
        return true
    }

    /// Extracts ISO 23091-2 CICP color aspects from a `CMVideoFormatDescription`
    /// packed as `(range & 0xFF) | ((primaries & 0xFF) << 8) | ((transfer & 0xFF) << 16) | ((matrix & 0xFF) << 24)`.
    /// Returns `0` when the bitstream does not carry explicit color metadata.
    internal static func extractPackedColorAspects(from fmtDesc: CMVideoFormatDescription) -> UInt32 {
        let primStr = CMFormatDescriptionGetExtension(
            fmtDesc,
            extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
        ) as? NSString
        let trcStr = CMFormatDescriptionGetExtension(
            fmtDesc,
            extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? NSString
        let matStr = CMFormatDescriptionGetExtension(
            fmtDesc,
            extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix
        ) as? NSString
        let fullRangeVal = CMFormatDescriptionGetExtension(
            fmtDesc,
            extensionKey: kCMFormatDescriptionExtension_FullRangeVideo
        ) as? NSNumber

        let primaries = primStr.map { max(0, Int(CVColorPrimariesGetIntegerCodePointForString($0))) } ?? 0
        let transfer = trcStr.map { max(0, Int(CVTransferFunctionGetIntegerCodePointForString($0))) } ?? 0
        let matrix = matStr.map { max(0, Int(CVYCbCrMatrixGetIntegerCodePointForString($0))) } ?? 0
        guard primaries != 0 || transfer != 0 || matrix != 0 else {
            return 0
        }
        let range: UInt32 = (fullRangeVal?.boolValue == true) ? 1 : 0
        return (range & 0xFF)
            | ((UInt32(primaries) & 0xFF) << 8)
            | ((UInt32(transfer) & 0xFF) << 16)
            | ((UInt32(matrix) & 0xFF) << 24)
    }

    private func buildFormatDescriptionLocked() -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let paramSets: [Data]
        switch codec {
        case .h264:
            guard !spsList.isEmpty, !ppsList.isEmpty else { return nil }
            paramSets = spsList + ppsList
        case .hevc:
            guard !vpsList.isEmpty, !spsList.isEmpty, !ppsList.isEmpty else { return nil }
            paramSets = vpsList + spsList + ppsList
        }

        // Pin all parameter set buffers simultaneously for the CoreMedia C API call.
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(paramSets.count)
        sizes.reserveCapacity(paramSets.count)

        func invoke(index: Int) -> OSStatus {
            if index == paramSets.count {
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { szBuf in
                        switch codec {
                        case .h264:
                            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: paramSets.count,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: szBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                formatDescriptionOut: &desc
                            )
                        case .hevc:
                            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: paramSets.count,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: szBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &desc
                            )
                        }
                    }
                }
            }
            let item = paramSets[index]
            return item.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else {
                    return OSStatus(-1)
                }
                pointers.append(ptr)
                sizes.append(item.count)
                return invoke(index: index + 1)
            }
        }

        let status = invoke(index: 0)
        if status != noErr {
            lastError = status
            return nil
        }
        return desc
    }

    private func decodeSampleLocked(
        _ avcc: Data,
        pts: Int64,
        isEpochInitialKey: Bool,
        formatDescription: CMVideoFormatDescription,
        session: VTDecompressionSession,
        measureTiming: Bool
    ) -> (status: OSStatus, decodeNs: UInt64, extractNs: UInt64) {
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == noErr, let block = blockBuffer else {
            return (createStatus, 0, 0)
        }

        let replaceStatus = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard replaceStatus == noErr else {
            return (replaceStatus, 0, 0)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sample = sampleBuffer else {
            return (sbStatus, 0, 0)
        }

        final class DecodeResultBox: @unchecked Sendable {
            var status: OSStatus = noErr
            var frame: DecodedVideoFrame?
            var extractNs: UInt64 = 0
        }

        var infoFlags = VTDecodeInfoFlags()
        let outFormat = self.outputFormat
        // Cap retained IOSurface CVPixelBuffers to <= 12 so steady-state playback
        // (up to 4-5 deliverable frames + up to 4 B-frame reorder depth) never drops
        // zero-copy GPU blits, while still protecting VideoToolbox's IOSurface pool.
        let retainedPBCount = self.decodedFrames.reduce(0) { $0 + ($1.frame.pixelBufferBox != nil ? 1 : 0) }
        let keepLazyPB = self.preferLazyPixelBuffer && retainedPBCount < 12
        let box = DecodeResultBox()
        let t0 = measureTiming ? DispatchTime.now().uptimeNanoseconds : 0

        let vtStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [], // Synchronous decode per access unit
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, presentationTimeStamp, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else {
                if status != noErr { box.status = status }
                return
            }
            if keepLazyPB {
                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                if w > 0 && h > 0 && CVPixelBufferIsPlanar(pixelBuffer) && CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 {
                    box.frame = DecodedVideoFrame(
                        width: UInt32(w),
                        height: UInt32(h),
                        pts: presentationTimeStamp.value,
                        pixelFormat: outFormat,
                        yPlane: Data(),
                        uvPlane: Data(),
                        pixelBufferBox: PixelBufferBox(pixelBuffer)
                    )
                    return
                }
            }
            let e0 = measureTiming ? DispatchTime.now().uptimeNanoseconds : 0
            if let frame = Self.extractFrame(from: pixelBuffer, pts: presentationTimeStamp.value, format: outFormat) {
                box.frame = frame
            }
            if measureTiming {
                box.extractNs = DispatchTime.now().uptimeNanoseconds &- e0
            }
        }

        let totalDecodeNs = measureTiming ? (DispatchTime.now().uptimeNanoseconds &- t0) : 0

        if let frame = box.frame {
            codedWidth = frame.width
            codedHeight = frame.height
            totalDecoded += 1
            insertDecodedFrameLocked(frame, isEpochInitialKey: isEpochInitialKey)
        }

        let finalStatus = vtStatus != noErr ? vtStatus : box.status
        return (finalStatus, totalDecodeNs, box.extractNs)
    }

    private func insertDecodedFrameLocked(_ frame: DecodedVideoFrame, isEpochInitialKey: Bool) {
        let entry = QueuedFrame(epoch: currentEpoch, isEpochInitialKey: isEpochInitialKey, frame: frame)
        let idx = decodedFrames.firstIndex(where: { existing in
            if existing.epoch != entry.epoch {
                return existing.epoch > entry.epoch
            }
            return existing.frame.pts > entry.frame.pts
        }) ?? decodedFrames.endIndex
        decodedFrames.insert(entry, at: idx)
        // Cap queue defensively if guest stalls draining output.
        if decodedFrames.count > 64 {
            decodedFrames.removeFirst()
        }
    }

    internal static func extractPlanes(
        from pixelBuffer: CVPixelBuffer,
        format: VideoPixelFormat
    ) -> (yPlane: Data, uvPlane: Data)? {
        guard CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return nil }

        let bpc = (format == .p010) ? 2 : 1
        let yRowBytes = w * bpc
        let uvWidthBytes = ((w + 1) & ~1) * bpc
        let uvHeight = (h + 1) / 2

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return nil
        }
        let ySrcStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvSrcStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        guard ySrcStride >= yRowBytes, uvSrcStride >= uvWidthBytes else {
            return nil
        }

        var yData = Data(count: yRowBytes * h)
        yData.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress else { return }
            if ySrcStride == yRowBytes {
                memcpy(dst, yBase, yRowBytes * h)
            } else {
                for row in 0..<h {
                    memcpy(dst.advanced(by: row * yRowBytes), yBase.advanced(by: row * ySrcStride), yRowBytes)
                }
            }
        }

        var uvData = Data(count: uvWidthBytes * uvHeight)
        uvData.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress else { return }
            if uvSrcStride == uvWidthBytes {
                memcpy(dst, uvBase, uvWidthBytes * uvHeight)
            } else {
                for row in 0..<uvHeight {
                    memcpy(dst.advanced(by: row * uvWidthBytes), uvBase.advanced(by: row * uvSrcStride), uvWidthBytes)
                }
            }
        }

        return (yData, uvData)
    }

    private static func extractFrame(
        from pixelBuffer: CVPixelBuffer,
        pts: Int64,
        format: VideoPixelFormat
    ) -> DecodedVideoFrame? {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0,
              let planes = extractPlanes(from: pixelBuffer, format: format) else {
            return nil
        }

        return DecodedVideoFrame(
            width: UInt32(w),
            height: UInt32(h),
            pts: pts,
            pixelFormat: format,
            yPlane: planes.yPlane,
            uvPlane: planes.uvPlane
        )
    }
}
