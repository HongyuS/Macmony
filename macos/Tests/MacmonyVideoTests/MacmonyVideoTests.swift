import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Metal
import Testing
import VideoToolbox
@testable import MacmonyVideo

/// Generates real H.264 or HEVC Annex-B frames in-process using Apple VideoToolbox
/// (`VTCompressionSession`) so tests require zero external media fixtures.
private func encodeSyntheticAnnexBFrames(
    codec: VideoCodec,
    width: Int,
    height: Int,
    frameCount: Int,
    lumaValues: [UInt8]
) throws -> [Data] {
    let cmCodec: CMVideoCodecType = (codec == .h264) ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
    var session: VTCompressionSession?
    let st = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: Int32(width),
        height: Int32(height),
        codecType: cmCodec,
        encoderSpecification: nil,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: nil,
        refcon: nil,
        compressionSessionOut: &session
    )
    #expect(st == noErr)
    guard let enc = session else {
        throw NSError(domain: "MacmonyVideoTests", code: Int(st))
    }
    defer { VTCompressionSessionInvalidate(enc) }

    VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTCompressionSessionPrepareToEncodeFrames(enc)

    final class UnitCollector: @unchecked Sendable {
        var units: [Data] = []
    }
    let collector = UnitCollector()
    let startCode = Data([0x00, 0x00, 0x00, 0x01])

    for i in 0..<frameCount {
        var pb: CVPixelBuffer?
        let pbSt = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pb
        )
        #expect(pbSt == kCVReturnSuccess)
        guard let pixelBuffer = pb else { continue }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let yVal = lumaValues[i % lumaValues.count]
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            memset(yBase, Int32(yVal), yStride * height)
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let uvH = (height + 1) / 2
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            for row in 0..<uvH {
                for x in stride(from: 0, to: width, by: 2) {
                    uvPtr[row * uvStride + x] = 0x60 // U
                    uvPtr[row * uvStride + x + 1] = 0xA0 // V
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let pts = CMTime(value: Int64(i) * 33_333, timescale: 1_000_000)
        var flags = VTEncodeInfoFlags()
        let encSt = VTCompressionSessionEncodeFrame(
            enc,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 33_333, timescale: 1_000_000),
            frameProperties: nil,
            infoFlagsOut: &flags
        ) { status, _, sampleBuffer in
            guard status == noErr, let sb = sampleBuffer else { return }
            var annexB = Data()

            if let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
                if codec == .h264 {
                    for idx in 0..<2 {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                            fmtDesc, parameterSetIndex: idx,
                            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                        ) == noErr, let p = ptr, size > 0 {
                            annexB.append(startCode)
                            annexB.append(p, count: size)
                        }
                    }
                } else {
                    for idx in 0..<3 {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                            fmtDesc, parameterSetIndex: idx,
                            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                        ) == noErr, let p = ptr, size > 0 {
                            annexB.append(startCode)
                            annexB.append(p, count: size)
                        }
                    }
                }
            }

            if let dataBuf = CMSampleBufferGetDataBuffer(sb) {
                var totalLen = 0
                var dataPtr: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == noErr,
                   let base = dataPtr {
                    let u8 = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
                    var off = 0
                    while off + 4 <= totalLen {
                        let nalLen = (Int(u8[off]) << 24) | (Int(u8[off + 1]) << 16) | (Int(u8[off + 2]) << 8) | Int(u8[off + 3])
                        off += 4
                        guard nalLen > 0, off + nalLen <= totalLen else { break }
                        annexB.append(startCode)
                        annexB.append(u8.advanced(by: off), count: nalLen)
                        off += nalLen
                    }
                }
            }

            if !annexB.isEmpty {
                collector.units.append(annexB)
            }
        }
        #expect(encSt == noErr)
    }

    VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
    return collector.units
}

