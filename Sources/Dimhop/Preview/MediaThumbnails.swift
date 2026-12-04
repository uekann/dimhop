import AppKit
import AVFoundation
import CryptoKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

enum MediaThumbnail {
    static let pixels = 96

    static func cacheName(for item: BrowserItem, identity: String) -> String {
        let fields = [identity, item.url.path, String(item.size ?? -1), String((item.modified ?? .distantPast).timeIntervalSinceReferenceDate.bitPattern)]
        return SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined() + ".png"
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    static func image(_ data: Data, complete: Bool) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: complete
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        return try png(image)
    }

    static func local(_ url: URL) async throws -> Data {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: pixels, height: pixels), scale: 1, representationTypes: .thumbnail)
        return try await withTaskCancellationHandler {
            try await png(QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage)
        } onCancel: { QLThumbnailGenerator.shared.cancel(request) }
    }

    @MainActor static func video(_ source: RemoteVideoSource, file: URL) async throws -> Data {
        let loader = RemoteVideoLoader(source: source, file: file)
        let asset = loader.asset(for: file)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        defer { loader.stop() }
        return try await withTaskCancellationHandler {
            let (frame, _) = try await generator.image(at: .zero)
            return try png(frame)
        } onCancel: { generator.cancelAllCGImageGeneration() }
    }
}
