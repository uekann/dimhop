import Foundation

/// Each page keeps its original index. Only an unfinished read is interrupted when the user turns a page.
@MainActor
final class ImagePreviewQueue {
    private var requested = 0
    private var active: (index: Int, read: Task<Void, Error>)?
    private var pending: IndexSet

    init(count: Int) { pending = IndexSet(integersIn: 0..<count) }

    func revisit(_ indices: IndexSet) { pending = indices }

    func select(_ index: Int) {
        guard requested != index else { return }
        requested = index
        if pending.contains(index), let active, active.index != index { active.read.cancel() }
    }

    func run(read: @escaping @MainActor (Int) async throws -> Void,
             failed: @MainActor (Int, Error) -> Void) async throws {
        while let index = pending.integerGreaterThanOrEqualTo(requested) ?? pending.first {
            try Task.checkCancellation()
            let task = Task { try await read(index) }
            active = (index, task)
            do {
                try await task.valueCancellable()
                pending.remove(index)
            } catch {
                try Task.checkCancellation()
                if !task.isCancelled {
                    if error is CancellationError { throw error }
                    pending.remove(index)
                    failed(index, error)
                }
            }
            active = nil
        }
    }
}
