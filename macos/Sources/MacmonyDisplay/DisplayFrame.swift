import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Post-shader linear Display-P3 EDR luminance diagnostics for verifying true HDR headroom (`> 1.0`)
/// and guarding against full-screen SDR bright-flash frames (`p50`/`p90` spikes).
public struct LinearEDRMetrics: Sendable, Equatable {
    public let edrGain: Float
    public let colorSpace: DisplayColorSpace
    public let maxLinearLuminance: Double
    public let p99LinearLuminance: Double
    public let p90LinearLuminance: Double
    public let p50LinearLuminance: Double
    public let pctPixelsAbove1_0: Double
    public let sdrWhiteReference: Double

    public func toDictionary() -> [String: Any] {
        [
            "edrGain": (Double(edrGain) * 1000.0).rounded() / 1000.0,
            "colorSpace": colorSpace.rawValue,
            "maxLinearLuminance": (maxLinearLuminance * 1000.0).rounded() / 1000.0,
            "p99LinearLuminance": (p99LinearLuminance * 1000.0).rounded() / 1000.0,
            "p90LinearLuminance": (p90LinearLuminance * 1000.0).rounded() / 1000.0,
            "p50LinearLuminance": (p50LinearLuminance * 1000.0).rounded() / 1000.0,
            "pctPixelsAbove1_0": (pctPixelsAbove1_0 * 1000.0).rounded() / 1000.0,
            "sdrWhiteReference": (sdrWhiteReference * 1000.0).rounded() / 1000.0,
        ]
    }
}

/// Exact pixel-level summary of a decoded framebuffer.
public struct DisplayFrameStats: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let totalPixels: Int
    public let nonBlackPixels: Int
    public let uniqueColors: Int

    public var isNonBlankAndNonUniform: Bool {
        nonBlackPixels > 0 && uniqueColors >= 2
    }
}

/// A single linear framebuffer received from the guest display driver.
public struct DisplayFrame: Sendable, Equatable {
    public let seq: UInt64
    public let width: Int
    public let height: Int
    public let stride: Int
    public let format: DisplayPixelFormat
    public let flags: UInt32
    public let edrGain: Float
    public let pixels: Data
    /// Logical presentation width in pixels (defaults to `width` unless `frameFlagHasLogicalSize` is set).
    public let logicalWidth: Int
    /// Logical presentation height in pixels (defaults to `height` unless `frameFlagHasLogicalSize` is set).
    public let logicalHeight: Int

    /// Input color space and transfer function decoded from `flags` bits `2..4`.
    public var colorSpace: DisplayColorSpace {
        DisplayWireProtocol.decodeColorSpace(flags: flags)
    }

    public init(
        seq: UInt64,
        width: Int,
        height: Int,
        stride: Int,
        format: DisplayPixelFormat,
        flags: UInt32 = 0,
        edrGain: Float = 1.0,
        pixels: Data,
        logicalWidth: Int? = nil,
        logicalHeight: Int? = nil
    ) {
        self.seq = seq
        self.width = width
        self.height = height
        self.stride = stride
        self.format = format
        self.flags = flags
        self.edrGain = edrGain
        self.pixels = pixels
        self.logicalWidth = (logicalWidth ?? 0) > 0 ? logicalWidth! : width
        self.logicalHeight = (logicalHeight ?? 0) > 0 ? logicalHeight! : height
    }

    /// Converts the linear framebuffer into tightly packed RGBA8888 (`width * height * 4` bytes).
    public func toTightRGBA8888() -> Data {
        let outRowBytes = width * 4
        var out = Data(count: outRowBytes * height)
        pixels.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }

