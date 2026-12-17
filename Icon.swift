import AppKit
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let n = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let factor = Double(n) / 1024
        NSGraphicsContext.current?.cgContext.scaleBy(x: factor, y: factor)
        let box = NSBezierPath(roundedRect: NSRect(x: 97, y: 97, width: 830, height: 830), xRadius: 199, yRadius: 199)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -14)
        shadow.shadowBlurRadius = 27
        shadow.shadowColor = .black.withAlphaComponent(0.32)
        shadow.set()
        NSColor.systemIndigo.setFill()
        box.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors: [NSColor(red: 0.49, green: 0.43, blue: 1, alpha: 1),
                            NSColor(red: 0.36, green: 0.29, blue: 0.87, alpha: 1),
                            NSColor(red: 0.18, green: 0.17, blue: 0.61, alpha: 1)])!.draw(in: box, angle: -68)
        NSColor.white.withAlphaComponent(0.36).setStroke()
        box.lineWidth = 5
        box.stroke()
        for (i, height) in [155.0, 355, 537, 332, 140].enumerated() {
            let bar = NSBezierPath(roundedRect: NSRect(x: 229 + Double(i) * 122, y: 512 - height / 2,
                                                        width: 78, height: height), xRadius: 39, yRadius: 39)
            (i == 3 ? NSColor(red: 0.51, green: 1, blue: 0.85, alpha: 1) : NSColor.white).setFill()
            bar.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
}
