import AppKit

private let space = CGColorSpace(name: CGColorSpace.sRGB)!

private func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

private func gradient(_ shape: CGPath, top: UInt32, bottom: UInt32, in context: CGContext) {
    let bounds = shape.boundingBoxOfPath
    let colors = [color(top), color(bottom)] as CFArray
    guard let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) else { return }
    context.saveGState()
    context.addPath(shape)
    context.clip()
    context.drawLinearGradient(gradient, start: CGPoint(x: bounds.midX, y: bounds.maxY),
                               end: CGPoint(x: bounds.midX, y: bounds.minY), options: [])
    context.restoreGState()
}

private func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerWidth: radius, cornerHeight: radius, transform: nil)
}

private func drawIcon(in context: CGContext) {
    let tile = rounded(95, 95, 834, 834, 190)
    gradient(tile, top: 0x5447A7, bottom: 0x28245D, in: context)
    context.addPath(tile)
    context.setStrokeColor(color(0xDACFFF, alpha: 0.36))
    context.setLineWidth(3)
    context.strokePath()

    for (x, y, angle, height) in [(455.0, 575.0, 0.23, 236.0), (583.0, 586.0, -0.31, 213.0)] {
        context.saveGState()
        context.translateBy(x: x, y: y)
        context.rotate(by: angle)
        gradient(rounded(-55, 0, 110, height, 55), top: 0xD9FFF5, bottom: 0x56C9BD, in: context)
        context.addPath(rounded(-16, 72, 32, height - 106, 16))
        context.setFillColor(color(0xFFF0DE, alpha: 0.9))
        context.fillPath()
        context.restoreGState()
    }

    let back = CGMutablePath()
    back.move(to: CGPoint(x: 252, y: 347))
    back.addLine(to: CGPoint(x: 252, y: 620))
    back.addQuadCurve(to: CGPoint(x: 293, y: 663), control: CGPoint(x: 252, y: 663))
    back.addLine(to: CGPoint(x: 405, y: 663))
    back.addQuadCurve(to: CGPoint(x: 434, y: 648), control: CGPoint(x: 420, y: 663))
    back.addLine(to: CGPoint(x: 473, y: 607))
    back.addLine(to: CGPoint(x: 724, y: 607))
    back.addQuadCurve(to: CGPoint(x: 765, y: 565), control: CGPoint(x: 765, y: 607))
    back.addLine(to: CGPoint(x: 765, y: 347))
    back.closeSubpath()
    gradient(back, top: 0xB8F5E9, bottom: 0x41A9A1, in: context)

    let front = rounded(226, 293, 572, 270, 63)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -15), blur: 25, color: color(0x151239, alpha: 0.42))
    context.addPath(front)
    context.setFillColor(color(0x151239))
    context.fillPath()
    context.restoreGState()
    gradient(front, top: 0xA4F7E4, bottom: 0x4ABEB5, in: context)

    let hop = CGMutablePath()
    hop.move(to: CGPoint(x: 414, y: 409))
    hop.addQuadCurve(to: CGPoint(x: 607, y: 440), control: CGPoint(x: 514, y: 532))
    context.addPath(hop)
    context.setLineWidth(31)
    context.setLineCap(.round)
    context.setStrokeColor(color(0x276C73))
    context.strokePath()
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: DrawIcon.swift OUTPUT_DIRECTORY\n", stderr)
    exit(2)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1]).appending(path: "dimhop.iconset")
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
        let graphics = context.cgContext
        graphics.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        drawIcon(in: graphics)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        let suffix = scale == 2 ? "@2x" : ""
        try data.write(to: destination.appending(path: "icon_\(points)x\(points)\(suffix).png"))
    }
}
