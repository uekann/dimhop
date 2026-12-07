import Foundation

struct FileTransferProgress: Equatable, Sendable {
    let id: UUID
    let title: String
    var total: Int
    var completed = 0
    var priority = 1
    var percentage = false
    var cancellable = false
    var missingBytes: Int64?
    var fraction: Int? = nil
    var started = ContinuousClock.now

    var finished: Bool { completed >= total }

    static func precedes(_ left: Self, _ right: Self) -> Bool {
        (left.finished ? 1 : 0, left.priority, left.started) <
            (right.finished ? 1 : 0, right.priority, right.started)
    }
}
