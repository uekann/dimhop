import Foundation

@MainActor
final class DownloadOperation {
    let id = UUID()
    private var progress: FileTransferProgress
    private let publish: (FileTransferProgress) -> Void

    init(title: String, count: Int, publish: @escaping (FileTransferProgress) -> Void) {
        progress = FileTransferProgress(id: id, title: title, total: count, priority: 0, cancellable: true)
        self.publish = publish
    }

    func start() { publish(progress) }

    func addFiles(_ count: Int) {
        guard count > 0 else { return }
        progress.total += count
        publish(progress)
    }

    func finishFile() {
        progress.completed += 1
        progress.fraction = nil
        publish(progress)
    }

    func reportPercent(_ percent: Int?) {
        guard progress.total == 1 else { return }
        progress.fraction = percent
        publish(progress)
    }

    func finish() {
        progress.completed = progress.total
        progress.fraction = nil
        progress.cancellable = false
        publish(progress)
    }
}

@MainActor
final class DownloadRequests<Key: Hashable & Sendable> {
    private struct Request {
        let id: UUID
        let job: Task<Void, Never>
        var clients: [UUID: CheckedContinuation<URL, Error>]
    }

    private var requests: [Key: Request] = [:]
    private let changed: () -> Void

    init(changed: @escaping () -> Void = {}) { self.changed = changed }

    deinit { for request in requests.values { request.job.cancel() } }

    var keys: Set<Key> { Set(requests.keys) }
    var isEmpty: Bool { requests.isEmpty }
    var jobs: [Key: Task<Void, Never>] { requests.mapValues(\.job) }
    func contains(_ key: Key) -> Bool { requests[key] != nil }
    func contains(where predicate: (Key) -> Bool) -> Bool { requests.keys.contains(where: predicate) }

    func request(_ key: Key, start: @escaping @MainActor () async throws -> URL) async throws -> URL {
        let client = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: URL = try await withCheckedThrowingContinuation { continuation in
                if requests[key] != nil {
                    requests[key]?.clients[client] = continuation
                    return
                }
                let id = UUID()
                let job = Task { [weak self] in
                    let result: Result<URL, Error>
                    do { result = .success(try await start()) }
                    catch { result = .failure(error) }
                    guard let self, requests[key]?.id == id,
                          let request = requests.removeValue(forKey: key) else { return }
                    changed()
                    for client in request.clients.values { client.resume(with: result) }
                }
                requests[key] = Request(id: id, job: job, clients: [client: continuation])
                changed()
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(key, client: client) }
        }
    }

    private func cancel(_ key: Key, client: UUID) {
        guard let continuation = requests[key]?.clients.removeValue(forKey: client) else { return }
        if requests[key]?.clients.isEmpty == true {
            requests.removeValue(forKey: key)?.job.cancel()
            changed()
        }
        continuation.resume(throwing: CancellationError())
    }

    func cancelAll(throwing error: Error) {
        let active = requests
        requests.removeAll()
        changed()
        for request in active.values {
            request.job.cancel()
            for client in request.clients.values { client.resume(throwing: error) }
        }
    }
}
