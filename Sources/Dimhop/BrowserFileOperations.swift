import Darwin
import Foundation

enum BrowserFileOperations {
    static func createEmptyFile(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        Darwin.close(fd)
    }

    static func copyAtomically(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent().appending(path: ".dimhop-partial-\(UUID())")
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: source, to: staging)
        try fm.moveItem(at: staging, to: destination)
    }

    static func restore(_ item: URL, to destination: URL) throws {
        let result = item.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                renameatx_np(AT_FDCWD, source!, AT_FDCWD, target!, UInt32(RENAME_EXCL))
            }
        }
        if result == 0 { return }
        let cause = errno
        guard cause == EXDEV else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(cause), userInfo: [NSFilePathErrorKey: destination.path])
        }
        try copyAtomically(item, to: destination)
        try FileManager.default.removeItem(at: item)
    }

    static func duplicate(_ source: URL) throws -> URL {
        let fm = FileManager.default
        let folder = source.deletingLastPathComponent()
        let fileExtension = source.pathExtension
        let stem = source.deletingPathExtension().lastPathComponent
        let suffix = tr("のコピー", " copy")
        for index in 1...10_000 {
            let number = index == 1 ? "" : " \(index)"
            let name = stem + suffix + number + (fileExtension.isEmpty ? "" : "." + fileExtension)
            let target = folder.appending(path: name)
            if fm.fileExists(atPath: target.path) { continue }
            do {
                try copyAtomically(source, to: target)
                return target
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
        throw DimhopError(tr("複製の名前を作成できませんでした。", "Could not create a name for the duplicate."))
    }
}
