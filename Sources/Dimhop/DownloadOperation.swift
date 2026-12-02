import Foundation

enum DownloadPriority: Int, Sendable {
    case preview, normal, background
}

@MainActor
final class DownloadReadQueue {
    private struct Waiter {
        let id: UUID
        var priority: DownloadPriority
        let continuation: CheckedContinuation<Void, Error>
    }

    private var waiting: [Waiter] = []
    private var active: [UUID: DownloadPriority] = [:]
    var hasForeground: Bool {
        active.values.contains { $0 != .background } || waiting.contains { $0.priority != .background }
    }

    func run<T: Sendable>(_ priority: DownloadPriority, id: UUID = UUID(),
                          _ read: () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiting.append(Waiter(id: id, priority: priority, continuation: continuation))
                admit()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiting(id) }
        }
        defer {
            active[id] = nil
            admit()
        }
        try Task.checkCancellation()
        return try await read()
    }

    func promoteToPreview(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting[index].priority = .preview
            admit()
        } else if active[id] != nil {
            active[id] = .preview
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        admit()
    }

    private func admit() {
        while let index = waiting.indices.min(by: { waiting[$0].priority.rawValue < waiting[$1].priority.rawValue }) {
            let next = waiting[index]
            switch next.priority {
            case .preview:
                guard active.count < 4 else { return }
            case .normal:
                // Reserve a slot for preview. A video continuation yields after each block.
                guard active.count < 3, !active.values.contains(.preview) else { return }
            case .background:
                guard active.isEmpty else { return }
            }
            waiting.remove(at: index)
            active[next.id] = next.priority
            next.continuation.resume()
        }
    }
}

@MainActor
final class DownloadOperation {
    let id = UUID()
    private var progress: FileTransferProgress
    private let publish: (FileTransferProgress) -> Void

    init(title: String, count: Int, priority: DownloadPriority = .normal, publish: @escaping (FileTransferProgress) -> Void) {
        let order = priority == .background ? 3 : priority.rawValue
        progress = FileTransferProgress(id: id, title: title, total: count, priority: order, cancellable: true)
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
        guard progress.total == 1, progress.fraction != percent else { return }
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
final class DownloadRequests<Key: Hashable & Sendable, Value: Sendable> {
    private struct Request {
        let id: UUID
        let job: Task<Void, Never>
        var clients: [UUID: CheckedContinuation<Value, Error>]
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

    func request(_ key: Key, start: @escaping @MainActor () async throws -> Value) async throws -> Value {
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
