import DimhopCore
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
            case .upload: return tr("iCloud へアップロード \(url.lastPathComponent)（macOS）", "Uploading \(url.lastPathComponent) to iCloud (macOS)")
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
    private let requests = DownloadRequests<URL, URL>()
    private var generations: [URL: UUID] = [:]
    private var grouped: [URL: [UUID: DownloadOperation]] = [:]
    private var hiddenDownloads = Set<URL>()
    private var observed: [UUID: Set<URL>] = [:]
    private var observedFolders: [UUID: Set<URL>] = [:]
    private(set) var folderStorage: [URL: BrowserItem.Storage] = [:]
    private var measured: [URL: Date] = [:]
    private var folderSampler: Task<Void, Never>?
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
        folderSampler?.cancel()
    }

    var windowProgress: [FileTransferProgress] {
        progress.compactMap { url, value in
            hiddenDownloads.contains(url) && directions[url] != .upload ? nil : value
        }
    }

    func observe(_ urls: Set<URL>, folders: Set<URL> = [], in pane: UUID) {
        observedFolders[pane] = folders.isEmpty ? nil : folders
        let visible = observedFolders.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
        folderStorage = folderStorage.filter { visible.contains($0.key) }
        measured = measured.filter { visible.contains($0.key) }
        if visible.isEmpty { folderSampler?.cancel(); folderSampler = nil }
        else { sampleFolders() }
        if urls.isEmpty { observed[pane] = nil }
        else if observed[pane] != urls { observed[pane] = urls }
        if observed.isEmpty && directions.isEmpty {
            sampler?.cancel()
            sampler = nil
            availability.removeAll()
            hiddenDownloads.formIntersection(requests.keys)
        } else if sampler == nil {
            sampler = Task { [weak self] in
                while !Task.isCancelled {
                    self?.sampleFolders()
                    await self?.sampleObservedItems()
                    guard self.map({ !$0.observed.isEmpty || !$0.directions.isEmpty }) == true else {
                        self?.sampler = nil
                        return
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    func invalidateFolders() {
        measured.removeAll()
        sampleFolders()
    }

    private func sampleFolders() {
        guard folderSampler == nil else { return }
        let visible = observedFolders.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
        let due = visible.filter { Date().timeIntervalSince(measured[$0] ?? .distantPast) >= 15 }
        guard !due.isEmpty else { return }
        folderSampler = Task { [weak self] in
            for url in due {
                let value = try? await Task.detached(priority: .utility) {
                    try Self.storageOfFolder(url)
                }.valueCancellable()
                guard !Task.isCancelled else { return }
                guard let self, observedFolders.values.contains(where: { $0.contains(url) }) else { continue }
                measured[url] = Date()
                let storage = value ?? .checking
                if folderStorage.updateValue(storage, forKey: url) != storage { revision += 1 }
            }
            self?.folderSampler = nil
        }
    }

    nonisolated static func storageOfFolder(_ folder: URL, probe: (URL) throws -> BrowserItem.Storage = metadataStorage) throws -> BrowserItem.Storage {
        let root = try probe(folder)
        if root == .remoteOnly { return root }
        var result = root
        var failure: Error?
        guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                            options: [], errorHandler: { _, error in failure = error; return false })
        else { throw CocoaError(.fileReadUnknown) }
        for case let url as URL in entries {
            try Task.checkCancellation()
            if SyncEngine.ignored(url.lastPathComponent) {
                entries.skipDescendants()
                continue
            }
            if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                entries.skipDescendants()
                continue
            }
            switch try probe(url) {
            case .remoteOnly: return .remoteOnly
            case .localOnly: result = .localOnly
            default: break
            }
        }
        if let failure { throw failure }
        return result
    }

    nonisolated private static func metadataStorage(_ url: URL) throws -> BrowserItem.Storage {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { return .remoteOnly }
        let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey])
        if values.ubiquitousItemDownloadingStatus == .notDownloaded { return .remoteOnly }
        return values.ubiquitousItemIsUploaded == false ? .localOnly : .available
    }

    func downloadFolder(_ folder: URL, operation: DownloadOperation) async throws -> URL {
        var directories = [folder]
        while let dir = directories.popLast() {
            try Task.checkCancellation()
            if Self.requiresMaterialization(dir) { _ = try await download(dir, operation: operation) }
            let children = try await Task.detached(priority: .utility) {
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
                return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)).compactMap { url -> (URL, Bool)? in
                    guard !SyncEngine.ignored(url.lastPathComponent) else { return nil }
                    let metadata = try url.resourceValues(forKeys: keys)
                    guard metadata.isSymbolicLink != true else { return nil }
                    if metadata.isDirectory == true { return (url, true) }
                    return try Self.metadataStorage(url) == .remoteOnly ? (url, false) : nil
                }
            }.valueCancellable()
            for (child, directory) in children {
                if directory { directories.append(child) }
                else {
                    operation.addFiles(1)
                    _ = try await download(child, operation: operation)
                    operation.finishFile()
                }
            }
        }
        invalidateFolders()
        operation.finishFile()
        return folder
    }

    private func sampleObservedItems() async {
        let all = observed.values.reduce(into: Set<URL>()) { $0.formUnion($1) }.subtracting(requests.keys)
        let ordered = all.sorted { $0.path < $1.path }
        if sampleOffset >= ordered.count { sampleOffset = 0 }
        let end = min(sampleOffset + 256, ordered.count)
        let urls = Set(ordered[sampleOffset..<end]).union(directions.keys).subtracting(requests.keys)
        sampleOffset = end
        let samples = await Task.detached(priority: .utility) { [read] in
            urls.map { url in (url, try? read(url)) }
        }.value
        guard !Task.isCancelled else { return }
        let visible = observed.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
        availability = availability.filter { visible.contains($0.key) }
        hiddenDownloads.formIntersection(visible.union(directions.keys).union(requests.keys))
        var presenceChanged = false
        for (url, status) in samples where !requests.contains(url) && (visible.contains(url) || directions[url] != nil) {
            guard let status else { update(nil, for: url); continue }
            if visible.contains(url), let prior = availability.updateValue(status.available, forKey: url),
               prior != status.available { presenceChanged = true }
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
            if progress[url] != next { progress[url] = next }
            if direction == .download {
                for operation in grouped[url, default: [:]].values { operation.reportPercent(percent) }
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

    nonisolated static func requiresMaterialization(_ url: URL) -> Bool {
        if isDataless(url) { return true }
        return (try? readStatus(url).available) == false
    }

    nonisolated private static func readStatus(_ url: URL) throws -> Status {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                                                        .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey,
                                                        .ubiquitousItemDownloadingErrorKey])
        let dataless = isDataless(url)
        let mayBeTransferring = dataless || values.ubiquitousItemDownloadingStatus != .current ||
            values.ubiquitousItemIsUploaded != true || values.ubiquitousItemIsUploading == true ||
            values.ubiquitousItemIsDownloading == true
        let metadata = mayBeTransferring ? NSMetadataItem(url: fresh) : nil
        func flag(_ key: String) -> Bool { (metadata?.value(forAttribute: key) as? NSNumber)?.boolValue == true }
        func fraction(_ key: String) -> Int? {
            guard let percent = (metadata?.value(forAttribute: key) as? NSNumber)?.doubleValue,
                  percent.isFinite, (0...100).contains(percent) else { return nil }
            return Int(percent)
        }
        let indexedStatus = metadata?.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
        let notDownloaded = values.ubiquitousItemDownloadingStatus == .notDownloaded ||
            (values.ubiquitousItemDownloadingStatus == nil && indexedStatus == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded)
        let available = !notDownloaded && !dataless
        let downloadPercent = fraction(NSMetadataUbiquitousItemPercentDownloadedKey)
        let uploadPercent = fraction(NSMetadataUbiquitousItemPercentUploadedKey)
        let downloading = values.ubiquitousItemIsDownloading == true || flag(NSMetadataUbiquitousItemIsDownloadingKey)
            || (!available && (1..<100).contains(downloadPercent ?? 0))
        let uploading = values.ubiquitousItemIsUploading == true || flag(NSMetadataUbiquitousItemIsUploadingKey)
            || (values.ubiquitousItemIsUploaded == false && (1..<100).contains(uploadPercent ?? 0))
        let direction: Direction? = downloading ? .download : (uploading ? .upload : nil)
        let percent = direction == .upload ? uploadPercent : downloadPercent
        return Status(available: available, direction: direction, percent: percent,
                      error: values.ubiquitousItemDownloadingError?.localizedDescription)
    }
}
