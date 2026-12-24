// swift scripts/icon/make_icon.swift <out.png> — 1024 px app icon (no Xcode needed).
// Squircle, deep indigo → teal, a white sound wave, a coral "recording" dot.
import AppKit

let S: CGFloat = 1024
// Exact 1024×1024 pixels with alpha (NSImage.lockFocus would render @2x).
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))
// macOS icon grid: 824 px body centered, ~185 px corner radius.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let path = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
ctx.saveGState()
let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.35); sh.shadowBlurRadius = 28; sh.shadowOffset = NSSize(width: 0, height: -10); sh.set()
NSColor.black.setFill(); path.fill()
ctx.restoreGState()
path.addClip()
NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.10, blue: 0.42, alpha: 1),
                    NSColor(srgbRed: 0.05, green: 0.33, blue: 0.55, alpha: 1),
                    NSColor(srgbRed: 0.00, green: 0.62, blue: 0.58, alpha: 1)])!.draw(in: body, angle: -55)
// soft top highlight
NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)
// sound wave: 7 rounded bars
let heights: [CGFloat] = [140, 260, 400, 500, 340, 220, 130]
let w: CGFloat = 54, gap: CGFloat = 34
let total = CGFloat(heights.count) * w + CGFloat(heights.count - 1) * gap
var x = (S - total) / 2
NSColor.white.withAlphaComponent(0.96).setFill()
for h in heights {
    NSBezierPath(roundedRect: NSRect(x: x, y: S / 2 - h / 2 - 30, width: w, height: h), xRadius: w / 2, yRadius: w / 2).fill()
    x += w + gap
}
// coral dot, top right
let dot = NSRect(x: 738, y: 738, width: 84, height: 84)
NSColor(srgbRed: 1.0, green: 0.42, blue: 0.38, alpha: 1).setFill()
NSBezierPath(ovalIn: dot).fill()
NSColor.white.withAlphaComponent(0.9).setStroke()
let ring = NSBezierPath(ovalIn: dot.insetBy(dx: -10, dy: -10)); ring.lineWidth = 8; ring.stroke()
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
