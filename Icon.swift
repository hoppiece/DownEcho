import AppKit

// Artwork coordinates use a 1024-point canvas centered at the origin.
// A separate mark for small icons keeps the gaps between strokes open.
private func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

private func icon(pixels: Int) -> NSBitmapImageRep {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let context = NSGraphicsContext.current!.cgContext
    let scale = CGFloat(pixels) / 1024
    let small = pixels <= 32, tiny = pixels <= 16
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 512, y: 512)

    let tile = NSBezierPath(roundedRect: NSRect(x: -415, y: -415, width: 830, height: 830),
                            xRadius: 200, yRadius: 200)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 18 * scale,
                      color: NSColor.black.withAlphaComponent(0.31).cgColor)
    color(0x363340).setFill()
    tile.fill()
    context.restoreGState()
    NSGradient(starting: color(0x363340), ending: color(0x4b4756))!.draw(in: tile, angle: 90)
    NSColor.white.withAlphaComponent(small ? 0.26 : 0.18).setStroke()
    tile.lineWidth = max(4, 0.8 / scale)
    tile.stroke()

    context.translateBy(x: tiny ? -32 : -17, y: tiny ? -32 : -3)
    if !small { context.scaleBy(x: 0.95, y: 0.95) }
    context.setLineCap(.round)
    func stroke(_ start: CGPoint, _ end: CGPoint) {
        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()
    }
    let levels: [CGFloat] = tiny ? [60, 25, 109, 41, 110, 24, 74] :
        small ? [30, 63, 114, 43, 27, 88, 54, 126, 68, 26, 85, 113, 43] :
        [33, 71, 102, 56, 20, 41, 95, 29, 63, 119, 86, 38, 13, 56, 114, 72, 25, 42, 84, 53]
    context.setStrokeColor(color(0xffaf91).cgColor)
    context.setLineWidth(tiny ? 76 : small ? 52 : 36)
    for (index, height) in levels.enumerated() {
        let angle = (-96 + (small ? 276 : 272) * CGFloat(index) / CGFloat(levels.count)) * CGFloat.pi / 180
        func point(_ r: CGFloat) -> CGPoint { CGPoint(x: cos(angle) * r, y: sin(angle) * r) }
        stroke(point(251), point(251 + height))
    }

    let r: CGFloat = tiny ? 209 : small ? 194 : 189
    func bubble(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * r, y: y * r) }
    context.setFillColor(color(0xfffdf6).cgColor)
    context.fillEllipse(in: CGRect(x: -r, y: -r, width: 2*r, height: 2*r))
    context.move(to: bubble(-0.75, -0.4))
    context.addQuadCurve(to: bubble(-0.79, -0.97), control: bubble(-0.64, -0.64))
    context.addQuadCurve(to: bubble(-0.68, -1.06), control: bubble(-0.84, -1.10))
    context.addQuadCurve(to: bubble(-0.1, -0.88), control: bubble(-0.40, -1.03))
    context.addLine(to: .zero)
    context.closePath()
    context.fillPath()

    context.setStrokeColor(color(0x37313e).cgColor)
    context.setLineWidth(tiny ? 58 : small ? 52 : 38)
    let rows: [CGFloat] = small ? [64, -64] : [66, 0, -66]
    for y in rows {
        stroke(CGPoint(x: -90, y: y), CGPoint(x: y < 0 ? (small ? 23.4 : 14.4) : 90, y: y))
    }
    return bitmap
}

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let name = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
        let image = icon(pixels: size * scale)
        try image.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
}
