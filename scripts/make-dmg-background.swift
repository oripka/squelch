#!/usr/bin/env swift
// Draws the window background of the disk image: an arrow from Squelch to the Applications folder.
// Usage: make-dmg-background.swift <output.tiff>   (one file with the normal and the Retina picture)
import AppKit

let size = NSSize(width: 600, height: 440)
func draw(_ scale: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Light, because Finder writes the names under the icons in black on a picture background.
    NSColor(srgbRed: 0.945, green: 0.957, blue: 0.965, alpha: 1).setFill()
    NSRect(origin: .zero, size: size).fill()

    func text(_ s: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
        a.draw(at: NSPoint(x: (size.width - a.size().width) / 2, y: y))
    }
    text("Drag Squelch into Applications", 374, .systemFont(ofSize: 22, weight: .semibold), NSColor(white: 0.10, alpha: 1))
    text("Then open it from there. It lives in the menu bar.", 346, .systemFont(ofSize: 13), NSColor(white: 0.35, alpha: 1))

    let arrow = NSBezierPath()
    arrow.lineWidth = 7
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 245, y: 240)); arrow.line(to: NSPoint(x: 353, y: 240))
    arrow.move(to: NSPoint(x: 329, y: 264)); arrow.line(to: NSPoint(x: 354, y: 240)); arrow.line(to: NSPoint(x: 329, y: 216))
    NSColor(srgbRed: 0.06, green: 0.58, blue: 0.52, alpha: 1).setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}
let data = NSBitmapImageRep.representationOfImageReps(in: [draw(1), draw(2)], using: .tiff, properties: [:])!
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
