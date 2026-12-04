import Darwin
import DimhopCore
import Foundation

extension SyncCoordinator: PreviewFileAccess {
    struct LocalRevision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    func cachedRevision(at file: URL) -> LocalRevision? {
        guard remotePath(file) else { return nil }
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return LocalRevision(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                             seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    func refreshPreview(at file: URL) async throws -> URL {
        guard gate == .open else { return file }
        return try await materialize(file, priority: .preview)
    }
}
