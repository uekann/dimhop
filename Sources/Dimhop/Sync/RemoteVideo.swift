import DimhopCore
@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

actor RemoteVideoSource {
    struct Stale: LocalizedError {
        var errorDescription: String? {
            tr("プレビュー中にリモートの動画が変わりました。", "The remote video changed during preview.")
        }
    }

    nonisolated let length: Int64
    private let temporary: URL
    private let handle: FileHandle
    private let fetch: @Sendable (Int64, Int, DownloadPriority) async throws -> Data
    private let install: @Sendable (URL) async throws -> URL
    private let diskSpace: DownloadSpace?
    private let cachePolicy: CachePolicy?
    private let chunkSize: Int64
    private var chunks: Set<Int64> = []

    init(length: Int64, temporary: URL, chunkSize: Int64 = 2 * 1024 * 1024, diskSpace: DownloadSpace? = nil, cachePolicy: CachePolicy? = nil,
         fetch: @escaping @Sendable (Int64, Int, DownloadPriority) async throws -> Data,
         install: @escaping @Sendable (URL) async throws -> URL) throws {
        self.diskSpace = diskSpace
        self.cachePolicy = cachePolicy
        self.chunkSize = chunkSize
        self.length = length
        self.temporary = temporary
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do { handle = try FileHandle(forUpdating: temporary) }
        catch { try? FileManager.default.removeItem(at: temporary); throw error }
        self.fetch = fetch
        self.install = install
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: temporary)
    }

    var hasBytes: Bool { !chunks.isEmpty }

    func bytes(at offset: Int64, until end: Int64) async throws -> Data {
        try Task.checkCancellation()
        guard offset >= 0, offset < end, offset < length else { return Data() }
        let block = offset / chunkSize * chunkSize
        if !chunks.contains(block) { try await fill(from: block, count: min(length - block, chunkSize), priority: .preview) }
        try handle.seek(toOffset: UInt64(offset))
        let count = Int(min(end - offset, length - offset, block + chunkSize - offset))
        guard let bytes = try handle.read(upToCount: count), bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }

    func complete(report: @Sendable (Int) async -> Void) async throws -> URL {
        var offset: Int64 = 0
        while offset < length {
            try Task.checkCancellation()
            if chunks.contains(offset) { offset += chunkSize; continue }
            var end = offset + chunkSize
            while end < length, end - offset < 4 * chunkSize, !chunks.contains(end) { end += chunkSize }
            try await fill(from: offset, count: min(length, end) - offset, priority: .background)
            await report(Int(min(99, Double(chunks.count) * Double(chunkSize) * 100 / Double(length))))
            offset = end
        }
        try Task.checkCancellation()
        try handle.synchronize()
        return try await install(temporary)
    }

    private func fill(from offset: Int64, count: Int64, priority: DownloadPriority) async throws {
        let receive: @Sendable () async throws -> Void = { [self] in
            if let diskSpace {
                // Other range requests may be writing this same file.
                try await diskSpace.withSpace(for: temporary, bytes: count, creditGrowth: false) { try await self.writeChunk(offset, count, priority) }
            } else { try await writeChunk(offset, count, priority) }
        }
        if priority == .preview, let cachePolicy { try await cachePolicy.duringForegroundRead(receive) }
        else { try await receive() }
    }

    private func writeChunk(_ offset: Int64, _ count: Int64, _ priority: DownloadPriority) async throws {
        let data = try await fetch(offset, Int(count), priority)
        try Task.checkCancellation()
        guard data.count == count else { throw CocoaError(.fileReadCorruptFile) }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
        for block in stride(from: offset, to: offset + count, by: Int(chunkSize)) { chunks.insert(block) }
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