                for y in 0..<height {
                    let sRow = src.advanced(by: y * stride)
                    let dRow = dst.advanced(by: y * outRowBytes)

                    switch format {
                    case .rgba8888:
                        memcpy(dRow, sRow, outRowBytes)

                    case .rgbx8888:
                        for x in 0..<width {
                            let off = x * 4
                            dRow[off] = sRow[off]
                            dRow[off + 1] = sRow[off + 1]
                            dRow[off + 2] = sRow[off + 2]
                            dRow[off + 3] = 0xFF
                        }

                    case .bgrx8888:
                        for x in 0..<width {
                            let off = x * 4
                            dRow[off] = sRow[off + 2]
                            dRow[off + 1] = sRow[off + 1]
                            dRow[off + 2] = sRow[off]
                            dRow[off + 3] = 0xFF
                        }

                    case .bgra8888:
                        for x in 0..<width {
                            let off = x * 4
                            dRow[off] = sRow[off + 2]
                            dRow[off + 1] = sRow[off + 1]
                            dRow[off + 2] = sRow[off]
                            dRow[off + 3] = sRow[off + 3]
                        }

                    case .rgba1010102:
                        for x in 0..<width {
                            let off = x * 4
                            let px = UInt32(sRow[off])
                                | (UInt32(sRow[off + 1]) << 8)
                                | (UInt32(sRow[off + 2]) << 16)
                                | (UInt32(sRow[off + 3]) << 24)
                            dRow[off] = UInt8((px & 0x3FF) >> 2)
                            dRow[off + 1] = UInt8(((px >> 10) & 0x3FF) >> 2)
                            dRow[off + 2] = UInt8(((px >> 20) & 0x3FF) >> 2)
                            dRow[off + 3] = UInt8(((px >> 30) & 0x3) * 85)
                        }

                    case .rgba16Float:
                        for x in 0..<width {
                            let sOff = x * 8
                            let dOff = x * 4
                            for c in 0..<4 {
                                let bits = UInt16(sRow[sOff + c * 2]) | (UInt16(sRow[sOff + c * 2 + 1]) << 8)
                                let v = Float(Float16(bitPattern: bits))
                                let clamped = v.isFinite ? min(max(v, 0.0), 1.0) : 0.0
                                dRow[dOff + c] = UInt8((clamped * 255.0).rounded())
                            }
                        }

                    case .rgb565:
                        for x in 0..<width {
                            let lo = UInt16(sRow[x * 2])
                            let hi = UInt16(sRow[x * 2 + 1])
                            let px = lo | (hi << 8)
                            let r5 = (px >> 11) & 0x1F
                            let g6 = (px >> 5) & 0x3F
                            let b5 = px & 0x1F
                            let off = x * 4
                            dRow[off] = UInt8((r5 << 3) | (r5 >> 2))
                            dRow[off + 1] = UInt8((g6 << 2) | (g6 >> 4))
                            dRow[off + 2] = UInt8((b5 << 3) | (b5 >> 2))
                            dRow[off + 3] = 0xFF
                        }
                    }
                }
            }
        }
        return out
    }

    /// Computes exact RGB24 unique color count and non-black pixel count across the frame.
    public func analyze() -> DisplayFrameStats {
        guard width > 0, height > 0 else {
            return DisplayFrameStats(width: width, height: height, totalPixels: 0, nonBlackPixels: 0, uniqueColors: 0)
        }
        let rgba = toTightRGBA8888()
        let pixelCount = width * height
        var seen = [UInt64](repeating: 0, count: 1 << 18) // 2 MiB exact bitset for 2^24 RGB24 space
        var uniqueCount = 0
        var nonBlackCount = 0

        rgba.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            seen.withUnsafeMutableBufferPointer { bits in
                for i in 0..<pixelCount {
                    let off = i * 4
                    let r = Int(ptr[off])
                    let g = Int(ptr[off + 1])
                    let b = Int(ptr[off + 2])
                    let rgb = (r << 16) | (g << 8) | b
                    if rgb != 0 {
                        nonBlackCount += 1
                    }
                    let wordIdx = rgb >> 6
                    let mask = UInt64(1) << UInt64(rgb & 63)
                    if (bits[wordIdx] & mask) == 0 {
                        bits[wordIdx] |= mask
                        uniqueCount += 1
                    }
                }
            }
        }
        return DisplayFrameStats(
            width: width,
            height: height,
            totalPixels: pixelCount,
            nonBlackPixels: nonBlackCount,
            uniqueColors: uniqueCount
        )
    }

    /// Returns `true` when the frame has at least two distinct RGB colors and is not solid black.
    public var isNonBlankAndNonUniform: Bool {
        guard width > 0, height > 0 else { return false }
        let rgba = toTightRGBA8888()
        var firstPixel: (UInt8, UInt8, UInt8)?
        var sawDifferentColor = false
        var sawNonBlack = false

        rgba.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = width * height
            for i in 0..<count {
                let off = i * 4
                let r = ptr[off]
                let g = ptr[off + 1]
                let b = ptr[off + 2]
                if r != 0 || g != 0 || b != 0 {
                    sawNonBlack = true
                }
                if let first = firstPixel {
                    if r != first.0 || g != first.1 || b != first.2 {
                        sawDifferentColor = true
                        if sawNonBlack { return }
                    }
                } else {
                    firstPixel = (r, g, b)
                }
            }
        }
        return sawNonBlack && sawDifferentColor
    }

    /// Builds a `CGImage` backed by tightly packed sRGB RGBA8888 pixel data.
    public func makeCGImage() -> CGImage? {
        let rgba = toTightRGBA8888()
        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Writes the frame to disk as a PNG file.
    public func writePNG(to url: URL) throws {
        guard let cgImage = makeCGImage() else {
            throw DisplayImageError.cgImageCreationFailed
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw DisplayImageError.destinationCreationFailed(url.path)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw DisplayImageError.pngFinalizeFailed(url.path)
        }
    }

    /// Returns an aspect-preserving downscaled RGBA8888 copy fitting within `maxWidth x maxHeight`,
    /// or `self` unchanged if the frame already fits within those bounds.
    public func downscaled(maxWidth: Int, maxHeight: Int) -> DisplayFrame {
        guard width > 0, height > 0, maxWidth > 0, maxHeight > 0 else { return self }
        if width <= maxWidth && height <= maxHeight {
            return self
        }
        let scale = min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height))
        let outW = max(1, Int((Double(width) * scale).rounded()))
        let outH = max(1, Int((Double(height) * scale).rounded()))
        let srcRGBA = toTightRGBA8888()
        let srcRowBytes = width * 4
        let dstRowBytes = outW * 4
        var dstRGBA = Data(count: dstRowBytes * outH)

        srcRGBA.withUnsafeBytes { srcRaw in
            dstRGBA.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }

                let stepX = Double(width) / Double(outW)
                let stepY = Double(height) / Double(outH)
                for dy in 0..<outH {
                    let y0 = min(height - 1, Int((Double(dy) + 0.25) * stepY))
                    let y1 = min(height - 1, Int((Double(dy) + 0.75) * stepY))
                    let row0 = y0 * srcRowBytes
                    let row1 = y1 * srcRowBytes
                    let dRow = dy * dstRowBytes
                    for dx in 0..<outW {
                        let x0 = min(width - 1, Int((Double(dx) + 0.25) * stepX)) * 4
                        let x1 = min(width - 1, Int((Double(dx) + 0.75) * stepX)) * 4
                        let p00 = row0 + x0
                        let p10 = row0 + x1
                        let p01 = row1 + x0
                        let p11 = row1 + x1
                        let dOff = dRow + dx * 4
                        dst[dOff + 0] = UInt8((Int(src[p00 + 0]) + Int(src[p10 + 0]) + Int(src[p01 + 0]) + Int(src[p11 + 0]) + 2) >> 2)
                        dst[dOff + 1] = UInt8((Int(src[p00 + 1]) + Int(src[p10 + 1]) + Int(src[p01 + 1]) + Int(src[p11 + 1]) + 2) >> 2)
                        dst[dOff + 2] = UInt8((Int(src[p00 + 2]) + Int(src[p10 + 2]) + Int(src[p01 + 2]) + Int(src[p11 + 2]) + 2) >> 2)
                        dst[dOff + 3] = UInt8((Int(src[p00 + 3]) + Int(src[p10 + 3]) + Int(src[p01 + 3]) + Int(src[p11 + 3]) + 2) >> 2)
                    }
                }
            }
        }

        return DisplayFrame(
            seq: seq,
            width: outW,
            height: outH,
            stride: dstRowBytes,
            format: .rgba8888,
            flags: flags,
            edrGain: edrGain,
            pixels: dstRGBA,
            logicalWidth: outW,
            logicalHeight: outH
        )
    }

    /// Evaluates post-shader linear Display-P3 EDR luminance metrics across sampled pixels
    /// using the exact same EOTF, gamma-2.2 `edrGain` recovery, gamut matrix, and hue-preserving
    /// soft-clip knee as `DisplayMetalView`'s `.rgba16Float` fragment shader.
    public func analyzeLinearEDR(
        maxEDRHeadroom: Float = 4.0,
        sdrWhiteNits: Float = 203.0
    ) -> LinearEDRMetrics {
        LinearEDRMetrics.evaluate(
            frame: self,
            maxEDRHeadroom: maxEDRHeadroom,
            sdrWhiteNits: sdrWhiteNits
        )
    }
}

