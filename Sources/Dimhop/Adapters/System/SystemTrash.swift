import CRemoveFile
import Darwin
import Foundation

/// Finder combines the user's home Trash and the user's Trash on each mounted local volume.
struct SystemTrash: Sendable {
    static let home = (FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
        ?? URL.dimhopHome.appending(path: ".Trash")).standardizedFileURL
    static let system = SystemTrash(primary: home) {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsBrowsableKey, .volumeIsReadOnlyKey]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? [])
            .compactMap { volume in
                guard volume.path.hasPrefix("/Volumes/"), let values = try? volume.resourceValues(forKeys: keys),
                      values.volumeIsLocal == true, values.volumeIsBrowsable != false, values.volumeIsReadOnly != true else { return nil }
                return volume.appending(path: ".Trashes").appending(path: String(geteuid()))
            }
    }

    let primary: URL
    let otherRoots: @Sendable () -> [URL]

    struct Entry: Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t
    }
    struct Snapshot: Sendable {
        var entries: [Entry] = []
        var errors: [DimhopError] = []

        var readError: DimhopError? {
            guard !errors.isEmpty else { return nil }
            return DimhopError(errors.map(\.message).joined(separator: "\n"), recovery: errors.compactMap(\.recovery).first)
        }
    }
    struct Result: Sendable {
        var removed: Set<URL> = []
        var errors: [String] = []
    }

    func roots() -> [URL] {
        Set(([primary] + otherRoots()).map { $0.standardizedFileURL.path }).sorted().map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    private func openRoot(_ root: URL) throws -> Int32 {
        // Open both the per-volume .Trashes directory and the user directory without following links.
        let parent = root.deletingLastPathComponent()
        let pfd = open(parent.path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard pfd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(pfd) }
        let fd = openat(pfd, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid() else { close(fd); throw POSIXError(.EACCES) }
        return fd
    }

    func snapshot() -> Snapshot {
        var result = Snapshot()
        for root in roots() {
            do {
                let fd = try openRoot(root)
                guard let directory = fdopendir(fd) else {
                    let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    close(fd)
                    throw error
                }
                defer { closedir(directory) }
                while true {
                    errno = 0
                    guard let record = readdir(directory) else {
                        if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        break
                    }
                    let name = withUnsafeBytes(of: &record.pointee.d_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                    if [".", "..", ".DS_Store", ".localized"].contains(name) { continue }
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno == ENOENT { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    result.entries.append(Entry(url: root.appending(path: name), device: info.st_dev, inode: info.st_ino))
                }
            } catch let error as POSIXError where error.code == .ENOENT { continue }
            catch let error as POSIXError where error.code == .EPERM || error.code == .EACCES {
                let message = tr("ゴミ箱を読み取れません。OK を押すとシステム設定が開きます。「プライバシーとセキュリティ → フルディスクアクセス」で dimhop の権限を確認してください。",
                                 "Cannot read the Trash. Click OK to open System Settings and check dimhop under Privacy & Security → Full Disk Access.")
                result.errors.append(DimhopError(root.path + " · " + message, recovery: .fullDiskAccess))
            }
            catch { result.errors.append(DimhopError(root.path + " · " + error.localizedDescription)) }
        }
        return result
    }

    /// A cancellation, replacement, newly mounted volume, or item added after confirmation
    /// must not turn an old confirmation into permission to remove a different item.
    func empty(_ snapshot: Snapshot) -> Result {
        var result = Result()
        let mounted = Set(roots().map(\.path))
        for (root, items) in Dictionary(grouping: snapshot.entries, by: { $0.url.deletingLastPathComponent().standardizedFileURL }) {
            guard mounted.contains(root.path) else { result.errors.append(root.path); continue }
            do {
                let fd = try openRoot(root)
                defer { close(fd) }
                for item in items {
                    let name = item.url.lastPathComponent
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno != ENOENT { result.errors.append(item.url.path + " · " + String(cString: strerror(errno))) }
                        continue
                    }
                    guard info.st_dev == item.device, info.st_ino == item.inode else {
                        result.errors.append(item.url.path + " · " + tr("確認後に変更されました", "Changed after confirmation"))
                        continue
                    }
                    if removefileat(fd, name, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 {
                        result.removed.insert(item.url.standardizedFileURL)
                    } else { result.errors.append(item.url.path + " · " + String(cString: strerror(errno))) }
                }
            } catch { result.errors.append(root.path + " · " + error.localizedDescription) }
        }
        return result
    }
}
