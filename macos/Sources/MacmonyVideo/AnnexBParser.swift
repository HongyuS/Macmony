import Foundation

/// Splits Annex-B H.264 / HEVC byte streams into individual NAL units and
/// converts slice NAL units into 4-byte big-endian length-prefixed AVCC/HVCC
/// sample payloads required by Apple VideoToolbox (`CMBlockBuffer` / `CMSampleBuffer`).
public enum AnnexBParser {
    /// Extracts raw NAL units (excluding 3-byte `00 00 01` and 4-byte `00 00 00 01`
    /// start codes) from an Annex-B bitstream buffer.
    public static func splitNALUnits(_ data: Data) -> [Data] {
        guard data.count >= 3 else { return [] }
        var result: [Data] = []
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count

            // Find every start code (startOffset, payloadOffset).
            var starts: [(start: Int, payload: Int)] = []
            var i = 0
            while i + 2 < count {
                if base[i] == 0 && base[i + 1] == 0 {
                    if base[i + 2] == 1 {
                        starts.append((i, i + 3))
                        i += 3
                        continue
                    } else if i + 3 < count && base[i + 2] == 0 && base[i + 3] == 1 {
                        starts.append((i, i + 4))
                        i += 4
                        continue
                    }
                }
                i += 1
            }

            if starts.isEmpty {
                // Fallback 1: check for valid 4-byte big-endian length-prefixed AVCC/HVCC NALs
                // (used by some HEIC/MP4 callers without Annex-B start codes).
                if let lp = splitLengthPrefixedNALUnits(base: base, count: count) {
                    result = lp
                    return
                }
                // Fallback 2: treat entire non-empty buffer as a single raw NAL.
                if count > 0 {
                    result.append(Data(bytes: base, count: count))
                }
                return
            }

            for idx in 0..<starts.count {
                let payloadStart = starts[idx].payload
                var payloadEnd = (idx + 1 < starts.count) ? starts[idx + 1].start : count
                // Trim trailing zero padding bytes that belong to a 4-byte start code prefix.
                while payloadEnd > payloadStart && base[payloadEnd - 1] == 0 {
                    // Only strip trailing zero bytes if followed by another NAL or at buffer end
                    // when more than 1 trailing zero exists (RBSP trailing bits never end in 0x00).
                    if idx + 1 < starts.count {
                        payloadEnd -= 1
                    } else {
                        break
                    }
                }
                if payloadEnd > payloadStart {
                    result.append(Data(bytes: base + payloadStart, count: payloadEnd - payloadStart))
                }
            }
        }
        return result
    }

    /// Encodes a list of NAL units into a 4-byte big-endian length-prefixed
    /// AVCC / HVCC sample buffer.
    public static func makeLengthPrefixedSample(_ nals: [Data]) -> Data {
        var total = 0
        for nal in nals {
            total += 4 + nal.count
        }
        var out = Data(capacity: total)
        for nal in nals {
            var lenBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
            out.append(nal)
        }
        return out
    }

    /// H.264 NAL unit type (`nal[0] & 0x1F`).
    @inline(__always)
    public static func h264NALType(_ nal: Data) -> UInt8? {
        guard let first = nal.first else { return nil }
        return first & 0x1F
    }

    /// HEVC NAL unit type (`(nal[0] >> 1) & 0x3F`).
    @inline(__always)
    public static func hevcNALType(_ nal: Data) -> UInt8? {
        guard nal.count >= 2, let first = nal.first else { return nil }
        return (first >> 1) & 0x3F
    }

    /// Returns whether an H.264 SPS profile permits B-frame reordering.
    /// Baseline (`66`) and CAVLC 4:4:4 Intra (`44`) never reorder frames.
    public static func h264SPSAllowsReordering(_ sps: Data) -> Bool {
        guard sps.count >= 2 else { return false }
        let profileIDC = sps[sps.startIndex + 1]
        return profileIDC != 66 && profileIDC != 44
    }

    /// Parses `max_num_reorder_frames` from an H.264 SPS NAL (ITU-T H.264 §7.3.2.1.1 + Annex E.1.1).
    /// Returns `0` for Baseline / CAVLC 4:4:4 Intra or when VUI `bitstream_restriction_flag`
    /// explicitly specifies `max_num_reorder_frames`, or `nil` when VUI does not specify it.
    public static func h264SPSMaxReorderFrames(_ sps: Data) -> Int? {
        guard sps.count >= 4 else { return nil }
        let profileIDC = sps[sps.startIndex + 1]
        if profileIDC == 66 || profileIDC == 44 { return 0 }

        let rbsp = removeEmulationPrevention(sps.subdata(in: (sps.startIndex + 1)..<sps.endIndex))
        var br = BitReader(rbsp)
        guard br.skipBits(24), // profile_idc, constraint_flags, level_idc
              br.readUE() != nil // seq_parameter_set_id
        else { return nil }

        let highProfiles: Set<UInt8> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
        if highProfiles.contains(profileIDC) {
            guard let chroma = br.readUE() else { return nil }
            if chroma == 3, !br.skipBits(1) { return nil } // separate_colour_plane_flag
            guard br.readUE() != nil, // bit_depth_luma_minus8
                  br.readUE() != nil, // bit_depth_chroma_minus8
                  br.skipBits(1),     // qpprime_y_zero_transform_bypass_flag
                  let seqScaling = br.readBit()
            else { return nil }
            if seqScaling != 0 {
                let count = (chroma != 3) ? 8 : 12
                for i in 0..<count {
                    guard let present = br.readBit() else { return nil }
                    if present != 0 {
                        let sizeOfList = (i < 6) ? 16 : 64
                        var lastScale = 8
                        var nextScale = 8
                        for _ in 0..<sizeOfList {
                            if nextScale != 0 {
                                guard let delta = br.readSE() else { return nil }
                                nextScale = (lastScale + delta + 256) % 256
                            }
                            lastScale = (nextScale == 0) ? lastScale : nextScale
                        }
                    }
                }
            }
        }

        guard br.readUE() != nil, // log2_max_frame_num_minus4
              let picOrderCntType = br.readUE()
        else { return nil }
        if picOrderCntType == 0 {
            guard br.readUE() != nil else { return nil } // log2_max_pic_order_cnt_lsb_minus4
        } else if picOrderCntType == 1 {
            guard br.skipBits(1),
                  br.readSE() != nil,
                  br.readSE() != nil,
                  let nRef = br.readUE()
            else { return nil }
            for _ in 0..<min(nRef, 256) {
                guard br.readSE() != nil else { return nil }
            }
        } else if picOrderCntType == 2 {
            // POC type 2 forbids frame reordering by specification.
            return 0
        }

        guard let maxNumRefFrames = br.readUE() else { return nil }
        if maxNumRefFrames <= 1 {
            // A B-frame referencing both past and future pictures requires >= 2 reference frames.
            return 0
        }
        guard br.skipBits(1),     // gaps_in_frame_num_value_allowed_flag
              br.readUE() != nil, // pic_width_in_mbs_minus1
              br.readUE() != nil, // pic_height_in_map_units_minus1
              let frameMbsOnly = br.readBit()
        else { return nil }
        if frameMbsOnly == 0, !br.skipBits(1) { return nil } // mb_adaptive_frame_field_flag
        guard br.skipBits(1), // direct_8x8_inference_flag
              let frameCropping = br.readBit()
        else { return nil }
        if frameCropping != 0 {
            for _ in 0..<4 { guard br.readUE() != nil else { return nil } }
        }
        guard let vuiPresent = br.readBit(), vuiPresent != 0 else { return nil }

        // Annex E.1.1 VUI parameters
        guard let aspectRatioPresent = br.readBit() else { return nil }
        if aspectRatioPresent != 0 {
            guard let idc = br.readBits(8) else { return nil }
            if idc == 255, !br.skipBits(32) { return nil }
        }
        guard let overscanPresent = br.readBit() else { return nil }
        if overscanPresent != 0, !br.skipBits(1) { return nil }
        guard let videoSignalPresent = br.readBit() else { return nil }
        if videoSignalPresent != 0 {
            guard br.skipBits(4), let colorDesc = br.readBit() else { return nil }
            if colorDesc != 0, !br.skipBits(24) { return nil }
        }
        guard let chromaLocPresent = br.readBit() else { return nil }
        if chromaLocPresent != 0 {
            guard br.readUE() != nil, br.readUE() != nil else { return nil }
        }
        guard let timingPresent = br.readBit() else { return nil }
        if timingPresent != 0, !br.skipBits(65) { return nil }

        func skipHRD() -> Bool {
            guard let cpbCntMinus1 = br.readUE(), br.skipBits(8) else { return false }
            for _ in 0...min(cpbCntMinus1, 31) {
                guard br.readUE() != nil, br.readUE() != nil, br.skipBits(1) else { return false }
            }
            return br.skipBits(20)
        }
        guard let nalHRD = br.readBit() else { return nil }
        if nalHRD != 0, !skipHRD() { return nil }
        guard let vclHRD = br.readBit() else { return nil }
        if vclHRD != 0, !skipHRD() { return nil }
        if (nalHRD != 0 || vclHRD != 0), !br.skipBits(1) { return nil } // low_delay_hrd_flag
        guard br.skipBits(1), // pic_struct_present_flag
              let bitstreamRestriction = br.readBit(),
              bitstreamRestriction != 0
        else { return nil }

        guard br.skipBits(1),     // motion_vectors_over_pic_boundaries_flag
              br.readUE() != nil, // max_bytes_per_pic_denom
              br.readUE() != nil, // max_bits_per_mb_denom
              br.readUE() != nil, // log2_max_mv_length_horizontal
              br.readUE() != nil, // log2_max_mv_length_vertical
              let maxReorder = br.readUE()
        else { return nil }
        return Int(min(maxReorder, 16))
    }

    private struct HEVCSPSInfo {
        let profileIDC: UInt32
        let bitDepth: Int
        let maxReorderPics: Int
    }

    private static func parseHEVCSPS(_ sps: Data) -> HEVCSPSInfo? {
        guard sps.count >= 16 else { return nil }
        let rbsp = removeEmulationPrevention(sps.subdata(in: (sps.startIndex + 2)..<sps.endIndex))
        var br = BitReader(rbsp)
        guard br.skipBits(4), // sps_video_parameter_set_id
              let maxSubLayersMinus1 = br.readBits(3),
              maxSubLayersMinus1 <= 6,
              br.skipBits(1) // sps_temporal_id_nesting_flag
        else { return nil }

        // profile_tier_level(profilePresentFlag=true, maxSubLayersMinus1)
        guard br.skipBits(3), // general_profile_space (2) + general_tier_flag (1)
              let profileIDC = br.readBits(5),
              br.skipBits(88) // compat(32) + constraint(48) + level(8)
        else { return nil }
        var subProfilePresent: [Bool] = []
        var subLevelPresent: [Bool] = []
        if maxSubLayersMinus1 > 0 {
            subProfilePresent.reserveCapacity(Int(maxSubLayersMinus1))
            subLevelPresent.reserveCapacity(Int(maxSubLayersMinus1))
            for _ in 0..<maxSubLayersMinus1 {
                guard let pp = br.readBit(), let lp = br.readBit() else { return nil }
                subProfilePresent.append(pp != 0)
                subLevelPresent.append(lp != 0)
            }
            for _ in maxSubLayersMinus1..<8 {
                guard br.skipBits(2) else { return nil }
            }
            for i in 0..<Int(maxSubLayersMinus1) {
                if subProfilePresent[i], !br.skipBits(88) { return nil }
                if subLevelPresent[i], !br.skipBits(8) { return nil }
            }
        }

        guard br.readUE() != nil, // sps_seq_parameter_set_id
              let chromaFormatIDC = br.readUE()
        else { return nil }
        if chromaFormatIDC == 3, !br.skipBits(1) { return nil } // separate_colour_plane_flag
        guard br.readUE() != nil, // pic_width_in_luma_samples
              br.readUE() != nil, // pic_height_in_luma_samples
              let confWin = br.readBit()
        else { return nil }
        if confWin != 0 {
            for _ in 0..<4 {
                guard br.readUE() != nil else { return nil }
            }
        }
        guard let bitDepthLumaMinus8 = br.readUE(),
              let bitDepthChromaMinus8 = br.readUE(),
              br.readUE() != nil, // log2_max_pic_order_cnt_lsb_minus4
              let subLayerOrderingPresent = br.readBit()
        else { return nil }

        let startLayer = (subLayerOrderingPresent != 0) ? 0 : Int(maxSubLayersMinus1)
        var maxReorder = 0
        for _ in startLayer...Int(maxSubLayersMinus1) {
            guard br.readUE() != nil, // sps_max_dec_pic_buffering_minus1
                  let reorder = br.readUE(),
                  br.readUE() != nil  // sps_max_latency_increase_plus1
            else { return nil }
            maxReorder = Int(min(reorder, 16))
        }
        let bitDepth = 8 + Int(max(bitDepthLumaMinus8, bitDepthChromaMinus8))
        return HEVCSPSInfo(profileIDC: profileIDC, bitDepth: bitDepth, maxReorderPics: maxReorder)
    }

    /// Parses `sps_max_num_reorder_pics[sps_max_sub_layers_minus1]` from an HEVC SPS NAL
    /// (ITU-T H.265 §7.3.2.2.1), returning `nil` if the SPS is truncated or malformed.
    public static func hevcSPSMaxReorderPics(_ sps: Data) -> Int? {
        parseHEVCSPS(sps)?.maxReorderPics
    }

    /// Returns whether an HEVC SPS NAL declares a >8-bit (Main 10 / 10-bit) bitstream.
    public static func hevcSPSIs10Bit(_ sps: Data) -> Bool {
        guard let info = parseHEVCSPS(sps) else { return false }
        return info.bitDepth > 8 || info.profileIDC == 2
    }

    private static func splitLengthPrefixedNALUnits(base: UnsafePointer<UInt8>, count: Int) -> [Data]? {
        guard count > 4 else { return nil }
        var off = 0
        var nals: [Data] = []
        while off + 4 <= count {
            let len = (Int(base[off]) << 24) |
                      (Int(base[off + 1]) << 16) |
                      (Int(base[off + 2]) << 8) |
                      Int(base[off + 3])
            off += 4
            guard len > 0, len <= count - off else { return nil }
            nals.append(Data(bytes: base + off, count: len))
            off += len
        }
        return (off == count && !nals.isEmpty) ? nals : nil
    }

    private static func removeEmulationPrevention(_ data: Data) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        var zeros = 0
        for b in data {
            if zeros == 2 && b == 0x03 {
                zeros = 0
                continue
            }
            out.append(b)
            zeros = (b == 0) ? (zeros + 1) : 0
        }
        return out
    }

    private struct BitReader {
        private let bytes: [UInt8]
        private var bitOffset = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func readBit() -> UInt32? {
            let byteIdx = bitOffset >> 3
            guard byteIdx < bytes.count else { return nil }
            let shift = 7 - (bitOffset & 7)
            bitOffset += 1
            return UInt32((bytes[byteIdx] >> shift) & 1)
        }

        mutating func readBits(_ count: Int) -> UInt32? {
            guard count >= 0 && count <= 32 else { return nil }
            var v: UInt32 = 0
            for _ in 0..<count {
                guard let b = readBit() else { return nil }
                v = (v << 1) | b
            }
            return v
        }

        mutating func skipBits(_ count: Int) -> Bool {
            guard count >= 0, bitOffset + count <= bytes.count * 8 else { return false }
            bitOffset += count
            return true
        }

        mutating func readUE() -> UInt32? {
            var leadingZeros = 0
            while true {
                guard let b = readBit() else { return nil }
                if b == 1 { break }
                leadingZeros += 1
                if leadingZeros > 31 { return nil }
            }
            if leadingZeros == 0 { return 0 }
            guard let suffix = readBits(leadingZeros) else { return nil }
            return ((1 as UInt32) << leadingZeros) - 1 + suffix
        }

        mutating func readSE() -> Int? {
            guard let ue = readUE() else { return nil }
            let mag = Int((ue + 1) >> 1)
            return ((ue & 1) != 0) ? mag : -mag
        }
    }
}
