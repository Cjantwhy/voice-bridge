#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders crisp 1024x1024 iOS (full-bleed) and macOS (squircle-padded) icons
// matching Resources/AppIcon.svg geometry.

func drawArtwork(in ctx: CGContext, size: CGFloat, macSquircle: Bool) {
    ctx.saveGState()

    // Flip to top-left origin coordinate system matching SVG 1024x1024
    ctx.translateBy(x: 0, y: size)
    ctx.scaleBy(x: size / 1024.0, y: -(size / 1024.0))

    if macSquircle {
        // Apple macOS icon grid: ~824x824 squircle centered in 1024x1024 with soft drop shadow
        let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
        let squirclePath = CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -18),
            blur: 28,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36)
        )
        ctx.addPath(squirclePath)
        ctx.setFillColor(CGColor(red: 0.08, green: 0.12, blue: 0.27, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(squirclePath)
        ctx.clip()
    }

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Diagonal background gradient (#141E46 -> #1E5EFF -> #1CC5DC)
    let bgColors = [
        CGColor(red: 0x14 / 255.0, green: 0x1E / 255.0, blue: 0x46 / 255.0, alpha: 1.0),
        CGColor(red: 0x1E / 255.0, green: 0x5E / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
        CGColor(red: 0x1C / 255.0, green: 0xC5 / 255.0, blue: 0xDC / 255.0, alpha: 1.0)
    ] as CFArray
    let bgLocations: [CGFloat] = [0.0, 0.52, 1.0]
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: bgLocations) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 1024, y: 1024),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Center radial glow
    let glowColors = [
        CGColor(red: 0x66 / 255.0, green: 0xF0 / 255.0, blue: 0xFF / 255.0, alpha: 0.32),
        CGColor(red: 0x1E / 255.0, green: 0x5E / 255.0, blue: 0xFF / 255.0, alpha: 0.0)
    ] as CFArray
    if let glowGrad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: 512, y: 450)
        ctx.drawRadialGradient(glowGrad, startCenter: center, startRadius: 0, endCenter: center, endRadius: 460, options: [])
    }

    // Subtle scale tweak inside macOS squircle so padding matches Apple HIG
    if macSquircle {
        ctx.translateBy(x: 512, y: 512)
        ctx.scaleBy(x: 0.86, y: 0.86)
        ctx.translateBy(x: -512, y: -512)
    }

    let shadowColor = CGColor(red: 0x07 / 255.0, green: 0x12 / 255.0, blue: 0x30 / 255.0, alpha: 0.35)

    // Helper for symmetric arcs
    func drawArc(centerX: CGFloat, centerY: CGFloat, radius: CGFloat, startDeg: CGFloat, endDeg: CGFloat, color: CGColor, width: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 18, color: shadowColor)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.addArc(
            center: CGPoint(x: centerX, y: centerY),
            radius: radius,
            startAngle: startDeg * .pi / 180.0,
            endAngle: endDeg * .pi / 180.0,
            clockwise: false
        )
        ctx.strokePath()
        ctx.restoreGState()
    }

    let innerArcColor = CGColor(red: 0xA6 / 255.0, green: 0xF6 / 255.0, blue: 1.0, alpha: 0.88)
    let outerArcColor = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.45)

    // Left & Right inner arcs
    drawArc(centerX: 512, centerY: 440, radius: 215, startDeg: 146, endDeg: 214, color: innerArcColor, width: 26)
    drawArc(centerX: 512, centerY: 440, radius: 215, startDeg: -34, endDeg: 34, color: innerArcColor, width: 26)

    // Left & Right outer arcs
    drawArc(centerX: 512, centerY: 440, radius: 315, startDeg: 142, endDeg: 218, color: outerArcColor, width: 24)
    drawArc(centerX: 512, centerY: 440, radius: 315, startDeg: -38, endDeg: 38, color: outerArcColor, width: 24)

    // Microphone capsule with gradient fill & shadow
    let capsuleRect = CGRect(x: 424, y: 218, width: 176, height: 316)
    let capsulePath = CGPath(roundedRect: capsuleRect, cornerWidth: 88, cornerHeight: 88, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 20, color: shadowColor)
    ctx.addPath(capsulePath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(capsulePath)
    ctx.clip()
    let micColors = [
        CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        CGColor(red: 0xE2 / 255.0, green: 0xF1 / 255.0, blue: 1.0, alpha: 1.0)
    ] as CFArray
    if let micGrad = CGGradient(colorsSpace: colorSpace, colors: micColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(micGrad, start: CGPoint(x: 512, y: 218), end: CGPoint(x: 512, y: 534), options: [])
    }

    // Subtle grille bars inside capsule
    let barColor = CGColor(red: 0x1E / 255.0, green: 0x5E / 255.0, blue: 1.0, alpha: 0.22)
    ctx.setFillColor(barColor)
    for y in [302, 346, 390] {
        let bar = CGRect(x: 466, y: CGFloat(y), width: 92, height: 14)
        ctx.addPath(CGPath(roundedRect: bar, cornerWidth: 7, cornerHeight: 7, transform: nil))
        ctx.fillPath()
    }
    ctx.restoreGState()

    // Cradle U-arm, stem, and base
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 20, color: shadowColor)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.setLineWidth(34)
    ctx.setLineCap(.round)

    // U-arm (bottom half of circle centered at (512, 440), radius 146)
    ctx.addArc(
        center: CGPoint(x: 512, y: 440),
        radius: 146,
        startAngle: 0,
        endAngle: .pi,
        clockwise: false
    )
    ctx.strokePath()

    // Stem
    ctx.move(to: CGPoint(x: 512, y: 586))
    ctx.addLine(to: CGPoint(x: 512, y: 722))
    ctx.strokePath()

    // Base
    ctx.move(to: CGPoint(x: 408, y: 734))
    ctx.addLine(to: CGPoint(x: 616, y: 734))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()
}

func renderPNG(to path: String, size: Int, macSquircle: Bool) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create CGContext")
    }

    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    drawArtwork(in: ctx, size: CGFloat(size), macSquircle: macSquircle)

    guard let image = ctx.makeImage() else {
        fatalError("Failed to make CGImage")
    }

    let rep = NSBitmapImageRep(cgImage: image)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    try pngData.write(to: URL(fileURLWithPath: path))
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iosIconPath = root.appendingPathComponent("iOSApp/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png").path
let macIconBase = root.appendingPathComponent("MacApp/Assets.xcassets/AppIcon.appiconset")

try FileManager.default.createDirectory(atPath: (iosIconPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
try FileManager.default.createDirectory(atPath: macIconBase.path, withIntermediateDirectories: true)

try renderPNG(to: iosIconPath, size: 1024, macSquircle: false)
for size in [16, 32, 64, 128, 256, 512, 1024] {
    let out = macIconBase.appendingPathComponent("icon_\(size)x\(size).png").path
    try renderPNG(to: out, size: size, macSquircle: true)
}

print("Rendered iOS and macOS AppIcon PNGs.")