extension LinearEDRMetrics {
    @inline(__always)
    private static func srgbToLinear(_ c: Float) -> Float {
        let clamped = max(c, 0.0)
        return clamped <= 0.04045 ? (clamped / 12.92) : pow((clamped + 0.055) / 1.055, 2.4)
    }

    @inline(__always)
    private static func evalLinearDisplayP3RGB(
        r: Float,
        g: Float,
        b: Float,
        inputIsLinear: Bool,
        colorSpace: DisplayColorSpace,
        edrGain: Float,
        maxEDRHeadroom: Float,
        sdrWhiteNits: Float
    ) -> (Float, Float, Float) {
        let gain: Float = (edrGain.isFinite && edrGain > 1.001) ? min(edrGain, 16.0) : 1.0
        let headroom: Float = max(1.0, maxEDRHeadroom.isFinite ? maxEDRHeadroom : 1.0)
        let sdrNits: Float = max(80.0, sdrWhiteNits.isFinite ? sdrWhiteNits : 203.0)

        var outR: Float
        var outG: Float
        var outB: Float

        switch colorSpace {
        case .bt2020HLG:
            func hlgScene(_ e: Float) -> Float {
                let ec = min(max(e, 0.0), 1.0)
                if ec <= 0.5 { return (ec * ec) / 3.0 }
                return (exp((ec - 0.55991073) / 0.17883277) + 0.28466892) / 12.0
            }
            let sr = hlgScene(r), sg = hlgScene(g), sb = hlgScene(b)
            let ys = max(0.2627 * sr + 0.6780 * sg + 0.0593 * sb, 1e-6)
            let peak = (gain > 1.001) ? gain : max(1.0, min(headroom, 1000.0 / sdrNits))
            let scale = pow(ys, 0.2) * peak
            let lr = sr * scale, lg = sg * scale, lb = sb * scale
            outR =  1.343578 * lr - 0.282180 * lg - 0.061399 * lb
            outG = -0.065297 * lr + 1.075788 * lg - 0.010490 * lb
            outB =  0.002822 * lr - 0.019598 * lg + 1.016777 * lb

        case .bt2020PQ:
            func pqLin(_ e: Float) -> Float {
                let p = pow(min(max(e, 0.0), 1.0), 1.0 / 78.84375)
                let num = max(p - 0.8359375, 0.0)
                let den = max(18.8515625 - 18.6875 * p, 1e-6)
                return pow(num / den, 1.0 / 0.1593017578125) * (10000.0 / sdrNits)
            }
            let lr = pqLin(r), lg = pqLin(g), lb = pqLin(b)
            outR =  1.343578 * lr - 0.282180 * lg - 0.061399 * lb
            outG = -0.065297 * lr + 1.075788 * lg - 0.010490 * lb
            outB =  0.002822 * lr - 0.019598 * lg + 1.016777 * lb

        case .bt2020Linear:
            let lr = inputIsLinear ? r : srgbToLinear(r)
            let lg = inputIsLinear ? g : srgbToLinear(g)
            let lb = inputIsLinear ? b : srgbToLinear(b)
            outR = ( 1.343578 * lr - 0.282180 * lg - 0.061399 * lb) * gain
            outG = (-0.065297 * lr + 1.075788 * lg - 0.010490 * lb) * gain
            outB = ( 0.002822 * lr - 0.019598 * lg + 1.016777 * lb) * gain

        case .displayP3:
            let lr: Float
            let lg: Float
            let lb: Float
            if inputIsLinear {
                lr = r; lg = g; lb = b
            } else if gain > 1.001 {
                lr = pow(max(r, 0.0), 2.2)
                lg = pow(max(g, 0.0), 2.2)
                lb = pow(max(b, 0.0), 2.2)
            } else {
                lr = srgbToLinear(r); lg = srgbToLinear(g); lb = srgbToLinear(b)
            }
            outR = lr * gain; outG = lg * gain; outB = lb * gain

        case .sRGB:
            let lr: Float
            let lg: Float
            let lb: Float
            if inputIsLinear {
                lr = r; lg = g; lb = b
            } else if gain > 1.001 {
                lr = pow(max(r, 0.0), 2.2)
                lg = pow(max(g, 0.0), 2.2)
                lb = pow(max(b, 0.0), 2.2)
            } else {
                lr = srgbToLinear(r); lg = srgbToLinear(g); lb = srgbToLinear(b)
            }
            outR = (0.822462 * lr + 0.177538 * lg) * gain
            outG = (0.033194 * lr + 0.966806 * lg) * gain
            outB = (0.017083 * lr + 0.072397 * lg + 0.910520 * lb) * gain
        }

        // Hue-preserving soft knee roll-off into [1.0, headroom], keeping SDR [0..1] untouched.
        let peak = max(outR, max(outG, outB))
        if headroom <= 1.001 {
            outR = min(outR, 1.0); outG = min(outG, 1.0); outB = min(outB, 1.0)
        } else if peak > 1.0 {
            let knee = max(1.0, headroom * 0.85)
            if peak > knee {
                let span = max(headroom - knee, 1e-4)
                let over = peak - knee
                let compressed = knee + span * (over / (over + span))
                let s = compressed / peak
                outR *= s; outG *= s; outB *= s
            }
        }
        return (outR, outG, outB)
    }

