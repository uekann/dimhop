import DimhopCore
import AppKit
import Combine
import CoreServices
import Darwin
import Foundation
import Network
import ProviderBridge

@MainActor
final class SyncCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle, queued, paused, syncing, ready(Date), failed(String)
    }

    enum Gate: Equatable {
        case checking, offline, lowPower, open

        static func evaluate(online: Bool?, lowPower: Bool) -> Self {
            guard let online else { return .checking }
            guard online else { return .offline }
            return lowPower ? .lowPower : .open
        }

        var message: String {
            switch self {
            case .checking: return tr("接続を確認中", "Checking network")
            case .offline: return tr("オフライン", "Offline")
            case .lowPower: return tr("低電力モードで一時停止", "Paused in Low Power Mode")
            case .open: return tr("同期可能", "Ready to sync")
            }
        }
    }

    @Published private(set) var gate: Gate = .checking
    @Published private(set) var phases: [String: Phase] = [:]
    @Published private(set) var conflicts: [String: Int] = [:]
    @Published private(set) var revision = 0
    let uploadActivity = PassthroughSubject<Void, Never>()
    @Published private(set) var transfers: [String: FileTransferProgress] = [:]
    @Published var providerRoots: [String: URL] = [:]
    @Published var providerIssues: [String: String] = [:]
    var providerAllowsEviction: ((Configuration.Remote, String, FileStamp) async -> Bool)?
    var providerResidencyChanged: ((Configuration.Remote, String, FileStamp, Bool) -> Void)?
    let iCloud = ICloudTransfers()
    let directoryCache = DirectoryListingCache()

    private var inventories: [String: [String: FileStamp]] = [:]
    private var config = Configuration()
    private var configured = false
    private let monitor = NWPathMonitor()
    private var engines: [String: SyncEngine] = [:]
    private let makeSession: () -> RcloneSession
    private let thumbnails = NSCache<NSString, NSImage>()
    private var thumbnailTasks: [URL: Task<NSImage?, Never>] = [:]
    private var thumbnailIdentities: [String: String] = [:]
    private var thumbnailMisses: [URL: Date] = [:]
    private var online: Bool?
    private var power: NSObjectProtocol?
    private var ticker: Task<Void, Never>?
    private var retentionTicker: Task<Void, Never>?
    private var pendingRetention: Set<String> = []
    let cachePolicy: CachePolicy
    private var cacheSweep: Task<Void, Never>?
    private var lastCacheSweep = Date.distantPast
    private var cacheWaits: [UUID: DownloadSpace.Wait] = [:]
    @Published private(set) var spaceNeeded: Int64?
    private let inspectSpace: @Sendable (URL) throws -> DownloadSpace.Volume
    private lazy var diskSpace = DownloadSpace(inspect: inspectSpace) { [weak self] id, wait in
        await self?.spaceChanged(id, wait)
    }
    private var parkedSync: [String: Task<Void, Never>] = [:]
    private var uploadsWaitingForSpace: Set<String> = []
    private var restorePins: Set<String> = []
    private var pinJobs: [String: Task<Void, Never>] = [:]
    private var workers: [String: Task<Void, Never>] = [:]
    private var queued: Set<String> = []
    private var retrySchedule: [String: (delay: TimeInterval, after: Date)] = [:]
    private var requested: [String] = []
    private var paused: Set<String> = []
    private static let syncLimit = 3
    private var activeUploadSelections: [String: Set<String>] = [:]
    private struct UploadRequest {
        var paths: Set<String> = []
        var progress: FileTransferProgress
        var key: String { "upload-now/" + progress.id.uuidString }
    }
    private var manualUploads: [String: UploadRequest] = [:]
    private var retryUploads: [String: Set<String>] = [:]
    private var manualWorkers: [String: String] = [:]
    private struct Directory: Hashable {
        let profile: String
        let path: String
    }
    private var listings: [Directory: Task<Void, Never>] = [:]
    private var listingErrors: [Directory: (label: String, detail: String)] = [:]
    private var listed: [Directory: Date] = [:]
    private var listedTrees: [Directory: Date] = [:]
    private static let listingLifetime: TimeInterval = 600
    private lazy var downloads = DownloadRequests<Directory, SyncEngine.FetchResult> { [weak self] in self?.revision += 1 }
    private var folderDownloads: [Directory: Int] = [:]
    private let reads = DownloadReadQueue()
    private struct FileRead {
        let id = UUID()
        var priority: DownloadPriority
    }
    private var fileReads: [Directory: FileRead] = [:]
    private struct VideoCache {
        let source: RemoteVideoSource
        let file: URL
        let version: FileStamp
        var viewers = 1
        var completion: Task<Void, Never>?
        var retryAfter = Date.distantPast
    }
    private var videos: [Directory: VideoCache] = [:]
    private var videoOperations: [UUID: Directory] = [:]
    private struct ActiveDownload {
        let cancel: () -> Void
        let wait: () async -> Void
    }
    private var activeDownloads: [UUID: ActiveDownload] = [:]
    private var providerUploads: [String: UUID] = [:]
    private var uploadPaths: [String: String] = [:]
    private var backgroundReads: [String: String] = [:]
    private var automaticProviderEvictions: Set<Directory> = []
    private var retainedCopies: [Directory: Int] = [:]
    private var mutatingProfiles: Set<String> = []
    private var localWatcher: FSEventStreamRef?
    let deletionRegister: DeletionRegister
    private var expiringDeletions: Set<String> = []
    private var holdingBatches: [String: Int] = [:]
    private let stateDirectory: URL
    private var mountCleanup: Task<Void, Never>?

    init(inspectSpace: @escaping @Sendable (URL) throws -> DownloadSpace.Volume = { try DownloadSpace.volume(at: $0) },
         stateDirectory: URL = URL.dimhopSupport.appending(path: "Sync"),
         makeSession: @escaping () -> RcloneSession = { RcloneSession() }) {
        thumbnails.countLimit = 1024
        self.makeSession = makeSession
        self.inspectSpace = inspectSpace
        self.stateDirectory = stateDirectory
        cachePolicy = CachePolicy(directory: stateDirectory)
        deletionRegister = DeletionRegister(directory: stateDirectory.appending(path: "DeletedItems"))
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                self?.online = available
                self?.updateGate()
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.dimhop.network"))
        power = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateGate() }
        }
    }

    deinit {
        monitor.cancel()
        if let power { NotificationCenter.default.removeObserver(power) }
        ticker?.cancel()
        cacheSweep?.cancel()
        retentionTicker?.cancel()
        for task in parkedSync.values { task.cancel() }
        for task in pinJobs.values { task.cancel() }
        for worker in workers.values { worker.cancel() }
        for job in listings.values { job.cancel() }
        for job in activeDownloads.values { job.cancel() }
        for video in videos.values { video.completion?.cancel() }
        if let localWatcher { Self.stopWatching(localWatcher) }
        mountCleanup?.cancel()
    }

    func configure(_ settings: Configuration) {
        let config = Configuration(general: .init(rclone_path: settings.general?.rclone_path, icloud_path: settings.general?.icloud_path),
                                   sync: settings.sync, remote: settings.remote)
        guard !configured || config != self.config else { return }
        configured = true
        cacheSweep?.cancel()
        lastCacheSweep = .distantPast
        uploadsWaitingForSpace.removeAll()
        for task in pinJobs.values { task.cancel() }
        pinJobs.removeAll()
        restorePins = Set(config.remotes.filter(\.active).map(\.id))
        for task in parkedSync.values { task.cancel() }
        parkedSync.removeAll()
        cachePolicy.keepIdentities(Set(config.remotes.map { $0.identity(icloud: config.iCloud) }))
        let old = self.config
        if old.remotes != config.remotes || old.iCloud != config.iCloud { directoryCache.clear() }
        for task in thumbnailTasks.values { task.cancel() }
        thumbnails.removeAllObjects()
        thumbnailIdentities = Dictionary(uniqueKeysWithValues: config.remotes.filter(\.active).map { ($0.id, $0.identity(icloud: config.iCloud)) })
        thumbnailMisses.removeAll()
        let closing = Array(downloads.jobs.values)
        let closingOperations = activeDownloads.values.map(\.wait)
        let closingSync = Array(workers.values)
        let changed = engines.filter { id, engine in
            !config.remotes.contains(where: { $0.id == id && $0.active && $0 == engine.profile }) ||
                config.general?.rclone_path != old.general?.rclone_path || config.iCloud != old.iCloud
        }
        let shutdown = changed.values.map { engine in Task { await engine.session.shutdown() } }
        for id in changed.keys { engines[id] = nil }
        let closingLists = Array(listings.values)
        let closingVideo = videos.values.compactMap(\.completion)
        self.config = config
        activeUploadSelections = [:]
        retryUploads.removeAll()
        retrySchedule.removeAll()
        requested.removeAll()
        queued = Set(config.remotes.filter(\.active).map(\.id))
        pendingRetention.removeAll()
        paused.formIntersection(config.remotes.filter(\.active).map(\.id))
        for request in manualUploads.values { transfers[request.key] = nil }
        manualUploads = [:]
        phases = Dictionary(uniqueKeysWithValues: paused.map { ($0, .paused) })
        for profile in config.remotes where profile.active {
            do {
                try FileManager.default.createDirectory(at: profile.root, withIntermediateDirectories: true)
            } catch {
                phases[profile.id] = .failed(tr("同期フォルダを作成できません", "Could Not Create Mirror") + " · " + error.localizedDescription)
            }
        }
        configureLocalWatch(config.remotes.filter(\.active).map(\.root))
        for worker in workers.values { worker.cancel() }
        cancelListings()
        discardVideoCaches()
        cancelDownloads(DimhopError(tr("同期設定が変更されました。", "Sync settings changed.")))
        inventories = [:]
        conflicts = [:]
        for profile in config.remotes where profile.active {
            let file = stateDirectory.appending(path: "\(profile.id).json")
            if let journal = try? SyncJournal.read(at: file, identity: profile.identity(icloud: config.iCloud)) {
                inventories[profile.id] = journal.entries.compactMapValues(\.remote)
                conflicts[profile.id] = journal.entries.values.filter(\.conflict).count
            }
            if let index = RemoteInventory.read(indexFile(profile.id), identity: profile.identity(icloud: config.iCloud)) {
                inventories[profile.id] = index.files
                for (path, date) in index.directories { listed[Directory(profile: profile.id, path: path)] = date }
                for (path, date) in index.trees { listedTrees[Directory(profile: profile.id, path: path)] = date }
            }
        }
        reconcileMounts(config, previous: old, sync: closingSync + shutdown + closingLists + closingVideo, downloads: closing, operations: closingOperations)
        revision += 1
        if old.interval != config.interval || ticker == nil {
            ticker?.cancel()
            ticker = config.interval.map { interval in
                Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                        self?.requestSync()
                    }
                }
            }
        }
        retentionTicker?.cancel()
        if config.sync?.cacheTargetBytes != nil || config.remotes.contains(where: { $0.active && $0.expiresDownloads }) {
            retentionTicker = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    self?.requestRetention(periodic: true)
                }
            }
        }
        requestSync()
    }

    func credentialsChanged(for id: String) {
        if let session = engines.removeValue(forKey: id)?.session { Task { await session.shutdown() } }
        workers[id]?.cancel()
        syncNow(id)
    }

    private func reconcileMounts(_ settings: Configuration, previous: Configuration, sync: [Task<Void, Never>],
                                 downloads: [Task<Void, Never>], operations: [() async -> Void]) {
        // Persist identifiers, never user-supplied paths, so an offline configuration edit can be reconciled safely.
        let registry = stateDirectory.appending(path: "ManagedRemotes.json")
        let saved = (try? Data(contentsOf: registry)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        let current = Set(settings.remotes.map(\.id))
        let prior = saved.union(previous.remotes.map(\.id))
        let pending = prior.subtracting(current)
        func record(_ ids: Set<String>) {
            do {
                try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
                try JSONEncoder().encode(ids.sorted()).write(to: registry, options: .atomic)
            } catch { NSLog("dimhop: %@", error.localizedDescription) }
        }
        record(current.union(pending))
        let priorCleanup = mountCleanup
        mountCleanup = Task { [weak self] in
            await priorCleanup?.value
            for worker in sync { await worker.value }
            for download in downloads { await download.value }
            for operation in operations { await operation() }
            guard let self, !Task.isCancelled, self.config == settings else { return }
            RemoteInventory.finishPendingWrites()
            var retry = Set<String>()
            for id in pending where id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$"#, options: .regularExpression) != nil {
                while mutatingProfiles.contains(id) {
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled || self.config != settings { return }
                }
                do {
                    let root = previous.remotes.first { $0.id == id }?.root ?? Configuration.Remote.mirrors.appending(path: id)
                    if previous.remotes.first(where: { $0.id == id })?.backingRoot == nil {
                        let expected = Configuration.Remote.mirrors.appending(path: id)
                        guard root.standardizedFileURL.path == expected.standardizedFileURL.path,
                              root.canonicalDirectory.path == URL.dimhopHome.canonicalDirectory
                                .appending(path: "Library/Application Support/dimhop/Mirrors").appending(path: id).path else {
                            throw DimhopError(tr("同期フォルダがリンクに置き換わっています。", "The mirror location is a symbolic link."))
                        }
                    }
                    try removeMirror(root)
                    for file in [stateDirectory.appending(path: id + ".json"), indexFile(id),
                                 stateDirectory.appending(path: "Downloads/" + id), stateDirectory.appending(path: "Provider/" + id + ".json"),
                                 stateDirectory.appending(path: "Thumbnails/" + id)] where FileManager.default.fileExists(atPath: file.path) {
                        try FileManager.default.removeItem(at: file)
                    }
                } catch { retry.insert(id); log(id, "remove", [error.localizedDescription]) }
            }
            record(current.union(retry))
        }
    }

    private func removeMirror(_ root: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        let protected = [URL.dimhopHome, URL.dimhopSupport, URL.dimhopConfig.deletingLastPathComponent(), config.iCloud]
            + [.desktopDirectory, .documentDirectory, .downloadsDirectory, .libraryDirectory, .applicationDirectory].flatMap {
                fm.urls(for: $0, in: .userDomainMask)
            }
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isVolumeKey])
        guard values.isDirectory == true, values.isSymbolicLink != true, values.isVolume != true,
              !protected.contains(where: { $0.canonicalDirectory.relativePath(in: root.canonicalDirectory) != nil }) else {
            throw DimhopError(tr("同期フォルダを安全に取り外せません。", "Could not safely remove the mirror folder.") + " · " + root.path)
        }
        do { try fm.trashItem(at: root, resultingItemURL: nil) }
        catch {
            let backup = root.deletingLastPathComponent().appending(path: ".\(root.lastPathComponent).dimhop-recovered-\(UUID())")
            try fm.moveItem(at: root, to: backup)
        }
    }

    private func updateGate() {
        let next = Gate.evaluate(online: online, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard next != gate else { return }
        gate = next
        if gate == .open {
            retrySchedule.removeAll()
            restorePins = Set(config.remotes.filter(\.active).map(\.id))
            requestSync()
        } else {
            queued.formUnion(workers.keys)
            for task in parkedSync.values { task.cancel() }
            parkedSync.removeAll()
            uploadsWaitingForSpace.removeAll()
            for task in pinJobs.values { task.cancel() }
            pinJobs.removeAll()
            for (id, paths) in activeUploadSelections { retryUploads[id, default: []].formUnion(paths) }
            for worker in workers.values { worker.cancel() }
            cancelListings(clearCache: false)
            for (id, phase) in phases where phase == .syncing { phases[id] = .idle }
            cancelDownloads(DimhopError(gate.message))
        }
        revision += 1
    }

    private func cancelListings(clearCache: Bool = true) {
        for job in listings.values { job.cancel() }
        listings.removeAll()
        listingErrors.removeAll()
        if clearCache { listed.removeAll(); listedTrees.removeAll() }
    }

    private func configureLocalWatch(_ roots: [URL]) {
        if let localWatcher { Self.stopWatching(localWatcher) }
        localWatcher = nil
        guard !roots.isEmpty else { return }
        let paths = roots.map { $0.canonicalDirectory.path }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents |
                                           kFSEventStreamCreateFlagIgnoreSelf | kFSEventStreamCreateFlagWatchRoot |
                                           kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, { _, context, count, eventPaths, flags, _ in
            guard let context else { return }
            let events = Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            let changes = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed |
                                 kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagMustScanSubDirs)
            let paths = events.prefix(count).enumerated().compactMap { index, path -> String? in
                guard flags[index] & changes != 0, !SyncEngine.ignored(path) else { return nil }
                // Renames also report the old name. A vanished entry needn't interrupt an active scan.
                var metadata = stat()
                if lstat(path, &metadata) != 0 && (errno == ENOENT || errno == ENOTDIR) { return nil }
                return path
            }
            guard !paths.isEmpty else { return }
            let owner = Unmanaged<SyncCoordinator>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor [weak owner] in owner?.prioritizeUploads(paths.map(URL.local), force: false) }
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        if FSEventStreamStart(stream) { localWatcher = stream }
        else { Self.stopWatching(stream) }
    }

    private nonisolated static func stopWatching(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    func prioritizeUploads(_ files: [URL], force: Bool) {
        var changes: [String: Set<String>] = [:]
        for file in files {
            guard let profile = profile(for: file) ?? config.remotes.first(where: {
                $0.active && file.relativePath(in: $0.root.canonicalDirectory) != nil
            }), let path = file.relativePath(in: profile.root) ?? file.relativePath(in: profile.root.canonicalDirectory),
                  (force || !paused.contains(profile.id)), !SyncEngine.ignored(path) else { continue }
            changes[profile.id, default: []].insert(path)
        }
        for (id, paths) in changes {
            guard let profile = config.remotes.first(where: { $0.id == id }) else { continue }
            let title = tr("\(profile.title) にアップロード", "Uploading to \(profile.title)")
            var request = manualUploads[id] ?? UploadRequest(progress: FileTransferProgress(id: UUID(), title: title, total: 1, cancellable: true))
            request.paths.formUnion(retryUploads.removeValue(forKey: id) ?? [])
            request.paths.formUnion(paths)
            request.progress.total = request.paths.count
            manualUploads[id] = request
            publishTransfer(request.progress, for: request.key)
            if force { paused.remove(id); retrySchedule[id] = nil }
            if manualWorkers[id] == nil && uploadPaths[id] == nil && backgroundReads[id] == nil, let worker = workers[id] {
                queued.insert(id)
                worker.cancel()
            }
        }
        if !changes.isEmpty { uploadActivity.send(); startSyncWorkers() }
    }

    var logsDirectory: URL { RemoteLog.directory(for: stateDirectory) }

    func logProvider(_ id: String, level: String, _ message: String) {
        RemoteLog(stateDirectory: stateDirectory, profileID: id).write(level, operation: "file-provider", messages: [message])
    }

    func openLogsDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        return logsDirectory
    }

    private func log(_ id: String, _ operation: String, _ errors: [String]) {
        RemoteLog(stateDirectory: stateDirectory, profileID: id).write("ERROR", operation: operation, messages: errors)
    }

    func syncNow(_ id: String? = nil) {
        let ids = config.remotes.filter { $0.active && (id == nil || $0.id == id) }.map(\.id)
        for id in ids {
            paused.remove(id)
            retrySchedule[id] = nil
            resumePendingUploads(id)
            if !requested.contains(id) { requested.append(id) }
            queued.insert(id)
        }
        startSyncWorkers()
    }

    func stopSync(_ id: String) {
        paused.insert(id)
        uploadsWaitingForSpace.remove(id)
        pinJobs.removeValue(forKey: id)?.cancel()
        parkedSync.removeValue(forKey: id)?.cancel()
        if let token = providerUploads[id] { activeDownloads[token]?.cancel() }
        requested.removeAll { $0 == id }
        queued.remove(id)
        pendingRetention.remove(id)
        if let request = manualUploads.removeValue(forKey: id) { transfers[request.key] = nil }
        phases[id] = .paused
        workers[id]?.cancel()
        startSyncWorkers()
    }

    private func resumePendingUploads(_ id: String) {
        guard let paths = retryUploads.removeValue(forKey: id),
              let profile = config.remotes.first(where: { $0.id == id }) else { return }
        prioritizeUploads(paths.map { profile.root.appending(path: $0) }, force: false)
    }

    func requestSync() {
        for profile in config.remotes where profile.active && !paused.contains(profile.id) && workers[profile.id] == nil {
            guard (retrySchedule[profile.id]?.after ?? .distantPast) <= Date() else { continue }
            queued.insert(profile.id)
            resumePendingUploads(profile.id)
        }
        startSyncWorkers()
        startVideoCompletion()
        expireDeletions()
    }

    func isPinned(_ file: URL) -> Bool {
        guard let profile = profile(for: file), let identity = thumbnailIdentities[profile.id],
              let path = file.relativePath(in: profile.root) else { return false }
        return cachePolicy.isPinned(path, identity: identity)
    }

    func setPinned(_ pinned: Bool, files: [URL]) throws {
        guard let first = files.first, let profile = profile(for: first), let identity = thumbnailIdentities[profile.id] else {
            throw ProviderBridge.Failure.unsupported
        }
        let paths = try files.map { file -> String in
            guard let path = file.relativePath(in: profile.root), SyncEngine.validRelative(path), !SyncEngine.ignored(path),
                  let version = inventories[profile.id]?[path], version.isDirectory != true
            else { throw ProviderBridge.Failure.unsupported }
            return path
        }
        try cachePolicy.setPinned(pinned, paths: paths, identity: identity)
        revision += 1
        if !pinned { requestCacheSweep() }
    }

    private func restorePinnedCopies(in profile: Configuration.Remote) {
        let id = profile.id, settings = config
        guard restorePins.remove(id) != nil, pinJobs[id] == nil, let identity = thumbnailIdentities[id] else { return }
        let paths = cachePolicy.pinnedPaths(identity: identity).sorted().filter {
            SyncEngine.validRelative($0) && !SyncEngine.ignored($0) && !FileManager.default.fileExists(atPath: profile.root.appending(path: $0).path)
        }
        guard !paths.isEmpty else { return }
        pinJobs[id] = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { pinJobs[id] = nil } }
            do {
                try await withDownload(title: tr("固定したファイルを取得", "Downloading Kept Files"), count: paths.count, priority: .background) { operation in
                    for path in paths {
                        try Task.checkCancellation()
                        guard self.config == settings, !self.paused.contains(id) else { throw CancellationError() }
                        if self.cachePolicy.isPinned(path, identity: identity) {
                            do { _ = try await self.materialize(profile.root.appending(path: path), priority: .background) }
                            catch is CancellationError { throw CancellationError() }
                            catch { self.log(id, "keep-local", [path + " · " + error.localizedDescription]) }
                        }
                        operation.finishFile()
                    }
                }
            } catch { /* Cancellation leaves the pin available for the next connection. */ }
        }
    }

    private func spaceChanged(_ id: UUID, _ wait: DownloadSpace.Wait?) {
        cacheWaits[id] = wait
        spaceNeeded = cacheWaits.values.map(\.missing).max()
        if wait != nil { requestCacheSweep() }
        if cacheWaits.isEmpty, !uploadsWaitingForSpace.isEmpty {
            uploadsWaitingForSpace.removeAll()
            startSyncWorkers()
        }
    }

    var displayedTransfers: [FileTransferProgress] {
        var result = transfers
        for (id, wait) in cacheWaits {
            let key = wait.transfer ?? "space/" + id.uuidString
            if result[key] == nil {
                result[key] = FileTransferProgress(id: id, title: tr("ダウンロード", "Download"), total: 1, cancellable: true)
            }
            let shortfall = max(result[key]?.missingBytes ?? 0, wait.missing)
            result[key]?.missingBytes = shortfall
        }
        return Array(result.values)
    }

    private func requestCacheSweep() {
        guard let target = config.sync?.cacheTargetBytes, gate == .open, cacheSweep == nil else { return }
        let settings = config
        lastCacheSweep = .now
        cacheSweep = Task { [weak self] in
            guard let self else { return }
            defer { cacheSweep = nil }
            await trimCache(to: target, settings: settings)
        }
    }

    /// Sort once across all remotes. Run each verified eviction in its profile's journal-writing slot.
    private func trimCache(to target: Int64, settings: Configuration) async {
        var files: [(Configuration.Remote, SyncEngine.CachedFile)] = []
        for profile in settings.remotes where profile.active {
            guard !Task.isCancelled, config == settings else { return }
            do {
                let engine = try makeEngine(profile, config: settings)
                let cached = try await Task.detached(priority: .utility) { try engine.cachedFiles() }.valueCancellable()
                files += cached.map { (profile, $0) }
            } catch { if !Task.isCancelled { log(profile.id, "cache", [error.localizedDescription]) } }
        }
        var total = files.reduce(Int64(0)) { $0 + $1.1.bytes }
        guard total > target || !cacheWaits.isEmpty else { return }
        let ranked = files.map { profile, file in
            (profile, file, cachePolicy.lastUse(file.path, identity: thumbnailIdentities[profile.id] ?? "", installed: file.installed))
        }.sorted { ($0.2, $0.0.id, $0.1.path) < ($1.2, $1.0.id, $1.1.path) }
        var freed: [dev_t: Int64] = [:]
        var unavailable: Set<String> = []
        let needed = Dictionary(grouping: cacheWaits.values, by: \.volume).mapValues { $0.map(\.missing).max() ?? 0 }
        for (profile, file, _) in ranked {
            guard !Task.isCancelled, config == settings, gate == .open else { return }
            let overTarget = total > target
            let waiting = Set(cacheWaits.filter { $0.value.volume == file.volume }.keys)
            if !overTarget && (waiting.isEmpty || (needed[file.volume] ?? 0) <= freed[file.volume, default: 0]) { continue }
            let id = profile.id
            guard file.bytes > 0, !unavailable.contains(id), let identity = thumbnailIdentities[id], workers[id] == nil, workers.count < Self.syncLimit,
                  !copyInUse(file.path, in: profile), !cachePolicy.isRecent(file.path, identity: identity, installed: file.installed, now: .now),
                  let engine = try? makeEngine(profile, config: settings) else { continue }
            var removed = false
            let job = Task {
                do {
                    let outcome = try await engine.run(retentionOnly: true, capacityPath: file.path, inUse: { @MainActor [weak self] path in
                        guard let self, self.config == settings, self.gate == .open else { return true }
                        if !overTarget && waiting.isDisjoint(with: self.cacheWaits.keys) { return true }
                        return self.copyInUse(path, in: profile) || self.cachePolicy.isRecent(path, identity: identity, installed: file.installed, now: .now)
                    }, allowEviction: { [weak self] path, stamp in
                        await self?.allowEviction(of: path, stamp: stamp, in: profile) ?? false
                    })
                    if !outcome.remote.isEmpty {
                        removed = true
                        didExpire(outcome.remote, in: profile)
                    }
                    if !outcome.errors.isEmpty { log(id, "cache", outcome.errors) }
                    if outcome.connectionInterrupted { unavailable.insert(id) }
                } catch { if !Task.isCancelled { log(id, "cache", [error.localizedDescription]) } }
                automaticProviderEvictions = automaticProviderEvictions.filter { $0.profile != id }
                workers[id] = nil
                startSyncWorkers()
            }
            workers[id] = job
            await job.value
            if removed { total -= file.bytes; freed[file.volume, default: 0] += file.bytes }
        }
    }

    func requestRetention(periodic: Bool = false) {
        if !periodic || !cacheWaits.isEmpty || Date().timeIntervalSince(lastCacheSweep) >= 60 { requestCacheSweep() }
        for profile in config.remotes where profile.active && profile.expiresDownloads && !paused.contains(profile.id) && workers[profile.id] == nil {
            pendingRetention.insert(profile.id)
        }
        startSyncWorkers()
    }

    private func startSyncWorkers() {
        guard gate == .open, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let now = Date()
        let available = config.remotes.filter { profile in
            let id = profile.id
            let upload = manualUploads[id] != nil
            let due = (retrySchedule[id]?.after ?? .distantPast) <= now
            return profile.active && !paused.contains(id) && !mutatingProfiles.contains(id) &&
                holdingBatches[id] == nil && workers[id] == nil && !uploadsWaitingForSpace.contains(id) &&
                (upload || pendingRetention.contains(id) || (parkedSync[id] == nil && queued.contains(id) && (due || requested.contains(id))))
        }
        let manual = available.filter { manualUploads[$0.id] != nil }.sorted {
            manualUploads[$0.id]!.progress.started < manualUploads[$1.id]!.progress.started
        }
        let explicit = requested.compactMap { id in available.first { $0.id == id && manualUploads[id] == nil && parkedSync[id] == nil } }
        let other = available.filter { manualUploads[$0.id] == nil && !requested.contains($0.id) }
        let automatic = other.filter { parkedSync[$0.id] == nil && queued.contains($0.id) && (retrySchedule[$0.id]?.after ?? .distantPast) <= now }
        let full = Set((automatic + explicit).map(\.id))
        let ordered = manual + explicit + automatic + other.filter { !full.contains($0.id) }
        for profile in ordered {
            let id = profile.id
            guard workers.count < Self.syncLimit else {
                if !pendingRetention.contains(id) || full.contains(id) || manualUploads[id] != nil { phases[id] = .queued }
                continue
            }
            let upload = manualUploads.removeValue(forKey: id)
            let refresh = upload == nil && requested.contains(id)
            let retentionOnly = upload == nil && !full.contains(id)
            if upload == nil { pendingRetention.remove(id) }
            if upload == nil && !retentionOnly {
                queued.remove(id)
                requested.removeAll { $0 == id }
            } else if let upload {
                activeUploadSelections[id] = upload.paths
                manualWorkers[id] = upload.key
            }
            let current = config
            if !retentionOnly { phases[id] = .syncing }
            workers[id] = Task { [weak self] in
                guard let self else { return }
                await perform(profile, config: current, manual: upload, refresh: refresh, retentionOnly: retentionOnly)
                automaticProviderEvictions = automaticProviderEvictions.filter { $0.profile != id }
                workers[id] = nil
                activeUploadSelections[id] = nil
                manualWorkers[id] = nil
                if upload != nil { uploadActivity.send() }
                if uploadsWaitingForSpace.contains(id) { requestCacheSweep() }
                startSyncWorkers()
            }
        }
    }

    private func perform(_ profile: Configuration.Remote, config: Configuration,
                         manual: UploadRequest?, refresh: Bool, retentionOnly: Bool) async {
        let id = profile.id
        let cached = manual != nil ? files(for: profile) : nil
        let progressKey = manual?.key ?? "sync/" + id
        defer {
            if !retentionOnly {
                if manualUploads[id]?.key != progressKey { retireTransfer(progressKey) }
                saveInventory(id)
            }
        }
        do {
            try Task.checkCancellation()
            let engine = try makeEngine(profile, config: config)
            let outcome = try await Task.detached(priority: .utility) { [weak self] in
                try await DownloadSpace.$holdsSyncWorker.withValue(true) {
                    try await engine.run(inventory: cached, retentionOnly: retentionOnly,
                                         uploadSelection: manual?.paths, directoryListing: { [weak self] path in
                        guard let self else { throw CancellationError() }
                        return try await self.listForSync(path, using: engine, config: config, refresh: refresh)
                    }, inUse: { [weak self] path in
                        await self?.copyInUse(path, in: profile) ?? true
                    }, allowEviction: { [weak self] path, stamp in
                        await self?.allowEviction(of: path, stamp: stamp, in: profile) ?? false
                    }, didEvict: { [weak self] files in
                        await self?.didExpire(files, in: profile)
                    }) { [weak self] progress in
                        guard !Task.isCancelled else { return }
                        var display = manual?.progress ?? progress
                        display.cancellable = true
                        display.total = progress.total
                        display.completed = progress.completed
                        await self?.publishTransfer(display, for: progressKey)
                    } beforeUpload: { [weak self] path in
                        try await self?.beginUpload(path, for: id, manual: manual != nil)
                    } didUpload: { [weak self] path, stamp in
                        await self?.endUpload(path, stamp: stamp, for: id)
                    } didRead: { [weak self] path, started in
                        await self?.backgroundDownload(path, for: id, started: started)
                    }
                }
            }.valueCancellable()
            try Task.checkCancellation()
            guard self.config == config, gate == .open else { return }
            if retentionOnly {
                if !outcome.errors.isEmpty { log(id, "retention", outcome.errors) }
                if conflicts[id] != outcome.conflicts { conflicts[id] = outcome.conflicts }
                return
            }
            if outcome.retryUploads.isEmpty { retrySchedule[id] = nil }
            else if outcome.connectionInterrupted { deferNetworkRetry(id) }
            conflicts[id] = outcome.conflicts
            for (path, downloaded) in outcome.residencyChanges where downloaded {
                if let stamp = outcome.remote[path] { providerResidencyChanged?(profile, path, stamp, true) }
            }
            if !paused.contains(id), !outcome.retryUploads.isEmpty {
                retryUploads[id, default: []].formUnion(outcome.retryUploads)
            }
            phases[id] = outcome.errors.first.map(Phase.failed) ?? (retryUploads[id]?.isEmpty == false ? .queued : .ready(Date()))
            log(id, manual == nil ? "sync" : "upload", outcome.errors)
            if manual == nil, outcome.errors.isEmpty { restorePinnedCopies(in: profile) }
            revision += 1
        } catch is DownloadSpace.YieldToDownload {
            guard !Task.isCancelled, self.config == config, !paused.contains(id) else { return }
            if let manual {
                if manualUploads[id] == nil { manualUploads[id] = manual }
                else { manualUploads[id]?.paths.formUnion(manual.paths) }
            } else { queued.insert(id) }
            phases[id] = .queued
        } catch let wait as DownloadSpace.Deferred {
            guard !Task.isCancelled, self.config == config, parkedSync[id] == nil else { return }
            if let manual { retryUploads[id, default: []].formUnion(manual.paths) }
            phases[id] = .queued
            let space = diskSpace
            parkedSync[id] = Task { [weak self] in
                do {
                    try await DownloadSpace.$transfer.withValue("sync/" + id) {
                        try await space.withSpace(for: wait.output, bytes: wait.bytes) {}
                    }
                    try Task.checkCancellation()
                    guard let self else { return }
                    parkedSync[id] = nil
                    syncNow(id)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    parkedSync[id] = nil
                    phases[id] = .failed(error.localizedDescription)
                }
            }
        } catch {
            if retentionOnly {
                if !Task.isCancelled { log(id, "retention", [error.localizedDescription]) }
                return
            }
            if Task.isCancelled || error is CancellationError {
                transfers[progressKey] = nil
                if self.config == config, phases[id] == .syncing { phases[id] = .idle }
            } else if self.config == config, gate == .open {
                phases[id] = .failed(error.localizedDescription)
                if RcloneDaemon.connectionInterrupted(error) { deferNetworkRetry(id) }
                log(id, manual == nil ? "sync" : "upload", [error.localizedDescription])
                // Setup or a local read can fail before the engine can identify individual items.
                if let manual, !paused.contains(id) { retryUploads[id, default: []].formUnion(manual.paths) }
            }
            revision += 1
        }
    }

    private func deferNetworkRetry(_ id: String) {
        let delay = min((retrySchedule[id]?.delay ?? 15) * 2, 300)
        retrySchedule[id] = (delay, Date().addingTimeInterval(delay))
    }

    private func beginUpload(_ path: String, for id: String, manual: Bool) async throws {
        while reads.hasForeground || !downloads.isEmpty || !folderDownloads.isEmpty {
            if !cacheWaits.isEmpty, config.sync?.cacheTargetBytes != nil {
                // Yield the journal to cache eviction while a higher-priority download waits for disk space.
                uploadsWaitingForSpace.insert(id)
                throw DownloadSpace.YieldToDownload()
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        try Task.checkCancellation()
        if !manual && manualUploads[id] != nil { throw CancellationError() }
        uploadPaths[id] = path
        uploadActivity.send()
    }

    private func endUpload(_ path: String, stamp: FileStamp?, for id: String) {
        if uploadPaths[id] == path { uploadPaths[id] = nil }
        if let stamp { inventories[id, default: [:]][path] = stamp }
        uploadActivity.send()
    }

    private func backgroundDownload(_ path: String, for id: String, started: Bool) {
        backgroundReads[id] = started ? path : nil
        revision += 1
    }

    private func publishTransfer(_ progress: FileTransferProgress, for key: String) {
        transfers[key] = progress
    }

    func progress(for id: String) -> FileTransferProgress? {
        transfers[manualWorkers[id] ?? "sync/" + id] ?? manualUploads[id]?.progress
    }

    private func retireTransfer(_ key: String) {
        guard let id = transfers[key]?.id else { return }
        Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            if self?.transfers[key]?.id == id { self?.transfers[key] = nil }
        }
    }

    func files(for profile: Configuration.Remote) -> [String: FileStamp] {
        inventories[profile.id] ?? [:]
    }

    func cacheInspector(for profile: Configuration.Remote) -> SyncEngine? {
        try? makeEngine(profile, config: config)
    }

    private func makeEngine(_ profile: Configuration.Remote, config: Configuration) throws -> SyncEngine {
        if let engine = engines[profile.id] { return engine }
        let binary = try Executable.locate("rclone", configured: config.general?.rclone_path)
        let engine = SyncEngine(profile: profile, iCloud: config.iCloud, executable: binary, stateDirectory: stateDirectory, session: makeSession(), diskSpace: diskSpace)
        engines[profile.id] = engine
        return engine
    }

    private func fresh(_ date: Date?) -> Bool {
        date.map { Date().timeIntervalSince($0) < Self.listingLifetime } == true
    }

    func knowsTree(_ path: String, in profile: Configuration.Remote) -> Bool {
        listedTrees.keys.contains { $0.profile == profile.id && ($0.path.isEmpty || path == $0.path || path.hasPrefix($0.path + "/")) }
    }

    func hasListing(for folder: URL, in profile: Configuration.Remote) -> Bool {
        guard let path = folder.relativePath(in: profile.root) else { return false }
        return listed[Directory(profile: profile.id, path: path)] != nil || knowsTree(path, in: profile)
    }

    func treePaths(for profile: Configuration.Remote) -> Set<String> {
        Set(listedTrees.keys.compactMap { $0.profile == profile.id ? $0.path : nil })
    }

    private func indexFile(_ id: String) -> URL { stateDirectory.appending(path: "Listings/").appending(path: id + ".json") }

    private func saveInventory(_ id: String) {
        guard let profile = config.remotes.first(where: { $0.id == id }) else { return }
        func timestamps(_ source: [Directory: Date]) -> [String: Date] {
            Dictionary(uniqueKeysWithValues: source.compactMap { key, date in key.profile == id ? (key.path, date) : nil })
        }
        RemoteInventory(identity: profile.identity(icloud: config.iCloud), files: files(for: profile),
                        directories: timestamps(listed), trees: timestamps(listedTrees)).save(indexFile(id))
    }

    private func publishTree(_ entries: [String: FileStamp], under key: Directory, began: Date, config: Configuration) {
        guard self.config == config, gate == .open else { return }
        let prefix = key.path.isEmpty ? "" : key.path + "/"
        let prior = inventories[key.profile] ?? [:]
        var result = prior.filter { !$0.key.hasPrefix(prefix) || $0.key == key.path }
        var complete = true
        result.updateListedFiles(entries)
        for (directory, timestamp) in listed where directory.profile == key.profile && timestamp > began {
            let folder = directory.path.isEmpty ? "" : directory.path + "/"
            guard folder.hasPrefix(prefix) else { continue }
            let directChild: (String) -> Bool = { $0 != directory.path && $0.hasPrefix(folder) && !$0.dropFirst(folder.count).contains("/") }
            // Preserve directory reads that completed after this recursive scan began.
            result = result.filter { !directChild($0.key) || prior[$0.key] != nil }
            let latest = prior.filter { directChild($0.key) }
            if latest.contains(where: { $0.value.isDirectory == true && entries[$0.key]?.isDirectory != true }) { complete = false }
            result.updateListedFiles(latest)
        }
        inventories[key.profile] = result
        listedTrees[key] = complete ? Date() : nil
        if !key.path.isEmpty { promoteKnownSubtrees(from: Directory(profile: key.profile, path: RemoteInventory.parent(of: key.path))) }
        saveInventory(key.profile)
        revision += 1
    }

    private func listForSync(_ path: String, using engine: SyncEngine, config: Configuration, refresh: Bool) async throws -> [String: FileStamp] {
        let id = engine.profile.id
        let key = Directory(profile: id, path: path)
        func cachedChildren() -> [String: FileStamp] {
            files(for: engine.profile).filter { RemoteInventory.parent(of: $0.key) == path }
        }
        try Task.checkCancellation()
        guard self.config == config else { throw CancellationError() }
        if !refresh && (fresh(listed[key]) || listedTrees.contains(where: { tree, date in
            tree.profile == id && fresh(date) && (tree.path.isEmpty || path == tree.path || path.hasPrefix(tree.path + "/"))
        })) { return cachedChildren() }
        let began = Date()
        let entries = try await engine.listDirectory(path)
        try Task.checkCancellation()
        guard self.config == config, gate == .open else { throw CancellationError() }
        if let newer = listed[key], newer > began { return cachedChildren() }
        publishDirectory(entries, for: key)
        revision += 1
        return entries
    }

    private func publishDirectory(_ entries: [String: FileStamp], for key: Directory) {
        let id = key.profile
        let path = key.path
        var inventory = inventories[id] ?? [:]
        let prefix = path.isEmpty ? "" : path + "/"
        let removed = Set(inventory.keys.compactMap { item -> String? in
            guard item.hasPrefix(prefix), let child = item.dropFirst(prefix.count).split(separator: "/").first else { return nil }
            let entry = prefix + child
            return entries[entry] == nil || (inventory[entry]?.isDirectory == true && entries[entry]?.isDirectory != true) ? entry : nil
        })
        if !removed.isEmpty {
            func retained(_ key: Directory) -> Bool {
                key.profile != id || !removed.contains { key.path == $0 || key.path.hasPrefix($0 + "/") }
            }
            listed = listed.filter { retained($0.key) }
            listedTrees = listedTrees.filter { retained($0.key) }
            inventory = inventory.filter { item, _ in
                guard item.hasPrefix(prefix), let child = item.dropFirst(prefix.count).split(separator: "/").first else { return true }
                return !removed.contains(prefix + child)
            }
        }
        let newFolders = entries.keys.filter { entries[$0]?.isDirectory == true && inventory[$0]?.isDirectory != true }
        if !newFolders.isEmpty {
            listedTrees = listedTrees.filter { tree, _ in tree.profile != id ||
                !newFolders.contains { tree.path.isEmpty || $0 == tree.path || $0.hasPrefix(tree.path + "/") }
            }
        }
        inventory.updateListedFiles(entries)
        inventories[id] = inventory
        listingErrors[key] = nil
        listed[key] = Date()
        promoteKnownSubtrees(from: key)
    }

    /// A direct listing covers its whole subtree only after every child directory is known.
    private func promoteKnownSubtrees(from start: Directory) {
        var key = start
        let inventory = inventories[start.profile] ?? [:]
        while let direct = listed[key] {
            var oldest = direct
            for (path, stamp) in inventory where stamp.isDirectory == true && RemoteInventory.parent(of: path) == key.path {
                guard let child = listedTrees[Directory(profile: key.profile, path: path)] else { return }
                oldest = min(oldest, child)
            }
            listedTrees[key] = oldest
            guard !key.path.isEmpty else { return }
            key = Directory(profile: key.profile, path: RemoteInventory.parent(of: key.path))
        }
    }

    private func awaitingFolderUpload(_ path: String, in profile: Configuration.Remote) -> Bool {
        guard !path.isEmpty, inventories[profile.id]?[path] == nil else { return false }
        return isUploading(path, in: profile) || retryUploads[profile.id]?.contains(path) == true
    }

    func browse(_ folder: URL, in profile: Configuration.Remote, force: Bool = false) {
        guard gate == .open, !mutatingProfiles.contains(profile.id), let relative = folder.relativePath(in: profile.root) else { return }
        guard !awaitingFolderUpload(relative, in: profile) else { return }
        let path = files(for: profile).remoteSpelling(of: relative)
        let key = Directory(profile: profile.id, path: path)
        if !force {
            guard listings[key] == nil, !fresh(listed[key]) else { return }
            if let tree = listedTrees.first(where: {
                $0.key.profile == key.profile && fresh($0.value) && ($0.key.path.isEmpty || key.path == $0.key.path || key.path.hasPrefix($0.key.path + "/"))
            }) {
                listed[key] = tree.value
                return
            }
        } else {
            listings[key]?.cancel()
        }
        let current = config
        listings[key] = Task { [weak self] in
            guard let self else { return }
            var receivedListing = false
            do {
                let engine = try makeEngine(profile, config: current)
                let entries = try await engine.listDirectory(path)
                try Task.checkCancellation()
                publishDirectory(entries, for: key)
                saveInventory(profile.id)
                receivedListing = true
                if force {
                    revision += 1
                    let outdated = try await Task.detached(priority: .userInitiated) { try engine.changedCopies(in: entries).outdated }.valueCancellable()
                    try Task.checkCancellation()
                    if !outdated.isEmpty {
                        try await withDownload(title: tr("ダウンロード済みのファイルを更新", "Updating Downloaded Files"), count: outdated.count) { operation in
                            var firstError: Error?
                            for path in outdated.sorted() {
                                try Task.checkCancellation()
                                let file = profile.root.appending(path: path)
                                do {
                                    if FileManager.default.fileExists(atPath: file.path) { _ = try await self.materialize(file) }
                                } catch is CancellationError { throw CancellationError() }
                                catch { if firstError == nil { firstError = error } }
                                operation.finishFile()
                            }
                            if let firstError { throw firstError }
                        }
                    }
                }
            } catch is CancellationError {
                if Task.isCancelled { return } // A superseding listing owns the dictionary entry.
            } catch {
                guard !Task.isCancelled else { return }
                let label = receivedListing ? tr("保存済みファイルを更新できません", "Could Not Update Downloaded Files")
                                            : tr("一覧を取得できません", "Could Not List Remote Folder")
                listingErrors[key] = (label, error.localizedDescription)
                log(profile.id, receivedListing ? "refresh downloads" : "list", [error.localizedDescription])
            }
            listings[key] = nil
            revision += 1
        }
    }

    func listingStatus(for folder: URL, profile: Configuration.Remote) -> (label: String, detail: String?)? {
        guard let path = folder.relativePath(in: profile.root) else { return nil }
        if awaitingFolderUpload(path, in: profile) { return (tr("フォルダの送信待ち", "Folder queued for upload"), nil) }
        if gate != .open { return (gate.message, nil) }
        let key = Directory(profile: profile.id, path: path)
        if listings[key] != nil {
            return hasListing(for: folder, in: profile) ? nil : (tr("リモートの一覧を取得中…", "Loading remote folder…"), nil)
        }
        if let error = listingErrors[key] { return error }
        if listed[key] == nil && !knowsTree(path, in: profile) { return (tr("リモートの一覧を確認中…", "Checking remote folder…"), nil) }
        return nil
    }

    func status(for folder: URL, profile: Configuration.Remote) -> (label: String, detail: String?)? {
        if let status = listingStatus(for: folder, profile: profile) { return status }
        if case .failed(let error) = phases[profile.id] { return (tr("同期できません", "Could Not Sync"), error) }
        return nil
    }

    func withDownload<T>(title: String, count: Int, priority: DownloadPriority = .normal,
                         perform: @escaping @MainActor (DownloadOperation) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let operation = DownloadOperation(title: title, count: count, priority: priority) { [weak self] progress in
            guard let self, activeDownloads[progress.id] != nil else { return }
            publishTransfer(progress, for: "download/" + progress.id.uuidString)
        }
        let progressKey = "download/" + operation.id.uuidString
        let job = Task {
            let value = try await DownloadSpace.$transfer.withValue(progressKey) { try await perform(operation) }
            try Task.checkCancellation()
            return value
        }
        activeDownloads[operation.id] = ActiveDownload(cancel: { job.cancel() }, wait: { _ = try? await job.value })
        operation.start()
        defer { activeDownloads[operation.id] = nil }
        do {
            let result = try await job.valueCancellable()
            try Task.checkCancellation()
            operation.finish()
            retireTransfer(progressKey)
            return result
        } catch {
            transfers[progressKey] = nil
            throw error
        }
    }

    func cancelTransfer(_ id: UUID) {
        if let profile = manualUploads.first(where: { $0.value.progress.id == id })?.key ??
            config.remotes.first(where: { profile in
                let key = manualWorkers[profile.id] ?? "sync/" + profile.id
                return (workers[profile.id] != nil || parkedSync[profile.id] != nil) &&
                    (transfers[key]?.id == id || cacheWaits[id]?.transfer == key)
            })?.id {
            stopSync(profile)
            return
        }
        if let key = videoOperations[id] { videos.removeValue(forKey: key)?.completion?.cancel() }
        activeDownloads[id]?.cancel()
        if cacheWaits[id] != nil { Task { await diskSpace.cancelWait(id) } }
    }

    func retainLocalCopies(_ files: [URL]) -> (() -> Void)? {
        let keys = Set(files.compactMap { file -> Directory? in
            guard let profile = profile(for: file), let path = file.relativePath(in: profile.root) else { return nil }
            return Directory(profile: profile.id, path: path)
        })
        guard !keys.isEmpty else { return nil }
        let identities = thumbnailIdentities
        func markUsed(_ key: Directory) {
            if config.sync?.cacheTargetBytes != nil, let identity = identities[key.profile], thumbnailIdentities[key.profile] == identity {
                cachePolicy.used(key.path, identity: identity)
            }
        }
        for key in keys { retainedCopies[key, default: 0] += 1; markUsed(key) }
        return { [weak self] in
            guard let self else { return }
            for key in keys {
                if retainedCopies[key] == 1 { retainedCopies[key] = nil; markUsed(key) }
                else { retainedCopies[key]? -= 1 }
            }
        }
    }

    private func copyInUse(_ path: String, in profile: Configuration.Remote) -> Bool {
        let id = profile.id
        guard cachePolicy.protectionKnown, config.remotes.contains(profile), !paused.contains(id), !mutatingProfiles.contains(id),
              !isPinned(profile.root.appending(path: path)), !isUploading(path, in: profile, directory: false),
              backgroundReads[id] != path else { return true }
        var relative = path
        while true {
            let key = Directory(profile: id, path: relative)
            if retainedCopies[key] != nil || downloads.contains(key) || folderDownloads[key] != nil || videos[key] != nil { return true }
            if relative.isEmpty { return false }
            relative = RemoteInventory.parent(of: relative)
        }
    }

    private func allowEviction(of path: String, stamp: FileStamp, in profile: Configuration.Remote) async -> Bool {
        guard !copyInUse(path, in: profile) else { return false }
        guard let providerAllowsEviction else { return true }
        let key = Directory(profile: profile.id, path: path)
        automaticProviderEvictions.insert(key)
        return await providerAllowsEviction(profile, path, stamp)
    }

    private func didExpire(_ files: [String: FileStamp], in profile: Configuration.Remote) {
        guard config.remotes.contains(profile) else { return }
        inventories[profile.id, default: [:]].updateListedFiles(files)
        cachePolicy.forgetEvicted(files.keys, identity: profile.identity(icloud: config.iCloud))
        for (path, stamp) in files { providerResidencyChanged?(profile, path, stamp, false) }
        RemoteLog(stateDirectory: stateDirectory, profileID: profile.id).write("INFO", operation: "retention",
                                                                              messages: ["evicted local copies · \(files.count)"])
        saveInventory(profile.id)
        revision += 1
    }

    func materialize(_ file: URL, priority: DownloadPriority = .normal, notifyFinder: Bool = true) async throws -> URL {
        try Task.checkCancellation()
        guard gate == .open else { throw DimhopError(gate.message) }
        guard let profile = profile(for: file), let relative = file.relativePath(in: profile.root),
              SyncEngine.validRelative(relative), !SyncEngine.ignored(relative),
              inventories[profile.id]?[relative]?.isDirectory != true else {
            throw DimhopError(tr("同期先にファイルがありません。", "The remote file is unavailable."))
        }
        guard !mutatingProfiles.contains(profile.id) else {
            throw DimhopError(tr("リモートの項目を変更中です。", "A remote change is in progress."))
        }
        let remote = inventories[profile.id]?[relative]
        let path = files(for: profile).remoteSpelling(of: relative)
        let key = Directory(profile: profile.id, path: path)
        if !downloads.contains(key) || fileReads[key] == nil {
            fileReads[key] = FileRead(priority: priority)
        } else if priority == .preview, let read = fileReads[key] {
            fileReads[key]?.priority = .preview
            reads.promoteToPreview(read.id)
        }
        let foreground = priority != .background && config.sync?.cacheTargetBytes != nil
        if foreground { cachePolicy.beginForeground() }
        defer { if foreground { cachePolicy.endForeground() } }
        let readID = fileReads[key]?.id ?? UUID()
        defer { if !downloads.contains(key), fileReads[key]?.id == readID { fileReads[key] = nil } }
        let result = try await downloads.request(key) { [self] in
            defer { if fileReads[key]?.id == readID { fileReads[key] = nil } }
            do {
                let engine = try makeEngine(profile, config: config)
                let result = try await reads.run(fileReads[key]?.priority ?? priority, id: readID) {
                    try await engine.fetch(path)
                }
                try Task.checkCancellation()
                if let version = result.version, version != remote, inventories[profile.id]?[path] == remote {
                    inventories[profile.id, default: [:]][path] = version
                    saveInventory(profile.id)
                }
                if result.newlyMaterialized, !paused.contains(profile.id) { queued.insert(profile.id); startSyncWorkers() }
                return result
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { log(profile.id, "download", [error.localizedDescription]) }
                throw error
            }
        }
        if foreground, config.remotes.contains(profile) { cachePolicy.used(path, identity: profile.identity(icloud: config.iCloud)) }
        if notifyFinder, config.remotes.contains(profile), let version = result.version, inventories[profile.id]?[path] == version {
            providerResidencyChanged?(profile, path, version, true)
        }
        return result.url
    }

    func supportsRangeReads(for file: URL) -> Bool { profile(for: file)?.type != .rsync }

    func videoSource(for file: URL) async throws -> RemoteVideoSource? {
        guard gate == .open else {
            if FileManager.default.fileExists(atPath: file.path) { return nil }
            throw DimhopError(gate.message)
        }
        guard let profile = profile(for: file), let relative = file.relativePath(in: profile.root),
              !mutatingProfiles.contains(profile.id),
              let stamp = files(for: profile)[relative], stamp.isDirectory != true else {
            throw DimhopError(tr("同期先に動画がありません。", "The remote video is unavailable."))
        }
        let path = files(for: profile).remoteSpelling(of: relative)
        let key = Directory(profile: profile.id, path: path)
        let settings = config
        let engine = try makeEngine(profile, config: settings)
        do {
            let policy = settings.sync?.cacheTargetBytes == nil ? nil : cachePolicy
            let playback = try await reads.run(.preview) { try await engine.videoPlayback(path, reads: reads, cachePolicy: policy) }
            try Task.checkCancellation()
            guard settings == config, gate == .open, !mutatingProfiles.contains(profile.id) else { throw CancellationError() }
            if let version = playback.version, version != stamp, inventories[profile.id]?[path] == stamp {
                inventories[profile.id]?[path] = version
                saveInventory(profile.id)
                revision += 1
            }
            guard let source = playback.source, let version = playback.version else { return nil }
            if let saved = videos[key], saved.version == version {
                videos[key]?.viewers += 1
                saved.completion?.cancel()
                return saved.source
            }
            videos[key]?.completion?.cancel()
            videos[key] = VideoCache(source: source, file: file, version: version)
            return source
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { log(profile.id, "video", [error.localizedDescription]) }
            throw error
        }
    }

    func releaseVideo(_ source: RemoteVideoSource) {
        guard let key = videos.first(where: { $0.value.source === source })?.key else { return }
        videos[key]?.viewers -= 1
        startVideoCompletion()
    }

    private func discardVideoCaches() {
        for video in videos.values { video.completion?.cancel() }
        videos.removeAll()
    }

    private func startVideoCompletion() {
        guard gate == .open, !videos.values.contains(where: { $0.completion != nil }),
              let (key, video) = videos.first(where: {
                  $0.value.viewers == 0 && $0.value.retryAfter <= Date() && !mutatingProfiles.contains($0.key.profile)
              }) else { return }
        videos[key]?.completion = Task { [weak self] in
            guard let self else { return }
            defer {
                if videos[key]?.source === video.source { videos[key]?.completion = nil }
                revision += 1
                startVideoCompletion()
            }
            guard await video.source.hasBytes, inventories[key.profile]?[key.path] == video.version else {
                if videos[key]?.viewers == 0 { videos[key] = nil }
                return
            }
            do {
                try Task.checkCancellation()
                let title = tr("動画のダウンロードを続行 \(video.file.lastPathComponent)",
                               "Finishing Download · \(video.file.lastPathComponent)")
                _ = try await withDownload(title: title, count: 1, priority: .background) { operation in
                    self.videoOperations[operation.id] = key
                    defer { self.videoOperations[operation.id] = nil }
                    return try await video.source.complete { percent in await operation.reportPercent(percent) }
                }
                guard videos[key]?.source === video.source else { return }
                if let profile = profile(for: video.file), inventories[key.profile]?[key.path] == video.version {
                    providerResidencyChanged?(profile, key.path, video.version, true)
                }
                if videos[key]?.viewers == 0 { videos[key] = nil }
            } catch {
                guard videos[key]?.source === video.source else { return }
                if !Task.isCancelled, !(error is CancellationError) {
                    log(key.profile, "video download", [error.localizedDescription])
                    if error is RemoteVideoSource.Stale {
                        videos[key] = nil
                    } else {
                        videos[key]?.retryAfter = Date().addingTimeInterval(config.interval ?? 30)
                    }
                }
            }
        }
        revision += 1
    }

    func materializeFolder(_ folder: URL, operation: DownloadOperation) async throws -> URL {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard let profile = profile(for: folder), let relative = folder.relativePath(in: profile.root),
              !relative.isEmpty, !mutatingProfiles.contains(profile.id) else {
            throw DimhopError(tr("同期フォルダを取得できません。", "Could not download the remote folder."))
        }
        let path = files(for: profile).remoteSpelling(of: relative)
        let key = Directory(profile: profile.id, path: path)
        let settings = config
        let engine = try makeEngine(profile, config: settings)
        folderDownloads[key, default: 0] += 1
        revision += 1
        defer {
            let remaining = folderDownloads[key, default: 1] - 1
            folderDownloads[key] = remaining == 0 ? nil : remaining
            revision += 1
        }
        let prefix = path + "/"
        let entries: [String: FileStamp]
        if listedTrees.contains(where: { $0.key.profile == profile.id && fresh($0.value) &&
            ($0.key.path.isEmpty || path == $0.key.path || path.hasPrefix($0.key.path + "/")) }) {
            entries = files(for: profile).filter { $0.key.hasPrefix(prefix) }
        } else {
            let began = Date()
            entries = try await reads.run(.normal) { try await engine.listTree(path) }
            try Task.checkCancellation()
            publishTree(entries, under: key, began: began, config: settings)
        }
        let directories = [path] + entries.filter { $0.value.isDirectory == true }.keys.sorted()
        try await Task.detached(priority: .userInitiated) { try engine.prepareFolders(directories) }.valueCancellable()
        try Task.checkCancellation()
        let missing = try await Task.detached(priority: .userInitiated) {
            let outdated = try engine.changedCopies(in: entries).outdated
            return entries.filter { $0.value.isDirectory != true }.keys.sorted().filter { relative in
                outdated.contains(relative) || !FileManager.default.fileExists(atPath: profile.root.appending(path: relative).path)
            }
        }.valueCancellable()
        operation.addFiles(missing.count - 1)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var remaining = missing.makeIterator()
            func download(_ path: String) {
                group.addTask { _ = try await self.materialize(profile.root.appending(path: path)) }
            }
            for _ in 0..<4 { if let path = remaining.next() { download(path) } }
            while try await group.next() != nil {
                try Task.checkCancellation()
                operation.finishFile()
                if let path = remaining.next() { download(path) }
            }
        }
        if missing.isEmpty { operation.finishFile() }
        return folder
    }

    private func cancelDownloads(_ error: Error) {
        downloads.cancelAll(throwing: error)
        for operation in activeDownloads.values { operation.cancel() }
    }

    private func profile(for file: URL) -> Configuration.Remote? {
        config.remotes.first { $0.active && file.relativePath(in: $0.root) != nil }
    }

    func remotePath(_ file: URL) -> Bool {
        guard let profile = profile(for: file), let path = file.relativePath(in: profile.root) else { return false }
        return inventories[profile.id]?[path] != nil
    }

    func confirmDestination(_ file: URL) async throws {
        guard let profile = profile(for: file), let path = file.relativePath(in: profile.root) else { return }
        let id = profile.id
        guard gate == .open, !paused.contains(id) else { throw DimhopError(tr("移動先の同期が停止中です。", "Destination sync is paused.")) }
        prioritizeUploads([file], force: false)
        while manualUploads[id] != nil || manualWorkers[id] != nil {
            try Task.checkCancellation()
            guard config.remotes.contains(profile), gate == .open, !paused.contains(id) else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(100))
        }
        let engine = try makeEngine(profile, config: config)
        guard try await Task.detached(priority: .utility, operation: { try engine.isUploaded(path) }).value else {
            throw DimhopError(tr("移動先への送信を確認できません。元の項目を保持しました。", "Destination upload is unconfirmed. The source has been retained."))
        }
    }

    func removeLocalCopies(_ files: [URL], title: String, notifyFinder: Bool = true) async throws {
        guard let first = files.first, let profile = profile(for: first) else { return }
        let id = profile.id
        guard !mutatingProfiles.contains(id) else {
            throw DimhopError(tr("リモートの項目を変更中です。", "A remote change is in progress."))
        }
        let inventory = self.files(for: profile)
        let copies = try files.map { file in
            if isPinned(file) {
                throw DimhopError(tr("「この Mac に保持」を解除してください。", "Turn off Keep on This Mac first.") + " · " + file.lastPathComponent)
            }
            guard let path = file.relativePath(in: profile.root), let stamp = inventory[path], stamp.isDirectory != true else {
                throw DimhopError(tr("同期先のコピーを確認できません。", "Could not verify the remote copy.") + " · " + file.lastPathComponent)
            }
            return (inventory.remoteSpelling(of: path), stamp)
        }
        let settings = config
        let engine = try makeEngine(profile, config: settings)
        let transferKey = "changes/" + id
        var progress = FileTransferProgress(id: UUID(), title: title, total: copies.count)
        mutatingProfiles.insert(id)
        publishTransfer(progress, for: transferKey)
        workers[id]?.cancel()
        defer {
            retireTransfer(transferKey)
            mutatingProfiles.remove(id)
            startSyncWorkers()
            startVideoCompletion()
            revision += 1
        }
        await workers[id]?.value
        await suspendVideoCompletion(for: id)
        for (key, download) in downloads.jobs where key.profile == id { await download.value }
        for (path, remote) in copies {
            guard config == settings else { throw CancellationError() }
            _ = try await Task.detached(priority: .userInitiated) {
                try engine.removeLocalCopy(path, expectedRemote: remote)
            }.valueCancellable()
            if notifyFinder { providerResidencyChanged?(profile, path, remote, false) }
            progress.completed += 1
            publishTransfer(progress, for: transferKey)
            revision += 1
        }
    }

    func relocate(_ files: [URL], to destinations: [URL?], title: String, showsProgress: Bool = true, copies: [URL: URL] = [:], holding: DeletionRegister.Entry? = nil,
                  remaining: (files: [URL], move: @MainActor (URL) async throws -> Void)? = nil) async throws {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard let first = files.first, let profile = profile(for: first) else { return }
        let id = profile.id
        guard !mutatingProfiles.contains(id) else {
            throw DimhopError(tr("リモートの項目を変更中です。", "A remote change is in progress."))
        }
        let inventory = self.files(for: profile)
        let changes = try zip(files, destinations).map { file, target in
            guard let path = file.relativePath(in: profile.root), let expected = file == holding?.holdingURL ? holding?.stamp : inventory[path] else {
                throw DimhopError(tr("同期先の項目を確認できません。", "Could not locate the remote item."))
            }
            let destination = try target.map { url -> String in
                guard let parent = url.deletingLastPathComponent().relativePath(in: profile.root) else {
                    throw DimhopError(tr("移動先のパスが無効です。", "Invalid destination path."))
                }
                return parent.isEmpty ? url.lastPathComponent : inventory.remoteSpelling(of: parent) + "/" + url.lastPathComponent
            }
            return RemoteRelocation(source: inventory.remoteSpelling(of: path), destination: destination, expected: expected, copiedTo: copies[file],
                                    holdingPath: holding?.holdingURL.relativePath(in: profile.root))
        }
        let engine = try makeEngine(profile, config: config)
        let transferKey = "changes/" + id
        var progress = FileTransferProgress(id: UUID(), title: title, total: changes.count + (remaining?.files.count ?? 0))
        mutatingProfiles.insert(id)
        if showsProgress { publishTransfer(progress, for: transferKey) }
        workers[id]?.cancel()
        cancelListings(for: id)
        defer {
            if showsProgress { retireTransfer(transferKey) }
            mutatingProfiles.remove(id)
            if !paused.contains(id) { queued.insert(id) }
            startSyncWorkers()
            startVideoCompletion()
            revision += 1
        }
        await workers[id]?.value
        await suspendVideoCompletion(for: id)
        for (key, download) in downloads.jobs where key.profile == id { await download.value }
        for change in changes {
            guard gate == .open, config.remotes.contains(profile) else { throw DimhopError(gate.message) }
            try await Task.detached(priority: .userInitiated) { try await engine.relocate(change) }.value
            let visibleTarget = change.destination.flatMap { SyncEngine.ignored($0) ? nil : $0 }
            cachePolicy.relocate(change.source, to: change.destination, identity: profile.identity(icloud: config.iCloud))
            let catalogURL = stateDirectory.appending(path: "Provider/" + id + ".json")
            if FileManager.default.fileExists(atPath: catalogURL.path) {
                var catalog = try ProviderCatalog.read(catalogURL, identity: profile.identity(icloud: config.iCloud))
                if let target = visibleTarget { catalog.move(change.source, to: target) } else { catalog.remove(change.source) }
                try catalog.save(catalogURL)
            }
            let prefix = change.source + "/"
            for path in Array(inventories[id]?.keys.map { $0 } ?? []) where path == change.source || path.hasPrefix(prefix) {
                if let stamp = inventories[id]?.removeValue(forKey: path), let target = visibleTarget {
                    inventories[id]?[target + path.dropFirst(change.source.count)] = stamp
                }
            }
            if let target = visibleTarget {
                inventories[id, default: [:]][target] = change.expected
                if holding != nil { listedTrees = listedTrees.filter { $0.key.profile != id }; listed = listed.filter { $0.key.profile != id } }
            }
            saveInventory(id)
            progress.completed += 1
            if showsProgress { publishTransfer(progress, for: transferKey) }
        }
        if let remaining {
            for file in remaining.files {
                try await remaining.move(file)
                progress.completed += 1
                if showsProgress { publishTransfer(progress, for: transferKey) }
            }
        }
    }

    func holdForPaste(_ items: [BrowserItem], batch: UUID, operation: DownloadOperation) async throws {
        // A multiple selection needs one inventory refresh after the last server rename.
        let sources = Set(items.compactMap { profile(for: $0.url)?.id })
        for id in sources { holdingBatches[id, default: 0] += 1 }
        defer {
            for id in sources {
                if holdingBatches[id] == 1 { holdingBatches[id] = nil }
                else { holdingBatches[id]? -= 1 }
            }
            startSyncWorkers()
        }
        for item in items {
            try Task.checkCancellation()
            try await holdForPaste(item, batch: batch)
            operation.finishFile()
        }
    }

    func holdForPaste(_ item: BrowserItem, batch: UUID) async throws {
        var entry = DeletionRegister.Entry(id: UUID(), batch: batch, created: Date(), original: item.url, directory: item.directory)
        if let profile = profile(for: item.url) {
            guard let relative = item.url.relativePath(in: profile.root), SyncEngine.validRelative(relative), !SyncEngine.ignored(relative) else {
                throw ProviderBridge.Failure.unsupported
            }
            var stamp = files(for: profile)[relative]
            if stamp == nil {
                // A queued or in-flight upload may already have published this local item.
                let id = profile.id
                guard gate == .open, mutatingProfiles.insert(id).inserted else { throw ProviderBridge.Failure.unavailable }
                defer { mutatingProfiles.remove(id); queued.insert(id); startSyncWorkers() }
                workers[id]?.cancel()
                await workers[id]?.value
                let engine = try makeEngine(profile, config: config)
                stamp = try await engine.providerStamp(relative)
                guard config.remotes.contains(profile) else { throw ProviderBridge.Failure.unavailable }
                if let stamp { inventories[id, default: [:]][relative] = stamp }
                else {
                    guard !item.remoteOnly else { throw ProviderBridge.Failure.missing }
                    try await holdInTrash(&entry)
                    return
                }
            }
            entry.remote = profile.id
            entry.remoteRoot = profile.root
            entry.identity = profile.identity(icloud: config.iCloud)
            entry.stamp = stamp
            // Keep the rename receipt even if a disconnect hides the server's acknowledgement.
            try deletionRegister.update(entry)
            do {
                try await relocate([item.url], to: [entry.holdingURL], title: Action.deleteToRegister.title, showsProgress: false, holding: entry)
            } catch {
                if config.remotes.contains(profile), gate == .open, let engine = try? makeEngine(profile, config: config),
                   let path = entry.holdingURL.relativePath(in: profile.root),
                   (try? await engine.heldStamp(path) == nil) == true { try deletionRegister.forget(entry.id) }
                throw error
            }
        } else {
            try await holdInTrash(&entry)
        }
    }

    private func holdInTrash(_ entry: inout DeletionRegister.Entry) async throws {
        let original = entry.original
        let trash = try await Task.detached(priority: .userInitiated) {
            var location: NSURL?
            try FileManager.default.trashItem(at: original, resultingItemURL: &location)
            guard let location else { throw CocoaError(.fileNoSuchFile) }
            return location as URL
        }.value
        entry.trashURL = trash
        do { try deletionRegister.update(entry) }
        catch {
            try FileManager.default.moveItem(at: trash, to: original)
            throw error
        }
    }

    func pasteHeld(_ entry: DeletionRegister.Entry, into folder: URL) async throws {
        let fm = FileManager.default
        let target = folder.appending(path: entry.original.lastPathComponent)
        if let published = entry.copiedTo, published != target {
            throw DimhopError(tr("コピー済みの移動先でペーストを再試行してください。", "Retry the paste at its original destination.") + " · " + published.path)
        }
        let retry = entry.copiedTo != nil
        guard retry || (!fm.fileExists(atPath: target.path) && !remotePath(target)) else { throw CocoaError(.fileWriteFileExists) }
        if !retry, let destination = profile(for: target), destination.id != entry.remote {
            guard let path = target.relativePath(in: destination.root),
                  SyncEngine.validRelative(path), !SyncEngine.ignored(path) else { throw ProviderBridge.Failure.unsupported }
            let parent = RemoteInventory.parent(of: path)
            let engine = try makeEngine(destination, config: config)
            if entry.trashURL == nil {
                guard gate == .open, !paused.contains(destination.id) else { throw ProviderBridge.Failure.unavailable }
                guard try await engine.providerStamp(path) == nil else { throw CocoaError(.fileWriteFileExists) }
            }
            // Browsing a remote-only folder does not create it on disk. Restore needs its local parent.
            if !parent.isEmpty {
                try await Task.detached(priority: .userInitiated) { try engine.prepareFolders([parent]) }.valueCancellable()
            }
            guard config.remotes.contains(destination) else { throw ProviderBridge.Failure.unavailable }
            guard !remotePath(target) else { throw CocoaError(.fileWriteFileExists) }
        }
        if let trash = entry.trashURL {
            try await Task.detached(priority: .userInitiated) { try BrowserFileOperations.restore(trash, to: target) }.value
            prioritizeUploads([target], force: false)
        } else {
            guard let profile = profile(for: entry.original), profile.id == entry.remote,
                  profile.identity(icloud: config.iCloud) == entry.identity, let stamp = entry.stamp,
                  let path = entry.holdingURL.relativePath(in: profile.root) else { throw ProviderBridge.Failure.unavailable }
            if self.profile(for: folder)?.id == profile.id {
                try await relocate([entry.holdingURL], to: [target], title: Action.paste.title, showsProgress: false, holding: entry)
            } else {
                let engine = try makeEngine(profile, config: config)
                if !retry {
                    let temp = folder.appending(path: ".dimhop-partial-" + UUID().uuidString)
                    defer { try? fm.removeItem(at: temp) }
                    try await reads.run(.normal) { try await engine.exportHeld(path, stamp: stamp, to: temp) }
                    try fm.moveItem(at: temp, to: target)
                    var published = entry
                    published.copiedTo = target
                    try deletionRegister.update(published)
                }
                try await confirmDestination(target)
                try await relocate([entry.holdingURL], to: [nil], title: Action.paste.title, showsProgress: false,
                                   copies: [entry.holdingURL: target], holding: entry)
            }
        }
        try deletionRegister.forget(entry.id)
    }

    func expireDeletions(now: Date = .now) {
        let cutoff = now.addingTimeInterval(-DeletionRegister.lifetime)
        let expired = deletionRegister.entries.filter {
            $0.created <= cutoff && $0.copiedTo == nil && !deletionRegister.restoring.contains($0.batch)
        }
        for entry in expired where entry.trashURL != nil { try? deletionRegister.forget(entry.id) }
        guard gate == .open else { return }
        for profile in config.remotes where profile.active && !paused.contains(profile.id) && !mutatingProfiles.contains(profile.id) {
            let identity = profile.identity(icloud: config.iCloud)
            let entries = expired.filter { $0.remote == profile.id && $0.identity == identity }
            guard !entries.isEmpty, expiringDeletions.insert(profile.id).inserted else { continue }
            Task {
                defer { expiringDeletions.remove(profile.id) }
                do {
                    let engine = try makeEngine(profile, config: config)
                    for entry in entries {
                        guard config.remotes.contains(profile), !paused.contains(profile.id), gate == .open else { break }
                        guard !deletionRegister.restoring.contains(entry.batch),
                              let path = entry.holdingURL.relativePath(in: profile.root) else { continue }
                        let exists = try await engine.heldStamp(path) != nil
                        guard !deletionRegister.restoring.contains(entry.batch) else { continue }
                        if exists {
                            try await relocate([entry.holdingURL], to: [nil], title: Action.trash.title, showsProgress: false, holding: entry)
                        }
                        try deletionRegister.forget(entry.id)
                    }
                } catch { log(profile.id, "expire-deletion", [error.localizedDescription]) }
            }
        }
    }

    private func cancelListings(for profile: String) {
        for (key, job) in listings where key.profile == profile { job.cancel(); listings[key] = nil }
    }

    private func suspendVideoCompletion(for id: String) async {
        let completions = videos.filter { $0.key.profile == id }.values.compactMap(\.completion)
        for completion in completions { completion.cancel() }
        for completion in completions { await completion.value }
    }

    func cachedThumbnail(for item: BrowserItem) -> NSImage? {
        let identity = profile(for: item.url).flatMap { thumbnailIdentities[$0.id] } ?? ""
        return thumbnails.object(forKey: MediaThumbnail.cacheName(for: item, identity: identity) as NSString)
    }

    func thumbnail(for item: BrowserItem) async -> NSImage? {
        guard !item.directory, let kind = MediaSelection.Kind(item.url), kind != .pdf else { return nil }
        let remote = profile(for: item.url)
        if item.iCloudOnly || (remote == nil && ICloudTransfers.isDataless(item.url)) { return nil }
        let useRemote = item.remoteOnly || item.syncStorage == .outdated
        if useRemote, gate != .open { return nil }
        let key = MediaThumbnail.cacheName(for: item, identity: remote.flatMap { thumbnailIdentities[$0.id] } ?? "")
        if let cached = thumbnails.object(forKey: key as NSString) { return cached }
        let dir = remote.map { stateDirectory.appending(path: "Thumbnails/" + $0.id) } ??
            URL.cachesDirectory.appending(path: "dimhop/Thumbnails")
        let cache = dir.appending(path: key)
        if let task = thumbnailTasks[cache] { return await task.value }
        if let retry = thumbnailMisses[cache], retry > Date() { return nil }
        let task = Task<NSImage?, Never> {
            do {
                var data = await Task.detached(priority: .utility) { try? Data(contentsOf: cache) }.value
                if data == nil {
                    if let remote, useRemote {
                        guard let path = item.url.relativePath(in: remote.root), let stamp = files(for: remote)[path] else { return nil }
                        let name = files(for: remote).remoteSpelling(of: path)
                        data = try await makeEngine(remote, config: config).thumbnail(name, stamp: stamp, reads: reads)
                    } else {
                        data = try await MediaThumbnail.local(item.url)
                    }
                    try Task.checkCancellation()
                    if let remote, !config.remotes.contains(remote) { return nil }
                    if let data {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try data.write(to: cache, options: .atomic)
                    }
                }
                guard let data, let image = NSImage(data: data) else { return nil }
                thumbnails.setObject(image, forKey: key as NSString)
                return image
            } catch {
                if !Task.isCancelled { thumbnailMisses[cache] = Date().addingTimeInterval(600) }
                return nil
            }
        }
        thumbnailTasks[cache] = task
        defer { thumbnailTasks[cache] = nil }
        return await task.value
    }

    func visibleURL(_ file: URL) -> URL? {
        guard let remote = profile(for: file), let root = providerRoots[remote.id], let path = file.relativePath(in: remote.root) else { return nil }
        return path.isEmpty ? root : root.appending(path: path)
    }

    func backingURL(_ file: URL) -> URL {
        for remote in config.remotes where remote.active {
            guard let root = providerRoots[remote.id], let path = file.relativePath(in: root) else { continue }
            return path.isEmpty ? remote.root : remote.root.appending(path: path)
        }
        return file
    }

    private func ensureProviderListing(_ path: String, in profile: Configuration.Remote) async throws {
        let folder = path.isEmpty ? profile.root : profile.root.appending(path: path)
        let cached = hasListing(for: folder, in: profile)
        browse(folder, in: profile)
        if !cached { await listings[Directory(profile: profile.id, path: path)]?.value }
        try Task.checkCancellation()
        guard config.remotes.contains(profile), hasListing(for: folder, in: profile) else { throw ProviderBridge.Failure.unavailable }
    }

    private func catalogURL(_ profile: Configuration.Remote) -> URL {
        stateDirectory.appending(path: "Provider").appending(path: profile.id + ".json")
    }

    func providerEntries(for files: [String: FileStamp], in profile: Configuration.Remote) throws -> [String: ProviderBridge.Entry] {
        guard config.remotes.contains(profile) else { throw ProviderBridge.Failure.missing }
        let url = catalogURL(profile)
        var catalog = try ProviderCatalog.read(url, identity: profile.identity(icloud: config.iCloud))
        let previous = catalog
        let inventory = self.files(for: profile)
        var entries: [String: ProviderBridge.Entry] = [:]
        for (path, version) in files where inventory[path] == version && version.isDirectory != true {
            entries[path] = catalog.observe(path, stamp: version)
        }
        if catalog != previous { try catalog.save(url) }
        return entries
    }

    /// Reconcile only this domain's confirmed versions. An ordinary folder listing never reads file contents.
    func reconcileProviderCopies(_ profile: Configuration.Remote, root: URL, resident: [String: Data],
                                 previous: [String: Data]?) async throws -> (downloads: [String: FileStamp], evictions: [String: FileStamp]) {
        guard config.remotes.contains(profile), !mutatingProfiles.contains(profile.id) else { throw CancellationError() }
        guard previous != resident else { return ([:], [:]) }
        let engine = try makeEngine(profile, config: config)
        let catalog = try ProviderCatalog.read(catalogURL(profile), identity: profile.identity(icloud: config.iCloud))
        let inventory = files(for: profile)
        let added = previous.map { old in resident.filter { old[$0.key] != $0.value } } ?? resident
        let candidates = catalog.files(matching: added).filter { inventory[$0.key] == $0.value }
        let removed = catalog.files(matching: (previous ?? [:]).filter { resident[$0.key] == nil })
        let result = try await Task.detached(priority: .utility) {
            var adopted = false
            let pending = try engine.pendingProviderEvictions(in: candidates)
            for (path, version) in candidates where pending[path] == nil {
                try Task.checkCancellation()
                if try engine.adoptProviderFile(path, version: version, from: root) { adopted = true }
            }
            let evicted = removed.filter { path, version in
                inventory[path] == version && engine.providerPlaceholder(path, in: root)
            }
            let missing = previous == nil
                ? try engine.verifiedLocalFiles().filter { inventory[$0.key] == $0.value && candidates[$0.key] != $0.value }
                : [:]
            return (adopted: adopted, missing: missing, evicted: evicted, pending: pending)
        }.valueCancellable()
        guard config.remotes.contains(profile), !mutatingProfiles.contains(profile.id) else { throw CancellationError() }
        if result.adopted { revision += 1 }
        for (path, version) in result.evicted where files(for: profile)[path] == version {
            let url = profile.root.appending(path: path, directoryHint: .notDirectory)
            guard !copyInUse(path, in: profile), !isDownloading(path, in: profile),
                  !automaticProviderEvictions.contains(Directory(profile: profile.id, path: path)),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            // removeLocalCopies rechecks the receipt and the local stamp, preserving edits made during the scan.
            try await removeLocalCopies([url], title: tr("ダウンロードを削除", "Remove Download"), notifyFinder: false)
        }
        return (result.missing, result.pending)
    }

    func providerRequest(_ request: ProviderBridge.Request, transaction: URL,
                         signalFolders: (Set<String>) -> Void = { _ in }) async throws -> ProviderBridge.Reply {
        guard let profile = config.remotes.first(where: { $0.active && $0.id == request.domain }) else {
            throw ProviderBridge.Failure.missing
        }
        let id = profile.id
        let identity = profile.identity(icloud: config.iCloud)
        let file = catalogURL(profile)
        func read() throws -> ProviderCatalog { try ProviderCatalog.read(file, identity: identity) }
        func commit(_ catalog: ProviderCatalog) throws {
            guard self.config.remotes.contains(profile) else { throw ProviderBridge.Failure.missing }
            try catalog.save(file)
        }
        if request.operation == .item, request.id == ProviderBridge.rootID {
            // The XPC handshake only needs the domain root, regardless of the size of the previous NAS listing.
            return .init([try ProviderCatalog(identity: identity).entry(request.id, title: profile.title)])
        }
        if request.operation == .list, request.id == ProviderBridge.workingSetID {
            try await ensureProviderListing("", in: profile)
            var catalog = try read()
            let previous = catalog
            catalog.acknowledgeReset(request.acknowledgedReset)
            let entries = catalog.workingSet(files(for: profile), complete: knowsTree("", in: profile)) { folder in
                self.listed[Directory(profile: id, path: folder)] != nil || self.knowsTree(folder, in: profile)
            }
            if previous != catalog {
                try commit(catalog)
                signalFolders(catalog.changedFolderIDs(since: previous))
            }
            return .init(entries, reset: catalog.reset)
        }
        var catalog = try read()
        if request.operation == .item { return .init([try catalog.entry(request.id, title: profile.title)]) }
        if request.operation == .list {
            let path = try catalog.path(for: request.id)
            try await ensureProviderListing(path, in: profile)
            let prefix = path.isEmpty ? "" : path + "/"
            let direct = files(for: profile).filter { $0.key.hasPrefix(prefix) && !$0.key.dropFirst(prefix.count).contains("/") }
            catalog = try read()
            guard try catalog.path(for: request.id) == path else { throw ProviderBridge.Failure.changed }
            let previous = catalog
            let entries = catalog.apply(direct, in: path, complete: true)
            if previous != catalog { try commit(catalog) }
            return .init(entries)
        }
        let original = request.operation == .create ? nil : try catalog.entry(request.id, title: profile.title)
        guard original?.id != ProviderBridge.rootID else { throw ProviderBridge.Failure.unsupported }
        if let version = request.version, original?.contentVersion != version { throw ProviderBridge.Failure.changed }
        let source = try original.map { try catalog.path(for: $0.id) }
        let engine = try makeEngine(profile, config: config)
        if request.operation == .fetch, let source, let original {
            guard !original.directory else { throw ProviderBridge.Failure.unsupported }
            let release = retainLocalCopies([profile.root.appending(path: source)])
            defer { release?() }
            let version = FileStamp(size: original.size, date: original.modified)
            let destination = transaction.appending(path: "output")
            if let listed = files(for: profile)[source] {
                guard listed == version else { throw ProviderBridge.Failure.changed }
            } else if hasListing(for: profile.root.appending(path: source).deletingLastPathComponent(), in: profile) {
                throw ProviderBridge.Failure.missing
            }
            func copyCached() async throws -> SyncEngine.CacheCopy {
                try await Task.detached(priority: .userInitiated) {
                    try engine.copyProviderCache(source, version: version, to: destination)
                }.valueCancellable()
            }
            let cached = try await copyCached()
            if cached == .copied {
                guard config.remotes.contains(profile) else { throw ProviderBridge.Failure.missing }
                logProvider(id, level: "INFO", "fetch · local copy · " + source)
                return .init([original])
            }
            guard gate == .open else { throw ProviderBridge.Failure.unavailable }
            let local = profile.root.appending(path: source, directoryHint: .notDirectory)
            if files(for: profile)[source] == nil {
                let parent = source.lastIndex(of: "/").map { String(source[..<$0]) } ?? ""
                try await ensureProviderListing(parent, in: profile)
                guard let listed = files(for: profile)[source] else { throw ProviderBridge.Failure.missing }
                guard listed == version else { throw ProviderBridge.Failure.changed }
            }
            try await withDownload(title: tr("ダウンロード ", "Downloading ") + original.name, count: 1) { _ in
                if self.files(for: profile)[source] == version,
                   cached == .missing || cached == .outdated || self.downloads.contains(Directory(profile: id, path: source)) {
                    _ = try await self.materialize(local, notifyFinder: false)
                    if try await copyCached() == .copied { return }
                }
                // A pending local edit belongs to the user. Fetch Finder's version separately.
                try await self.reads.run(.normal) {
                    try await engine.providerFetch(source, version: version, to: destination)
                }
            }
            guard config.remotes.contains(profile) else { throw ProviderBridge.Failure.missing }
            return .init([original])
        }
        guard gate == .open, !paused.contains(id), !mutatingProfiles.contains(id) else { throw ProviderBridge.Failure.unavailable }
        mutatingProfiles.insert(id)
        workers[id]?.cancel()
        cancelListings(for: id)
        defer {
            mutatingProfiles.remove(id)
            if config.remotes.contains(profile) {
                queued.insert(id)
                startSyncWorkers()
                revision += 1
            }
        }
        await workers[id]?.value
        guard config.remotes.contains(profile) else { throw ProviderBridge.Failure.missing }
        let expected = original.map { FileStamp(size: $0.size, date: $0.modified, isDirectory: $0.directory ? true : nil) }
        var target = source
        if request.operation != .delete {
            guard let parent = request.parent ?? original?.parent, let name = request.name ?? original?.name,
                  SyncEngine.validRelative(name), !name.contains("/"), !SyncEngine.ignored(name),
                  try catalog.entry(parent, title: profile.title).directory else { throw ProviderBridge.Failure.unsupported }
            let parentPath = try catalog.path(for: parent)
            target = parentPath.isEmpty ? name : parentPath + "/" + name
            if let source, target?.hasPrefix(source + "/") == true { throw ProviderBridge.Failure.unsupported }
        }
        if let source, let expected, request.operation == .delete || source != target {
            try await engine.relocate(.init(source: source, destination: request.operation == .delete ? nil : target, expected: expected))
            cachePolicy.relocate(source, to: request.operation == .delete ? nil : target, identity: identity)
            catalog = try read()
            let removed = files(for: profile).filter { $0.key == source || $0.key.hasPrefix(source + "/") }
            for (path, stamp) in removed {
                inventories[id]?[path] = nil
                if request.operation != .delete, let target { inventories[id]?[target + path.dropFirst(source.count)] = stamp }
            }
            if request.operation == .delete { catalog.remove(source) } else if let target { catalog.move(source, to: target) }
            try commit(catalog)
            saveInventory(id)
        }
        if request.operation == .delete { return .init() }
        guard let target else { throw ProviderBridge.Failure.unsupported }
        let stamp: FileStamp
        if request.operation == .create || request.hasContents {
            let input = transaction.appending(path: "input")
            let directory = request.directory == true
            if !directory && !request.hasContents { try Data().write(to: input) }
            uploadPaths[id] = target
            revision += 1
            defer { uploadPaths[id] = nil; providerUploads[id] = nil }
            stamp = try await withDownload(title: tr("アップロード ", "Uploading ") + (request.name ?? original?.name ?? target), count: 1) { operation in
                self.providerUploads[id] = operation.id
                return try await engine.providerWrite(target, input: directory ? nil : input, directory: directory, expected: expected)
            }
        } else {
            guard let current = try await engine.providerStamp(target) else { throw ProviderBridge.Failure.missing }
            stamp = current
        }
        inventories[id, default: [:]][target] = stamp
        catalog = try read()
        let entry = catalog.observe(target, stamp: stamp)
        try commit(catalog)
        saveInventory(id)
        return .init([entry])
    }

    func isDownloading(_ path: String, in profile: Configuration.Remote) -> Bool {
        downloads.contains(where: { $0.profile == profile.id && ($0.path == path || $0.path.hasPrefix(path + "/")) }) ||
        videos.contains { key, video in
            key.profile == profile.id && video.completion != nil && (key.path == path || key.path.hasPrefix(path + "/"))
        } ||
        folderDownloads.keys.contains { $0.profile == profile.id && ($0.path == path || $0.path.hasPrefix(path + "/")) } ||
        backgroundReads[profile.id].map { $0 == path || $0.hasPrefix(path + "/") } == true
    }

    func isUploading(_ path: String, in profile: Configuration.Remote, directory: Bool = true) -> Bool {
        let queued = manualUploads[profile.id]?.paths ?? []
        let active = activeUploadSelections[profile.id] ?? []
        if let current = uploadPaths[profile.id], current == path || (directory && current.hasPrefix(path + "/")) { return true }
        var ancestor = path
        while true {
            if queued.contains(ancestor) || active.contains(ancestor) { return true }
            guard let slash = ancestor.lastIndex(of: "/") else { break }
            ancestor = String(ancestor[..<slash])
        }
        if queued.contains("") || active.contains("") { return true }
        return directory && (queued.contains { $0.hasPrefix(path + "/") } || active.contains { $0.hasPrefix(path + "/") })
    }

}

extension Task where Failure == Error {
    func valueCancellable() async throws -> Success {
        try await withTaskCancellationHandler {
            try await value
        } onCancel: {
            cancel()
        }
    }
}
