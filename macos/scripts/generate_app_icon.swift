#!/usr/bin/env swift
// Generates Macmony's native macOS 27 Liquid Glass AppIcon.icns reproducibly
// using CoreGraphics and AppKit (no external artwork or copyrighted assets).
//
// Usage:
//   swift macos/scripts/generate_app_icon.swift [--out path/to/AppIcon.icns] [--preview path/to/preview.png]

import AppKit
import CoreGraphics
import Foundation

struct CLIOptions {
    var outputPath: String
    var previewPath: String?
}

func parseArgs() -> CLIOptions {
    let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let macosDir = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    var outPath = macosDir
        .appendingPathComponent("Sources/MacmonyApp/Resources/AppIcon.icns")
        .path
    var previewPath: String?

    var i = 1
    let args = CommandLine.arguments
    while i < args.count {
        switch args[i] {
        case "--out", "-o":
            if i + 1 < args.count {
                outPath = args[i + 1]
                i += 2
            } else {
                fputs("Missing value for \(args[i])\n", stderr)
                exit(2)
            }
        case "--preview":
            if i + 1 < args.count {
                previewPath = args[i + 1]
                i += 2
            } else {
                fputs("Missing value for \(args[i])\n", stderr)
                exit(2)
            }
        case "-h", "--help":
            print("Usage: generate_app_icon.swift [--out path/to/AppIcon.icns] [--preview path/to/preview.png]")
            exit(0)
        default:
            fputs("Unknown argument: \(args[i])\n", stderr)
            exit(2)
        }
    }
    return CLIOptions(outputPath: outPath, previewPath: previewPath)
}

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}

/// Builds an authentic macOS continuous-corner squircle (flat edges with smooth
/// G2 continuous corner transitions matching Apple's macOS icon silhouette).
func macOSIconSquirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    // Apple's continuous rounded rectangle uses a ~1.528665 corner span multiplier
    // with three cubic Bezier segments per corner (exact Sketch/Apple HIG coefficients).
    let maxR = min(rect.width, rect.height) * 0.5
    let radius = min(r, maxR)
    let p = min(radius * 1.52866483, maxR)

    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY

    // Normalized control offsets along corner span (derived from Apple continuous curve).
    let a = radius * 1.08849323
    let b = radius * 0.86840686
    let c = radius * 0.66993427
    let d = radius * 0.37282392
    let e = radius * 0.16906013
    let f = radius * 0.07491176

    let path = CGMutablePath()
    // Start on top edge after top-left corner, trace clockwise (y-up CoreGraphics coords).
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

/// Builds a clean, non-self-intersecting rounded ribbon outline from ordered waypoints.
func cleanRibbonPath(points: [CGPoint], width: CGFloat) -> CGPath {
    let line = CGMutablePath()
    guard let first = points.first else { return line }
    line.move(to: first)
    for pt in points.dropFirst() {
        line.addLine(to: pt)
    }
    let rawOutline = line.copy(
        strokingWithWidth: width,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4.0
    )
    // Normalize using non-zero winding rule to eliminate internal self-intersection seams.
    return rawOutline.normalized(using: .winding)
}

