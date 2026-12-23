#!/usr/bin/env swift
// Renders a crisp macOS .icns icon for Squelch (dark slate rounded square + camera and microphone inside a teal protective capsule).
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: make-icon.swift <output.icns>\n", stderr)
    exit(1)
}
let outURL = URL(fileURLWithPath: CommandLine.arguments[1])
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("SquelchIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

func renderIcon(px: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let cg = NSGraphicsContext.current?.cgContext else { return nil }

    let s = CGFloat(px)
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Deep slate gradient background
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()
    let cs = CGColorSpaceCreateDeviceRGB()
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.085, green: 0.115, blue: 0.165, alpha: 1),
            CGColor(srgbRed: 0.035, green: 0.045, blue: 0.068, alpha: 1),
        ] as CFArray,
        locations: [0, 1]
    )!
    cg.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    cg.restoreGState()

    // Subtle hairline border
    cg.setStrokeColor(CGColor(srgbRed: 0.176, green: 0.831, blue: 0.749, alpha: 0.35))
    cg.setLineWidth(max(1.0, s * 0.014))
    cg.addPath(bgPath)
    cg.strokePath()

    // Camera and microphone side by side, inside one protective capsule
    let teal = NSColor(srgbRed: 0.176, green: 0.831, blue: 0.749, alpha: 1)
    let capsule = CGRect(x: s * 0.17, y: s * 0.32, width: s * 0.66, height: s * 0.36)
    let capPath = CGPath(roundedRect: capsule, cornerWidth: capsule.height / 2, cornerHeight: capsule.height / 2, transform: nil)
    cg.setFillColor(teal.withAlphaComponent(0.13).cgColor)
    cg.addPath(capPath)
    cg.fillPath()
    cg.setStrokeColor(teal.withAlphaComponent(0.95).cgColor)
    cg.setLineWidth(max(1.5, s * 0.032))
    cg.addPath(capPath)
    cg.strokePath()

    func drawSymbol(_ name: String, centerX: CGFloat, height: CGFloat) {
        let cfg = NSImage.SymbolConfiguration(pointSize: height, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [teal]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
        let scale = height / img.size.height
        let w = img.size.width * scale
        img.draw(in: CGRect(x: centerX - w / 2, y: s * 0.5 - height / 2, width: w, height: height))
    }
    drawSymbol("video.fill", centerX: s * 0.385, height: s * 0.155)
    drawSymbol("mic.fill", centerX: s * 0.655, height: s * 0.20)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in sizes {
    if let data = renderIcon(px: px) {
        try data.write(to: tmpDir.appendingPathComponent(name))
    }
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tmpDir.path, "-o", outURL.path]
try proc.run()
proc.waitUntilExit()
exit(proc.terminationStatus)
