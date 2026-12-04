import DimhopCore
import Foundation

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
