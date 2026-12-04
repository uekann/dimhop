import Foundation

@MainActor
package final class DownloadRequests<Key: Hashable & Sendable, Value: Sendable> {
    private struct Request {
        let id: UUID
        let job: Task<Void, Never>
        var clients: [UUID: CheckedContinuation<Value, Error>]
    }

    private var requests: [Key: Request] = [:]
    private let changed: () -> Void

    package init(changed: @escaping () -> Void = {}) { self.changed = changed }

    deinit { for request in requests.values { request.job.cancel() } }

    package var keys: Set<Key> { Set(requests.keys) }
    package var isEmpty: Bool { requests.isEmpty }
    package var jobs: [Key: Task<Void, Never>] { requests.mapValues(\.job) }
    package func contains(_ key: Key) -> Bool { requests[key] != nil }
    package func contains(where predicate: (Key) -> Bool) -> Bool { requests.keys.contains(where: predicate) }

    package func request(_ key: Key, start: @escaping @MainActor () async throws -> Value) async throws -> Value {
        let client = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: Value = try await withCheckedThrowingContinuation { continuation in
                if requests[key] != nil {
                    requests[key]?.clients[client] = continuation
                    return
                }
                let id = UUID()
                let job = Task { [weak self] in
                    let result: Result<Value, Error>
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

    package func cancelAll(throwing error: Error) {
        let active = requests
        requests.removeAll()
        changed()
        for request in active.values {
            request.job.cancel()
            for client in request.clients.values { client.resume(throwing: error) }
        }
    }
}
