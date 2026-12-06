// Renders the app icon into an .iconset folder. Usage: swift icon.swift <out.iconset>
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Rounded square inset like macOS icons, deep violet to coral.
    let inset = s * 0.1
    let box = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let shape = NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.30, green: 0.16, blue: 0.62, alpha: 1),
                        NSColor(red: 0.95, green: 0.38, blue: 0.40, alpha: 1)])!.draw(in: shape, angle: -60)

    // White waveform symbol.
    let config = NSImage.SymbolConfiguration(pointSize: s * 0.36, weight: .semibold)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let r = NSRect(x: (s - sym.size.width) / 2, y: s * 0.40, width: sym.size.width, height: sym.size.height)
        sym.draw(in: r)
    }

    // "FLAC" label.
    let font = NSFont.systemFont(ofSize: s * 0.13, weight: .heavy)
    let text = NSAttributedString(string: "FLAC", attributes: [.font: font, .foregroundColor: NSColor.white, .kern: s * 0.01])
    let ts = text.size()
    text.draw(at: NSPoint(x: (s - ts.width) / 2, y: s * 0.20))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
