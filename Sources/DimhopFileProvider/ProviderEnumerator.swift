import CryptoKit
import FileProvider
import ProviderBridge

final class ProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let client: ProviderClient
    private let container: NSFileProviderItemIdentifier

    init(client: ProviderClient, container: NSFileProviderItemIdentifier) {
        self.client = client
        self.container = container
    }

    func invalidate() { client.invalidate() }

    private func list(acknowledging reset: UUID? = nil) async throws -> ProviderBridge.Reply {
        try await client.send(.init(.list, domain: client.id, id: container.wire, acknowledgedReset: reset))
    }

    // Anchors address immutable snapshots. A restarted enumerator can still report removals and moves.
    private func withSnapshotDirectory<T>(_ work: (URL) throws -> T) throws -> T {
        guard let manager = NSFileProviderManager(for: client.domain) else { throw ProviderBridge.Failure.unavailable }
        let base: URL
        if #available(macOS 15, *) { base = try manager.stateDirectoryURL() }
        else { base = try manager.temporaryDirectoryURL() }
        let scoped = base.startAccessingSecurityScopedResource()
        defer { if scoped { base.stopAccessingSecurityScopedResource() } }
        let key = SHA256.hash(data: Data(container.wire.utf8)).map { String(format: "%02x", $0) }.joined()
        let dir = base.appending(path: "Enumeration/" + key)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try work(dir)
    }

    private func snapshot(_ entries: [ProviderBridge.Entry], deliveredReset: UUID? = nil) throws -> NSFileProviderSyncAnchor {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(entries.sorted { $0.id < $1.id })
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try withSnapshotDirectory { dir in
            let file = dir.appending(path: hash)
            guard !FileManager.default.fileExists(atPath: file.path) else { return }
            try data.write(to: file, options: .atomic)
            let old = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
                .compactMap { url -> (URL, Date)? in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (url, $0) } }
                .sorted { $0.1 > $1.1 }
            for item in old.dropFirst(8) { try? FileManager.default.removeItem(at: item.0) }
        }
        return .init(ProviderBridge.EnumerationAnchor(digest: hash, reset: deliveredReset).data)
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        _ = client.run({ try await self.list() }) { result in
            switch result {
            case .success(let reply): observer.didEnumerate(reply.entries.map(ProviderItem.init)); observer.finishEnumerating(upTo: nil)
            case .failure(let error): observer.finishEnumeratingWithError(error)
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        _ = client.run({ try await self.snapshot(self.list().entries) }) { result in completionHandler(try? result.get()) }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        _ = client.run({
            let previousAnchor = try ProviderBridge.EnumerationAnchor(anchor.rawValue)
            guard let data = try? self.withSnapshotDirectory({ try Data(contentsOf: $0.appending(path: previousAnchor.digest)) }),
                  let previous = try? JSONDecoder().decode([ProviderBridge.Entry].self, from: data) else { throw ProviderBridge.Failure.expired }
            // Only an anchor supplied back by macOS acknowledges that its previous deletions were applied.
            let next = try await self.list(acknowledging: previousAnchor.reset)
            let changes = next.changes(since: previous)
            return (changes.updated, changes.removed, try self.snapshot(next.entries, deliveredReset: next.reset?.id))
        }) { result in
            switch result {
            case .success(let (changes, removed, next)):
                observer.didDeleteItems(withIdentifiers: removed.map(NSFileProviderItemIdentifier.init(wire:)))
                observer.didUpdate(changes.map(ProviderItem.init))
                observer.finishEnumeratingChanges(upTo: next, moreComing: false)
            case .failure(let error): observer.finishEnumeratingWithError(error)
            }
        }
    }
}
