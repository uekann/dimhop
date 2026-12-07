import DimhopCore
import AppKit
import FileProvider
import ProviderBridge

@MainActor
final class ProviderHost {
    private let sync: SyncCoordinator
    private let executableURL = Bundle.main.executableURL
    private struct ExecutableIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init?(_ url: URL?) {
            var file = stat()
            guard let url, stat(url.path, &file) == 0 else { return nil }
            device = file.st_dev
            inode = file.st_ino
        }
    }
    private let launchFileID: ExecutableIdentity?
    private var appWasReplaced: Bool {
        launchFileID != nil && ExecutableIdentity(executableURL) != launchFileID
    }
    private var restartMessage: String {
        tr("起動中に dimhop が更新されました。⌘Q で終了し、新しい dimhop を開いてください。",
           "dimhop was replaced while running. Quit with ⌘Q and reopen the updated app.")
    }
    private var connections: [String: NSXPCConnection] = [:]
    private var reconnects: [String: Task<Void, Never>] = [:]
    private var registration: Task<Void, Never>?
    private var domains: [String: NSFileProviderDomain] = [:]
    private struct Inventory: Equatable {
        let rootIsListed: Bool
        let files: [String: FileStamp]
    }
    private var inventories: [String: Inventory] = [:]
    private var profiles: [Configuration.Remote] = []
    private var started = false
    private var domainObserver: NSObjectProtocol?
    private var disabledDomains: Set<String> = []
    private var materializationObserver: NSObjectProtocol?
    private var materialized: [String: [String: Data]] = [:]
    private var scans: [String: Task<Void, Never>] = [:]
    private var evictionRetries: [String: Task<Void, Never>] = [:]
    private var rescan: Set<String> = []
    private struct Residency {
        let version: FileStamp
        let downloaded: Bool
    }
    private var pending: [String: [String: Residency]] = [:]
    // A previously unvisited Finder folder may not yet contain placeholders for the working-set entries.
    private var awaitingEnumeration: [String: [String: (id: String, version: FileStamp)]] = [:]
    private var publications: [String: Task<Void, Never>] = [:]

    init(sync: SyncCoordinator) {
        self.sync = sync
        launchFileID = ExecutableIdentity(executableURL)
        sync.providerResidencyChanged = { [weak self] profile, path, version, downloaded in
            self?.publish(profile, files: [path: version], downloaded: downloaded)
        }
        sync.providerAllowsEviction = { [weak self] profile, path, stamp in
            guard let self else { return false }
            guard let domain = domains[profile.id], !disabledDomains.contains(profile.id) else { return true }
            do {
                guard let entry = try sync.providerEntries(for: [path: stamp], in: profile)[path],
                      let manager = NSFileProviderManager(for: domain) else { return false }
                // fileproviderd checks open descriptors, outstanding edits and Finder's Keep Downloaded flag.
                try await manager.evictItem(identifier: NSFileProviderItemIdentifier(rawValue: entry.id))
                return true
            } catch let error as NSFileProviderError where error.code == .noSuchItem { return true }
            catch { return false }
        }
        domainObserver = NotificationCenter.default.addObserver(forName: .fileProviderDomainDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.updateAvailability() }
        }
        materializationObserver = NotificationCenter.default.addObserver(forName: .fileProviderMaterializedSetDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                for profile in self.profiles { self.scheduleScan(profile) }
            }
        }
    }

    private func updateAvailability() async {
        if appWasReplaced {
            for id in domains.keys where sync.providerIssues[id] != restartMessage {
                sync.providerIssues[id] = restartMessage
            }
            return
        }
        guard !domains.isEmpty, let registered = try? await NSFileProviderManager.domains() else { return }
        let enableMessage = tr("Finder の「場所」から開き「有効にする」を選んでください。", "Open this location in Finder and choose Enable.")
        for domain in registered where domains[domain.identifier.rawValue] != nil {
            let id = domain.identifier.rawValue
            if !domain.userEnabled {
                disabledDomains.insert(id)
                sync.providerIssues[id] = enableMessage
            } else {
                if sync.providerIssues[id] == enableMessage { sync.providerIssues[id] = nil }
                if disabledDomains.remove(id) != nil, let profile = profiles.first(where: { $0.id == id }) {
                    materialized[id] = nil
                    scheduleScan(profile)
                    flush(profile)
                    signal(domain)
                }
            }
        }
    }

    func configure(_ config: Configuration) {
        let active = config.remotes.filter(\.active)
        guard !started || profiles != active else { return }
        started = true
        for profile in profiles where !active.contains(profile) {
            let id = profile.id
            scans.removeValue(forKey: id)?.cancel()
            evictionRetries.removeValue(forKey: id)?.cancel()
            publications.removeValue(forKey: id)?.cancel()
            rescan.remove(id)
            materialized[id] = nil
            disabledDomains.remove(id)
            pending[id] = nil
            awaitingEnumeration[id] = nil
        }
        inventories = inventories.filter { pair in active.contains { $0.id == pair.key && profiles.contains($0) } }
        profiles = active
        let last = registration
        registration = Task { [weak self] in
            await last?.value
            guard let self, profiles == active else { return }
            do {
                let existing = try await NSFileProviderManager.domains()
                let wanted = Set(active.map(\.id))
                for domain in existing where !wanted.contains(domain.identifier.rawValue) {
                    _ = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
                    let id = domain.identifier.rawValue
                    domains[id] = nil
                    reconnects.removeValue(forKey: id)?.cancel()
                    connections.removeValue(forKey: id)?.invalidate()
                }
                sync.providerRoots = sync.providerRoots.filter { wanted.contains($0.key) }
                sync.providerIssues = sync.providerIssues.filter { wanted.contains($0.key) }
                await withTaskGroup(of: Void.self) { group in
                    for remote in active {
                        group.addTask { await self.register(remote, existing: existing) }
                    }
                }
                await updateAvailability()
                changed()
            } catch {
                for remote in active { sync.providerIssues[remote.id] = error.localizedDescription }
            }
        }
    }

    private func register(_ remote: Configuration.Remote, existing: [NSFileProviderDomain]) async {
        let domain = NSFileProviderDomain(identifier: .init(rawValue: remote.id), displayName: remote.title)
        guard profiles.contains(remote) else { return }
        do {
            if !existing.contains(where: { $0.identifier == domain.identifier && $0.displayName == domain.displayName }) {
                try await NSFileProviderManager.add(domain)
            }
            guard profiles.contains(remote) else { return }
            domains[remote.id] = domain
            try await makeAvailable(domain)
            sync.providerIssues[remote.id] = nil
        } catch {
            sync.providerIssues[remote.id] = error.localizedDescription
            sync.logProvider(remote.id, level: "ERROR", "registration · " + Self.diagnostic(error))
            if !appWasReplaced { reconnect(remote.id) }
        }
    }

    func changed() {
        for profile in profiles {
            guard let domain = domains[profile.id] else { continue }
            let inventory = Inventory(rootIsListed: sync.hasListing(for: profile.root, in: profile), files: sync.files(for: profile))
            guard inventories[profile.id] != inventory else { continue }
            if inventory.rootIsListed, inventories[profile.id]?.rootIsListed != true {
                materialized[profile.id] = nil
                scheduleScan(profile)
            }
            inventories[profile.id] = inventory
            signal(domain)
        }
    }

    private static func diagnostic(_ error: Error) -> String {
        let cause = error as NSError
        return "\(cause.localizedDescription) [\(cause.domain) \(cause.code)]"
    }

    private func signal(_ domain: NSFileProviderDomain, containers: [NSFileProviderItemIdentifier] = [.workingSet, .rootContainer]) {
        guard !containers.isEmpty, let manager = NSFileProviderManager(for: domain) else { return }
        let id = domain.identifier.rawValue
        guard connections[id] != nil, !disabledDomains.contains(id) else { return }
        for container in containers {
            manager.signalEnumerator(for: container) { [weak self] error in
                if let error {
                    Task { @MainActor in self?.sync.logProvider(id, level: "ERROR",
                        "signal · \(container.rawValue) · \(Self.diagnostic(error))") }
                }
            }
        }
    }

    private func makeAvailable(_ domain: NSFileProviderDomain) async throws {
        if appWasReplaced { throw DimhopError(restartMessage) }
        guard let manager = NSFileProviderManager(for: domain) else { throw ProviderBridge.Failure.unavailable }
        async let connected: Void = connect(domain)
        let url = try await manager.getUserVisibleURL(for: .rootContainer)
        sync.providerRoots[domain.identifier.rawValue] = url
        try await connected
        if let profile = profiles.first(where: { $0.id == domain.identifier.rawValue }) {
            materialized[profile.id] = nil
            scheduleScan(profile)
            flush(profile)
        }
    }

    private func scheduleScan(_ profile: Configuration.Remote) {
        let id = profile.id
        guard connections[id] != nil, !disabledDomains.contains(id), let root = sync.providerRoots[id], let domain = domains[id],
              let manager = NSFileProviderManager(for: domain) else { return }
        rescan.insert(id)
        guard scans[id] == nil else { return }
        scans[id] = Task {
            defer { if !Task.isCancelled { scans[id] = nil } }
            while rescan.remove(id) != nil {
                do {
                    try await Task.sleep(for: .milliseconds(200))
                    guard !disabledDomains.contains(id) else { return }
                    let versions = try await MaterializedPage.versions(in: manager)
                    try Task.checkCancellation()
                    let files = try await sync.reconcileProviderCopies(profile, root: root, resident: versions, previous: materialized[id])
                    try Task.checkCancellation()
                    materialized[id] = versions
                    publish(profile, files: files.downloads, downloaded: true)
                    publish(profile, files: files.evictions, downloaded: false)
                } catch {
                    if !Task.isCancelled { sync.logProvider(id, level: "INFO", "materialized items · " + error.localizedDescription) }
                    return
                }
            }
        }
    }

    private func publish(_ profile: Configuration.Remote, files: [String: FileStamp], downloaded: Bool) {
        guard !files.isEmpty, profiles.contains(profile) else { return }
        for (path, version) in files {
            awaitingEnumeration[profile.id]?[path] = nil
            pending[profile.id, default: [:]][path] = Residency(version: version, downloaded: downloaded)
        }
        flush(profile)
    }

    private func flush(_ profile: Configuration.Remote) {
        let id = profile.id
        guard pending[id]?.isEmpty == false, publications[id] == nil, connections[id] != nil, !disabledDomains.contains(id),
              let domain = domains[id], let manager = NSFileProviderManager(for: domain) else { return }
        publications[id] = Task {
            defer { if !Task.isCancelled { publications[id] = nil } }
            while let changes = pending.removeValue(forKey: id) {
                do { try await apply(changes, in: profile, using: manager) }
                catch {
                    if Task.isCancelled { return }
                    sync.logProvider(id, level: "ERROR", "residency · " + error.localizedDescription)
                }
            }
        }
    }

    private func apply(_ changes: [String: Residency], in profile: Configuration.Remote, using manager: NSFileProviderManager) async throws {
        let id = profile.id
        var remaining = try sync.providerEntries(for: changes.mapValues(\.version), in: profile)
        guard !remaining.isEmpty else { return }
        if changes.values.contains(where: \.downloaded) { try await manager.signalEnumerator(for: .workingSet) }
        // A working-set batch may introduce both an item and its parents. Give fileproviderd time to ingest it.
        for delay in [0, 250, 1000, 3000] {
            if remaining.isEmpty { return }
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let batch = remaining
            remaining.removeAll(keepingCapacity: true)
            for (path, entry) in batch {
                try Task.checkCancellation()
                guard let change = changes[path], pending[id]?[path] == nil else { continue }
                let item = NSFileProviderItemIdentifier(rawValue: entry.id)
                do {
                    if change.downloaded { try await manager.requestDownloadForItem(withIdentifier: item, requestedRange: nil) }
                    else { try await manager.evictItem(identifier: item) }
                } catch let error as NSFileProviderError where error.code == .noSuchItem {
                    if change.downloaded { remaining[path] = entry }
                } catch {
                    sync.logProvider(id, level: "ERROR", "residency · " + path + " · " + error.localizedDescription)
                    if !change.downloaded, evictionRetries[id] == nil {
                        evictionRetries[id] = Task { [weak self] in
                            do { try await Task.sleep(for: .seconds(30)) } catch { return }
                            guard let self else { return }
                            evictionRetries[id] = nil
                            materialized[id] = nil
                            scheduleScan(profile)
                        }
                    }
                }
            }
        }
        for (path, entry) in remaining where pending[id]?[path] == nil {
            if let change = changes[path] {
                awaitingEnumeration[id, default: [:]][path] = (entry.id, change.version)
            }
        }
    }

    private func didList(_ entries: [ProviderBridge.Entry], in id: String) {
        guard let waiting = awaitingEnumeration[id], !waiting.isEmpty, let profile = profiles.first(where: { $0.id == id }) else { return }
        let listedIDs = Set(entries.map(\.id))
        let files = waiting.filter { listedIDs.contains($0.value.id) }.mapValues(\.version)
        publish(profile, files: files, downloaded: true)
    }

    private func connect(_ domain: NSFileProviderDomain) async throws {
        let id = domain.identifier.rawValue
        guard connections[id] == nil else { return }
        guard let manager = NSFileProviderManager(for: domain), let plugins = Bundle.main.builtInPlugInsURL else { throw ProviderBridge.Failure.unavailable }
        guard let service = try await manager.service(named: ProviderBridge.service, for: .rootContainer) else { throw ProviderBridge.Failure.unavailable }
        let connection = try await service.fileProviderConnection()
        let backend = Backend(domain: id, sync: sync, didList: { [weak self] entries in self?.didList(entries, in: id) }) { [weak self] folders in
            self?.signal(domain, containers: folders.map(NSFileProviderItemIdentifier.init(rawValue:)))
        }
        connection.setCodeSigningRequirement(try ProviderBridge.requirement(for: plugins.appending(path: "DimhopFileProvider.appex")))
        connection.remoteObjectInterface = NSXPCInterface(with: ProviderPeer.self)
        connection.exportedInterface = NSXPCInterface(with: ProviderBackend.self)
        connection.exportedObject = backend
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.invalidationHandler = { [weak self, weak connection] in
            Task { @MainActor in
                backend.stop()
                guard let self, self.connections[id] === connection else { return }
                self.connections[id] = nil
                self.reconnect(id)
            }
        }
        guard profiles.contains(where: { $0.id == id }) else { connection.invalidate(); throw CancellationError() }
        connections[id] = connection
        connection.resume()
        let timeout = Task {
            try await Task.sleep(for: .seconds(8))
            connection.invalidate()
        }
        defer { timeout.cancel() }
        do {
            try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, Error>) in
                let remote = connection.remoteObjectProxyWithErrorHandler { wait.resume(throwing: $0) }
                guard let peer = remote as? ProviderPeer else { wait.resume(throwing: ProviderBridge.Failure.unavailable); return }
                peer.attach { ready in
                    if ready { wait.resume() } else { wait.resume(throwing: ProviderBridge.Failure.unavailable) }
                }
            }
            sync.logProvider(id, level: "INFO", "XPC attached")
            // An earlier inventory notification may have arrived before the extension could call us back.
            signal(domain)
        } catch { connection.invalidate(); throw error }
    }

    private func reconnect(_ id: String) {
        guard domains[id] != nil, reconnects[id] == nil else { return }
        reconnects[id] = Task { [weak self] in
            defer { self?.reconnects[id] = nil }
            var delay = 1
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, profiles.contains(where: { $0.id == id }), let domain = domains[id] else { return }
                do {
                    try await makeAvailable(domain)
                    sync.providerIssues[id] = nil
                    await updateAvailability()
                    return
                } catch {
                    sync.providerIssues[id] = error.localizedDescription
                    sync.logProvider(id, level: "ERROR", "XPC reconnect · " + Self.diagnostic(error))
                    if appWasReplaced { return }
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    deinit {
        if let domainObserver { NotificationCenter.default.removeObserver(domainObserver) }
        if let materializationObserver { NotificationCenter.default.removeObserver(materializationObserver) }
        for task in scans.values { task.cancel() }
        for task in publications.values { task.cancel() }
        registration?.cancel()
        for task in reconnects.values { task.cancel() }
        for connection in connections.values { connection.invalidate() }
    }
}

private final class MaterializedPage: NSObject, NSFileProviderEnumerationObserver {
    typealias Page = (versions: [String: Data], next: NSFileProviderPage?)
    private var versions: [String: Data] = [:]
    private let completion: CheckedContinuation<Page, Error>

    init(_ completion: CheckedContinuation<Page, Error>) { self.completion = completion }

    static func versions(in manager: NSFileProviderManager) async throws -> [String: Data] {
        let enumerator = manager.enumeratorForMaterializedItems()
        defer { enumerator.invalidate() }
        var page: NSFileProviderPage? = NSFileProviderPage(Data())
        var all: [String: Data] = [:]
        while let current = page {
            try Task.checkCancellation()
            let batch: Page = try await withCheckedThrowingContinuation { wait in
                enumerator.enumerateItems(for: MaterializedPage(wait), startingAt: current)
            }
            all.merge(batch.versions) { _, new in new }
            page = batch.next
        }
        return all
    }

    func didEnumerate(_ items: [NSFileProviderItem]) {
        for item in items where item.contentType?.conforms(to: .directory) != true && item.isUploaded != false {
            versions[item.itemIdentifier.rawValue] = item.itemVersion?.contentVersion
        }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { completion.resume(returning: (versions, nextPage)) }
    func finishEnumeratingWithError(_ error: Error) { completion.resume(throwing: error) }
}

private final class Backend: NSObject, ProviderBackend {
    let domain: String
    private let sync: SyncCoordinator
    private let didList: @MainActor ([ProviderBridge.Entry]) -> Void
    private let signalFolders: @MainActor (Set<String>) -> Void
    @MainActor private var jobs: [UUID: Task<Void, Never>] = [:]

    init(domain: String, sync: SyncCoordinator, didList: @escaping @MainActor ([ProviderBridge.Entry]) -> Void,
         signalFolders: @escaping @MainActor (Set<String>) -> Void) {
        self.domain = domain
        self.sync = sync
        self.didList = didList
        self.signalFolders = signalFolders
    }

    func perform(_ token: UUID, request: Data, input: FileHandle?, output: FileHandle?, withReply reply: @escaping (Data) -> Void) {
        Task { @MainActor in
            jobs[token] = Task {
                defer { jobs[token] = nil; try? input?.close(); try? output?.close() }
                let dir = FileManager.default.temporaryDirectory.appending(path: "dimhop-provider-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: dir) }
                let response: ProviderBridge.Reply
                var operation = "request"
                do {
                    let message = try JSONDecoder().decode(ProviderBridge.Request.self, from: request)
                    operation = message.operation.rawValue + " · " + message.id
                    guard message.domain == domain, message.hasContents == (input != nil), (message.operation == .fetch) == (output != nil) else {
                        throw ProviderBridge.Failure.unsupported
                    }
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    if let input {
                        try await Task.detached {
                            let destination = dir.appending(path: "input")
                            try BrowserFileOperations.createEmptyFile(destination)
                            let file = try FileHandle(forWritingTo: destination)
                            defer { try? file.close() }
                            try Self.copy(input, file)
                        }.valueCancellable()
                    }
                    response = try await sync.providerRequest(message, transaction: dir, signalFolders: signalFolders)
                    if message.operation == .list {
                        if message.id != ProviderBridge.workingSetID { didList(response.entries) }
                        let reset = response.reset.map { " · \($0.removed.count) retired identifiers" } ?? ""
                        sync.logProvider(domain, level: "INFO", "\(operation) · \(response.entries.count) items" + reset)
                    }
                    if let output {
                        try await Task.detached {
                            let file = try FileHandle(forReadingFrom: dir.appending(path: "output"))
                            defer { try? file.close() }
                            try Self.copy(file, output)
                        }.valueCancellable()
                    }
                    reply(try JSONEncoder().encode(response))
                } catch {
                    if !(error is CancellationError) {
                        let detail = (error as? ProviderBridge.Failure)?.rawValue ?? error.localizedDescription
                        sync.logProvider(domain, level: "ERROR", operation + " · " + detail)
                    }
                    let failure = ProviderBridge.Reply(failure: error as? ProviderBridge.Failure ?? .unavailable)
                    reply((try? JSONEncoder().encode(failure)) ?? Data())
                }
            }
        }
    }

    private static func copy(_ input: FileHandle, _ output: FileHandle) throws {
        while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: bytes)
        }
    }

    func cancel(_ token: UUID) { Task { @MainActor in jobs[token]?.cancel() } }
    @MainActor func stop() { for task in jobs.values { task.cancel() } }
}