@Suite("MacmonyVideo")
struct MacmonyVideoTests {
    @Test("AnnexBParser splits 3-byte and 4-byte start codes and length-prefixes cleanly")
    func annexBSplitAndPack() {
        let stream = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E,
            0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80,
            0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84,
        ])
        let nals = AnnexBParser.splitNALUnits(stream)
        #expect(nals.count == 3)
        #expect(AnnexBParser.h264NALType(nals[0]) == 7)
        #expect(AnnexBParser.h264NALType(nals[1]) == 8)
        #expect(AnnexBParser.h264NALType(nals[2]) == 5)

        let packed = AnnexBParser.makeLengthPrefixedSample([nals[2]])
        #expect(packed == Data([0x00, 0x00, 0x00, 0x03, 0x65, 0x88, 0x84]))
    }

    @Test("VideoToolboxDecoder decodes real H.264 Annex-B frames to non-black NV12")
    func decodeH264Hardware() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .h264,
            width: 320,
            height: 240,
            frameCount: 4,
            lumaValues: [0x60, 0x90, 0xC0, 0xB0]
        )
        #expect(units.count == 4)

        let dec = VideoToolboxDecoder(codec: .h264)
        var decodedFrames: [DecodedVideoFrame] = []
        for (i, unit) in units.enumerated() {
            let pts = Int64(i) * 33_333
            let res = dec.submitAccessUnit(unit, pts: pts, flags: 0, ohosColorFormat: 24)
            #expect(res.status == VideoWire.statusNone)
            if case .picture(let frame) = dec.dequeueOutput(eos: false, guestWidth: 320, guestHeight: 240) {
                decodedFrames.append(frame)
            }
        }
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            decodedFrames.append(frame)
        }
        #expect(decodedFrames.count == 4)
        let first = decodedFrames[0]
        #expect(first.width == 320)
        #expect(first.height == 240)
        #expect(first.yPlane.count == 320 * 240)
        #expect(first.uvPlane.count == 320 * 120)
        let centerY = first.yPlane[120 * 320 + 160]
        #expect(centerY > 0x40 && centerY < 0x80)
        dec.close()
    }

    @Test("VideoToolboxDecoder decodes real HEVC Annex-B frames to non-black NV12")
    func decodeHEVCHardware() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .hevc,
            width: 320,
            height: 240,
            frameCount: 3,
            lumaValues: [0xA0, 0xB0, 0xC0]
        )
        #expect(units.count == 3)

        let dec = VideoToolboxDecoder(codec: .hevc)
        var decodedFrames: [DecodedVideoFrame] = []
        for (i, unit) in units.enumerated() {
            let res = dec.submitAccessUnit(unit, pts: Int64(i) * 33_333, flags: 0, ohosColorFormat: 24)
            #expect(res.status == VideoWire.statusNone)
            if case .picture(let frame) = dec.dequeueOutput(eos: false, guestWidth: 320, guestHeight: 240) {
                decodedFrames.append(frame)
            }
        }
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            decodedFrames.append(frame)
        }
        #expect(decodedFrames.count == 3)
        let centerY = decodedFrames[0].yPlane[120 * 320 + 160]
        #expect(centerY > 0x80 && centerY < 0xC0)
        dec.close()
    }

    @Test("VideoSession wire round-trip over socketpair decodes H.264 and negotiates resize")
    func videoSessionWireRoundTrip() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .h264,
            width: 320,
            height: 240,
            frameCount: 2,
            lumaValues: [0x88, 0xAA]
        )
        #expect(units.count == 2)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        let finishedSem = DispatchSemaphore(value: 0)
        let session = VideoSession(
            fileDescriptor: serverFD,
            closeOnFinish: true,
            onFinished: { _ in finishedSem.signal() }
        )
        session.start()

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        // 1. OPEN H.264 decoder
        let openReq = VideoOpenRequest(codec: .h264, isEncoder: false, width: 160, height: 120).encode()
        let openRes = rpc(.open, payload: openReq)
        #expect(openRes?.0.status == VideoWire.statusNone)

        // 2. Submit frame 0
        var inPayload = VideoInRequest(pts: 1000, flags: 0, color: 24, width: 160, height: 120, dataLength: UInt32(units[0].count)).encode()
        inPayload.append(units[0])
        let inRes = rpc(.input, payload: inPayload)
        #expect(inRes?.0.status == VideoWire.statusNone)
        #expect(inRes?.0.width == 320)
        #expect(inRes?.0.height == 240)

        // 3. Request OUT with undersized guest buffer -> host returns statusNone + 320x240 without consuming frame
        let smallOut = VideoOutRequest(color: 24, eos: false, wait: false, width: 160, height: 120, stride: 256).encode()
        let resizeRes = rpc(.output, payload: smallOut)
        #expect(resizeRes?.0.status == VideoWire.statusNone)
        #expect(resizeRes?.0.width == 320)
        #expect(resizeRes?.0.height == 240)
        #expect(resizeRes?.1.isEmpty == true)

        // 4. Request OUT with resized 320x240 buffer -> host delivers decoded NV12 frame!
        let goodOut = VideoOutRequest(color: 24, eos: false, wait: false, width: 320, height: 240, stride: 512).encode()
        let picRes = rpc(.output, payload: goodOut)
        let expectedY = 320 * 240
        let expectedUV = 320 * 120
        let expectedTotal = expectedY + expectedUV
        #expect(picRes?.0.status == VideoWire.statusPicture)
        #expect(picRes?.0.pts == 1000)
        #expect(picRes?.0.yBytes == UInt32(expectedY))
        #expect(picRes?.0.uvBytes == UInt32(expectedUV))
        #expect(picRes?.1.count == expectedTotal)
        let sampleY = picRes?.1[120 * 320 + 160] ?? 0
        #expect(sampleY > 0x68 && sampleY < 0xA8)

        // 5. CLOSE
        let closeRes = rpc(.close, payload: Data())
        #expect(closeRes?.0.status == VideoWire.statusNone)
        #expect(finishedSem.wait(timeout: .now() + 2.0) == .success)
    }

    @Test("VideoSocketService profiling captures decode, extract, and send latency metrics when enabled")
    func videoSocketServiceProfilingMetrics() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .h264,
            width: 320,
            height: 240,
            frameCount: 3,
            lumaValues: [0x70, 0x90, 0xB0]
        )
        #expect(units.count == 3)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        let service = VideoSocketService()
        service.profilingEnabled = true
        _ = service.attachTestSession(fileDescriptor: serverFD, closeOnFinish: true)

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        let openReq = VideoOpenRequest(codec: .h264, isEncoder: false, width: 320, height: 240).encode()
        #expect(rpc(.open, payload: openReq)?.0.status == VideoWire.statusNone)

        let goodOut = VideoOutRequest(color: 24, eos: false, wait: false, width: 320, height: 240, stride: 320).encode()
        for (idx, unit) in units.enumerated() {
            var inPayload = VideoInRequest(
                pts: Int64(idx) * 33_333,
                flags: 0,
                color: 24,
                width: 320,
                height: 240,
                dataLength: UInt32(unit.count)
            ).encode()
            inPayload.append(unit)
            #expect(rpc(.input, payload: inPayload)?.0.status == VideoWire.statusNone)
            #expect(rpc(.output, payload: goodOut)?.0.status == VideoWire.statusPicture)
        }

        #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)

        let st = service.stats
        let expectedBytes = UInt64(3 * (320 * 240 + 320 * 120))
        #expect(st.profilingEnabled == true)
        #expect(st.peakConcurrentSessions >= 1)
        #expect(st.framesDecoded == 3)
        #expect(st.framesDelivered == 3)
        #expect(st.decodeSampleCount == 3)
        #expect(st.decodeTotalNs > 0)
        #expect(st.decodeP50Ms > 0)
        #expect(st.pixelExtractSampleCount == 3)
        #expect(st.pixelExtractTotalNs > 0)
        #expect(st.vsockSendSampleCount == 3)
        #expect(st.vsockSendBytes == expectedBytes)
        #expect(st.vsockSendTotalNs > 0)

        service.resetProfilingStats()
        let cleared = service.stats
        #expect(cleared.decodeSampleCount == 0)
        #expect(cleared.vsockSendBytes == 0)
        #expect(cleared.decodeP50Ms == 0)
    }

    @Test("VideoSocketService direct NV12 GPU blit returns 0 pixel bytes and falls back cleanly on rejection")
    func videoSocketServiceDirectNV12BlitAndFallback() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .h264,
            width: 320,
            height: 240,
            frameCount: 2,
            lumaValues: [0x80, 0xB0]
        )
        #expect(units.count == 2)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        final class BlitRecorder: @unchecked Sendable {
            let lock = NSLock()
            var calls: [(yRes: UInt32, uvRes: UInt32, w: UInt32, h: UInt32, is10: Bool)] = []
            var allowFirst = true
        }
        let recorder = BlitRecorder()

        let service = VideoSocketService { yRes, uvRes, yTexPtr, uvTexPtr, w, h, is10 in
            #expect(yTexPtr != uvTexPtr)
            recorder.lock.lock()
            defer { recorder.lock.unlock() }
            recorder.calls.append((yRes, uvRes, w, h, is10))
            if recorder.allowFirst {
                recorder.allowFirst = false
                return true
            }
            return false // force self-healing AF_VSOCK fallback on second frame!
        }
        service.profilingEnabled = true
        _ = service.attachTestSession(fileDescriptor: serverFD, closeOnFinish: true)

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        let openReq = VideoOpenRequest(codec: .h264, isEncoder: false, width: 320, height: 240).encode()
        #expect(rpc(.open, payload: openReq)?.0.status == VideoWire.statusNone)

        // Frame 0: direct GPU blit succeeds -> statusDirect, 0 pixel bytes on wire!
        var in0 = VideoInRequest(pts: 0, flags: 0, color: 24, width: 320, height: 240, dataLength: UInt32(units[0].count)).encode()
        in0.append(units[0])
        #expect(rpc(.input, payload: in0)?.0.status == VideoWire.statusNone)

        let outDirectReq = VideoOutRequest(color: 24, eos: false, wait: false, width: 320, height: 240, stride: 320, yResID: 101, uvResID: 102).encode()
        let directRes = rpc(.output, payload: outDirectReq)
        #expect(directRes?.0.status == VideoWire.statusDirect)
        #expect(directRes?.0.yBytes == 0)
        #expect(directRes?.0.uvBytes == 0)
        #expect(directRes?.1.isEmpty == true)

        // Frame 1: handler returns false -> transparent self-healing fallback to statusPicture with full NV12 bytes!
        var in1 = VideoInRequest(pts: 33_333, flags: 0, color: 24, width: 320, height: 240, dataLength: UInt32(units[1].count)).encode()
        in1.append(units[1])
        #expect(rpc(.input, payload: in1)?.0.status == VideoWire.statusNone)

        let fallbackRes = rpc(.output, payload: outDirectReq)
        let expectedY = 320 * 240
        let expectedUV = 320 * 120
        let expectedTotal = expectedY + expectedUV
        #expect(fallbackRes?.0.status == VideoWire.statusPicture)
        #expect(fallbackRes?.0.yBytes == UInt32(expectedY))
        #expect(fallbackRes?.0.uvBytes == UInt32(expectedUV))
        #expect(fallbackRes?.1.count == expectedTotal)

        #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)

        let st = service.stats
        #expect(st.framesDelivered == 2)
        #expect(st.directFramesDelivered == 1)
        #expect(st.directBlitSampleCount == 1)
        #expect(st.vsockSendBytes == UInt64(expectedTotal))
        #expect(recorder.calls.count == 2)
        #expect(recorder.calls[0].yRes == 101 && recorder.calls[0].uvRes == 102)
    }

    @Test("VideoSocketService direct YUV blit forwards swapUV=true for NV21 (color 25)")
    func videoSocketServiceDirectNV21SwapUV() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .h264,
            width: 320,
            height: 240,
            frameCount: 1,
            lumaValues: [0x90]
        )
        #expect(units.count == 1)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        final class SwapRecorder: @unchecked Sendable {
            let lock = NSLock()
            var sawSwapUV = false
            var yRes: UInt32 = 0
            var uvRes: UInt32 = 0
        }
        let rec = SwapRecorder()

        let service = VideoSocketService(directYUVBlitHandler: { yRes, uvRes, _, _, _, _, is10, swapUV in
            rec.lock.lock()
            rec.sawSwapUV = swapUV
            rec.yRes = yRes
            rec.uvRes = uvRes
            rec.lock.unlock()
            return !is10 && swapUV
        })
        _ = service.attachTestSession(fileDescriptor: serverFD, closeOnFinish: true)

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        let openReq = VideoOpenRequest(codec: .h264, isEncoder: false, width: 320, height: 240).encode()
        #expect(rpc(.open, payload: openReq)?.0.status == VideoWire.statusNone)

        var in0 = VideoInRequest(pts: 0, flags: 0, color: 25, width: 320, height: 240, dataLength: UInt32(units[0].count)).encode()
        in0.append(units[0])
        #expect(rpc(.input, payload: in0)?.0.status == VideoWire.statusNone)

        let outReq = VideoOutRequest(color: 25, eos: false, wait: false, width: 320, height: 240, stride: 320, yResID: 201, uvResID: 202).encode()
        let res = rpc(.output, payload: outReq)
        #expect(res?.0.status == VideoWire.statusDirect)
        #expect(res?.0.yBytes == 0 && res?.0.uvBytes == 0)
        #expect(res?.1.isEmpty == true)
        #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)

        rec.lock.lock()
        let sawSwap = rec.sawSwapUV
        let gotY = rec.yRes
        let gotUV = rec.uvRes
        rec.lock.unlock()
        #expect(sawSwap == true)
        #expect(gotY == 201 && gotUV == 202)
        #expect(service.stats.directFramesDelivered == 1)
    }

    @Test("AnnexBParser splits length-prefixed HVCC packets and parses HEVC SPS max reorder pics")
    func annexBLengthPrefixedAndHEVCSPSReorder() throws {
        // Length-prefixed 2-NAL HVCC packet (no 00 00 00 01 start codes)
        let nalA = Data([0x40, 0x01, 0x0C, 0x01])
        let nalB = Data([0x26, 0x01, 0xAF, 0x08, 0x10])
        let hvcc = AnnexBParser.makeLengthPrefixedSample([nalA, nalB])
        let split = AnnexBParser.splitNALUnits(hvcc)
        #expect(split == [nalA, nalB])

        // Real HEVC SPS from VideoToolbox with AllowFrameReordering = false -> max reorder == 0
        let unitsNoReorder = try encodeSyntheticAnnexBFrames(
            codec: .hevc,
            width: 320,
            height: 240,
            frameCount: 1,
            lumaValues: [0x80]
        )
        let sps = AnnexBParser.splitNALUnits(unitsNoReorder[0]).first(where: { AnnexBParser.hevcNALType($0) == 33 })
        #expect(sps != nil)
        if let spsData = sps {
            let maxReorder = AnnexBParser.hevcSPSMaxReorderPics(spsData)
            #expect(maxReorder == 0)
        }
    }

    @Test("VideoToolboxDecoder emits first-GOP B-frames in strict monotonic PTS order with zero backward jumps")
    func firstGopBFrameReorderingZeroBackwardJump() throws {
        // Encode 6 frames with real VideoToolbox H.264 B-frame reordering enabled.
        var session: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 320,
            height: 240,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        #expect(st == noErr)
        guard let enc = session else { return }
        defer { VTCompressionSessionInvalidate(enc) }

        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanTrue)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTCompressionSessionPrepareToEncodeFrames(enc)

        final class Collector: @unchecked Sendable {
            var packets: [(pts: Int64, data: Data)] = []
        }
        let col = Collector()
        let startCode = Data([0x00, 0x00, 0x00, 0x01])

        for i in 0..<8 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb) == kCVReturnSuccess)
            guard let pixelBuffer = pb else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
                memset(yBase, Int32(0x40 + i * 16), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * 240)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: Int64(i) * 33_333, timescale: 1_000_000)
            var flags = VTEncodeInfoFlags()
            let encSt = VTCompressionSessionEncodeFrame(
                enc, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                duration: CMTime(value: 33_333, timescale: 1_000_000),
                frameProperties: nil, infoFlagsOut: &flags
            ) { status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer else { return }
                var annexB = Data()
                if let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
                    for idx in 0..<2 {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                            fmtDesc, parameterSetIndex: idx,
                            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                        ) == noErr, let p = ptr, size > 0 {
                            annexB.append(startCode)
                            annexB.append(p, count: size)
                        }
                    }
                }
                if let dataBuf = CMSampleBufferGetDataBuffer(sb) {
                    var totalLen = 0
                    var dataPtr: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == noErr,
                       let base = dataPtr {
                        let u8 = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
                        var off = 0
                        while off + 4 <= totalLen {
                            let nalLen = (Int(u8[off]) << 24) | (Int(u8[off + 1]) << 16) | (Int(u8[off + 2]) << 8) | Int(u8[off + 3])
                            off += 4
                            guard nalLen > 0, off + nalLen <= totalLen else { break }
                            annexB.append(startCode)
                            annexB.append(u8.advanced(by: off), count: nalLen)
                            off += nalLen
                        }
                    }
                }
                let outPts = CMSampleBufferGetPresentationTimeStamp(sb).value
                col.packets.append((outPts, annexB))
            }
            #expect(encSt == noErr)
        }
        VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
        #expect(col.packets.count == 8)

        // Feed packets one by one and dequeue eagerly after EVERY input (worst case for first-GOP jump).
        let dec = VideoToolboxDecoder(codec: .h264)
        var emittedPTS: [Int64] = []
        for pkt in col.packets {
            _ = dec.submitAccessUnit(pkt.data, pts: pkt.pts, flags: 0, ohosColorFormat: 24)
            while case .picture(let frame) = dec.dequeueOutput(eos: false, guestWidth: 320, guestHeight: 240) {
                emittedPTS.append(frame.pts)
            }
        }
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            emittedPTS.append(frame.pts)
        }
        #expect(emittedPTS.count == 8)
        for i in 1..<emittedPTS.count {
            #expect(emittedPTS[i] >= emittedPTS[i - 1])
        }
        dec.close()
    }

    @Test("VideoToolboxDecoder isolates epochs on loop PTS wrap without flush")
    func loopingPTSWrapDoesNotJumpBackward() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .hevc,
            width: 320,
            height: 240,
            frameCount: 4,
            lumaValues: [0x60, 0x80, 0xA0, 0xC0]
        )
        #expect(units.count == 4)

        let dec = VideoToolboxDecoder(codec: .hevc)
        // Epoch 0 tail frames near 10s, then wrap to 0s WITHOUT flush().
        _ = dec.submitAccessUnit(units[0], pts: 9_966_666, flags: VideoWire.omxFlagSync, ohosColorFormat: 24)
        _ = dec.submitAccessUnit(units[1], pts: 10_000_000, flags: 0, ohosColorFormat: 24)
        // Loop wrap back to 0 without flush!
        _ = dec.submitAccessUnit(units[0], pts: 0, flags: VideoWire.omxFlagSync, ohosColorFormat: 24)
        _ = dec.submitAccessUnit(units[1], pts: 33_333, flags: 0, ohosColorFormat: 24)

        var emitted: [Int64] = []
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            emitted.append(frame.pts)
        }
        #expect(emitted == [9_966_666, 10_000_000, 0, 33_333])
        dec.close()
    }

    @Test("VideoToolboxDecoder decodes single-frame HEVC still image with EOS immediately (HEIC path)")
    func singleFrameHEVCStillImageEOS() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .hevc,
            width: 320,
            height: 240,
            frameCount: 1,
            lumaValues: [0x98]
        )
        #expect(units.count == 1)

        let dec = VideoToolboxDecoder(codec: .hevc)
        let res = dec.submitAccessUnit(units[0], pts: 0, flags: VideoWire.omxFlagSync | VideoWire.omxFlagEOS, ohosColorFormat: 35)
        #expect(res.status == VideoWire.statusNone)
        #expect(res.decodedNow == 1)

        var gotPic: DecodedVideoFrame?
        if case .picture(let f) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            gotPic = f
        }
        #expect(gotPic != nil)
        #expect(gotPic?.pixelFormat == .p010)
        #expect(gotPic?.yPlane.count == 320 * 240 * 2)
        #expect(gotPic?.uvPlane.count == 320 * 120 * 2)

        if case .endOfStream = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            // expected
        } else {
            Issue.record("Expected .endOfStream after single-frame HEVC still image")
        }
        dec.close()
    }

    @Test("H.264 1324x414 (odd UV height 207) SPS reorder=1 and deliverable readyCount accuracy")
    func h264OddUVHeightAndDeliverableReadyCount() throws {
        // Real H.264 High Level 3.1 1324x414 SPS with VUI bitstream_restriction_flag=1,
        // max_num_reorder_frames=1, max_dec_frame_buffering=2.
        let sps1324 = Data([
            0x67, 0x64, 0x00, 0x1F, 0xAC, 0xD3, 0x01, 0x4C,
            0x35, 0xEE, 0xA1, 0x00, 0x00, 0x03, 0x00, 0x01,
            0x00, 0x00, 0x03, 0x00, 0x3C, 0x0F, 0x18, 0x31, 0x38,
        ])
        #expect(AnnexBParser.h264SPSAllowsReordering(sps1324) == true)
        #expect(AnnexBParser.h264SPSMaxReorderFrames(sps1324) == 1)

        // Encode 1324x414 (uvW=662, uvH=207 — odd UV height!) with H.264 B-frames enabled.
        var session: VTCompressionSession?
        #expect(VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 1324,
            height: 414,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        ) == noErr)
        guard let enc = session else { return }
        defer { VTCompressionSessionInvalidate(enc) }

        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanTrue)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTCompressionSessionPrepareToEncodeFrames(enc)

        final class Collector: @unchecked Sendable {
            var packets: [(pts: Int64, data: Data)] = []
        }
        let col = Collector()
        let startCode = Data([0x00, 0x00, 0x00, 0x01])

        for i in 0..<6 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 1324, 414, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb) == kCVReturnSuccess)
            guard let pixelBuffer = pb else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
                memset(yBase, Int32(0x30 + i * 20), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * 414)
            }
            if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
                memset(uvBase, 0x80, CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) * 207)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: Int64(i) * 33_333, timescale: 1_000_000)
            var flags = VTEncodeInfoFlags()
            let encSt = VTCompressionSessionEncodeFrame(
                enc, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                duration: CMTime(value: 33_333, timescale: 1_000_000),
                frameProperties: nil, infoFlagsOut: &flags
            ) { status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer else { return }
                var annexB = Data()
                if let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
                    for idx in 0..<2 {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                            fmtDesc, parameterSetIndex: idx,
                            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                        ) == noErr, let p = ptr, size > 0 {
                            annexB.append(startCode)
                            annexB.append(p, count: size)
                        }
                    }
                }
                if let dataBuf = CMSampleBufferGetDataBuffer(sb) {
                    var totalLen = 0
                    var dataPtr: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == noErr,
                       let base = dataPtr {
                        let u8 = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
                        var off = 0
                        while off + 4 <= totalLen {
                            let nalLen = (Int(u8[off]) << 24) | (Int(u8[off + 1]) << 16) | (Int(u8[off + 2]) << 8) | Int(u8[off + 3])
                            off += 4
                            guard nalLen > 0, off + nalLen <= totalLen else { break }
                            annexB.append(startCode)
                            annexB.append(u8.advanced(by: off), count: nalLen)
                            off += nalLen
                        }
                    }
                }
                col.packets.append((CMSampleBufferGetPresentationTimeStamp(sb).value, annexB))
            }
            #expect(encSt == noErr)
        }
        VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
        #expect(col.packets.count == 6)

        let dec = VideoToolboxDecoder(codec: .h264)
        var emittedPTS: [Int64] = []
        for pkt in col.packets {
            _ = dec.submitAccessUnit(pkt.data, pts: pkt.pts, flags: 0, ohosColorFormat: 24)
            // Verify readyCount accurately reflects deliverable frames (no false-positive polls).
            while dec.readyCount > 0 {
                if case .picture(let frame) = dec.dequeueOutput(eos: false, guestWidth: 1324, guestHeight: 414) {
                    #expect(frame.width == 1324)
                    #expect(frame.height == 414)
                    #expect(frame.yPlane.count == 1324 * 414)
                    #expect(frame.uvPlane.count == 1324 * 207)
                    emittedPTS.append(frame.pts)
                } else {
                    Issue.record("readyCount > 0 but dequeueOutput returned non-picture")
                    break
                }
            }
        }
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 1324, guestHeight: 414) {
            #expect(frame.yPlane.count == 1324 * 414)
            #expect(frame.uvPlane.count == 1324 * 207)
            emittedPTS.append(frame.pts)
        }
        #expect(emittedPTS.count == 6)
        for i in 1..<emittedPTS.count {
            #expect(emittedPTS[i] >= emittedPTS[i - 1])
        }
        dec.close()
    }

    @Test("VideoToolboxDecoder retains lazy CVPixelBuffers up to 12 queued frames for zero-copy GPU blit")
    func lazyPixelBufferRetentionSupportsFullQueueDepth() throws {
        let units = try encodeSyntheticAnnexBFrames(
            codec: .h264,
            width: 320,
            height: 240,
            frameCount: 10,
            lumaValues: [0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xA0, 0xB0, 0xC0]
        )
        #expect(units.count == 10)

        let dec = VideoToolboxDecoder(codec: .h264, preferLazyPixelBuffer: true)
        for (i, unit) in units.enumerated() {
            let res = dec.submitAccessUnit(unit, pts: Int64(i) * 33_333, flags: 0, ohosColorFormat: 24)
            #expect(res.status == VideoWire.statusNone)
            #expect(res.decodedNow == 1)
        }
        var lazyCount = 0
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            if frame.pixelBufferBox != nil && frame.yPlane.isEmpty {
                lazyCount += 1
            }
        }
        #expect(lazyCount == 10)
        dec.close()
    }

    @Test("HEVC Main 10 4K HLG SPS max_num_reorder_pics=2 and IDR_W_RADL leading-frame ordering")
    func hevcMain10HLGSPSAndOpenGOPOrdering() throws {
        // Real 3840x2160 HEVC Main 10 HLG (arib-std-b67, bt2020) SPS with sps_max_num_reorder_pics = 2.
        let sps4k10 = Data([
            0x42, 0x01, 0x01, 0x22, 0x20, 0x00, 0x00, 0x03,
            0x00, 0xB0, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03,
            0x00, 0x99, 0xA0, 0x01, 0xE0, 0x20, 0x02, 0x1C,
            0x4D, 0x94, 0x67, 0x92, 0x42, 0x96, 0xD5, 0x80,
            0xA1, 0x09, 0x12, 0x09, 0x14, 0x00, 0x00, 0x03,
            0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xCB, 0xE0,
            0x0B, 0xDE, 0xFC, 0x00, 0x00, 0x43, 0x54, 0x50,
            0x00, 0x01, 0xAE, 0xE8, 0x60, 0x00, 0x02, 0x1A,
            0xA2, 0x80, 0x00, 0x0D, 0x77, 0x42, 0x20,
        ])
        #expect(AnnexBParser.hevcSPSMaxReorderPics(sps4k10) == 2)
        #expect(AnnexBParser.hevcSPSIs10Bit(sps4k10) == true)

        // Verify submitting the 10-bit HEVC SPS with initial guest color=24 (8-bit NV12)
        // automatically upgrades activePixelFormat to .p010 so guest OMX reconfigures port 1.
        let auto10Dec = VideoToolboxDecoder(codec: .hevc)
        var spsPacket = Data([0x00, 0x00, 0x00, 0x01])
        spsPacket.append(sps4k10)
        _ = auto10Dec.submitAccessUnit(spsPacket, pts: 0, flags: VideoWire.omxFlagConfig, ohosColorFormat: 24)
        #expect(auto10Dec.activePixelFormat == .p010)
        auto10Dec.close()

        // Verify CoreMedia CICP extraction packs BT.2020 + HLG (prim=9, trc=18, mat=9, range=0)
        // cleanly into VideoReply.reserved for guest OMX Meta colorspace stamping.
        let hlgExtensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
            kCMFormatDescriptionExtension_FullRangeVideo: kCFBooleanFalse as Any,
        ]
        var hlgFmt: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: 3840,
            height: 2160,
            extensions: hlgExtensions as CFDictionary,
            formatDescriptionOut: &hlgFmt
        ) == noErr)
        if let f = hlgFmt {
            let packed = VideoToolboxDecoder.extractPackedColorAspects(from: f)
            #expect((packed & 0xFF) == 0)         // limited range
            #expect(((packed >> 8) & 0xFF) == 9)  // BT.2020 primaries
            #expect(((packed >> 16) & 0xFF) == 18) // ARIB STD-B67 HLG
            #expect(((packed >> 24) & 0xFF) == 9)  // BT.2020 matrix
        }
        let pqExtensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
            kCMFormatDescriptionExtension_FullRangeVideo: kCFBooleanTrue as Any,
        ]
        var pqFmt: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: 3840,
            height: 2160,
            extensions: pqExtensions as CFDictionary,
            formatDescriptionOut: &pqFmt
        ) == noErr)
        if let f = pqFmt {
            let packed = VideoToolboxDecoder.extractPackedColorAspects(from: f)
            #expect((packed & 0xFF) == 1)          // full range
            #expect(((packed >> 8) & 0xFF) == 9)   // BT.2020 primaries
            #expect(((packed >> 16) & 0xFF) == 16) // SMPTE ST 2084 PQ
            #expect(((packed >> 24) & 0xFF) == 9)  // BT.2020 matrix
        }

        // Encode an HEVC stream with B-frame reordering enabled and verify eager dequeue
        // emits strict monotonic PTS even when the opening keyframe carries a later PTS
        // than leading frames (IDR_W_RADL pattern).
        var session: VTCompressionSession?
        #expect(VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 320,
            height: 240,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        ) == noErr)
        guard let enc = session else { return }
        defer { VTCompressionSessionInvalidate(enc) }

        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(enc)

        final class Collector: @unchecked Sendable {
            var packets: [(pts: Int64, data: Data)] = []
        }
        let col = Collector()
        let startCode = Data([0x00, 0x00, 0x00, 0x01])

        for i in 0..<8 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb) == kCVReturnSuccess)
            guard let pixelBuffer = pb else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
                memset(yBase, Int32(0x30 + i * 20), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * 240)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: Int64(i) * 20_000, timescale: 1_000_000)
            var flags = VTEncodeInfoFlags()
            let encSt = VTCompressionSessionEncodeFrame(
                enc, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                duration: CMTime(value: 20_000, timescale: 1_000_000),
                frameProperties: nil, infoFlagsOut: &flags
            ) { status, _, sampleBuffer in
                guard status == noErr, let sb = sampleBuffer else { return }
                var annexB = Data()
                if let fmtDesc = CMSampleBufferGetFormatDescription(sb) {
                    for idx in 0..<3 {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                            fmtDesc, parameterSetIndex: idx,
                            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                        ) == noErr, let p = ptr, size > 0 {
                            annexB.append(startCode)
                            annexB.append(p, count: size)
                        }
                    }
                }
                if let dataBuf = CMSampleBufferGetDataBuffer(sb) {
                    var totalLen = 0
                    var dataPtr: UnsafeMutablePointer<Int8>?
                    if CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == noErr,
                       let base = dataPtr {
                        let u8 = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
                        var off = 0
                        while off + 4 <= totalLen {
                            let nalLen = (Int(u8[off]) << 24) | (Int(u8[off + 1]) << 16) | (Int(u8[off + 2]) << 8) | Int(u8[off + 3])
                            off += 4
                            guard nalLen > 0, off + nalLen <= totalLen else { break }
                            annexB.append(startCode)
                            annexB.append(u8.advanced(by: off), count: nalLen)
                            off += nalLen
                        }
                    }
                }
                col.packets.append((CMSampleBufferGetPresentationTimeStamp(sb).value, annexB))
            }
            #expect(encSt == noErr)
        }
        VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
        #expect(col.packets.count == 8)

        // Feed P010 output format (color 35) and eagerly dequeue after every packet.
        let dec = VideoToolboxDecoder(codec: .hevc)
        var emittedPTS: [Int64] = []
        for pkt in col.packets {
            _ = dec.submitAccessUnit(pkt.data, pts: pkt.pts, flags: 0, ohosColorFormat: 35)
            while dec.readyCount > 0 {
                if case .picture(let frame) = dec.dequeueOutput(eos: false, guestWidth: 320, guestHeight: 240) {
                    #expect(frame.pixelFormat == .p010)
                    emittedPTS.append(frame.pts)
                } else {
                    break
                }
            }
        }
        while case .picture(let frame) = dec.dequeueOutput(eos: true, guestWidth: 320, guestHeight: 240) {
            #expect(frame.pixelFormat == .p010)
            emittedPTS.append(frame.pts)
        }
        #expect(emittedPTS.count == 8)
        for i in 1..<emittedPTS.count {
            #expect(emittedPTS[i] >= emittedPTS[i - 1])
        }
        dec.close()
    }

    @Test("VideoSocketService vectored writev delivers large 1080p NV12 frames cleanly across partial socket writes")
    func videoSocketServiceVectoredLargeFrameDelivery() throws {
        let width: UInt32 = 1920
        let height: UInt32 = 1080
        let units = try encodeSyntheticAnnexBFrames(
            codec: .hevc,
            width: Int(width),
            height: Int(height),
            frameCount: 2,
            lumaValues: [0x50, 0xB0]
        )
        #expect(units.count == 2)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        // Force small client receive buffer so server writev exercises partial-write looping.
        var smallBuf: Int32 = 65_536
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))

        let service = VideoSocketService()
        _ = service.attachTestSession(fileDescriptor: serverFD, closeOnFinish: true)

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        let openReq = VideoOpenRequest(codec: .hevc, isEncoder: false, width: width, height: height).encode()
        #expect(rpc(.open, payload: openReq)?.0.status == VideoWire.statusNone)

        let expectedY = Int(width * height)
        let expectedUV = Int(width * height / 2)
        let expectedTotal = expectedY + expectedUV
        let expectedLuma: [UInt8] = [0x50, 0xB0]

        for (idx, unit) in units.enumerated() {
            var inReq = VideoInRequest(
                pts: Int64(idx) * 20_000,
                flags: 0,
                color: 24,
                width: width,
                height: height,
                dataLength: UInt32(unit.count)
            ).encode()
            inReq.append(unit)
            #expect(rpc(.input, payload: inReq)?.0.status == VideoWire.statusNone)

            let outReq = VideoOutRequest(
                color: 24, eos: false, wait: false,
                width: width, height: height, stride: width,
                yResID: 0, uvResID: 0
            ).encode()
            let res = rpc(.output, payload: outReq)
            #expect(res?.0.status == VideoWire.statusPicture)
            #expect(res?.0.yBytes == UInt32(expectedY))
            #expect(res?.0.uvBytes == UInt32(expectedUV))
            #expect(res?.1.count == expectedTotal)
            if let payload = res?.1, payload.count == expectedTotal {
                let sampleY = payload[expectedY / 2]
                let diff = abs(Int(sampleY) - Int(expectedLuma[idx]))
                #expect(diff <= 20)
            }
        }

        #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)
    }

    @Test("VideoSocketService async direct YUV blit delivers statusDirect on GPU success and falls back to CPU on GPU error")
    func videoSocketServiceAsyncDirectBlitAndFallback() throws {
        let width: UInt32 = 320
        let height: UInt32 = 240
        let units = try encodeSyntheticAnnexBFrames(
            codec: .hevc,
            width: Int(width),
            height: Int(height),
            frameCount: 2,
            lumaValues: [0x48, 0xA8]
        )
        #expect(units.count == 2)

        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        final class AsyncBlitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var callIndex = 0
            func next() -> Int {
                lock.lock(); defer { lock.unlock() }
                let cur = callIndex
                callIndex += 1
                return cur
            }
        }
        let counter = AsyncBlitCounter()
        let asyncQueue = DispatchQueue(label: "org.macmony.test.async-blit")

        let service = VideoSocketService(
            directYUVBlitAsyncHandler: { yResID, uvResID, _, _, w, h, is10Bit, swapUV, completion in
                guard yResID == 101 && uvResID == 102 && w == width && h == height && !is10Bit && !swapUV else {
                    return false
                }
                let call = counter.next()
                asyncQueue.asyncAfter(deadline: .now() + .milliseconds(5)) {
                    // First frame succeeds on GPU; second simulates GPU blit error to exercise CPU fallback.
                    completion(call == 0)
                }
                return true
            }
        )
        service.profilingEnabled = true
        _ = service.attachTestSession(fileDescriptor: serverFD, closeOnFinish: true)

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        let openReq = VideoOpenRequest(codec: .hevc, isEncoder: false, width: width, height: height).encode()
        #expect(rpc(.open, payload: openReq)?.0.status == VideoWire.statusNone)

        // Frame 0: async GPU blit succeeds -> 0-byte statusDirect reply.
        var inReq0 = VideoInRequest(
            pts: 0, flags: 0, color: 24, width: width, height: height, dataLength: UInt32(units[0].count)
        ).encode()
        inReq0.append(units[0])
        #expect(rpc(.input, payload: inReq0)?.0.status == VideoWire.statusNone)

        let outReq = VideoOutRequest(
            color: 24, eos: false, wait: false,
            width: width, height: height, stride: width,
            yResID: 101, uvResID: 102
        ).encode()
        let res0 = rpc(.output, payload: outReq)
        #expect(res0?.0.status == VideoWire.statusDirect)
        #expect(res0?.0.yBytes == 0)
        #expect(res0?.0.uvBytes == 0)
        #expect(res0?.1.isEmpty == true)

        // Frame 1: async GPU blit reports failure -> automatic CPU fallback with valid pixels.
        var inReq1 = VideoInRequest(
            pts: 20_000, flags: 0, color: 24, width: width, height: height, dataLength: UInt32(units[1].count)
        ).encode()
        inReq1.append(units[1])
        #expect(rpc(.input, payload: inReq1)?.0.status == VideoWire.statusNone)

        let res1 = rpc(.output, payload: outReq)
        let expectedY = Int(width * height)
        let expectedUV = Int(width * height / 2)
        #expect(res1?.0.status == VideoWire.statusPicture)
        #expect(res1?.0.yBytes == UInt32(expectedY))
        #expect(res1?.0.uvBytes == UInt32(expectedUV))
        #expect(res1?.1.count == expectedY + expectedUV)
        if let payload = res1?.1, payload.count == expectedY + expectedUV {
            #expect(abs(Int(payload[expectedY / 2]) - 0xA8) <= 20)
        }

        #expect(rpc(.flush, payload: Data())?.0.status == VideoWire.statusNone)
        #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)
        #expect(service.stats.directFramesDelivered == 1)
        #expect(service.stats.framesDelivered == 2)
        #expect(service.stats.directBlitSampleCount == 1)
    }

    @Test("VideoSession H.264 and HEVC hardware encoder round-trips NV12 and RGBA frames over socketpair")
    func videoSessionEncoderSocketpairRoundTrip() throws {
        let width: UInt32 = 320
        let height: UInt32 = 240

        for (codec, colorFmt) in [(VideoCodec.h264, UInt32(24)), (VideoCodec.hevc, UInt32(12))] {
            var fds: [Int32] = [-1, -1]
            #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            let clientFD = fds[0]
            let serverFD = fds[1]
            defer { Darwin.close(clientFD) }

            let service = VideoSocketService()
            let session = service.attachTestSession(fileDescriptor: serverFD)
            defer { session.stop() }

            func sendAll(_ data: Data) -> Bool {
                data.withUnsafeBytes { raw in
                    var off = 0
                    while off < data.count {
                        let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                        if n <= 0 { return false }
                        off += n
                    }
                    return true
                }
            }
            func recvAll(_ count: Int) -> Data? {
                var d = Data(count: count)
                var got = 0
                let ok = d.withUnsafeMutableBytes { raw -> Bool in
                    while got < count {
                        let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                        if n <= 0 { return false }
                        got += n
                    }
                    return true
                }
                return ok ? d : nil
            }
            func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
                let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
                guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
                guard let rHdrData = recvAll(VideoWire.headerSize),
                      let rHdr = VideoPacketHeader(decoding: rHdrData),
                      rHdr.isValid,
                      let rBody = recvAll(Int(rHdr.payloadLength)),
                      let rep = VideoReply(decoding: rBody) else {
                    return nil
                }
                let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
                return (rep, extra)
            }

            let openReq = VideoOpenRequest(codec: codec, isEncoder: true, width: width, height: height).encode()
            #expect(rpc(.open, payload: openReq)?.0.status == VideoWire.statusNone)

            let setReq = VideoSetRequest(
                width: width, height: height, color: colorFmt,
                bitrate: 2_000_000, framerate: 30 << 16, gop: 30, bitrateMode: 1, forceKey: 1
            ).encode()
            #expect(rpc(.configure, payload: setReq)?.0.status == VideoWire.statusNone)

            let frameCount = 4
            for i in 0..<frameCount {
                let pixels: Data
                if colorFmt == 24 {
                    let ySize = Int(width * height)
                    let uvSize = Int(width * height / 2)
                    var d = Data(count: ySize + uvSize)
                    let yVal = UInt8(0x40 + i * 0x20)
                    d.replaceSubrange(0..<ySize, with: repeatElement(yVal, count: ySize))
                    d.replaceSubrange(ySize..<(ySize + uvSize), with: repeatElement(UInt8(0x80), count: uvSize))
                    pixels = d
                } else {
                    var d = Data(count: Int(width * height * 4))
                    let rVal = UInt8(0x30 + i * 0x30)
                    for px in 0..<Int(width * height) {
                        d[px * 4] = rVal
                        d[px * 4 + 1] = 0x70
                        d[px * 4 + 2] = 0xB0
                        d[px * 4 + 3] = 0xFF
                    }
                    pixels = d
                }
                var inPayload = VideoInRequest(
                    pts: Int64(i) * 33_333,
                    flags: 0,
                    color: colorFmt,
                    width: width,
                    height: height,
                    dataLength: UInt32(pixels.count)
                ).encode()
                inPayload.append(pixels)
                #expect(rpc(.input, payload: inPayload)?.0.status == VideoWire.statusNone)
            }

            var sawConfig = false
            var sawSync = false
            var sawEOS = false
            var annexBPackets: [Data] = []
            for _ in 0..<32 {
                let outReq = VideoOutRequest(
                    color: colorFmt, eos: true, wait: true,
                    width: width, height: height, stride: width
                ).encode()
                guard let (rep, extra) = rpc(.output, payload: outReq) else {
                    Issue.record("Encoder output RPC failed")
                    break
                }
                if rep.status == VideoWire.statusPicture {
                    #expect(extra.count == Int(rep.yBytes))
                    #expect(extra.starts(with: [0x00, 0x00, 0x00, 0x01]))
                    if (rep.reserved & VideoWire.encFlagConfig) != 0 {
                        sawConfig = true
                    } else {
                        if (rep.reserved & VideoWire.encFlagSync) != 0 { sawSync = true }
                        annexBPackets.append(extra)
                    }
                } else if rep.status == VideoWire.statusEnd {
                    sawEOS = true
                    break
                }
            }

            #expect(sawConfig)
            #expect(sawSync)
            #expect(sawEOS)
            #expect(annexBPackets.count == frameCount)

            // Decode emitted Annex-B packets back with VideoToolboxDecoder to prove stream validity.
            let dec = VideoToolboxDecoder(codec: codec, initialWidth: width, initialHeight: height)
            defer { dec.close() }
            var decodedCount = 0
            for (idx, pkt) in annexBPackets.enumerated() {
                let res = dec.submitAccessUnitWithTiming(pkt, pts: Int64(idx) * 33_333, flags: 0, ohosColorFormat: 24, measureTiming: false)
                #expect(res.status == VideoWire.statusNone)
                while case .picture = dec.dequeueOutput(eos: false, guestWidth: width, guestHeight: height) {
                    decodedCount += 1
                }
            }
            while case .picture = dec.dequeueOutput(eos: true, guestWidth: width, guestHeight: height) {
                decodedCount += 1
            }
            #expect(decodedCount == frameCount)

            #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)
            #expect(service.stats.encoderSessions == 1)
            #expect(service.stats.framesEncoded == UInt64(frameCount))
        }
    }

    @Test("VideoSession zero-copy Metal scanout texture encoder produces valid H.264 stream")
    func videoSessionZeroCopyScanoutEncode() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return
        }
        let width: UInt32 = 320
        let height: UInt32 = 240
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: Int(width),
            height: Int(height),
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else {
            Issue.record("Failed to allocate test MTLTexture")
            return
        }
        var rgba = [UInt8](repeating: 0, count: Int(width * height * 4))
        for i in 0..<Int(width * height) {
            rgba[i * 4] = 0x20
            rgba[i * 4 + 1] = 0xC0
            rgba[i * 4 + 2] = 0x40
            rgba[i * 4 + 3] = 0xFF
        }
        tex.replace(
            region: MTLRegionMake2D(0, 0, Int(width), Int(height)),
            mipmapLevel: 0,
            withBytes: rgba,
            bytesPerRow: Int(width * 4)
        )

        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(clientFD) }

        final class TextureBox: @unchecked Sendable {
            let texture: MTLTexture
            init(_ texture: MTLTexture) { self.texture = texture }
        }
        let texBox = TextureBox(tex)
        let service = VideoSocketService(directScanoutTextureProvider: { resID, _, _, _, _ in
            resID == 777 ? texBox.texture : nil
        })
        let session = service.attachTestSession(fileDescriptor: serverFD)
        defer { session.stop() }

        func sendAll(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < data.count {
                    let n = Darwin.send(clientFD, raw.baseAddress!.advanced(by: off), data.count - off, 0)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func recvAll(_ count: Int) -> Data? {
            var d = Data(count: count)
            var got = 0
            let ok = d.withUnsafeMutableBytes { raw -> Bool in
                while got < count {
                    let n = Darwin.recv(clientFD, raw.baseAddress!.advanced(by: got), count - got, 0)
                    if n <= 0 { return false }
                    got += n
                }
                return true
            }
            return ok ? d : nil
        }
        func rpc(_ op: VideoOp, payload: Data) -> (VideoReply, Data)? {
            let hdr = VideoPacketHeader(op: op, payloadLength: UInt32(payload.count)).encode()
            guard sendAll(hdr), (payload.isEmpty || sendAll(payload)) else { return nil }
            guard let rHdrData = recvAll(VideoWire.headerSize),
                  let rHdr = VideoPacketHeader(decoding: rHdrData),
                  rHdr.isValid,
                  let rBody = recvAll(Int(rHdr.payloadLength)),
                  let rep = VideoReply(decoding: rBody) else {
                return nil
            }
            let extra = rBody.count > VideoWire.replySize ? Data(rBody[VideoWire.replySize...]) : Data()
            return (rep, extra)
        }

        let openRes = rpc(.open, payload: VideoOpenRequest(codec: .h264, isEncoder: true, width: width, height: height).encode())
        #expect(openRes?.0.status == VideoWire.statusNone)
        #expect((openRes?.0.reserved ?? 0) & VideoWire.openFlagScanoutEncode != 0)

        var inReq = VideoInRequest(pts: 0, flags: 0, color: 12, width: width, height: height, dataLength: 0)
        inReq.reserved = 777
        #expect(rpc(.input, payload: inReq.encode())?.0.status == VideoWire.statusNone)

        var gotFrame = false
        for _ in 0..<16 {
            let outReq = VideoOutRequest(color: 12, eos: true, wait: true, width: width, height: height, stride: width * 4).encode()
            guard let (rep, extra) = rpc(.output, payload: outReq) else { break }
            if rep.status == VideoWire.statusPicture && (rep.reserved & VideoWire.encFlagConfig) == 0 {
                #expect(extra.starts(with: [0x00, 0x00, 0x00, 0x01]))
                gotFrame = true
            } else if rep.status == VideoWire.statusEnd {
                break
            }
        }
        #expect(gotFrame)
        #expect(rpc(.close, payload: Data())?.0.status == VideoWire.statusNone)
        #expect(service.stats.directScanoutFramesEncoded == 1)
    }
}
