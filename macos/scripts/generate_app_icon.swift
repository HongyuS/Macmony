#!/usr/bin/env swift
// Generates Macmony's minimalist macOS 27 AppIcon.icns reproducibly using
// CoreGraphics and ImageIO (zero external artwork or copyrighted assets).
//
// Design:
//   - Standard Apple continuous-corner squircle (824x824 centered in 1024x1024)
//     with soft neutral Dock drop shadow and whisper-thin specular edge rim.
//   - Calm obsidian-graphite substrate (#0F1117 -> #080A0F).
//   - Crisp silver-white geometric ring rising above a clean horizontal horizon
//     bar with a restrained cool-blue atmospheric underglow (#3B82F6 / #60A5FA).
//
// Usage:
//   swift macos/scripts/generate_app_icon.swift \
//     [--out path/to/AppIcon.icns] \
//     [--preview path/to/preview.png] \
//     [--contact-sheet path/to/contact-sheet.png]

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CLIOptions {
    var outputPath: String
    var previewPath: String?
    var contactSheetPath: String?
}

func parseArgs() -> CLIOptions {
    let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let macosDir = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    var outPath = macosDir
        .appendingPathComponent("Sources/MacmonyApp/Resources/AppIcon.icns")
        .path
    var previewPath: String?
    var contactSheetPath: String?

    var i = 1
    let args = CommandLine.arguments
    while i < args.count {
        switch args[i] {
        case "--out", "-o":
            guard i + 1 < args.count else {
                fputs("Missing value for \(args[i])\n", stderr)
                exit(2)
            }
            outPath = args[i + 1]
            i += 2
        case "--preview":
            guard i + 1 < args.count else {
                fputs("Missing value for \(args[i])\n", stderr)
                exit(2)
            }
            previewPath = args[i + 1]
            i += 2
        case "--contact-sheet":
            guard i + 1 < args.count else {
                fputs("Missing value for \(args[i])\n", stderr)
                exit(2)
            }
            contactSheetPath = args[i + 1]
            i += 2
        case "-h", "--help":
            print("Usage: generate_app_icon.swift [--out path/to/AppIcon.icns] [--preview path/to/preview.png] [--contact-sheet path/to/sheet.png]")
            exit(0)
        default:
            fputs("Unknown argument: \(args[i])\n", stderr)
            exit(2)
        }
    }
    return CLIOptions(outputPath: outPath, previewPath: previewPath, contactSheetPath: contactSheetPath)
}

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}

func makeBitmapContext(width: Int, height: Int) -> CGContext {
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fputs("Failed to allocate sRGB bitmap context for \(width)x\(height)\n", stderr)
        exit(1)
    }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    return ctx
}

func encodePNG(_ image: CGImage) -> Data {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
        data,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        fputs("Failed to create PNG encoder\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        fputs("Failed to finalize PNG encoding\n", stderr)
        exit(1)
    }
    return data as Data
}

