import AppKit
import FileProvider
import ProviderBridge

@MainActor
final class ProviderHost {
    private let sync: SyncCoordinator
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

    init(sync: SyncCoordinator) {
        self.sync = sync
        domainObserver = NotificationCenter.default.addObserver(forName: .fileProviderDomainDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.updateAvailability() }
        }
    }

    private func updateAvailability() async {
        guard !domains.isEmpty, let registered = try? await NSFileProviderManager.domains() else { return }
        let disabled = tr("Finder の「場所」から開き「有効にする」を選んでください。", "Open this location in Finder and choose Enable.")
        for domain in registered where domains[domain.identifier.rawValue] != nil {
            let id = domain.identifier.rawValue
            if !domain.userEnabled { sync.providerIssues[id] = disabled }
            else if sync.providerIssues[id] == disabled { sync.providerIssues[id] = nil }
        }
    }

    func configure(_ config: Configuration) {
        let active = config.remotes.filter(\.active)
        guard !started || profiles != active else { return }
        started = true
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
            sync.logProvider(remote.id, level: "ERROR", "registration · " + error.localizedDescription)
            reconnect(remote.id)
        }
    }

    func changed() {
        for profile in profiles {
            guard let domain = domains[profile.id] else { continue }
            let inventory = Inventory(rootIsListed: sync.hasListing(for: profile.root, in: profile), files: sync.files(for: profile))
            guard inventories[profile.id] != inventory else { continue }
            inventories[profile.id] = inventory
            signal(domain)
        }
    }

    private func signal(_ domain: NSFileProviderDomain, containers: [NSFileProviderItemIdentifier] = [.workingSet, .rootContainer]) {
        guard !containers.isEmpty, let manager = NSFileProviderManager(for: domain) else { return }
        for container in containers {
            manager.signalEnumerator(for: container) { [weak self] error in
                if let error {
                    Task { @MainActor in self?.sync.logProvider(domain.identifier.rawValue, level: "ERROR",
                        "signal · \(container.rawValue) · \(error.localizedDescription)") }
                }
            }
        }
    }

    private func makeAvailable(_ domain: NSFileProviderDomain) async throws {
        guard let manager = NSFileProviderManager(for: domain) else { throw ProviderBridge.Failure.unavailable }
        async let connected: Void = connect(domain)
        let url = try await manager.getUserVisibleURL(for: .rootContainer)
        sync.providerRoots[domain.identifier.rawValue] = url
        try await connected
    }

    private func connect(_ domain: NSFileProviderDomain) async throws {
        let id = domain.identifier.rawValue
        guard connections[id] == nil else { return }
        guard let manager = NSFileProviderManager(for: domain), let plugins = Bundle.main.builtInPlugInsURL else { throw ProviderBridge.Failure.unavailable }
        guard let service = try await manager.service(named: ProviderBridge.service, for: .rootContainer) else { throw ProviderBridge.Failure.unavailable }
        let connection = try await service.fileProviderConnection()
        let backend = Backend(domain: id, sync: sync) { [weak self] folders in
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
                    sync.logProvider(id, level: "ERROR", "XPC reconnect · " + error.localizedDescription)
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    deinit {
        if let domainObserver { NotificationCenter.default.removeObserver(domainObserver) }
        registration?.cancel()
        for task in reconnects.values { task.cancel() }
        for connection in connections.values { connection.invalidate() }
    }
}

private final class Backend: NSObject, ProviderBackend {
    let domain: String
    private let sync: SyncCoordinator
    private let signalFolders: @MainActor (Set<String>) -> Void
    @MainActor private var jobs: [UUID: Task<Void, Never>] = [:]

    init(domain: String, sync: SyncCoordinator, signalFolders: @escaping @MainActor (Set<String>) -> Void) {
        self.domain = domain
        self.sync = sync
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
