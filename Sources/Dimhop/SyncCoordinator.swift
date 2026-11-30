import Combine
import CoreServices
import Foundation
import Network

@MainActor
final class SyncCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle, syncing, ready(Date), failed(String)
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
    @Published private(set) var transfers: [String: FileTransferProgress] = [:]
    let iCloud = ICloudTransfers()
    let directoryCache = DirectoryListingCache()

    private var inventories: [String: [String: FileStamp]] = [:]
    private var config = Configuration()
    private var configured = false
    private let monitor = NWPathMonitor()
    private var addresses = IPv4Subnet.connectedAddresses()
    private var online: Bool?
    private var power: NSObjectProtocol?
    private var ticker: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var needsPass = false
    private var pendingUploads: [String: Set<String>] = [:]
    private struct UploadRequest {
        var paths: Set<String> = []
        let progress: FileTransferProgress
        var key: String { "upload-now/" + progress.id.uuidString }
    }
    private var manualUploads: [String: UploadRequest] = [:]
    private var runningManualUpload = false
    private struct Directory: Hashable {
        let profile: String
        let path: String
    }
    private var listings: [Directory: Task<Void, Never>] = [:]
    private var listingErrors: [Directory: String] = [:]
    private var listed: [Directory: Date] = [:]
    private var listedTrees: [Directory: Date] = [:]
    private static let listingLifetime: TimeInterval = 600
    private lazy var downloads = DownloadRequests<Directory> { [weak self] in self?.revision += 1 }
    private var folderDownloads: [Directory: Int] = [:]
    private struct ActiveDownload {
        let cancel: () -> Void
        let wait: () async -> Void
    }
    private var activeDownloads: [UUID: ActiveDownload] = [:]
    private var uploadPaths: [String: String] = [:]
    private var backgroundReads: [String: String] = [:]
    private var pinnedPaths: [Directory: Date] = [:]
    private var mutatingProfile: String?
    private var localCopyRemoval: Task<(path: String, stamp: FileStamp), Error>?
    private var localWatcher: FSEventStreamRef?
    private let stateDirectory: URL
    private var mountCleanup: Task<Void, Never>?

    init(stateDirectory: URL = URL.dimhopSupport.appending(path: "Sync")) {
        self.stateDirectory = stateDirectory
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                self?.online = available
                self?.updateGate()
                self?.updateNetworkLocation()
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
        worker?.cancel()
        localCopyRemoval?.cancel()
        for job in listings.values { job.cancel() }
        for job in activeDownloads.values { job.cancel() }
        if let localWatcher { Self.stopWatching(localWatcher) }
        mountCleanup?.cancel()
    }

    func configure(_ config: Configuration) {
        guard !configured || config != self.config else { return }
        configured = true
        let old = self.config
        if old.remotes != config.remotes || old.iCloud != config.iCloud { directoryCache.clear() }
        let closing = Array(downloads.jobs.values)
        let closingOperations = activeDownloads.values.map(\.wait)
        let closingSync = worker
        self.config = config
        pendingUploads = [:]
        for request in manualUploads.values { transfers[request.key] = nil }
        manualUploads = [:]
        phases = [:]
        for profile in config.remotes where profile.active {
            do {
                try FileManager.default.createDirectory(at: profile.root, withIntermediateDirectories: true)
            } catch {
                phases[profile.id] = .failed(tr("同期フォルダを作成できません", "Could Not Create Mirror") + " · " + error.localizedDescription)
            }
        }
        configureLocalWatch(config.remotes.filter(\.active).map(\.root))
        worker?.cancel()
        localCopyRemoval?.cancel()
        cancelListings()
        cancelDownloads(DimhopError(tr("同期設定が変更されました。", "Sync settings changed.")))
        inventories = [:]
        conflicts = [:]
        for profile in config.remotes where profile.active {
            let file = stateDirectory.appending(path: "\(profile.id).json")
            if let journal = try? SyncJournal.read(at: file, identity: profile.identity(icloud: config.iCloud)) {
                inventories[profile.id] = journal.entries.compactMapValues(\.remote)
                conflicts[profile.id] = journal.entries.values.filter(\.conflict).count
                listedTrees[Directory(profile: profile.id, path: "")] = journal.inventoried
            }
        }
        reconcileMounts(config, previous: old, sync: closingSync, downloads: closing, operations: closingOperations)
        revision += 1
        if old.interval != config.interval || ticker == nil {
            ticker?.cancel()
            let interval = config.interval
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                    self?.updateNetworkLocation()
                    self?.requestSync()
                }
            }
        }
        requestSync()
    }

    func updateNetworkLocation() {
        let current = IPv4Subnet.connectedAddresses()
        guard current != addresses else { return }
        let old = addresses
        addresses = current
        guard config.remotes.contains(where: { $0.active && $0.endpoint(on: old) != $0.endpoint(on: current) }) else { return }
        worker?.cancel()
        localCopyRemoval?.cancel()
        cancelListings(clearCache: false)
        cancelDownloads(DimhopError(tr("接続先のネットワークが変わりました。", "The network location changed.")))
        revision += 1
        requestSync()
    }

    private func reconcileMounts(_ settings: Configuration, previous: Configuration, sync: Task<Void, Never>?,
                                 downloads: [Task<Void, Never>], operations: [() async -> Void]) {
        let registry = stateDirectory.appending(path: "Mirrors.json")
        let saved = (try? Data(contentsOf: registry)).flatMap { try? JSONDecoder().decode([URL].self, from: $0) } ?? []
        let prior = Set(saved + previous.remotes.filter(\.active).map(\.root))
        let current = settings.remotes.map(\.root)
        let pending = prior.filter { root in
            !current.contains { isSameOrOverlapping(root, $0) }
        }
        let managed = Set(settings.remotes.filter(\.active).map(\.root)).union(prior.filter { !pending.contains($0) })
        saveMounts(managed.union(pending), at: registry)
        let priorCleanup = mountCleanup
        mountCleanup = Task { [weak self] in
            await priorCleanup?.value
            await sync?.value
            for download in downloads { await download.value }
            for operation in operations { await operation() }
            guard let self, !Task.isCancelled, config == settings else { return }
            var retry = Set<URL>()
            for root in pending {
                do { try removeMirror(root) }
                catch { retry.insert(root); NSLog("Dimhop: %@", error.localizedDescription) }
            }
            saveMounts(managed.union(retry), at: registry)
        }
    }

    private func isSameOrOverlapping(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.relativePath(in: rhs) != nil || rhs.relativePath(in: lhs) != nil
            || lhs.canonicalDirectory.relativePath(in: rhs.canonicalDirectory) != nil
            || rhs.canonicalDirectory.relativePath(in: lhs.canonicalDirectory) != nil
    }

    private func saveMounts(_ roots: Set<URL>, at file: URL) {
        do {
            try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(roots.sorted { $0.path < $1.path }).write(to: file, options: .atomic)
        } catch { NSLog("Dimhop: %@", error.localizedDescription) }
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
            requestSync()
        } else {
            worker?.cancel()
            localCopyRemoval?.cancel()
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
        guard let stream = FSEventStreamCreate(nil, { _, context, _, eventPaths, _, _ in
            guard let context else { return }
            let paths = (Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? [])
                .filter { !SyncEngine.ignored($0) }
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
        var queued = false
        for file in files {
            guard let match = profile(for: file) ?? config.remotes.first(where: {
                $0.active && file.relativePath(in: $0.root.canonicalDirectory) != nil
            }), let path = file.relativePath(in: match.root) ?? file.relativePath(in: match.root.canonicalDirectory) else { continue }
            if force {
                let title = tr("\(match.title) にアップロード", "Uploading to \(match.title)")
                var request = manualUploads[match.id] ?? UploadRequest(progress: FileTransferProgress(id: UUID(), title: title, total: 1))
                request.paths.insert(path)
                manualUploads[match.id] = request
                publishTransfer(request.progress, for: request.key)
                queued = true
            } else {
                pendingUploads[match.id, default: []].insert(path)
            }
        }
        // A recursive scan can be stopped immediately. Let an in-flight copy finish first.
        if queued && !runningManualUpload && uploadPaths.isEmpty && backgroundReads.isEmpty { worker?.cancel() }
        requestSync()
    }

    func requestSync() {
        needsPass = true
        let profiles = config.remotes.filter(\.active)
        guard worker == nil, mutatingProfile == nil, gate == .open, !ProcessInfo.processInfo.isLowPowerModeEnabled, !profiles.isEmpty else { return }
        let nextManual = manualUploads.min { $0.value.progress.started < $1.value.progress.started }
        let request = nextManual.flatMap { manualUploads.removeValue(forKey: $0.key) }
        let pending = request == nil ? pendingUploads : [:]
        if request == nil { pendingUploads = [:] }
        needsPass = !manualUploads.isEmpty || !pendingUploads.isEmpty
        runningManualUpload = request != nil
        let order: [Configuration.Remote]
        if let nextManual { order = profiles.filter { $0.id == nextManual.key } }
        else { order = profiles.filter { pending[$0.id] != nil } + profiles.filter { pending[$0.id] == nil } }
        pinnedPaths = pinnedPaths.filter { $0.value > Date() }
        let current = config
        worker = Task { [weak self] in
            guard let self else { return }
            await self.perform(order, config: current, prioritized: pending, manual: request)
            self.runningManualUpload = false
            self.worker = nil
            if self.needsPass { self.requestSync() }
        }
    }

    private func perform(_ profiles: [Configuration.Remote], config: Configuration,
                         prioritized: [String: Set<String>], manual: UploadRequest?) async {
        defer { if let manual { retireTransfer(manual.key) } }
        for profile in profiles {
            guard !Task.isCancelled, gate == .open, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
            let id = profile.id
            let root = Directory(profile: id, path: "")
            let cached = manual != nil || fresh(listedTrees[root]) ? files(for: profile) : nil
            let progressKey = manual?.key ?? "sync/" + id
            let protected = Set(pinnedPaths.compactMap { key, time in key.profile == id && time > Date() ? key.path : nil })
            phases[id] = .syncing
            do {
                let engine = try makeEngine(profile, config: config)
                let began = Date()
                let outcome = try await Task.detached(priority: .utility) {
                    try await engine.run(inventory: cached, protectedPaths: protected,
                                         priorityPaths: prioritized[id] ?? [], uploadSelection: manual?.paths) { [weak self] inventory in
                        guard !Task.isCancelled else { return }
                        await self?.publishTree(inventory, under: root, began: began, config: config)
                    } didTransfer: { [weak self] progress in
                        guard !Task.isCancelled else { return }
                        var display = manual?.progress ?? progress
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
                }.valueCancellable()
                try Task.checkCancellation()
                guard self.config == config, gate == .open else { return }
                conflicts[id] = outcome.conflicts
                phases[id] = outcome.errors.first.map(Phase.failed) ?? .ready(Date())
                revision += 1
            } catch is CancellationError {
                transfers[progressKey] = nil
                if self.config == config, phases[id] == .syncing { phases[id] = .idle }
                revision += 1
                return
            } catch {
                guard self.config == config, gate == .open else { return }
                phases[id] = .failed(error.localizedDescription)
                revision += 1
            }
            if manual == nil { retireTransfer(progressKey) }
        }
    }

    private func beginUpload(_ path: String, for id: String, manual: Bool) async throws {
        while !downloads.isEmpty || !folderDownloads.isEmpty {
            try await Task.sleep(for: .milliseconds(60))
        }
        try Task.checkCancellation()
        if !manual && !manualUploads.isEmpty { throw CancellationError() }
        uploadPaths[id] = path
        revision += 1
    }

    private func endUpload(_ path: String, stamp: FileStamp?, for id: String) {
        if uploadPaths[id] == path { uploadPaths[id] = nil }
        if let stamp { inventories[id, default: [:]][path] = stamp }
        revision += 1
    }

    private func backgroundDownload(_ path: String, for id: String, started: Bool) {
        backgroundReads[id] = started ? path : nil
        revision += 1
    }

    private func publishTransfer(_ progress: FileTransferProgress, for key: String) {
        transfers[key] = progress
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

    private func makeEngine(_ profile: Configuration.Remote, config: Configuration) throws -> SyncEngine {
        let binary = try Executable.locate("rclone", configured: config.general?.rclone_path)
        return SyncEngine(profile: profile, iCloud: config.iCloud, executable: binary, stateDirectory: stateDirectory, addresses: addresses)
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
        revision += 1
    }

    func browse(_ folder: URL, in profile: Configuration.Remote, force: Bool = false) {
        guard gate == .open, mutatingProfile != profile.id, let relative = folder.relativePath(in: profile.root) else { return }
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
            do {
                let entries = try await makeEngine(profile, config: current).listDirectory(path)
                try Task.checkCancellation()
                var inventory = inventories[profile.id] ?? [:]
                let prefix = path.isEmpty ? "" : path + "/"
                let removed = Set(inventory.keys.compactMap { item -> String? in
                    guard item.hasPrefix(prefix), let child = item.dropFirst(prefix.count).split(separator: "/").first else { return nil }
                    let entry = prefix + child
                    return entries[entry] == nil ? entry : nil
                })
                if !removed.isEmpty {
                    inventory = inventory.filter { item, _ in
                        guard item.hasPrefix(prefix), let child = item.dropFirst(prefix.count).split(separator: "/").first else { return true }
                        return !removed.contains(prefix + child)
                    }
                }
                let newFolders = entries.keys.filter { entries[$0]?.isDirectory == true && inventory[$0]?.isDirectory != true }
                if !newFolders.isEmpty {
                    listedTrees = listedTrees.filter { tree, _ in tree.profile != profile.id ||
                        !newFolders.contains { tree.path.isEmpty || $0 == tree.path || $0.hasPrefix(tree.path + "/") }
                    }
                }
                inventory.updateListedFiles(entries)
                inventories[profile.id] = inventory
                listingErrors[key] = nil
                listed[key] = Date()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                listingErrors[key] = error.localizedDescription
            }
            listings[key] = nil
            revision += 1
            if force && listingErrors[key] == nil { requestSync() }
        }
    }

    func listingStatus(for folder: URL, profile: Configuration.Remote) -> (label: String, detail: String?)? {
        guard let path = folder.relativePath(in: profile.root) else { return nil }
        if gate != .open { return (gate.message, nil) }
        let key = Directory(profile: profile.id, path: path)
        if listings[key] != nil {
            return hasListing(for: folder, in: profile) ? nil : (tr("リモートの一覧を取得中…", "Loading remote folder…"), nil)
        }
        if let error = listingErrors[key] { return (tr("一覧を取得できません", "Could Not List Remote Folder"), error) }
        if listed[key] == nil && !knowsTree(path, in: profile) { return (tr("リモートの一覧を確認中…", "Checking remote folder…"), nil) }
        return nil
    }

    func status(for folder: URL, profile: Configuration.Remote) -> (label: String, detail: String?)? {
        if let status = listingStatus(for: folder, profile: profile) { return status }
        if case .failed(let error) = phases[profile.id] { return (tr("同期できません", "Could Not Sync"), error) }
        return nil
    }

    func withDownload<T>(title: String, count: Int,
                         perform: @escaping @MainActor (DownloadOperation) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let operation = DownloadOperation(title: title, count: count) { [weak self] progress in
            guard let self, activeDownloads[progress.id] != nil else { return }
            publishTransfer(progress, for: "download/" + progress.id.uuidString)
        }
        let progressKey = "download/" + operation.id.uuidString
        let job = Task {
            let value = try await perform(operation)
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

    func cancelTransfer(_ id: UUID) { activeDownloads[id]?.cancel() }

    func materialize(_ file: URL) async throws -> URL {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard let profile = profile(for: file), let relative = file.relativePath(in: profile.root),
              let remote = inventories[profile.id]?[relative], remote.isDirectory != true else {
            throw DimhopError(tr("同期先にファイルがありません。", "The remote file is unavailable."))
        }
        guard mutatingProfile != profile.id else {
            throw DimhopError(tr("リモートの項目を変更中です。", "A remote change is in progress."))
        }
        let path = files(for: profile).remoteSpelling(of: relative)
        let key = Directory(profile: profile.id, path: path)
        return try await downloads.request(key) { [self] in
            let engine = try makeEngine(profile, config: config)
            let url = try await Task.detached(priority: .userInitiated) { try await engine.fetch(path) }.valueCancellable()
            try Task.checkCancellation()
            pinnedPaths[key] = Date().addingTimeInterval(120)
            requestSync()
            return url
        }
    }

    func videoSource(for file: URL) async throws -> RemoteVideoSource {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard let profile = profile(for: file), let relative = file.relativePath(in: profile.root),
              let stamp = files(for: profile)[relative], stamp.isDirectory != true else {
            throw DimhopError(tr("同期先に動画がありません。", "The remote video is unavailable."))
        }
        let path = files(for: profile).remoteSpelling(of: relative)
        let engine = try makeEngine(profile, config: config)
        return try await engine.videoSource(path)
    }

    func materializeFolder(_ folder: URL, operation: DownloadOperation) async throws -> URL {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard let profile = profile(for: folder), let relative = folder.relativePath(in: profile.root),
              !relative.isEmpty, mutatingProfile != profile.id else {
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
            pinnedPaths[key] = Date().addingTimeInterval(120)
            revision += 1
        }
        let prefix = path + "/"
        let entries: [String: FileStamp]
        if listedTrees.contains(where: { $0.key.profile == profile.id && fresh($0.value) &&
            ($0.key.path.isEmpty || path == $0.key.path || path.hasPrefix($0.key.path + "/")) }) {
            entries = files(for: profile).filter { $0.key.hasPrefix(prefix) }
        } else {
            let began = Date()
            entries = try await engine.listTree(path)
            try Task.checkCancellation()
            publishTree(entries, under: key, began: began, config: settings)
        }
        let directories = [path] + entries.filter { $0.value.isDirectory == true }.keys.sorted()
        try await Task.detached(priority: .userInitiated) { try engine.prepareFolders(directories) }.valueCancellable()
        try Task.checkCancellation()
        pinnedPaths[key] = Date().addingTimeInterval(7200)
        let missing = entries.filter { $0.value.isDirectory != true }.keys.sorted().filter { relative in
            !FileManager.default.fileExists(atPath: profile.root.appending(path: relative).path)
        }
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

    func removeLocalCopies(_ files: [URL], title: String) async throws {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard mutatingProfile == nil else { throw DimhopError(tr("リモートの項目を変更中です。", "A remote change is in progress.")) }
        guard let first = files.first, let profile = profile(for: first) else { return }
        let id = profile.id
        let inventory = self.files(for: profile)
        let paths = try files.map { file in
            guard let path = file.relativePath(in: profile.root), let stamp = inventory[path], stamp.isDirectory != true else {
                throw DimhopError(tr("同期先のコピーを確認できません。", "Could not verify the remote copy.") + " · " + file.lastPathComponent)
            }
            return inventory.remoteSpelling(of: path)
        }
        let settings = config
        let engine = try makeEngine(profile, config: settings)
        let transferKey = "changes/" + id
        var progress = FileTransferProgress(id: UUID(), title: title, total: paths.count)
        mutatingProfile = id
        publishTransfer(progress, for: transferKey)
        worker?.cancel()
        defer {
            localCopyRemoval = nil
            retireTransfer(transferKey)
            mutatingProfile = nil
            requestSync()
            revision += 1
        }
        await worker?.value
        for (key, download) in downloads.jobs where key.profile == id { await download.value }
        for path in paths {
            guard config == settings, profile.endpoint(on: addresses) == profile.endpoint(on: engine.addresses) else {
                throw DimhopError(tr("同期先が変更されました。", "The sync destination changed."))
            }
            guard gate == .open else { throw DimhopError(gate.message) }
            let removal = Task.detached(priority: .userInitiated) {
                try await engine.removeLocalCopy(path)
            }
            localCopyRemoval = removal
            let remote = try await removal.valueCancellable()
            guard config == settings, profile.endpoint(on: addresses) == profile.endpoint(on: engine.addresses) else {
                throw CancellationError()
            }
            inventories[id, default: [:]].updateListedFiles([remote.path: remote.stamp])
            pinnedPaths[Directory(profile: id, path: path)] = nil
            progress.completed += 1
            publishTransfer(progress, for: transferKey)
            revision += 1
        }
    }

    func relocate(_ files: [URL], to destinations: [URL?], title: String,
                  remaining: (files: [URL], move: @MainActor (URL) async throws -> Void)? = nil) async throws {
        guard gate == .open else { throw DimhopError(gate.message) }
        guard mutatingProfile == nil else { throw DimhopError(tr("リモートの項目を変更中です。", "A remote change is in progress.")) }
        guard let first = files.first, let profile = profile(for: first) else { return }
        let id = profile.id
        let inventory = self.files(for: profile)
        let changes = try zip(files, destinations).map { file, target in
            guard let path = file.relativePath(in: profile.root), let expected = inventory[path] else {
                throw DimhopError(tr("同期先の項目を確認できません。", "Could not locate the remote item."))
            }
            let destination = try target.map { url -> String in
                guard let parent = url.deletingLastPathComponent().relativePath(in: profile.root) else {
                    throw DimhopError(tr("移動先のパスが無効です。", "Invalid destination path."))
                }
                return parent.isEmpty ? url.lastPathComponent : inventory.remoteSpelling(of: parent) + "/" + url.lastPathComponent
            }
            return RemoteRelocation(source: inventory.remoteSpelling(of: path), destination: destination, expected: expected)
        }
        let engine = try makeEngine(profile, config: config)
        let transferKey = "changes/" + id
        var progress = FileTransferProgress(id: UUID(), title: title, total: changes.count + (remaining?.files.count ?? 0))
        mutatingProfile = id
        publishTransfer(progress, for: transferKey)
        worker?.cancel()
        cancelListings(for: id)
        defer {
            retireTransfer(transferKey)
            mutatingProfile = nil
            requestSync()
            revision += 1
        }
        await worker?.value
        for (key, download) in downloads.jobs where key.profile == id { await download.value }
        for change in changes {
            guard gate == .open, config.remotes.contains(profile) else { throw DimhopError(gate.message) }
            try await Task.detached(priority: .userInitiated) { try await engine.relocate(change) }.value
            let prefix = change.source + "/"
            for path in Array(inventories[id]?.keys.map { $0 } ?? []) where path == change.source || path.hasPrefix(prefix) {
                if let stamp = inventories[id]?.removeValue(forKey: path), let target = change.destination {
                    inventories[id]?[target + path.dropFirst(change.source.count)] = stamp
                }
            }
            progress.completed += 1
            publishTransfer(progress, for: transferKey)
        }
        if let remaining {
            for file in remaining.files {
                try await remaining.move(file)
                progress.completed += 1
                publishTransfer(progress, for: transferKey)
            }
        }
    }

    private func cancelListings(for profile: String) {
        for (key, job) in listings where key.profile == profile { job.cancel(); listings[key] = nil }
    }

    func isDownloading(_ path: String, in profile: Configuration.Remote) -> Bool {
        downloads.contains(where: { $0.profile == profile.id && ($0.path == path || $0.path.hasPrefix(path + "/")) }) ||
        folderDownloads.keys.contains { $0.profile == profile.id && ($0.path == path || $0.path.hasPrefix(path + "/")) } ||
        backgroundReads[profile.id].map { $0 == path || $0.hasPrefix(path + "/") } == true
    }

    func isUploading(_ path: String, in profile: Configuration.Remote) -> Bool {
        uploadPaths[profile.id].map { $0 == path || $0.hasPrefix(path + "/") } == true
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
