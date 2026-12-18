import AppKit
import SwiftUI

// Artwork coordinates use a 1024-point canvas centered at the origin.
// A separate mark for small icons keeps the gaps between strokes open.
private func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

// Match the cover, lettering and paper clip of Clip Babel.
private let cover = color(0x334e78)
private let paper = color(0xfffaed)
private let brass = color(0xdda951)

private func drawCover(_ context: CGContext, pixels: Int) {
    let side = CGFloat(pixels)
    let inset = pixels == 16 ? 1 : (side * 100 / 1024).rounded()
    let edge = side - 2 * inset
    let bounds = CGRect(x: inset, y: inset, width: edge, height: edge)
    let tile = Path(roundedRect: bounds, cornerRadius: edge * 0.222, style: .continuous).cgPath
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -edge * 0.012), blur: edge * 0.023,
                      color: color(0x0c1825).withAlphaComponent(0.27).cgColor)
    context.setFillColor(cover.cgColor)
    context.addPath(tile)
    context.fillPath()
    context.restoreGState()

    // The cloth texture resolves only in the two largest representations.
    guard pixels >= 512 else { return }
    context.saveGState()
    context.addPath(tile)
    context.clip()
    let pitch = (edge / 200).rounded()
    for offset in stride(from: CGFloat.zero, to: edge, by: pitch) {
        context.setFillColor(color(0x101824).withAlphaComponent(0.05).cgColor)
        context.fill(CGRect(x: inset + offset, y: inset, width: pitch / 2, height: edge))
        context.setFillColor(color(0xfff4f3).withAlphaComponent(0.021).cgColor)
        context.fill(CGRect(x: inset, y: bounds.maxY - offset - pitch / 2, width: edge, height: pitch / 2))
    }
    context.restoreGState()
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
    drawCover(context, pixels: pixels)
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 512, y: 512)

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
    let waveform = CGMutablePath()
    for (index, height) in levels.enumerated() {
        let angle = (-96 + (small ? 276 : 272) * CGFloat(index) / CGFloat(levels.count)) * CGFloat.pi / 180
        func point(_ r: CGFloat) -> CGPoint { CGPoint(x: cos(angle) * r, y: sin(angle) * r) }
        waveform.move(to: point(251))
        waveform.addLine(to: point(251 + height))
    }
    let weight: CGFloat = tiny ? 76 : small ? 52 : 36
    context.saveGState()
    if !small {
        context.setShadow(offset: CGSize(width: 0, height: -7 * scale), blur: 8 * scale,
                          color: color(0x10182a).withAlphaComponent(0.36).cgColor)
    }
    context.setStrokeColor(brass.cgColor)
    context.setLineWidth(weight)
    context.addPath(waveform)
    context.strokePath()
    context.restoreGState()
    if !small {
        context.saveGState()
        context.translateBy(x: -2.5, y: 2.5)
        context.setLineWidth(weight * 0.71)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.23).cgColor)
        context.addPath(waveform)
        context.strokePath()
        context.restoreGState()
    }

    let r: CGFloat = tiny ? 209 : small ? 194 : 189
    func bubble(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * r, y: y * r) }
    context.setFillColor(paper.cgColor)
    context.fillEllipse(in: CGRect(x: -r, y: -r, width: 2*r, height: 2*r))
    context.move(to: bubble(-0.75, -0.4))
    context.addQuadCurve(to: bubble(-0.79, -0.97), control: bubble(-0.64, -0.64))
    context.addQuadCurve(to: bubble(-0.68, -1.06), control: bubble(-0.84, -1.10))
    context.addQuadCurve(to: bubble(-0.1, -0.88), control: bubble(-0.40, -1.03))
    context.addLine(to: .zero)
    context.closePath()
    context.fillPath()

    context.setStrokeColor(cover.cgColor)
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