    private static func summarizeLuminances(
        _ lums: [Double],
        edrGain: Float,
        colorSpace: DisplayColorSpace
    ) -> LinearEDRMetrics {
        guard !lums.isEmpty else {
            return LinearEDRMetrics(
                edrGain: edrGain,
                colorSpace: colorSpace,
                maxLinearLuminance: 0,
                p99LinearLuminance: 0,
                p90LinearLuminance: 0,
                p50LinearLuminance: 0,
                pctPixelsAbove1_0: 0,
                sdrWhiteReference: 1.0
            )
        }
        let sorted = lums.sorted()
        let maxLum = sorted.last ?? 0.0
        let p99Idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.99))
        let p99Lum = sorted[p99Idx]
        let p90Idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.90))
        let p90Lum = sorted[p90Idx]
        let p50Idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.50))
        let p50Lum = sorted[p50Idx]
        var above1 = 0
        for v in sorted where v > 1.01 { above1 += 1 }
        let pctAbove = (Double(above1) / Double(sorted.count)) * 100.0
        // SDR white reference check: what does dimmed SDR white (r = edrGain^(-1/2.2)) map to?
        let sdrInput: Float = (edrGain > 1.001) ? pow(1.0 / edrGain, 1.0 / 2.2) : 1.0
        let (wr, wg, wb) = evalLinearDisplayP3RGB(
            r: sdrInput, g: sdrInput, b: sdrInput,
            inputIsLinear: false,
            colorSpace: (colorSpace == .displayP3 || colorSpace == .sRGB) ? colorSpace : .displayP3,
            edrGain: edrGain,
            maxEDRHeadroom: max(1.0, edrGain),
            sdrWhiteNits: 203.0
        )
        let sdrRef = Double(0.228975 * wr + 0.691739 * wg + 0.079287 * wb)
        return LinearEDRMetrics(
            edrGain: edrGain,
            colorSpace: colorSpace,
            maxLinearLuminance: maxLum,
            p99LinearLuminance: p99Lum,
            p90LinearLuminance: p90Lum,
            p50LinearLuminance: p50Lum,
            pctPixelsAbove1_0: pctAbove,
            sdrWhiteReference: sdrRef
        )
    }

    public static func evaluate(
        frame: DisplayFrame,
        maxEDRHeadroom: Float = 4.0,
        sdrWhiteNits: Float = 203.0
    ) -> LinearEDRMetrics {
        guard frame.width > 0, frame.height > 0 else {
            return summarizeLuminances([], edrGain: frame.edrGain, colorSpace: frame.colorSpace)
        }
        let stepX = max(1, frame.width / 160)
        let stepY = max(1, frame.height / 100)
        var lums: [Double] = []
        lums.reserveCapacity((frame.width / stepX + 1) * (frame.height / stepY + 1))

        let inputIsLinear = (frame.format == .rgba16Float)
        frame.pixels.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var y = 0
            while y < frame.height {
                let rowOff = y * frame.stride
                var x = 0
                while x < frame.width {
                    var r: Float = 0, g: Float = 0, b: Float = 0
                    switch frame.format {
                    case .rgba8888, .rgbx8888:
                        let o = rowOff + x * 4
                        r = Float(ptr[o]) / 255.0
                        g = Float(ptr[o + 1]) / 255.0
                        b = Float(ptr[o + 2]) / 255.0
                    case .bgra8888, .bgrx8888:
                        let o = rowOff + x * 4
                        b = Float(ptr[o]) / 255.0
                        g = Float(ptr[o + 1]) / 255.0
                        r = Float(ptr[o + 2]) / 255.0
                    case .rgba1010102:
                        let o = rowOff + x * 4
                        let px = UInt32(ptr[o]) | (UInt32(ptr[o + 1]) << 8)
                            | (UInt32(ptr[o + 2]) << 16) | (UInt32(ptr[o + 3]) << 24)
                        r = Float(px & 0x3FF) / 1023.0
                        g = Float((px >> 10) & 0x3FF) / 1023.0
                        b = Float((px >> 20) & 0x3FF) / 1023.0
                    case .rgba16Float:
                        let o = rowOff + x * 8
                        let rb = UInt16(ptr[o]) | (UInt16(ptr[o + 1]) << 8)
                        let gb = UInt16(ptr[o + 2]) | (UInt16(ptr[o + 3]) << 8)
                        let bb = UInt16(ptr[o + 4]) | (UInt16(ptr[o + 5]) << 8)
                        r = Float(Float16(bitPattern: rb))
                        g = Float(Float16(bitPattern: gb))
                        b = Float(Float16(bitPattern: bb))
                    case .rgb565:
                        let o = rowOff + x * 2
                        let px = UInt16(ptr[o]) | (UInt16(ptr[o + 1]) << 8)
                        r = Float((px >> 11) & 0x1F) / 31.0
                        g = Float((px >> 5) & 0x3F) / 63.0
                        b = Float(px & 0x1F) / 31.0
                    }
                    let (pr, pg, pb) = evalLinearDisplayP3RGB(
                        r: r, g: g, b: b,
                        inputIsLinear: inputIsLinear,
                        colorSpace: frame.colorSpace,
                        edrGain: frame.edrGain,
                        maxEDRHeadroom: maxEDRHeadroom,
                        sdrWhiteNits: sdrWhiteNits
                    )
                    lums.append(Double(0.228975 * pr + 0.691739 * pg + 0.079287 * pb))
                    x += stepX
                }
                y += stepY
            }
        }
        return summarizeLuminances(lums, edrGain: frame.edrGain, colorSpace: frame.colorSpace)
    }

    /// Evaluates post-shader linear Display-P3 EDR luminance directly from an unclamped zero-copy
    /// `MTLTexture` (preserving full 10-bit `rgb10a2Unorm` and unclamped `rgba16Float` values).
    public static func evaluate(
        texture: MTLTexture,
        edrGain: Float,
        colorSpace: DisplayColorSpace,
        maxEDRHeadroom: Float = 4.0,
        sdrWhiteNits: Float = 203.0
    ) -> LinearEDRMetrics? {
        let w = texture.width
        let h = texture.height
        guard w > 0, h > 0 else { return nil }
        let bpp: Int
        let displayFmt: DisplayPixelFormat
        switch texture.pixelFormat {
        case .rgba8Unorm: displayFmt = .rgba8888; bpp = 4
        case .bgra8Unorm: displayFmt = .bgra8888; bpp = 4
        case .rgb10a2Unorm: displayFmt = .rgba1010102; bpp = 4
        case .rgba16Float: displayFmt = .rgba16Float; bpp = 8
        default: return nil
        }

        let stride = w * bpp
        var bytes = Data(count: stride * h)
        if texture.storageMode == .shared {
            bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                texture.getBytes(base, bytesPerRow: stride, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
        } else {
            let dev = texture.device
            guard let queue = dev.makeCommandQueue(),
                  let staging = dev.makeBuffer(length: stride * h, options: .storageModeShared),
                  let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder()
            else { return nil }
            blit.copy(
                from: texture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: w, height: h, depth: 1),
                to: staging,
                destinationOffset: 0,
                destinationBytesPerRow: stride,
                destinationBytesPerImage: stride * h
            )
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            guard cb.status == .completed else { return nil }
            bytes = Data(bytes: staging.contents(), count: stride * h)
        }
        let encoded = DisplayWireProtocol.encodeEDRGain(edrGain, baseFlags: DisplayWireProtocol.encodeColorSpace(colorSpace, baseFlags: 0))
        let frame = DisplayFrame(
            seq: 0,
            width: w,
            height: h,
            stride: stride,
            format: displayFmt,
            flags: encoded.flags,
            edrGain: edrGain,
            pixels: bytes
        )
        return evaluate(frame: frame, maxEDRHeadroom: maxEDRHeadroom, sdrWhiteNits: sdrWhiteNits)
    }
}

