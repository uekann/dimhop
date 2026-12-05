import AppKit

// The catalog order is also the CSS grid order. Keep a cell for every name,
// even when this macOS version cannot draw it.
let names = try JSONDecoder().decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())
let columns = 64
let cell = 48
let width = columns * cell
let height = ((names.count + columns - 1) / columns) * cell
let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
let drawingContext = NSGraphicsContext(cgContext: canvas, flipped: false)
let configuration = NSImage.SymbolConfiguration(pointSize: 30, weight: .regular)
    .applying(.preferringMonochrome())
var unavailable: [Int] = []
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = drawingContext
NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
    for (index, name) in names.enumerated() {
        autoreleasepool {
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil),
                  symbol.size.width > 0, symbol.size.height > 0 else {
                unavailable.append(index)
                return
            }
            let image = symbol.withSymbolConfiguration(configuration) ?? symbol
            let size = image.size
            let scale = min(40 / size.width, 40 / size.height)
            let w = size.width * scale, h = size.height * scale
            let x = CGFloat(index % columns * cell) + (CGFloat(cell) - w) / 2
            let y = CGFloat(height - (index / columns + 1) * cell) + (CGFloat(cell) - h) / 2
            image.draw(in: NSRect(x: x, y: y, width: w, height: h), from: .zero,
                       operation: .sourceOver, fraction: 1)
        }
    }
}
NSGraphicsContext.restoreGraphicsState()

// The browser supplies the theme color. Encode just 16 opacity levels.
canvas.flush()
let rgba = canvas.data!.assumingMemoryBound(to: UInt8.self)
let mask = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                     bytesPerRow: width * 2, space: CGColorSpaceCreateDeviceGray(),
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let pixels = mask.data!.assumingMemoryBound(to: UInt8.self)
for index in 0..<(width * height) {
    pixels[2 * index + 1] = UInt8((Int(rgba[4 * index + 3]) + 8) / 17 * 17)
}
let bitmap = NSBitmapImageRep(cgImage: mask.makeImage()!)
struct Sheet: Encodable {
    let png: Data
    let unavailable: [Int]
}
let png = bitmap.representation(using: .png, properties: [:])!
FileHandle.standardOutput.write(try JSONEncoder().encode(Sheet(png: png, unavailable: unavailable)))