func renderIcon(pixelSize: Int) -> Data {
    let width = pixelSize
    let height = pixelSize
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        fputs("Failed to allocate bitmap context for size \(pixelSize)\n", stderr)
        exit(1)
    }

    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Canonical 1024x1024 macOS icon coordinate grid (origin bottom-left).
    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)
    ctx.clear(CGRect(x: 0, y: 0, width: 1024, height: 1024))

    // Standard macOS icon body: 824x824 centered inside 1024x1024 with continuous radius 185.4.
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let outerSquircle = macOSIconSquirclePath(in: bodyRect, cornerRadius: 185.4)

    // 1. Soft Dock drop shadow behind the squircle.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -16 * scale),
        blur: 30 * scale,
        color: color(0.02, 0.04, 0.14, 0.40)
    )
    ctx.addPath(outerSquircle)
    ctx.setFillColor(color(0.04, 0.09, 0.22, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip inside the squircle for layered Liquid Glass surfaces.
    ctx.saveGState()
    ctx.addPath(outerSquircle)
    ctx.clip()

    // 2a. Deep obsidian-cobalt-sapphire substrate gradient.
    let bgGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.032, 0.068, 0.175, 1.0), // midnight obsidian-navy (bottom-left)
            color(0.058, 0.145, 0.365, 1.0), // deep cobalt (center)
            color(0.095, 0.265, 0.590, 1.0), // luminous sapphire (top-right)
        ] as CFArray,
        locations: [0.0, 0.50, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: 110, y: 110),
        end: CGPoint(x: 910, y: 920),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // 2b. Liquid Glass ambient cyan refraction (upper-left) & indigo-violet glow (lower-right).
    let cyanGlow = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.20, 0.80, 1.00, 0.48),
            color(0.14, 0.56, 0.96, 0.18),
            color(0.08, 0.30, 0.78, 0.0),
        ] as CFArray,
        locations: [0.0, 0.46, 1.0]
    )!
    ctx.drawRadialGradient(
        cyanGlow,
        startCenter: CGPoint(x: 255, y: 800),
        startRadius: 0,
        endCenter: CGPoint(x: 295, y: 745),
        endRadius: 560,
        options: []
    )

    let violetGlow = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.54, 0.34, 0.98, 0.44),
            color(0.36, 0.22, 0.86, 0.16),
            color(0.18, 0.12, 0.54, 0.0),
        ] as CFArray,
        locations: [0.0, 0.48, 1.0]
    )!
    ctx.drawRadialGradient(
        violetGlow,
        startCenter: CGPoint(x: 800, y: 225),
        startRadius: 0,
        endCenter: CGPoint(x: 745, y: 280),
        endRadius: 520,
        options: []
    )

    // 2c. Subtle translucent inner glass pane (macOS 27 Liquid Glass depth layer).
    let innerTileRect = CGRect(x: 158, y: 158, width: 708, height: 708)
    let innerTile = macOSIconSquirclePath(in: innerTileRect, cornerRadius: 152.0)
    ctx.saveGState()
    ctx.addPath(innerTile)
    ctx.clip()
    let tileFill = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.0, 1.0, 1.0, 0.12),
            color(0.76, 0.90, 1.0, 0.04),
            color(0.03, 0.08, 0.22, 0.20),
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        tileFill,
        start: CGPoint(x: 512, y: 866),
        end: CGPoint(x: 512, y: 158),
        options: []
    )
    ctx.restoreGState()

    // Soft glass hairline bevel around the inner pane.
    ctx.saveGState()
    ctx.addPath(innerTile)
    ctx.setLineWidth(2.5)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let tileRimGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.0, 1.0, 1.0, 0.34),
            color(0.75, 0.90, 1.0, 0.12),
            color(0.55, 0.65, 1.0, 0.18),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        tileRimGrad,
        start: CGPoint(x: 512, y: 866),
        end: CGPoint(x: 512, y: 158),
        options: []
    )
    ctx.restoreGState()

    // 2d. Soft luminous center aura behind the emblem.
    let centerHalo = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.38, 0.84, 1.0, 0.28),
            color(0.30, 0.54, 0.98, 0.10),
            color(0.14, 0.22, 0.66, 0.0),
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawRadialGradient(
        centerHalo,
        startCenter: CGPoint(x: 512, y: 500),
        startRadius: 0,
        endCenter: CGPoint(x: 512, y: 500),
        endRadius: 340,
        options: []
    )

    // 3. Sculptural Interlocking Crystalline "M" Emblem
    //    Two clean normalized glass ribbons bridging cleanly at the center valley.
    let strokeW: CGFloat = 98.0
    let leftBase = CGPoint(x: 292, y: 318)
    let leftTop = CGPoint(x: 292, y: 702)
    let centerValley = CGPoint(x: 512, y: 468)
    let rightTop = CGPoint(x: 732, y: 702)
    let rightBase = CGPoint(x: 732, y: 318)

    let rightRibbon = cleanRibbonPath(points: [centerValley, rightTop, rightBase], width: strokeW)
    let leftRibbon = cleanRibbonPath(points: [leftBase, leftTop, centerValley], width: strokeW)

    // 3a. Right wing (periwinkle-pearl glass ribbon).
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18 * scale),
        blur: 30 * scale,
        color: color(0.02, 0.05, 0.18, 0.50)
    )
    ctx.addPath(rightRibbon)
    ctx.setFillColor(color(0.75, 0.80, 1.0, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(rightRibbon)
    ctx.clip()
    let rightGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(0.96, 0.97, 1.0, 0.99), // crisp pearl top
            color(0.76, 0.80, 1.0, 0.97), // cool periwinkle mid
            color(0.56, 0.54, 0.99, 0.98), // luminous indigo-violet base
        ] as CFArray,
        locations: [0.0, 0.50, 1.0]
    )!
    ctx.drawLinearGradient(
        rightGrad,
        start: CGPoint(x: 700, y: 752),
        end: CGPoint(x: 640, y: 268),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // Inner top-lit specular sheen along right ribbon silhouette.
    ctx.addPath(rightRibbon)
    ctx.setLineWidth(6.0)
    ctx.setStrokeColor(color(1.0, 1.0, 1.0, 0.45))
    ctx.strokePath()
    ctx.restoreGState()

    // 3b. Left wing (crystalline cyan-white glass ribbon overlapping cleanly over the center joint).
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 10 * scale, height: -18 * scale),
        blur: 30 * scale,
        color: color(0.02, 0.06, 0.22, 0.56)
    )
    ctx.addPath(leftRibbon)
    ctx.setFillColor(color(0.88, 0.98, 1.0, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(leftRibbon)
    ctx.clip()
    let leftGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.0, 1.0, 1.0, 1.0),     // crystalline white top
            color(0.74, 0.95, 1.0, 0.99),  // glacial cyan mid
            color(0.28, 0.78, 1.0, 0.99),  // vivid sky-cyan base
        ] as CFArray,
        locations: [0.0, 0.48, 1.0]
    )!
    ctx.drawLinearGradient(
        leftGrad,
        start: CGPoint(x: 300, y: 752),
        end: CGPoint(x: 420, y: 268),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // Inner specular highlight along left ribbon silhouette.
    ctx.addPath(leftRibbon)
    ctx.setLineWidth(7.0)
    ctx.setStrokeColor(color(1.0, 1.0, 1.0, 0.65))
    ctx.strokePath()
    ctx.restoreGState()

    // 3c. Luminous jewel accent dot centered beneath the valley for balanced symmetry.
    let accentRect = CGRect(x: 484, y: 296, width: 56, height: 56)
    let accentPath = CGPath(ellipseIn: accentRect, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -6 * scale),
        blur: 20 * scale,
        color: color(0.32, 0.84, 1.0, 0.65)
    )
    ctx.addPath(accentPath)
    ctx.setFillColor(color(0.65, 0.92, 1.0, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(accentPath)
    ctx.clip()
    let accentGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.0, 1.0, 1.0, 1.0),
            color(0.45, 0.88, 1.0, 0.98),
            color(0.55, 0.58, 0.99, 0.96),
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        accentGrad,
        start: CGPoint(x: 492, y: 352),
        end: CGPoint(x: 534, y: 296),
        options: []
    )
    ctx.restoreGState()

    // 4. Liquid Glass upper meniscus reflection sweep.
    ctx.saveGState()
    let glossRect = CGRect(x: 24, y: 548, width: 976, height: 496)
    ctx.addEllipse(in: glossRect)
    ctx.clip()
    let glossGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.0, 1.0, 1.0, 0.16),
            color(0.85, 0.95, 1.0, 0.04),
            color(1.0, 1.0, 1.0, 0.0),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        glossGrad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 556),
        options: []
    )
    ctx.restoreGState()

    // 5. Outer Liquid Glass specular rim highlight inside the squircle edge.
    let rimInsetRect = bodyRect.insetBy(dx: 3.0, dy: 3.0)
    let rimPath = macOSIconSquirclePath(in: rimInsetRect, cornerRadius: 182.4)
    ctx.saveGState()
    ctx.addPath(rimPath)
    ctx.setLineWidth(6.0)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            color(1.0, 1.0, 1.0, 0.68),
            color(0.68, 0.88, 1.0, 0.24),
            color(0.48, 0.56, 0.98, 0.30),
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState() // end outer squircle clip

    guard let png = rep.representation(using: .png, properties: [:]) else {
        fputs("Failed to encode PNG for size \(pixelSize)\n", stderr)
        exit(1)
    }
    return png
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
    let data = renderIcon(pixelSize: spec.px)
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

print("Generated \(outURL.path)")