public extension DisplayCursorUpdate {
    /// Wraps this cursor update's pixel bitmap as a `DisplayFrame` for PNG inspection or stats.
    func makeDisplayFrame() -> DisplayFrame? {
        guard hasPixels, width > 0, height > 0 else { return nil }
        return DisplayFrame(
            seq: 0,
            width: Int(width),
            height: Int(height),
            stride: Int(stride),
            format: format,
            flags: 0,
            edrGain: 1.0,
            pixels: pixels
        )
    }
}

public extension DisplayFrame {
    /// Returns a new RGBA8888 `DisplayFrame` with the active hardware cursor overlay alpha-blended
    /// at `(cursor.x, cursor.y)` using exact signed edge clipping and premultiplied/straight alpha.
    func compositing(cursor: DisplayCursorUpdate, cachedPixels: DisplayCursorUpdate? = nil) -> DisplayFrame {
        guard cursor.isVisible else { return self }
        let pixelSource = cursor.hasPixels ? cursor : cachedPixels
        guard let src = pixelSource, let cursorFrame = src.makeDisplayFrame() else { return self }

        var dstRGBA = toTightRGBA8888()
        let srcRGBA = cursorFrame.toTightRGBA8888()
        let dstW = width
        let dstH = height
        let srcW = cursorFrame.width
        let srcH = cursorFrame.height
        let originX = Int(cursor.x)
        let originY = Int(cursor.y)
        let premul = src.isPremultiplied

        let startY = max(0, originY)
        let endY = min(dstH, originY + srcH)
        let startX = max(0, originX)
        let endX = min(dstW, originX + srcW)
        guard startX < endX && startY < endY else { return self }

        dstRGBA.withUnsafeMutableBytes { dstRaw in
            srcRGBA.withUnsafeBytes { srcRaw in
                guard let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
                for y in startY..<endY {
                    let sy = y - originY
                    let dstRow = y * dstW * 4
                    let srcRow = sy * srcW * 4
                    for x in startX..<endX {
                        let sx = x - originX
                        let sOff = srcRow + sx * 4
                        let a = Int(srcPtr[sOff + 3])
                        if a == 0 { continue }
                        let dOff = dstRow + x * 4
                        if a == 255 {
                            dstPtr[dOff + 0] = srcPtr[sOff + 0]
                            dstPtr[dOff + 1] = srcPtr[sOff + 1]
                            dstPtr[dOff + 2] = srcPtr[sOff + 2]
                            dstPtr[dOff + 3] = 255
                        } else {
                            let invA = 255 - a
                            let sr = Int(srcPtr[sOff + 0])
                            let sg = Int(srcPtr[sOff + 1])
                            let sb = Int(srcPtr[sOff + 2])
                            let dr = Int(dstPtr[dOff + 0])
                            let dg = Int(dstPtr[dOff + 1])
                            let db = Int(dstPtr[dOff + 2])
                            if premul {
                                dstPtr[dOff + 0] = UInt8(min(255, sr + (dr * invA + 127) / 255))
                                dstPtr[dOff + 1] = UInt8(min(255, sg + (dg * invA + 127) / 255))
                                dstPtr[dOff + 2] = UInt8(min(255, sb + (db * invA + 127) / 255))
                            } else {
                                dstPtr[dOff + 0] = UInt8(min(255, (sr * a + dr * invA + 127) / 255))
                                dstPtr[dOff + 1] = UInt8(min(255, (sg * a + dg * invA + 127) / 255))
                                dstPtr[dOff + 2] = UInt8(min(255, (sb * a + db * invA + 127) / 255))
                            }
                            dstPtr[dOff + 3] = 255
                        }
                    }
                }
            }
        }
        return DisplayFrame(
            seq: seq,
            width: dstW,
            height: dstH,
            stride: dstW * 4,
            format: .rgba8888,
            flags: flags,
            edrGain: edrGain,
            pixels: dstRGBA
        )
    }
}

public enum DisplayImageError: Error, LocalizedError, Sendable {
    case cgImageCreationFailed
    case destinationCreationFailed(String)
    case pngFinalizeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cgImageCreationFailed:
            return "Failed to create CGImage from framebuffer"
        case .destinationCreationFailed(let path):
            return "Failed to open PNG destination at \(path)"
        case .pngFinalizeFailed(let path):
            return "Failed to encode PNG file at \(path)"
        }
    }
}
