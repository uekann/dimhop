import Foundation

package enum DownloadPriority: Int, Sendable {
    case preview, normal, background
}

@MainActor
package final class DownloadReadQueue {
    package init() {}

    private struct Waiter {
        let id: UUID
        var priority: DownloadPriority
        let continuation: CheckedContinuation<Void, Error>
    }

    private var waiting: [Waiter] = []
    private var active: [UUID: DownloadPriority] = [:]
    package var hasForeground: Bool {
        active.values.contains { $0 != .background } || waiting.contains { $0.priority != .background }
    }

    package func run<T: Sendable>(_ priority: DownloadPriority, id: UUID = UUID(),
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

    package func promoteToPreview(_ id: UUID) {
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