/// Builds an authentic macOS continuous-corner squircle (flat edges with smooth
/// G2 continuous corner transitions matching Apple's macOS icon silhouette).
func macOSIconSquirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    let maxR = min(rect.width, rect.height) * 0.5
    let radius = min(r, maxR)
    let p = min(radius * 1.52866483, maxR)

    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY

    // Normalized cubic Bezier offsets derived from Apple's continuous rounded-rect curve.
    let a = radius * 1.08849323
    let b = radius * 0.86840686
    let c = radius * 0.66993427
    let d = radius * 0.37282392
    let e = radius * 0.16906013
    let f = radius * 0.07491176

    let path = CGMutablePath()
    path.move(to: CGPoint(x: minX + p, y: maxY))

    // Top edge -> Top-right corner
    path.addLine(to: CGPoint(x: maxX - p, y: maxY))
    path.addCurve(
        to: CGPoint(x: maxX - c, y: maxY - f),
        control1: CGPoint(x: maxX - a, y: maxY),
        control2: CGPoint(x: maxX - b, y: maxY)
    )
    path.addCurve(
        to: CGPoint(x: maxX - f, y: maxY - c),
        control1: CGPoint(x: maxX - d, y: maxY - e),
        control2: CGPoint(x: maxX - e, y: maxY - d)
    )
    path.addCurve(
        to: CGPoint(x: maxX, y: maxY - p),
        control1: CGPoint(x: maxX, y: maxY - b),
        control2: CGPoint(x: maxX, y: maxY - a)
    )

    // Right edge -> Bottom-right corner
    path.addLine(to: CGPoint(x: maxX, y: minY + p))
    path.addCurve(
        to: CGPoint(x: maxX - f, y: minY + c),
        control1: CGPoint(x: maxX, y: minY + a),
        control2: CGPoint(x: maxX, y: minY + b)
    )
    path.addCurve(
        to: CGPoint(x: maxX - c, y: minY + f),
        control1: CGPoint(x: maxX - e, y: minY + d),
        control2: CGPoint(x: maxX - d, y: minY + e)
    )
    path.addCurve(
        to: CGPoint(x: maxX - p, y: minY),
        control1: CGPoint(x: maxX - b, y: minY),
        control2: CGPoint(x: maxX - a, y: minY)
    )

    // Bottom edge -> Bottom-left corner
    path.addLine(to: CGPoint(x: minX + p, y: minY))
    path.addCurve(
        to: CGPoint(x: minX + c, y: minY + f),
        control1: CGPoint(x: minX + a, y: minY),
        control2: CGPoint(x: minX + b, y: minY)
    )
    path.addCurve(
        to: CGPoint(x: minX + f, y: minY + c),
        control1: CGPoint(x: minX + d, y: minY + e),
        control2: CGPoint(x: minX + e, y: minY + d)
    )
    path.addCurve(
        to: CGPoint(x: minX, y: minY + p),
        control1: CGPoint(x: minX, y: minY + b),
        control2: CGPoint(x: minX, y: minY + a)
    )

    // Left edge -> Top-left corner
    path.addLine(to: CGPoint(x: minX, y: maxY - p))
    path.addCurve(
        to: CGPoint(x: minX + f, y: maxY - c),
        control1: CGPoint(x: minX, y: maxY - a),
        control2: CGPoint(x: minX, y: maxY - b)
    )
    path.addCurve(
        to: CGPoint(x: minX + c, y: maxY - f),
        control1: CGPoint(x: minX + e, y: maxY - d),
        control2: CGPoint(x: minX + d, y: maxY - e)
    )
    path.addCurve(
        to: CGPoint(x: minX + p, y: maxY),
        control1: CGPoint(x: minX + b, y: maxY),
        control2: CGPoint(x: minX + a, y: maxY)
    )

    path.closeSubpath()
    return path
}

