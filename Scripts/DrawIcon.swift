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

private func drawAlternative(_ index: Int, in context: CGContext) {
    let tile = rounded(95, 95, 834, 834, 190)
    let palettes: [(UInt32, UInt32)] = [(0x234D75, 0x10243E), (0xFFF0D5, 0xEAB783), (0x237066, 0x123D43)]
    let palette = palettes[index]
    gradient(tile, top: palette.0, bottom: palette.1, in: context)

    func stroke(_ path: CGPath, _ rgb: UInt32, width: CGFloat) {
        context.addPath(path)
        context.setStrokeColor(color(rgb))
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
    }
    func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ rgb: UInt32) {
        context.setFillColor(color(rgb))
        context.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
    }

    switch index {
    case 0:
        let folded = CGMutablePath()
        folded.move(to: CGPoint(x: 265, y: 339))
        folded.addLine(to: CGPoint(x: 265, y: 638))
        folded.addQuadCurve(to: CGPoint(x: 300, y: 675), control: CGPoint(x: 265, y: 675))
        folded.addLine(to: CGPoint(x: 392, y: 675))
        folded.addLine(to: CGPoint(x: 458, y: 814))
        folded.addQuadCurve(to: CGPoint(x: 503, y: 806), control: CGPoint(x: 490, y: 843))
        folded.addLine(to: CGPoint(x: 526, y: 718))
        folded.addLine(to: CGPoint(x: 616, y: 781))
        folded.addQuadCurve(to: CGPoint(x: 652, y: 757), control: CGPoint(x: 653, y: 798))
        folded.addLine(to: CGPoint(x: 638, y: 650))
        folded.addLine(to: CGPoint(x: 725, y: 650))
        folded.addQuadCurve(to: CGPoint(x: 763, y: 608), control: CGPoint(x: 763, y: 650))
        folded.addLine(to: CGPoint(x: 763, y: 339))
        folded.closeSubpath()
        gradient(folded, top: 0xFFF0AE, bottom: 0xE6A254, in: context)
        gradient(rounded(226, 291, 572, 304, 58), top: 0xFFE099, bottom: 0xF4AF56, in: context)
        let fold = CGMutablePath()
        fold.move(to: CGPoint(x: 460, y: 409))
        fold.addLine(to: CGPoint(x: 563, y: 409))
        fold.addLine(to: CGPoint(x: 633, y: 476))
        stroke(fold, 0x805230, width: 30)
    case 1:
        let rabbit = CGMutablePath()
        rabbit.move(to: CGPoint(x: 284, y: 407))
        rabbit.addCurve(to: CGPoint(x: 548, y: 649), control1: CGPoint(x: 290, y: 561), control2: CGPoint(x: 427, y: 645))
        rabbit.addQuadCurve(to: CGPoint(x: 456, y: 780), control: CGPoint(x: 420, y: 742))
        rabbit.addQuadCurve(to: CGPoint(x: 590, y: 705), control: CGPoint(x: 511, y: 800))
        rabbit.addQuadCurve(to: CGPoint(x: 590, y: 815), control: CGPoint(x: 554, y: 794))
        rabbit.addQuadCurve(to: CGPoint(x: 660, y: 700), control: CGPoint(x: 640, y: 833))
        rabbit.addCurve(to: CGPoint(x: 756, y: 575), control1: CGPoint(x: 749, y: 690), control2: CGPoint(x: 790, y: 600))
        rabbit.addCurve(to: CGPoint(x: 593, y: 542), control1: CGPoint(x: 733, y: 555), control2: CGPoint(x: 636, y: 589))
        rabbit.addCurve(to: CGPoint(x: 663, y: 383), control1: CGPoint(x: 508, y: 485), control2: CGPoint(x: 613, y: 417))
        rabbit.addQuadCurve(to: CGPoint(x: 621, y: 339), control: CGPoint(x: 696, y: 345))
        rabbit.addLine(to: CGPoint(x: 320, y: 339))
        rabbit.addQuadCurve(to: CGPoint(x: 284, y: 407), control: CGPoint(x: 278, y: 342))
        rabbit.closeSubpath()
        gradient(rabbit, top: 0x513353, bottom: 0x312651, in: context)
        dot(259, 436, 46, 0xF38B68)
        dot(700, 627, 14, 0xFFF3DC)
    default:
        let key = rounded(250, 281, 524, 350, 100)
        gradient(key, top: 0xE0FFF3, bottom: 0x86DFBD, in: context)
        let ears = CGMutablePath()
        ears.move(to: CGPoint(x: 458, y: 625))
        ears.addQuadCurve(to: CGPoint(x: 418, y: 789), control: CGPoint(x: 426, y: 704))
        ears.move(to: CGPoint(x: 567, y: 625))
        ears.addQuadCurve(to: CGPoint(x: 620, y: 767), control: CGPoint(x: 594, y: 701))
        stroke(ears, 0xCEFDEC, width: 66)
        let route = CGMutablePath()
        route.move(to: CGPoint(x: 390, y: 413))
        route.addQuadCurve(to: CGPoint(x: 627, y: 484), control: CGPoint(x: 507, y: 558))
        stroke(route, 0x245E58, width: 31)
        dot(389, 412, 25, 0x245E58)
        dot(627, 484, 27, 0x245E58)
    }
}

private func render(_ width: Int, _ height: Int, to url: URL, draw: (CGContext) -> Void) throws {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    draw(context.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: url)
}

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--variants" {
    try render(1200, 370, to: URL(fileURLWithPath: CommandLine.arguments[2])) { context in
        context.setFillColor(color(0xF1EFF5))
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 370))
        for (index, label) in ["A  旧アイコン", "B  折り耳", "C  跳躍", "D  キーキャップ"].enumerated() {
            let base = CGFloat(index * 300)
            for (x, y, size) in [(base + 31, 96.0, 238.0), (base + 34, 27.0, 48.0)] {
                context.saveGState()
                context.translateBy(x: x, y: y)
                context.scaleBy(x: size / 1024, y: size / 1024)
                if index == 0 { drawIcon(in: context) }
                else { drawAlternative(index - 1, in: context) }
                context.restoreGState()
            }
            (label as NSString).draw(at: CGPoint(x: base + 94, y: 40), withAttributes: [
                .font: NSFont.systemFont(ofSize: 21, weight: .medium), .foregroundColor: NSColor(srgbRed: 0.19, green: 0.16, blue: 0.24, alpha: 1)
            ])
        }
    }
    exit(0)
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: DrawIcon.swift OUTPUT_DIRECTORY | --variants CONTACT_SHEET.png\n", stderr)
    exit(2)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1]).appending(path: "dimhop.iconset")
let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "Sources/Dimhop/Resources/AppIcons/app-icon-amber-black.png")
guard let icon = NSImage(contentsOf: source) else {
    fputs("Could not load the default icon from \(source.path)\n", stderr)
    exit(1)
}
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let suffix = scale == 2 ? "@2x" : ""
        try render(pixels, pixels, to: destination.appending(path: "icon_\(points)x\(points)\(suffix).png")) { _ in
            icon.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
    }
}
