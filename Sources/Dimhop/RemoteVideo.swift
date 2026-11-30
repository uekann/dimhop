@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

actor RemoteVideoSource {
    nonisolated let length: Int64
    private let fetch: @Sendable (Int64, Int) async throws -> Data
    private let chunkSize: Int64 = 2 * 1024 * 1024
    private var chunks: [Int64: Data] = [:]
    private var recent: [Int64] = []

    init(length: Int64, fetch: @escaping @Sendable (Int64, Int) async throws -> Data) {
        self.length = length
        self.fetch = fetch
    }

    func bytes(at offset: Int64, until end: Int64) async throws -> Data {
        try Task.checkCancellation()
        guard offset >= 0, offset < end, offset < length else { return Data() }
        let block = offset / chunkSize * chunkSize
        let data: Data
        if let cached = chunks[block] {
            data = cached
        } else {
            let count = Int(min(length - block, chunkSize))
            data = try await fetch(block, count)
            try Task.checkCancellation()
            guard data.count == count else { throw CocoaError(.fileReadCorruptFile) }
            chunks[block] = data
        }
        recent.removeAll { $0 == block }
        recent.append(block)
        if recent.count > 8 { chunks[recent.removeFirst()] = nil }
        let start = Int(offset - block)
        let finish = min(data.count, start + Int(min(end - offset, chunkSize)))
        return data.subdata(in: start..<finish)
    }
}

// The resource loader delegate runs on the main queue, so canceling a request and responding to it are serialized.
@MainActor
final class RemoteVideoLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    private let source: RemoteVideoSource
    private let contentType: String
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(source: RemoteVideoSource, file: URL) {
        self.source = source
        contentType = UTType(filenameExtension: file.pathExtension)?.identifier ?? UTType.movie.identifier
    }

    func asset(for file: URL) -> AVURLAsset {
        var url = URLComponents()
        url.scheme = "dimhop-stream"
        url.host = UUID().uuidString.lowercased()
        url.path = "/" + file.lastPathComponent
        let asset = AVURLAsset(url: url.url!)
        asset.resourceLoader.setDelegate(self, queue: .main)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(request)
        request.contentInformationRequest?.contentType = contentType
        request.contentInformationRequest?.contentLength = source.length
        request.contentInformationRequest?.isByteRangeAccessSupported = true
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let start = max(data.requestedOffset, data.currentOffset)
        let length = source.length
        let end = data.requestsAllDataToEndOfResource ? length
            : data.requestedOffset + min(Int64(data.requestedLength), max(0, length - data.requestedOffset))
        requests[id] = Task { [weak self, source] in
            defer { self?.requests[id] = nil }
            do {
                var next = start
                while next < end {
                    let bytes = try await source.bytes(at: next, until: end)
                    try Task.checkCancellation()
                    guard !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                    data.respond(with: bytes)
                    next += Int64(bytes.count)
                }
                try Task.checkCancellation()
                request.finishLoading()
            } catch is CancellationError {
                return
            } catch {
                request.finishLoading(with: error)
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    func stop() {
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }
}