func renderIconImage(pixelSize: Int) -> CGImage {
    let ctx = makeBitmapContext(width: pixelSize, height: pixelSize)

    // Canonical 1024x1024 macOS icon coordinate grid (origin bottom-left).
    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)
    ctx.clear(CGRect(x: 0, y: 0, width: 1024, height: 1024))

    // Standard Apple macOS icon silhouette: 824x824 centered inside 1024x1024 (~10% margin).
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let outerSquircle = macOSIconSquirclePath(in: bodyRect, cornerRadius: 185.4)

    // 1. Soft, neutral macOS Dock drop shadow behind the squircle.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14 * scale),
        blur: 28 * scale,
        color: color(0.0, 0.0, 0.0, 0.36)
    )
    ctx.addPath(outerSquircle)
    ctx.setFillColor(color(0.031, 0.039, 0.059, 1.0)) // #080A0F
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip inside the outer squircle.
    ctx.saveGState()
    ctx.addPath(outerSquircle)
    ctx.clip()

    // 2a. Deep, calm obsidian-graphite substrate (#0F1117 top -> #080A0F bottom).
    let bgGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.0588, 0.0667, 0.0902, 1.0), // #0F1117
            color(0.0431, 0.0510, 0.0745, 1.0), // #0B0D13
            color(0.0314, 0.0392, 0.0588, 1.0), // #080A0F
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 2b. Barely-there overhead studio ambient lift for tactile dark-metal depth.
    let topLift = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.88, 0.92, 1.00, 0.045),
            color(0.80, 0.88, 1.00, 0.000),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 910)
    ctx.scaleBy(x: 1.38, y: 0.68)
    ctx.drawRadialGradient(
        topLift,
        startCenter: .zero,
        startRadius: 0,
        endCenter: .zero,
        endRadius: 430,
        options: []
    )
    ctx.restoreGState()

    // 2c. Restrained cool-blue atmospheric horizon underglow beneath the lower arc.
    let wideHorizonGlow = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.2314, 0.5098, 0.9647, 0.16),  // #3B82F6 restrained mist
            color(0.2314, 0.5098, 0.9647, 0.055),
            color(0.1451, 0.3882, 0.9216, 0.00),
        ] as CFArray,
        locations: [0.0, 0.48, 1.0]
    )!
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 316)
    ctx.scaleBy(x: 1.60, y: 0.66)
    ctx.drawRadialGradient(
        wideHorizonGlow,
        startCenter: .zero,
        startRadius: 0,
        endCenter: .zero,
        endRadius: 270,
        options: []
    )
    ctx.restoreGState()

    let tightHorizonGlow = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.3765, 0.6471, 0.9804, 0.21),  // #60A5FA soft horizon core
            color(0.2314, 0.5098, 0.9647, 0.065),
            color(0.2314, 0.5098, 0.9647, 0.00),
        ] as CFArray,
        locations: [0.0, 0.50, 1.0]
    )!
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 300)
    ctx.scaleBy(x: 1.65, y: 0.42)
    ctx.drawRadialGradient(
        tightHorizonGlow,
        startCenter: .zero,
        startRadius: 0,
        endCenter: .zero,
        endRadius: 175,
        options: []
    )
    ctx.restoreGState()

    // 3. Optically balanced geometric ring ("O") rising above the horizon.
    // Subtle micro-size optical tuning preserves stroke crispness & gap at 16px and 32px.
    let ringCenterY: CGFloat = pixelSize <= 16 ? 574.0 : (pixelSize <= 32 ? 566.0 : 558.0)
    let ringCenter = CGPoint(x: 512.0, y: ringCenterY)
    let ringRadius: CGFloat = 170.0
    let ringStroke: CGFloat = pixelSize <= 16 ? 80.0 : (pixelSize <= 32 ? 70.0 : 64.0)

    let ringCircle = CGMutablePath()
    ringCircle.addArc(
        center: ringCenter,
        radius: ringRadius,
        startAngle: 0,
        endAngle: .pi * 2,
        clockwise: false
    )
    let ringPath = ringCircle.copy(
        strokingWithWidth: ringStroke,
        lineCap: .butt,
        lineJoin: .round,
        miterLimit: 4.0
    )

    // Subtle elevation shadow separating the ring cleanly from the obsidian field.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -8 * scale),
        blur: 18 * scale,
        color: color(0.0, 0.0, 0.0, 0.52)
    )
    ctx.addPath(ringPath)
    ctx.setFillColor(color(0.95, 0.97, 1.0, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp silver-white sculptural vertical sheen on the ring.
    ctx.saveGState()
    ctx.addPath(ringPath)
    ctx.clip()
    let ringGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.000, 1.000, 1.000, 1.0), // pure white crown
            color(0.956, 0.968, 0.986, 1.0), // clean silver mid
            color(0.858, 0.898, 0.958, 1.0), // subtle cool-silver reflection at lower arc
        ] as CFArray,
        locations: [0.0, 0.58, 1.0]
    )!
    ctx.drawLinearGradient(
        ringGrad,
        start: CGPoint(x: 512, y: ringCenter.y + ringRadius + ringStroke * 0.5),
        end: CGPoint(x: 512, y: ringCenter.y - ringRadius - ringStroke * 0.5),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 4. Clean horizontal horizon bar beneath the lower arc.
    let barWidth: CGFloat = 356.0
    let barHeight: CGFloat = pixelSize <= 16 ? 56.0 : (pixelSize <= 32 ? 40.0 : 32.0)
    let barCenterY: CGFloat = pixelSize <= 16 ? 276.0 : (pixelSize <= 32 ? 286.0 : 294.0)
    let barRect = CGRect(
        x: 512.0 - barWidth * 0.5,
        y: barCenterY - barHeight * 0.5,
        width: barWidth,
        height: barHeight
    )
    let barPath = CGPath(
        roundedRect: barRect,
        cornerWidth: barHeight * 0.5,
        cornerHeight: barHeight * 0.5,
        transform: nil
    )

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -5 * scale),
        blur: 14 * scale,
        color: color(0.0, 0.0, 0.0, 0.44)
    )
    ctx.addPath(barPath)
    ctx.setFillColor(color(0.90, 0.94, 0.99, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(barPath)
    ctx.clip()
    let barGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.945, 0.964, 0.992, 1.0),
            color(0.840, 0.888, 0.960, 1.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        barGrad,
        start: CGPoint(x: 512, y: barRect.maxY),
        end: CGPoint(x: 512, y: barRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // 5. Whisper-thin specular rim hugging the outer squircle edge so the dark tile
    //    stays crisp on both light and dark macOS wallpapers without double borders.
    let rimStroke = max(2.4, 1.0 / scale)
    let rimInset = bodyRect.insetBy(dx: rimStroke * 0.5, dy: rimStroke * 0.5)
    let rimPath = macOSIconSquirclePath(in: rimInset, cornerRadius: 185.4 - rimStroke * 0.5)
    ctx.saveGState()
    ctx.addPath(rimPath)
    ctx.setLineWidth(rimStroke)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.00, 1.00, 1.00, 0.26), // delicate top-edge catchlight
            color(0.84, 0.90, 0.98, 0.10), // subtle side definition
            color(0.60, 0.72, 0.90, 0.11), // gentle bottom edge bounce
        ] as CFArray,
        locations: [0.0, 0.42, 1.0]
    )!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState() // end outer squircle clip

    guard let image = ctx.makeImage() else {
        fputs("Failed to snapshot rendered icon for size \(pixelSize)\n", stderr)
        exit(1)
    }
    return image
}

