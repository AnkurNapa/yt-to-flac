// Renders the app icon into an .iconset folder. Usage: swift icon.swift <out.iconset>
// A vinyl record on a midnight tile, its warm label carrying a download arrow.
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

func circle(_ c: NSPoint, _ r: CGFloat) -> NSBezierPath {
    NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
}

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Tile: macOS grid inset with a soft drop shadow.
    let inset = s * 0.1
    let box = NSRect(x: inset, y: inset * 1.15, width: s - inset * 2, height: s - inset * 2)
    let tile = NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.width * 0.225)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = rgb(0, 0, 0, 0.35)
    shadow.shadowBlurRadius = s * 0.025
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
    shadow.set()
    rgb(20, 18, 40).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(colors: [rgb(44, 30, 92), rgb(14, 14, 32)])!.draw(in: tile, angle: -90)
    // Warm glow behind the record.
    let c = NSPoint(x: s / 2, y: box.midY)
    NSGradient(colors: [rgb(255, 120, 90, 0.35), rgb(255, 120, 90, 0)])!
        .draw(fromCenter: c, radius: 0, toCenter: c, radius: box.width * 0.55, options: [])
    NSGraphicsContext.restoreGraphicsState()

    // Record with grooves and a sheen.
    let R = box.width * 0.36
    NSGradient(colors: [rgb(38, 36, 52), rgb(8, 8, 14)])!.draw(in: circle(c, R), angle: -60)
    if px >= 64 {
        for i in 0..<7 {
            let ring = circle(c, R * (0.92 - CGFloat(i) * 0.07))
            ring.lineWidth = max(1, s * 0.003)
            rgb(255, 255, 255, 0.07).setStroke()
            ring.stroke()
        }
    }
    // Soft sheen from the top left, then a thin rim so the disc lifts off the tile.
    NSGradient(colors: [rgb(255, 255, 255, 0.16), rgb(255, 255, 255, 0), rgb(255, 255, 255, 0.05)])!
        .draw(in: circle(c, R), angle: -45)
    let rim = circle(c, R)
    rim.lineWidth = max(1, s * 0.004)
    rgb(255, 255, 255, 0.18).setStroke()
    rim.stroke()

    // Label: amber to coral, with a white download arrow.
    let L = R * 0.46
    NSGradient(colors: [rgb(255, 196, 92), rgb(255, 92, 110)])!.draw(in: circle(c, L), angle: -70)
    let w = L * 0.22, head = L * 0.62
    let arrow = NSBezierPath()
    let top = c.y + L * 0.55, tip = c.y - L * 0.58, neck = tip + head * 0.62
    arrow.move(to: NSPoint(x: c.x - w / 2, y: top))
    arrow.line(to: NSPoint(x: c.x + w / 2, y: top))
    arrow.line(to: NSPoint(x: c.x + w / 2, y: neck))
    arrow.line(to: NSPoint(x: c.x + head / 2, y: neck))
    arrow.line(to: NSPoint(x: c.x, y: tip))
    arrow.line(to: NSPoint(x: c.x - head / 2, y: neck))
    arrow.line(to: NSPoint(x: c.x - w / 2, y: neck))
    arrow.close()
    arrow.lineJoinStyle = .round
    arrow.lineWidth = L * 0.06
    NSColor.white.setFill(); NSColor.white.setStroke()
    arrow.fill(); arrow.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
