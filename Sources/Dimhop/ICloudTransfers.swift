import Combine
import Darwin
import Foundation

@MainActor
final class ICloudTransfers {
    enum Direction: Equatable, Sendable {
        case download, upload

        func title(for url: URL) -> String {
            switch self {
            case .download: return tr("iCloud からダウンロード \(url.lastPathComponent)", "Downloading \(url.lastPathComponent) from iCloud")
            case .upload: return tr("iCloud へアップロード \(url.lastPathComponent)", "Uploading \(url.lastPathComponent) to iCloud")
            }
        }
    }

    struct Status: Sendable {
        let available: Bool
        var direction: Direction? = nil
        var percent: Int? = nil
        var error: String? = nil
    }

    @Published private(set) var revision = 0
    @Published private(set) var progress: [URL: FileTransferProgress] = [:]
    private(set) var directions: [URL: Direction] = [:]
    private let requests = DownloadRequests<URL>()
    private var generations: [URL: UUID] = [:]
    private var grouped: [URL: [UUID: DownloadOperation]] = [:]
    private var hiddenDownloads = Set<URL>()
    private var observed: [UUID: Set<URL>] = [:]
    private var availability: [URL: Bool] = [:]
    private var sampleOffset = 0
    private var sampler: Task<Void, Never>?
    private let read: @Sendable (URL) throws -> Status
    private let start: @Sendable (URL) throws -> Void

    init(read: @escaping @Sendable (URL) throws -> Status = { try ICloudTransfers.readStatus($0) },
         start: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }) {
        self.read = read
        self.start = start
    }

    deinit {
        sampler?.cancel()
    }

    var windowProgress: [FileTransferProgress] {
        progress.compactMap { url, value in
            hiddenDownloads.contains(url) && directions[url] != .upload ? nil : value
        }
    }

    func observe(_ urls: Set<URL>, in pane: UUID) {
        if urls.isEmpty { observed[pane] = nil }
        else if observed[pane] != urls { observed[pane] = urls }
        if observed.isEmpty {
            sampler?.cancel()
            sampler = nil
            availability.removeAll()
            hiddenDownloads.formIntersection(requests.keys)
            for url in Array(directions.keys) where !requests.contains(url) { update(nil, for: url) }
        } else if sampler == nil {
            sampler = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.sampleObservedItems()
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    private func sampleObservedItems() async {
        let all = observed.values.reduce(into: Set<URL>()) { $0.formUnion($1) }.subtracting(requests.keys)
        let ordered = all.sorted { $0.path < $1.path }
        if sampleOffset >= ordered.count { sampleOffset = 0 }
        let end = min(sampleOffset + 256, ordered.count)
        let urls = Set(ordered[sampleOffset..<end]).union(all.intersection(directions.keys))
        sampleOffset = end
        let samples = await Task.detached(priority: .utility) { [read] in
            urls.compactMap { url in (try? read(url)).map { (url, $0) } }
        }.value
        guard !Task.isCancelled else { return }
        let visible = observed.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
        availability = availability.filter { visible.contains($0.key) }
        hiddenDownloads.formIntersection(visible.union(requests.keys))
        for url in Array(directions.keys) where !requests.contains(url) && !visible.contains(url) {
            update(nil, for: url)
        }
        var presenceChanged = false
        for (url, status) in samples where visible.contains(url) && !requests.contains(url) {
            if let prior = availability.updateValue(status.available, forKey: url), prior != status.available { presenceChanged = true }
            update(status.direction, for: url, percent: status.percent)
        }
        if presenceChanged { revision += 1 }
    }

    func download(_ url: URL, operation: DownloadOperation? = nil) async throws -> URL {
        let observer = UUID()
        if let operation {
            grouped[url, default: [:]][observer] = operation
            hiddenDownloads.insert(url)
            operation.reportPercent(currentPercent(for: url))
        } else if grouped[url] == nil {
            hiddenDownloads.remove(url)
        }
        defer {
            grouped[url]?.removeValue(forKey: observer)
            if grouped[url]?.isEmpty == true { grouped[url] = nil }
        }
        return try await requests.request(url) { [self, read, start] in
            let id = UUID()
            generations[url] = id
            update(.download, for: url)
            var succeeded = false
            defer { finishRequest(url, id: id, succeeded: succeeded) }
            try Task.checkCancellation()
            try await Task.detached(priority: .userInitiated) { try start(url) }.value
            let deadline = ContinuousClock.now + .seconds(90)
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let status = try await Task.detached(priority: .utility) { try read(url) }.value
                try Task.checkCancellation()
                if let error = status.error { throw DimhopError(error) }
                if status.available { succeeded = true; return url }
                update(.download, for: url, percent: status.percent)
                try await Task.sleep(for: .milliseconds(250))
            }
            throw DimhopError(tr("iCloud のダウンロードは完了していません", "The iCloud download has not finished"))
        }
    }

    private func currentPercent(for url: URL) -> Int? {
        guard let current = progress[url], current.percentage, directions[url] == .download else { return nil }
        return current.completed
    }

    private func finishRequest(_ url: URL, id: UUID, succeeded: Bool) {
        guard generations[url] == id else { return }
        generations[url] = nil
        if succeeded, let current = progress[url] {
            var finished = current
            finished.completed = current.total
            progress[url] = finished
            directions[url] = nil
            revision += 1
            Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                if self?.progress[url]?.id == finished.id, self?.directions[url] == nil { self?.progress[url] = nil }
            }
        } else {
            update(nil, for: url)
        }
    }

    private func update(_ direction: Direction?, for url: URL, percent: Int? = nil) {
        let previous = directions[url]
        if let direction {
            let existing = previous == direction ? progress[url] : nil
            let percent = percent ?? existing.flatMap { $0.percentage ? $0.completed : nil }
            let next = FileTransferProgress(id: existing?.id ?? UUID(), title: direction.title(for: url),
                                            total: percent == nil ? 1 : 100, completed: percent ?? 0,
                                            priority: 2, percentage: percent != nil, started: existing?.started ?? .now)
            if progress[url] != next {
                progress[url] = next
                if direction == .download {
                    for operation in grouped[url, default: [:]].values { operation.reportPercent(percent) }
                }
            }
        } else if previous != nil {
            progress[url] = nil
        }
        if previous != direction {
            directions[url] = direction
            revision += 1
        }
    }

    nonisolated static func isDataless(_ url: URL) -> Bool {
        var stat = stat()
        return lstat(url.path, &stat) == 0 && stat.st_flags & UInt32(SF_DATALESS) != 0
    }

    nonisolated private static func readStatus(_ url: URL) throws -> Status {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                                                        .ubiquitousItemIsUploadingKey, .ubiquitousItemDownloadingErrorKey])
        let direction: Direction? = values.ubiquitousItemIsDownloading == true ? .download
            : (values.ubiquitousItemIsUploading == true ? .upload : nil)
        let available = values.ubiquitousItemDownloadingStatus != .notDownloaded && !isDataless(url)
        let attribute = direction == .upload ? NSMetadataUbiquitousItemPercentUploadedKey : NSMetadataUbiquitousItemPercentDownloadedKey
        let value = direction != nil ? NSMetadataItem(url: fresh)?.value(forAttribute: attribute) as? NSNumber : nil
        let percent = value.flatMap { number -> Int? in
            let percent = number.doubleValue
            return percent.isFinite && (0...100).contains(percent) ? Int(percent) : nil
        }
        return Status(available: available, direction: direction, percent: percent,
                      error: values.ubiquitousItemDownloadingError?.localizedDescription)
    }
}
