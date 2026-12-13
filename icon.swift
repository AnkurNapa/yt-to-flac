// Renders the app icon into an .iconset folder. Usage: swift icon.swift <out.iconset> [photo]
// With a photo, the icon is that photo on the same rounded tile instead of the drawing.
// A small pocket music player on a midnight tile; its screen carries the warm download arrow.
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

func circle(_ c: NSPoint, _ r: CGFloat) -> NSBezierPath {
    NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
}

let photo = CommandLine.arguments.count > 2 ? NSImage(contentsOfFile: CommandLine.arguments[2]) : nil

/// The photo filling the macOS tile, with the same inset and shadow as the drawing.
func renderPhoto(_ px: Int, _ image: NSImage) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    let inset = s * 0.1
    let box = NSRect(x: inset, y: inset * 1.15, width: s - inset * 2, height: s - inset * 2)
    let tile = NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.width * 0.225)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = rgb(0, 0, 0, 0.35)
    shadow.shadowBlurRadius = s * 0.025
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
    shadow.set()
    NSColor.white.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    let side = min(image.size.width, image.size.height)
    let from = NSRect(x: (image.size.width - side) / 2, y: (image.size.height - side) / 2, width: side, height: side)
    image.draw(in: box, from: from, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func render(_ px: Int) -> Data {
    if let photo { return renderPhoto(px, photo) }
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
    let mid = NSPoint(x: s / 2, y: box.midY)
    NSGradient(colors: [rgb(255, 120, 90, 0.32), rgb(255, 120, 90, 0)])!
        .draw(fromCenter: mid, radius: 0, toCenter: mid, radius: box.width * 0.6, options: [])
    NSGraphicsContext.restoreGraphicsState()

    // Player body: a cream slab with a soft shadow, slightly tilted for life.
    let bw = box.width * 0.46, bh = box.width * 0.70
    let body = NSRect(x: -bw / 2, y: -bh / 2, width: bw, height: bh)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.saveGState()
    ctx.translateBy(x: mid.x, y: mid.y)
    ctx.rotate(by: -8 * .pi / 180)

    NSGraphicsContext.saveGraphicsState()
    let bodyShadow = NSShadow()
    bodyShadow.shadowColor = rgb(0, 0, 0, 0.45)
    bodyShadow.shadowBlurRadius = s * 0.04
    bodyShadow.shadowOffset = NSSize(width: s * 0.01, height: -s * 0.02)
    bodyShadow.set()
    let slab = NSBezierPath(roundedRect: body, xRadius: bw * 0.16, yRadius: bw * 0.16)
    rgb(240, 234, 222).setFill()
    slab.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [rgb(252, 249, 242), rgb(222, 214, 200)])!.draw(in: slab, angle: -90)

    // Screen: dark bezel, warm glass, white download arrow.
    let sw = bw * 0.80, sh = bh * 0.46
    let bezel = NSRect(x: -sw / 2, y: bh / 2 - bw * 0.10 - sh, width: sw, height: sh)
    rgb(28, 26, 40).setFill()
    NSBezierPath(roundedRect: bezel, xRadius: sw * 0.08, yRadius: sw * 0.08).fill()
    let glass = bezel.insetBy(dx: sw * 0.06, dy: sw * 0.06)
    let glassPath = NSBezierPath(roundedRect: glass, xRadius: sw * 0.05, yRadius: sw * 0.05)
    NSGradient(colors: [rgb(255, 196, 92), rgb(255, 92, 110)])!.draw(in: glassPath, angle: -70)

    let c = NSPoint(x: glass.midX, y: glass.midY)
    let L = glass.height * 0.36
    let w = L * 0.30, head = L * 0.95
    let top = c.y + L, tip = c.y - L, neck = tip + head * 0.62
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: c.x - w / 2, y: top))
    arrow.line(to: NSPoint(x: c.x + w / 2, y: top))
    arrow.line(to: NSPoint(x: c.x + w / 2, y: neck))
    arrow.line(to: NSPoint(x: c.x + head / 2, y: neck))
    arrow.line(to: NSPoint(x: c.x, y: tip))
    arrow.line(to: NSPoint(x: c.x - head / 2, y: neck))
    arrow.line(to: NSPoint(x: c.x - w / 2, y: neck))
    arrow.close()
    arrow.lineJoinStyle = .round
    arrow.lineWidth = L * 0.08
    NSColor.white.setFill(); NSColor.white.setStroke()
    arrow.fill(); arrow.stroke()

    // Controls: one big round button with a ring, two small keys beside it.
    let pad = NSPoint(x: 0, y: bezel.minY - bh * 0.25)
    let R = bw * 0.24
    NSGradient(colors: [rgb(214, 206, 192), rgb(244, 239, 230)])!.draw(in: circle(pad, R), angle: -90)
    let ring = circle(pad, R)
    ring.lineWidth = max(1, s * 0.004)
    rgb(170, 160, 146).setStroke()
    ring.stroke()
    rgb(40, 36, 52).setFill()
    circle(pad, R * 0.36).fill()
    if px >= 64 {
        for dx in [-1.0, 1.0] as [CGFloat] {
            let k = circle(NSPoint(x: pad.x + dx * bw * 0.36, y: pad.y - R * 0.55), bw * 0.055)
            rgb(196, 186, 170).setFill()
            k.fill()
        }
    }
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