func renderContactSheet() -> Data {
    // 512px, 128px, 32px, and 16px side-by-side on both light and dark macOS desktop backdrops.
    let width = 1040
    let rowHeight = 600
    let height = rowHeight * 2
    let ctx = makeBitmapContext(width: width, height: height)

    let img512 = renderIconImage(pixelSize: 512)
    let img128 = renderIconImage(pixelSize: 128)
    let img32 = renderIconImage(pixelSize: 32)
    let img16 = renderIconImage(pixelSize: 16)

    // Top row: Light macOS desktop backdrop (#ECEEF2)
    ctx.setFillColor(color(0.925, 0.933, 0.949, 1.0))
    ctx.fill(CGRect(x: 0, y: rowHeight, width: width, height: rowHeight))

    // Bottom row: Dark macOS desktop backdrop (#14161B)
    ctx.setFillColor(color(0.078, 0.086, 0.106, 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: rowHeight))

    for row in [0, 1] {
        let baseY = CGFloat(row * rowHeight)
        let midY = baseY + CGFloat(rowHeight) * 0.5
        ctx.draw(img512, in: CGRect(x: 52, y: midY - 256, width: 512, height: 512))
        ctx.draw(img128, in: CGRect(x: 624, y: midY - 64, width: 128, height: 128))
        ctx.draw(img32, in: CGRect(x: 816, y: midY - 16, width: 32, height: 32))
        ctx.draw(img16, in: CGRect(x: 904, y: midY - 8, width: 16, height: 16))
    }

    guard let sheet = ctx.makeImage() else {
        fputs("Failed to snapshot contact sheet\n", stderr)
        exit(1)
    }
    return encodePNG(sheet)
}

let opts = parseArgs()
let fm = FileManager.default
let tmpBase = fm.temporaryDirectory.appendingPathComponent("macmony-icon-\(UUID().uuidString)")
let iconsetDir = tmpBase.appendingPathComponent("AppIcon.iconset")

do {
    try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
} catch {
    fputs("Failed to create temp iconset directory: \(error)\n", stderr)
    exit(1)
}
defer {
    try? fm.removeItem(at: tmpBase)
}

let specs: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

var previewData: Data?
for spec in specs {
    let image = renderIconImage(pixelSize: spec.px)
    let data = encodePNG(image)
    let dest = iconsetDir.appendingPathComponent(spec.name)
    do {
        try data.write(to: dest)
    } catch {
        fputs("Failed to write \(spec.name): \(error)\n", stderr)
        exit(1)
    }
    if spec.px == 1024 {
        previewData = data
    }
}

let outURL = URL(fileURLWithPath: opts.outputPath)
do {
    try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
} catch {
    fputs("Failed to create output parent directory: \(error)\n", stderr)
    exit(1)
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", outURL.path]
do {
    try proc.run()
    proc.waitUntilExit()
} catch {
    fputs("Failed to launch iconutil: \(error)\n", stderr)
    exit(1)
}
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}

if let previewPath = opts.previewPath, let previewData {
    do {
        let previewURL = URL(fileURLWithPath: previewPath)
        try fm.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try previewData.write(to: previewURL)
    } catch {
        fputs("Failed to write preview PNG: \(error)\n", stderr)
        exit(1)
    }
}

if let contactSheetPath = opts.contactSheetPath {
    do {
        let sheetURL = URL(fileURLWithPath: contactSheetPath)
        try fm.createDirectory(at: sheetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try renderContactSheet().write(to: sheetURL)
    } catch {
        fputs("Failed to write contact sheet PNG: \(error)\n", stderr)
        exit(1)
    }
}

print("Generated \(outURL.path)")
