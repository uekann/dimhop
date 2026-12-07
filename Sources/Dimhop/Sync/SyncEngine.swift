import DimhopCore
import CryptoKit
import Darwin
import Foundation
import ProviderBridge

extension FileStamp {
    fileprivate static func regular(_ metadata: stat) -> Self {
        let time = Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1_000_000_000
        return Self(size: metadata.st_size, date: Date(timeIntervalSince1970: time))
    }
}

extension Dictionary where Key == String, Value == FileStamp {
    func remoteSpelling(of path: String) -> String {
        if let index = index(forKey: path) { return self[index].key }
        guard let slash = path.lastIndex(of: "/") else { return path }
        let parent = String(path[..<slash])
        return remoteSpelling(of: parent) + path[slash...]
    }

    mutating func updateListedFiles(_ entries: Self) {
        for (path, stamp) in entries {
            // Swift equates composed and decomposed Unicode, but some servers distinguish them.
            removeValue(forKey: path)
            self[path] = stamp
        }
    }
}

struct SyncEngine: Sendable {
    private struct DownloadReceipt: Codable, Equatable {
        let identity: String
        var path: String
        let local: FileStamp
        let remote: FileStamp
        let downloaded: Date
    }

    struct RemoteItem: Decodable {
        let Path: String
        let Size: Int64
        let IsDir: Bool
        let ModTime: String

        func stamp(using parser: ISO8601DateFormatter) throws -> FileStamp {
            if IsDir { return .folder }
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let precise = parser.date(from: ModTime)
            parser.formatOptions = [.withInternetDateTime]
            guard Size >= 0, let date = precise ?? parser.date(from: ModTime) else {
                throw DimhopError("Invalid file metadata · \(Path)")
            }
            return FileStamp(size: Size, date: date)
        }
    }

    let profile: Configuration.Remote
    let iCloud: URL
    let executable: URL
    let stateDirectory: URL
    var session = RcloneSession()
    var diskSpace: DownloadSpace?
    var lookupPassword: @Sendable (Configuration.Remote) throws -> String? = { try Credentials.password(for: $0) }
    private var fm: FileManager { .default }
    var journalFile: URL { stateDirectory.appending(path: "\(profile.id).json") }
    private let cacheRecords = CacheRecords()

    // The browser may redraw repeatedly during a transfer. Journal writes are atomic replacements.
    private final class CacheRecords: @unchecked Sendable {
        private struct Revision: Equatable {
            let inode: ino_t
            let stamp: FileStamp
            init?(_ url: URL) {
                var metadata = stat()
                guard lstat(url.path, &metadata) == 0 else { return nil }
                inode = metadata.st_ino
                stamp = .regular(metadata)
            }
        }
        private let lock = NSLock()
        private var journal: (Revision, SyncJournal)?
        private var receipts: (Revision, [String: DownloadReceipt])?

        func read(_ url: URL, identity: String) throws -> SyncJournal {
            try lock.withLock {
                guard let revision = Revision(url) else {
                    journal = nil
                    return try SyncJournal.read(at: url, identity: identity)
                }
                if let (previous, value) = journal, previous == revision, value.identity == identity { return value }
                let value = try SyncJournal.read(at: url, identity: identity)
                journal = (revision, value)
                return value
            }
        }

        func readReceipts(in directory: URL) throws -> [String: DownloadReceipt] {
            try lock.withLock {
                guard let revision = Revision(directory) else { receipts = nil; return [:] }
                if let (previous, value) = receipts, previous == revision { return value }
                var value: [String: DownloadReceipt] = [:]
                for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    try Task.checkCancellation()
                    if let data = try? Data(contentsOf: file), let receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data) {
                        value[receipt.path] = receipt
                    }
                }
                receipts = (revision, value)
                return value
            }
        }
    }

    static func validRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func ignored(_ path: String) -> Bool {
        path.split(separator: "/").contains {
            $0 == ".DS_Store"
                || $0.hasPrefix(".dimhop-partial-") || isHoldingName($0)
        }
    }

    private static func isHoldingName(_ component: Substring) -> Bool {
        let prefix = DeletionRegister.Entry.prefix
        return component.hasPrefix(prefix) && UUID(uuidString: String(component.dropFirst(prefix.count))) != nil
    }

    private func safeFile(in root: URL, path: String) throws -> URL {
        guard Self.validRelative(path) else { throw DimhopError("Invalid relative path · \(path)") }
        return try path.split(separator: "/").reduce(root) { current, part in
            let next = current.appending(path: String(part))
            if (try? next.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw DimhopError(tr("同期先にシンボリックリンクがあります", "Symbolic link in sync path") + " · " + next.path)
            }
            return next
        }
    }

    private func localMetadata(_ url: URL) throws -> stat? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if code == .ENOENT || code == .ENOTDIR { return nil }
            throw POSIXError(code)
        }
        return metadata
    }

    private func stamp(_ url: URL) throws -> FileStamp? {
        guard let metadata = try localMetadata(url) else { return nil }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw DimhopError(tr("通常ファイルが必要です", "Expected a regular file") + " · " + url.path)
        }
        return .regular(metadata)
    }

    private struct PathSelection {
        let selected: Set<String>
        var parents = Set<String>()

        init(_ selected: Set<String>) {
            self.selected = selected
            for path in selected {
                var name = path[...]
                while let slash = name.lastIndex(of: "/") {
                    name = name[..<slash]
                    if !parents.insert(String(name)).inserted { break }
                }
            }
        }

        func includes(_ path: String) -> Bool {
            if selected.contains("") || parents.contains(path) { return true }
            var name = path[...]
            while !selected.contains(String(name)) {
                guard let slash = name.lastIndex(of: "/") else { return false }
                name = name[..<slash]
            }
            return true
        }
    }

    private static func isMissingLocalItem(_ error: Error) -> Bool {
        if let error = error as? CocoaError { return [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) }
        if let error = error as? POSIXError { return [.ENOENT, .ENOTDIR].contains(error.code) }
        return false
    }

    private func localFiles(at root: URL, under directory: URL? = nil) throws -> [String: FileStamp] {
        var failure: Error?
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let directory = directory ?? root
        guard let sequence = fm.enumerator(at: directory, includingPropertiesForKeys: Array(keys), errorHandler: { url, error in
            if url != directory && Self.isMissingLocalItem(error) { return true }
            failure = error
            return false
        }) else { throw DimhopError("Could not read \(directory.path)") }
        var result: [String: FileStamp] = [:]
        for case let file as URL in sequence {
            try Task.checkCancellation()
            guard let path = file.relativePath(in: root) else { continue }
            let values: URLResourceValues
            do { values = try file.resourceValues(forKeys: keys) }
            catch where Self.isMissingLocalItem(error) { continue }
            if Self.ignored(path) || values.isSymbolicLink == true {
                // On macOS, pruning a regular file can skip the next directory's children.
                if values.isDirectory == true { sequence.skipDescendants() }
                continue
            }
            let metadata = values.isDirectory == true ? FileStamp.folder : (values.isRegularFile == true ? try stamp(file) : nil)
            guard let metadata else { continue }
            guard result.updateValue(metadata, forKey: path) == nil else {
                throw DimhopError("Duplicate path · \(path)")
            }
        }
        if let failure { throw failure }
        return result
    }

    private enum UploadSource {
        case item(String, FileStamp)
        case skipped(String)
    }

    private func uploadSource(_ path: String, in root: URL, folders: inout [String: String]) throws -> UploadSource {
        guard Self.validRelative(path) else { throw DimhopError("Invalid upload path · " + path) }
        if Self.ignored(path) { return .skipped("excluded item") }
        let components = path.split(separator: "/")
        var parent = ""
        for (index, component) in components.enumerated() {
            let prefix = parent.isEmpty ? "" : parent + "/"
            let requested = prefix + component
            if let folder = folders[requested] { parent = folder; continue }
            let url = root.appending(path: requested, directoryHint: .notDirectory)
            guard let metadata = try localMetadata(url) else { return .skipped("source no longer exists") }
            let type = metadata.st_mode & S_IFMT
            if type == S_IFLNK { return .skipped("symbolic link") }
            // A case-insensitive Mac may resolve a spelling different from the queued event.
            let storedName: String
            do { storedName = try url.resourceValues(forKeys: [.nameKey]).name ?? String(component) }
            catch where Self.isMissingLocalItem(error) { return .skipped("source no longer exists") }
            if Self.ignored(storedName) { return .skipped("excluded item") }
            let stored = prefix + storedName
            if type == S_IFDIR {
                folders[requested] = stored
                parent = stored
                continue
            }
            guard index == components.count - 1 else { return .skipped("parent is no longer a folder") }
            guard type == S_IFREG else { return .skipped("unsupported file type") }
            return .item(stored, .regular(metadata))
        }
        return .item(parent, .folder)
    }

    private func localUploads(_ requested: Set<String>, at root: URL, logSkipped: Bool) throws
        -> (files: [String: FileStamp], selected: Set<String>) {
        if requested.contains("") { return (try localFiles(at: root), [""]) }
        var targets: [String: FileStamp] = [:]
        var folders: [String: String] = [:]
        var skipped: [String] = []
        for path in requested.sorted() {
            try Task.checkCancellation()
            let source: UploadSource
            do { source = try uploadSource(path, in: root, folders: &folders) }
            catch { throw DimhopError("\(path) · \(error.localizedDescription)") }
            switch source {
            case let .item(name, metadata): targets[name] = metadata
            case let .skipped(reason): skipped.append("skipped · \(path) · \(reason)")
            }
        }
        if logSkipped && !skipped.isEmpty {
            RemoteLog(stateDirectory: stateDirectory, profileID: profile.id).write("INFO", operation: "upload", messages: skipped)
        }
        var files = targets
        target: for (path, metadata) in targets {
            var ancestor = path[...]
            while let slash = ancestor.lastIndex(of: "/") {
                ancestor = ancestor[..<slash]
                // A selected parent will enumerate this entire subtree once.
                if targets[String(ancestor)] != nil { continue target }
                files[String(ancestor)] = .folder
            }
            if metadata.isDirectory == true {
                let children = try localFiles(at: root, under: safeFile(in: root, path: path))
                files.merge(children) { _, latest in latest }
            }
        }
        return (files, Set(targets.keys))
    }

    private struct Endpoint: Sendable {
        var prefix: String
        let client: any RcloneServing

        func file(_ path: String) -> String {
            prefix.hasSuffix("/") || prefix.hasSuffix(":") ? prefix + path : prefix + "/" + path
        }
    }

    private func endpoint() async throws -> Endpoint {
        if profile.type == .rsync {
            let client = try await session.connectRsync {
                let password = try lookupPassword(profile)
                if profile.authentication == .password && password == nil {
                    throw DimhopError(tr("同期設定でパスワードをキーチェーンに保存してください。", "Save the password in Sync settings."))
                }
                return RsyncTransport(remote: profile, password: password,
                                      log: RemoteLog(stateDirectory: stateDirectory, profileID: profile.id))
            }
            return Endpoint(prefix: RsyncTransport.prefix, client: client)
        }
        let prefix: String
        if profile.type == .icloud {
            let base = iCloud.canonicalDirectory
            guard (try? base.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw DimhopError(tr("iCloud Drive を macOS で有効にしてください。", "Enable iCloud Drive in macOS."))
            }
            let path = profile.remote_path.split(separator: "/").joined(separator: "/")
            let root = path.isEmpty ? base : try safeFile(in: base, path: path)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            prefix = root.path
        } else if profile.type == .nfs {
            prefix = "dimhop:"
        } else {
            let path = profile.remote_path.split(separator: "/").joined(separator: "/")
            prefix = "dimhop:" + (profile.remote_path.hasPrefix("/") ? "/" : "") + path
        }
        let client = try await session.connect {
            try await RcloneDaemon.connect(profile: profile, executable: executable, stateDirectory: stateDirectory,
                                           lookupPassword: lookupPassword)
        }
        return Endpoint(prefix: prefix, client: client)
    }

    func listDirectory(_ path: String) async throws -> [String: FileStamp] {
        guard path.isEmpty || Self.validRelative(path) else { throw DimhopError("Invalid directory · \(path)") }
        let endpoint = try await endpoint()
        do { return try await remoteFiles(endpoint, directory: path) }
        catch let error as CocoaError where profile.type == .rsync && error.code == .fileNoSuchFile && !path.isEmpty {
            guard let actual = try await findListedFile(path, endpoint), actual.stamp.isDirectory == true,
                  !actual.path.utf8.elementsEqual(path.utf8) else { throw error }
            return try await remoteFiles(endpoint, directory: actual.path)
        }
    }

    func listTree(_ path: String) async throws -> [String: FileStamp] {
        guard Self.validRelative(path) else { throw DimhopError("Invalid directory · \(path)") }
        let endpoint = try await endpoint()
        guard let listed = try await remoteEntry(path, endpoint), listed.stamp.isDirectory == true else { throw changed(path) }
        return try await remoteFiles(endpoint, directory: listed.path, recursive: true)
    }

    func prepareFolders(_ paths: [String]) throws {
        for path in paths {
            let url = try safeFile(in: profile.root.canonicalDirectory, path: path)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private func remoteFiles(_ endpoint: Endpoint, directory: String, recursive: Bool = false) async throws -> [String: FileStamp] {
        let result = try await endpoint.client.job("operations/list", [
            "fs": endpoint.prefix, "remote": directory,
            "opt": ["noMimeType": true, "recurse": recursive]
        ], timeout: recursive ? 180 : 18)
        guard let list = result["list"] as? [[String: Any]] else { throw DimhopError("operations/list · invalid response") }
        let items = try JSONDecoder().decode([RemoteItem].self, from: JSONSerialization.data(withJSONObject: list))
        let parser = ISO8601DateFormatter()
        var files: [String: FileStamp] = [:]
        for item in items {
            let path = item.Path
            // When explicitly copying a held folder, filter the children relative to that folder.
            let relative = !directory.isEmpty && path.hasPrefix(directory + "/") ? String(path.dropFirst(directory.count + 1)) : path
            guard !Self.ignored(relative) else { continue }
            guard Self.validRelative(path), files.updateValue(try item.stamp(using: parser), forKey: path) == nil else {
                throw DimhopError("Invalid or duplicate remote path · \(item.Path)")
            }
        }
        return files
    }

    private func remoteStamp(_ path: String, _ endpoint: Endpoint) async throws -> FileStamp? {
        let result = try await endpoint.client.job("operations/stat", ["fs": endpoint.prefix, "remote": path,
                                                                        "opt": ["noMimeType": true]], timeout: 18)
        if result["item"] is NSNull { return nil }
        guard let value = result["item"] as? [String: Any] else { throw DimhopError("operations/stat · invalid response") }
        let item = try JSONDecoder().decode(RemoteItem.self, from: JSONSerialization.data(withJSONObject: value))
        return try item.stamp(using: ISO8601DateFormatter())
    }

    private func findListedFile(_ path: String, _ endpoint: Endpoint) async throws -> (path: String, stamp: FileStamp)? {
        var directory = ""
        let components = path.split(separator: "/")
        for (offset, component) in components.enumerated() {
            let entries = try await remoteFiles(endpoint, directory: directory)
            let candidate = directory.isEmpty ? String(component) : directory + "/" + component
            guard let index = entries.index(forKey: candidate) else { return nil }
            let entry = entries[index]
            if offset == components.count - 1 { return (entry.key, entry.value) }
            guard entry.value.isDirectory == true else { return nil }
            directory = entry.key
        }
        return nil
    }

    private func remoteEntry(_ path: String, _ endpoint: Endpoint) async throws -> (path: String, stamp: FileStamp)? {
        if let stamp = try await remoteStamp(path, endpoint) { return (path, stamp) }
        return try await findListedFile(path, endpoint)
    }

    private func remoteFile(_ path: String, _ endpoint: Endpoint) async throws -> (path: String, stamp: FileStamp)? {
        guard let entry = try await remoteEntry(path, endpoint), entry.stamp.isDirectory != true else { return nil }
        return entry
    }

    func thumbnail(_ path: String, stamp: FileStamp, reads: DownloadReadQueue) async throws -> Data {
        guard Self.validRelative(path), !Self.ignored(path), stamp.size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let file = URL(fileURLWithPath: path)
        if profile.type == .rsync && (MediaSelection.Kind(file) == .video || stamp.size > 4 * 1024 * 1024) {
            throw CocoaError(.featureUnsupported)
        }
        let endpoint = try await endpoint()
        if MediaSelection.Kind(file) == .video {
            let temp = fm.temporaryDirectory.appending(path: "dimhop-thumb-" + UUID().uuidString)
            let budget = ThumbnailBudget()
            let source = try RemoteVideoSource(length: stamp.size, temporary: temp, chunkSize: 256 * 1024) { offset, count, _ in
                try await budget.reserve(count)
                return try await reads.run(.background) {
                    try await endpoint.client.bytes(fs: endpoint.prefix, path: path, offset: offset, count: count)
                }
            } install: { _ in throw CancellationError() }
            return try await MediaThumbnail.video(source, file: file)
        }
        let count = Int(min(stamp.size, 4 * 1024 * 1024))
        let data = try await reads.run(.background) {
            try await endpoint.client.bytes(fs: endpoint.prefix, path: path, offset: 0, count: count)
        }
        if file.pathExtension.lowercased() == "svg", stamp.size == data.count {
            let temp = fm.temporaryDirectory.appending(path: "dimhop-thumb-" + UUID().uuidString + ".svg")
            defer { try? fm.removeItem(at: temp) }
            try data.write(to: temp)
            return try await MediaThumbnail.local(temp)
        }
        return try MediaThumbnail.image(data, complete: stamp.size == data.count)
    }

    private actor ThumbnailBudget {
        var remaining = 8 * 1024 * 1024
        func reserve(_ count: Int) throws {
            guard remaining >= count else { throw CocoaError(.fileReadTooLarge) }
            remaining -= count
        }
    }

    func videoPlayback(_ path: String, reads: DownloadReadQueue, cachePolicy: CachePolicy? = nil) async throws -> (source: RemoteVideoSource?, version: FileStamp?) {
        guard Self.validRelative(path), !Self.ignored(path) else { throw changed(path) }
        let file = try safeFile(in: profile.root.canonicalDirectory, path: path)
        let before = try self.stamp(file)
        let saved = try before.flatMap { try verifiedVersion(of: path, local: $0) }
        if before != nil && saved == nil { return (nil, nil) }
        let endpoint = try await endpoint()
        guard let (name, stamp) = try await remoteFile(path, endpoint), stamp.size > 0 else { throw changed(path) }
        if saved == stamp, try self.stamp(file) == before { return (nil, stamp) }
        let parent = file.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appending(path: ".dimhop-partial-\(UUID())")
        let source = try RemoteVideoSource(length: stamp.size, temporary: temporary, diskSpace: diskSpace, cachePolicy: cachePolicy) { offset, count, priority in
            try await reads.run(priority) {
                try await endpoint.client.bytes(fs: endpoint.prefix, path: name, offset: offset, count: count)
            }
        } install: { completed in
            guard try await reads.run(.background, { try await remoteStamp(name, endpoint) }) == stamp else {
                throw RemoteVideoSource.Stale()
            }
            try Task.checkCancellation()
            if let current = try self.stamp(file), try verifiedVersion(of: path, local: current) == stamp { return file }
            guard try self.stamp(file) == before else { throw RemoteVideoSource.Stale() }
            try fm.setAttributes([.modificationDate: stamp.date], ofItemAtPath: completed.path)
            let local = try installDownloaded(completed, at: file, expectedRemote: stamp, expectedLocal: before)
            try recordDownload(name, local: local, remote: stamp, now: Date())
            return file
        }
        return (source, stamp)
    }

    private func transfer(_ file: URL, path: String, uploading: Bool, endpoint: Endpoint, size: Int64) async throws {
        let local = file.deletingLastPathComponent().path
        let name = file.lastPathComponent
        _ = try await endpoint.client.job("operations/copyfile", [
            "srcFs": uploading ? local : endpoint.prefix, "srcRemote": uploading ? name : path,
            "dstFs": uploading ? endpoint.prefix : local, "dstRemote": uploading ? path : name,
            "_config": ["IgnoreTimes": true, "NoCheckDest": true, "Inplace": !uploading]
        ], timeout: size < 1_048_576 ? 35 : nil)
    }

    private func download(_ path: String, to file: URL, from endpoint: Endpoint,
                          expectedRemote: FileStamp, expectedLocal: FileStamp?) async throws -> FileStamp {
        let dir = file.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temporary = dir.appending(path: ".dimhop-partial-\(UUID())")
        defer { try? fm.removeItem(at: temporary) }
        let receive: @Sendable () async throws -> Void = {
            try await transfer(temporary, path: path, uploading: false, endpoint: endpoint, size: expectedRemote.size)
        }
        if let diskSpace {
            while true {
                do {
                    try await diskSpace.withSpace(for: temporary, bytes: expectedRemote.size, perform: receive)
                    break
                } catch where DownloadSpace.isOutOfSpace(error) {
                    // Another app may have filled the disk after the reservation. Only our unpublished
                    // output is disposable. Retry once the destination can fit the complete new version.
                    if fm.fileExists(atPath: temporary.path) { try fm.removeItem(at: temporary) }
                    guard try await diskSpace.hasShortfall(for: temporary, bytes: expectedRemote.size) else { throw error }
                }
            }
        } else { try await receive() }
        guard try await remoteStamp(path, endpoint) == expectedRemote else { throw changed(path) }
        try Task.checkCancellation()
        return try installDownloaded(temporary, at: file, expectedRemote: expectedRemote, expectedLocal: expectedLocal)
    }

    private func installDownloaded(_ temporary: URL, at file: URL, expectedRemote: FileStamp,
                                   expectedLocal: FileStamp?) throws -> FileStamp {
        guard let received = try stamp(temporary), received.size == expectedRemote.size else { throw changed(file.path) }
        // Create new files exclusively. Replace an existing file only after checking its stamp.
        guard try stamp(file) == expectedLocal else { throw changed(file.path) }
        let result = temporary.withUnsafeFileSystemRepresentation { source in
            file.withUnsafeFileSystemRepresentation { destination in
                expectedLocal == nil ? renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(RENAME_EXCL))
                    : Darwin.rename(source, destination)
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return received
    }

    private func checksum(_ source: String, _ endpoint: Endpoint) async throws -> String {
        let result = try await endpoint.client.job("operations/hashsum", ["fs": source, "hashType": "SHA-256", "download": true], timeout: nil)
        guard let lines = result["hashsum"] as? [String], lines.count == 1,
              let hash = lines[0].split(separator: " ", maxSplits: 1).first,
              hash.count == 64, hash.allSatisfy(\.isHexDigit) else {
            throw DimhopError("Unable to verify file contents · \(source)")
        }
        return String(hash)
    }

    private func haveSameContents(_ file: URL, path: String, _ endpoint: Endpoint) async throws -> Bool {
        let local = try await checksum(file.path, endpoint)
        return try await checksum(endpoint.file(path), endpoint) == local
    }

    func removeLocalCopy(_ path: String, expectedRemote: FileStamp? = nil) throws -> (path: String, stamp: FileStamp) {
        let file = try safeFile(in: profile.root.canonicalDirectory, path: path)
        let identity = profile.identity(icloud: iCloud)
        var journal = try SyncJournal.read(at: journalFile, identity: identity)
        let location = downloadReceipt(path)
        let local = try stamp(file)
        let verified = try local.flatMap { try verifiedVersion(of: path, local: $0) { journal } }
        // A newer server revision does not turn the unedited older download into a local edit.
        guard let remote = expectedRemote ?? verified ?? journal.entries[path]?.remote, remote.isDirectory != true,
              local == nil || verified != nil else {
            throw DimhopError(tr("同期済みのコピーを確認できません。", "Could not verify a synced copy.") + " · " + path)
        }
        guard let local else { return (path, remote) }
        try Task.checkCancellation()
        guard try stamp(file) == local else { throw changed(path) }
        try fm.removeItem(at: file)
        journal.entries[path] = .init(remote: remote, locallyEvicted: true)
        try journal.save(at: journalFile)
        try? fm.removeItem(at: location)
        return (path, remote)
    }

    private func saveConflict(_ path: String, local: FileStamp, remote: FileStamp,
                              endpoint: Endpoint) async throws -> SyncJournal.Entry {
        let base = stateDirectory.deletingLastPathComponent().appending(path: "Conflicts")
        let folder = base.appending(path: profile.id).appending(path: UUID().uuidString)
        let backup = try safeFile(in: folder, path: path)
        _ = try await download(path, to: backup, from: endpoint, expectedRemote: remote, expectedLocal: nil)
        return .init(local: local, remote: remote, conflict: true)
    }

    private func changed(_ path: String) -> DimhopError {
        DimhopError(tr("同期中にファイルが変わりました", "File changed during sync") + " · " + path)
    }

    private var receiptsDirectory: URL { stateDirectory.appending(path: "Downloads").appending(path: profile.id) }

    private func downloadReceipt(_ path: String) -> URL {
        let name = path.decomposedStringWithCanonicalMapping
        let key = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        return receiptsDirectory.appending(path: key + ".json")
    }

    private func verifiedVersion(of path: String, local: FileStamp, journal: () throws -> SyncJournal) throws -> FileStamp? {
        let identity = profile.identity(icloud: iCloud)
        if let data = try? Data(contentsOf: downloadReceipt(path)),
           let receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data),
           receipt.identity == identity, receipt.path == path, receipt.local == local { return receipt.remote }
        let entry = try journal().entries[path]
        return entry?.conflict == false && entry?.local == local ? entry?.remote : nil
    }

    private func verifiedVersion(of path: String, local: FileStamp) throws -> FileStamp? {
        try verifiedVersion(of: path, local: local) { try cacheRecords.read(journalFile, identity: profile.identity(icloud: iCloud)) }
    }

    /// Compare the listed versions with the last verified copies. Touch only potentially stale files on disk.
    func changedCopies(in inventory: [String: FileStamp], under directory: String = "") throws -> (outdated: Set<String>, edited: Set<String>) {
        var outdated = Set<String>(), edited = Set<String>()
        guard !inventory.isEmpty else { return (outdated, edited) }
        let identity = profile.identity(icloud: iCloud)
        let journal = try cacheRecords.read(journalFile, identity: identity)
        let receipts = try cacheRecords.readReceipts(in: receiptsDirectory)
        let prefix = directory.isEmpty ? "" : directory + "/"
        let root = profile.root.canonicalDirectory
        for (path, listed) in inventory where path.hasPrefix(prefix) && listed.isDirectory != true {
            try Task.checkCancellation()
            let entry = journal.entries[path]
            let receipt = receipts[path].flatMap { $0.identity == identity ? $0 : nil }
            guard entry?.conflict == true || (entry?.local != nil && entry?.remote != listed) ||
                    (receipt != nil && receipt?.remote != listed) else { continue }
            guard let file = try? safeFile(in: root, path: path), let local = try? stamp(file) else { continue }
            if let saved = try verifiedVersion(of: path, local: local, journal: { journal }) {
                if saved != listed { outdated.insert(path) }
            } else { edited.insert(path) }
        }
        return (outdated, edited)
    }

    enum CacheCopy { case copied, missing, outdated, unverified }

    /// The system takes ownership of the returned contents. Give it an independent copy of the requested version.
    func copyProviderCache(_ path: String, version: FileStamp, to destination: URL) throws -> CacheCopy {
        let file = try safeFile(in: profile.root.canonicalDirectory, path: path)
        guard let local = try stamp(file) else { return .missing }
        guard let saved = try verifiedVersion(of: path, local: local) else { return .unverified }
        guard saved == version else { return .outdated }
        try Task.checkCancellation()
        try fm.copyItem(at: file, to: destination)
        guard try stamp(file) == local, try stamp(destination) == local else {
            try fm.removeItem(at: destination)
            return .unverified
        }
        return .copied
    }

    func verifiedLocalFiles() throws -> [String: FileStamp] {
        let journal = try SyncJournal.read(at: journalFile, identity: profile.identity(icloud: iCloud))
        var result: [String: FileStamp] = [:]
        for (path, local) in try localFiles(at: profile.root.canonicalDirectory) where local.isDirectory != true {
            try Task.checkCancellation()
            result[path] = try verifiedVersion(of: path, local: local) { journal }
        }
        return result
    }

    /// Run synchronously on this thread. Even if storage pressure evicts a file mid-read, never trigger a hydration here.
    private func withProviderFile(_ path: String, in root: URL, flags: Int32,
                                  _ body: (Int32, stat) throws -> Bool) rethrows -> Bool {
        guard Self.validRelative(path), !Self.ignored(path) else { return false }
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return false }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        let fd = openat(directory, path, flags | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return try body(fd, info)
    }

    func providerPlaceholder(_ path: String, in root: URL) -> Bool {
        withProviderFile(path, in: root, flags: O_EVTONLY) { _, info in info.st_flags & UInt32(SF_DATALESS) != 0 }
    }

    func adoptProviderFile(_ path: String, version: FileStamp, from root: URL) throws -> Bool {
        let file = try safeFile(in: profile.root.canonicalDirectory, path: path)
        guard try stamp(file) == nil else { return false }
        return try withProviderFile(path, in: root, flags: O_RDONLY) { fd, info in
            let before = FileStamp.regular(info)
            guard info.st_flags & UInt32(SF_DATALESS) == 0, before.size == version.size,
                  abs(before.date.timeIntervalSince(version.date)) < 0.001 else { return false }
            let parent = file.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let temporary = parent.appending(path: ".dimhop-partial-" + UUID().uuidString)
            let output = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(output); try? fm.removeItem(at: temporary) }
            var after = stat()
            guard fcopyfile(fd, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
                  fstat(fd, &after) == 0, FileStamp.regular(after) == before else { return false }
            try Task.checkCancellation()
            try fm.setAttributes([.modificationDate: version.date], ofItemAtPath: temporary.path)
            let local: FileStamp
            do { local = try installDownloaded(temporary, at: file, expectedRemote: version, expectedLocal: nil) }
            catch {
                if try stamp(file) != nil { return false }
                throw error
            }
            try recordDownload(path, local: local, remote: version, now: Date())
            return true
        }
    }

    /// A still-open Finder copy can outlive an eviction request. Retry it without importing the bytes again.
    func pendingProviderEvictions(in resident: [String: FileStamp]) throws -> [String: FileStamp] {
        guard !resident.isEmpty else { return [:] }
        let journal = try cacheRecords.read(journalFile, identity: profile.identity(icloud: iCloud))
        return try resident.filter { path, version in
            guard let entry = journal.entries[path], entry.locallyEvicted == true, entry.remote == version else { return false }
            return try stamp(safeFile(in: profile.root.canonicalDirectory, path: path)) == nil
        }
    }

    struct FetchResult: Sendable {
        let url: URL
        let version: FileStamp?
        var newlyMaterialized = false
    }

    func fetch(_ path: String, now: Date? = nil) async throws -> FetchResult {
        let file = try safeFile(in: profile.root.canonicalDirectory, path: path)
        let before = try stamp(file)
        let saved = try before.flatMap { try verifiedVersion(of: path, local: $0) }
        if before != nil && saved == nil { return FetchResult(url: file, version: nil) }
        let endpoint = try await endpoint()
        guard let (remotePath, remote) = try await remoteFile(path, endpoint) else {
            throw DimhopError(tr("同期先にファイルがありません。", "The remote file is unavailable.") + " · " + path)
        }
        if saved == remote, try stamp(file) == before { return FetchResult(url: file, version: remote) }
        let local: FileStamp
        do { local = try await download(remotePath, to: file, from: endpoint, expectedRemote: remote, expectedLocal: before) }
        catch {
            try Task.checkCancellation()
            if let current = try stamp(file), current != before, try verifiedVersion(of: path, local: current) == remote {
                return FetchResult(url: file, version: remote)
            }
            throw error
        }
        try recordDownload(remotePath, local: local, remote: remote, now: now ?? Date())
        return FetchResult(url: file, version: remote, newlyMaterialized: before == nil)
    }

    private func recordDownload(_ path: String, local: FileStamp, remote: FileStamp, now: Date) throws {
        let receipt = DownloadReceipt(identity: profile.identity(icloud: iCloud), path: path, local: local, remote: remote, downloaded: now)
        let location = downloadReceipt(path)
        try fm.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(receipt).write(to: location, options: .atomic)
    }

    func relocate(_ change: RemoteRelocation) async throws {
        let root = profile.root.canonicalDirectory
        let source = try safeFile(in: root, path: change.source)
        let endpoint = try await endpoint()
        guard let entry = try await remoteEntry(change.source, endpoint), entry.stamp == change.expected else { throw changed(change.source) }
        var destination = change.destination
        if profile.type == .rsync, let target = destination, let slash = target.lastIndex(of: "/"),
           let parent = try await findListedFile(String(target[..<slash]), endpoint), parent.stamp.isDirectory == true {
            destination = parent.path + target[slash...]
        }
        let change = RemoteRelocation(source: entry.path, destination: destination, expected: entry.stamp, copiedTo: change.copiedTo, holdingPath: change.holdingPath)
        var journal = try SyncJournal.read(at: journalFile, identity: profile.identity(icloud: iCloud))
        if let target = change.destination {
            try await relocateRemoteFile(change, source: source, target: target, root: root, endpoint: endpoint)
        } else {
            try await permanentlyDelete(change, source: source, endpoint: endpoint)
        }
        let prefix = change.source + "/"
        for path in Array(journal.entries.keys) where path == change.source || path.hasPrefix(prefix) {
            if let entry = journal.entries.removeValue(forKey: path), let new = change.destination {
                journal.entries[new + path.dropFirst(change.source.count)] = entry
            }
        }
        try journal.save(at: journalFile)
        for file in (try? fm.contentsOfDirectory(at: receiptsDirectory, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: file), var receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data),
                  receipt.identity == journal.identity, receipt.path == change.source || receipt.path.hasPrefix(prefix) else { continue }
            if let target = change.destination {
                receipt.path = target + receipt.path.dropFirst(change.source.count)
                try JSONEncoder().encode(receipt).write(to: downloadReceipt(receipt.path), options: .atomic)
            }
            try fm.removeItem(at: file)
        }
    }

    private func relocateRemoteFile(_ change: RemoteRelocation, source: URL, target: String, root: URL,
                                    endpoint: Endpoint) async throws {
        guard target != change.source, !target.hasPrefix(change.source + "/"), (!Self.ignored(target) || target == change.holdingPath) else {
            throw DimhopError(tr("移動先のパスが無効です。", "Invalid destination path."))
        }
        let destination = try safeFile(in: root, path: target)
        let caseOnly = target.compare(change.source, options: [.caseInsensitive, .literal]) == .orderedSame
        if fm.fileExists(atPath: destination.path),
           !caseOnly || (try? destination.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames == true {
            throw CocoaError(.fileWriteFileExists)
        }
        let existing = try await remoteStamp(target, endpoint)
        guard existing == nil || (caseOnly && existing == change.expected && profile.type == .smb) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let staged = caseOnly ? ".dimhop-partial-\(UUID())" : target
        try await moveRemote(change.source, to: staged, directory: change.expected.isDirectory == true, endpoint: endpoint)
        do {
            if staged != target { try await moveRemote(staged, to: target, directory: change.expected.isDirectory == true, endpoint: endpoint) }
            guard fm.fileExists(atPath: source.path) else { return }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if caseOnly {
                let temporary = source.deletingLastPathComponent().appending(path: ".dimhop-partial-\(UUID())")
                try fm.moveItem(at: source, to: temporary)
                do { try fm.moveItem(at: temporary, to: destination) }
                catch { try? fm.moveItem(at: temporary, to: source); throw error }
            } else {
                try fm.moveItem(at: source, to: destination)
            }
        } catch {
            let rollback = (try? await remoteStamp(target, endpoint)) == nil ? staged : target
            try? await moveRemote(rollback, to: change.source, directory: change.expected.isDirectory == true, endpoint: endpoint)
            throw error
        }
    }

    private func permanentlyDelete(_ change: RemoteRelocation, source: URL, endpoint: Endpoint) async throws {
        let folder = source.deletingLastPathComponent().appending(path: ".dimhop-partial-\(UUID())")
        let staged = folder.appending(path: source.lastPathComponent)
        let present = fm.fileExists(atPath: source.path)
        if present {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            do { try fm.moveItem(at: source, to: staged) }
            catch { try? fm.removeItem(at: folder); throw error }
        }
        do {
            if let copy = change.copiedTo {
                try await removeCopiedItems(change, copy: copy, endpoint: endpoint)
            } else {
                let command = change.expected.isDirectory == true ? "purge" : "deletefile"
                _ = try await endpoint.client.job("operations/" + command, ["fs": endpoint.prefix, "remote": change.source], timeout: nil)
            }
        } catch {
            if present, !fm.fileExists(atPath: source.path), (try? fm.moveItem(at: staged, to: source)) != nil {
                try? fm.removeItem(at: folder)
            }
            throw error
        }
        if present { try fm.removeItem(at: folder) }
    }

    private func removeCopiedItems(_ change: RemoteRelocation, copy: URL, endpoint: Endpoint) async throws {
        var entries = change.expected.isDirectory == true ? try await remoteFiles(endpoint, directory: change.source, recursive: true) : [:]
        entries[change.source] = change.expected
        for (path, remote) in entries {
            let relative = String(path.dropFirst(change.source.count + 1))
            let local = relative.isEmpty ? copy : try safeFile(in: copy, path: relative)
            let attributes = try local.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isSymbolicLink != true, (remote.isDirectory == true) == (attributes.isDirectory == true) else { throw changed(path) }
            if remote.isDirectory != true {
                guard let resident = try stamp(local), resident.size == remote.size else { throw changed(path) }
                if !remote.matchesCopy(of: resident) {
                    guard try await haveSameContents(local, path: path, endpoint) else { throw changed(path) }
                }
            }
        }
        // A child created while the move is in progress must survive. Remove verified files and empty directories only.
        for path in entries.keys.sorted(by: { $0.count > $1.count }) {
            try Task.checkCancellation()
            guard let expected = entries[path], try await remoteStamp(path, endpoint) == expected else { throw changed(path) }
            let method = expected.isDirectory == true ? "operations/rmdir" : "operations/deletefile"
            _ = try await endpoint.client.job(method, ["fs": endpoint.prefix, "remote": path], timeout: nil)
        }
    }

    private func moveRemote(_ source: String, to target: String, directory: Bool, endpoint: Endpoint) async throws {
        if directory {
            _ = try await endpoint.client.job("sync/move", ["srcFs": endpoint.file(source), "dstFs": endpoint.file(target),
                                                           "createEmptySrcDirs": true, "deleteEmptySrcDirs": true,
                                                           "_config": ["Immutable": true]], timeout: nil)
            if try await remoteStamp(source, endpoint) != nil {
                _ = try await endpoint.client.job("operations/rmdir", ["fs": endpoint.prefix, "remote": source], timeout: 18)
            }
        } else {
            _ = try await endpoint.client.job("operations/movefile", ["srcFs": endpoint.prefix, "srcRemote": source,
                                                                     "dstFs": endpoint.prefix, "dstRemote": target,
                                                                     "_config": ["Immutable": true]], timeout: nil)
        }
    }

    private func checkNameCollisions(_ paths: Set<String>, root: URL) throws {
        let volume = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        guard profile.type == .smb || volume.volumeSupportsCaseSensitiveNames != true else { return }
        var names: [String: String] = [:]
        for path in paths {
            var parent = ""
            for component in path.split(separator: "/") {
                parent += "/" + component
                let key = parent.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                if let existing = names.updateValue(parent, forKey: key), existing != parent {
                    throw DimhopError(tr("大文字・小文字だけが異なるパスがあります", "Case-insensitive path collision") + " · \(existing) / \(parent)")
                }
            }
        }
    }

    struct CachedFile: Sendable {
        let path: String
        let bytes: Int64
        let volume: dev_t
        let installed: Date
    }

    private func hasOpenFileDescriptor(_ file: URL) -> Bool {
        var pid: pid_t = 0
        return proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, file.path, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY),
                                &pid, Int32(MemoryLayout<pid_t>.size)) != 0
    }

    private func cachedCopies(_ journal: SyncJournal, receipts: [String: DownloadReceipt], includeUploads: Bool) -> [String: DownloadReceipt] {
        var candidates = receipts
        for (path, entry) in journal.entries {
            guard let local = entry.local, let remote = entry.remote, remote.isDirectory != true,
                  includeUploads || entry.downloaded != nil else { continue }
            let date = entry.downloaded ?? .distantPast
            if let receipt = receipts[path], receipt.identity == journal.identity, receipt.downloaded >= date { continue }
            candidates[path] = DownloadReceipt(identity: journal.identity, path: path, local: local, remote: remote, downloaded: date)
        }
        return candidates
    }

    func cachedFiles() throws -> [CachedFile] {
        let identity = profile.identity(icloud: iCloud)
        let journal = try cacheRecords.read(journalFile, identity: identity)
        let receipts = try cacheRecords.readReceipts(in: receiptsDirectory)
        let root = profile.root.canonicalDirectory
        return try cachedCopies(journal, receipts: receipts, includeUploads: true).compactMap { path, copy in
            try Task.checkCancellation()
            guard copy.identity == identity, journal.entries[path]?.conflict != true, !Self.ignored(path),
                  let file = try? safeFile(in: root, path: path), let stat = try? localMetadata(file),
                  stat.st_mode & S_IFMT == S_IFREG, FileStamp.regular(stat) == copy.local else { return nil }
            return CachedFile(path: path, bytes: Int64(stat.st_blocks) * 512, volume: stat.st_dev, installed: copy.downloaded)
        }
    }

    /// Only the owning sync worker writes the journal. A capacity pass checks one chosen file;
    /// time-based expiry checks all download receipts, including receipts left after reconfiguration.
    private func expireDownloads(now: Date, root: URL, journal: inout SyncJournal, capacityPath: String? = nil,
                                 inUse: @Sendable (String) async -> Bool,
                                 allowEviction: @Sendable (String, FileStamp) async -> Bool) async throws -> SyncOutcome {
        let receipts: [String: DownloadReceipt]
        let candidates: [String: DownloadReceipt]
        if let path = capacityPath {
            let url = downloadReceipt(path)
            do { receipts = [path: try JSONDecoder().decode(DownloadReceipt.self, from: Data(contentsOf: url))] }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { receipts = [:] }
            var entry = SyncJournal(identity: journal.identity)
            entry.entries[path] = journal.entries[path]
            candidates = cachedCopies(entry, receipts: receipts, includeUploads: true)
        } else {
            receipts = try cacheRecords.readReceipts(in: receiptsDirectory)
            candidates = cachedCopies(journal, receipts: receipts, includeUploads: false)
        }
        var result = SyncOutcome(remote: [:])
        var backend: Endpoint?
        var changedJournal = false
        for (path, copy) in candidates {
            if Task.isCancelled { break }
            guard Self.validRelative(path), !Self.ignored(path), copy.local.isDirectory != true,
                  journal.entries[path]?.conflict != true else { continue }
            if capacityPath == nil {
                guard let lifetime = profile.retentionInterval(for: path),
                      now.timeIntervalSince(copy.downloaded) >= max(2, lifetime) else { continue }
            } else if copy.identity != journal.identity { continue }
            do {
                let file = try safeFile(in: root, path: path)
                guard let before = try localMetadata(file), before.st_mode & S_IFMT == S_IFREG,
                      FileStamp.regular(before) == copy.local, !(await inUse(path)), !hasOpenFileDescriptor(file) else { continue }
                if backend == nil { backend = try await endpoint() }
                let name = copy.path
                guard let backend, let remote = try await remoteStamp(name, backend),
                      remote.isDirectory != true, copy.local.size == remote.size else { continue }
                // An old receipt can point to a different host after reconfiguration. Only the
                // current endpoint's actual contents can establish that this copy is expendable.
                let identical = try await haveSameContents(file, path: name, backend)
                guard try await remoteStamp(name, backend) == remote, !(await inUse(path)) else { continue }
                if identical, !(await allowEviction(path, remote)) { continue }
                guard !(await inUse(path)),
                      let after = try localMetadata(file), before.st_dev == after.st_dev, before.st_ino == after.st_ino,
                      before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
                      FileStamp.regular(after) == copy.local else { continue }
                let receiptFile = downloadReceipt(path)
                if let data = try? Data(contentsOf: receiptFile) {
                    let current = try JSONDecoder().decode(DownloadReceipt.self, from: data)
                    guard current == receipts[path] else { continue }
                } else if receipts[path] != nil { continue }
                try Task.checkCancellation()
                guard identical else {
                    if capacityPath == nil, copy.identity == journal.identity, copy.remote == remote {
                        journal.entries[name] = try await saveConflict(name, local: copy.local, remote: remote, endpoint: backend)
                        changedJournal = true
                    }
                    continue
                }
                // External editors and players can hold the backing URL directly.
                guard !hasOpenFileDescriptor(file) else { continue }
                try fm.removeItem(at: file)
                journal.entries[name] = .init(remote: remote, locallyEvicted: true)
                if receipts[path] != nil { try? fm.removeItem(at: receiptFile) }
                result.remote[name] = remote
                result.residencyChanges[name] = false
                changedJournal = true
            } catch is CancellationError {
                break
            } catch {
                result.errors.append("\(path) · \(error.localizedDescription)")
                if RcloneDaemon.connectionInterrupted(error) { result.connectionInterrupted = true; break }
            }
        }
        if changedJournal { try journal.save(at: journalFile) }
        result.conflicts = journal.entries.values.filter(\.conflict).count
        return result
    }

    func run(now: Date? = nil, inventory: [String: FileStamp]? = nil, retentionOnly: Bool = false, capacityPath: String? = nil,
             priorityPaths: Set<String> = [], uploadSelection: Set<String>? = nil,
             directoryListing: (@Sendable (String) async throws -> [String: FileStamp])? = nil,
             inUse: @Sendable (String) async -> Bool = { _ in false },
             allowEviction: @Sendable (String, FileStamp) async -> Bool = { _, _ in true },
             didEvict: @Sendable ([String: FileStamp]) async -> Void = { _ in },
             didTransfer: @Sendable (FileTransferProgress) async -> Void = { _ in },
             beforeUpload: @Sendable (String) async throws -> Void = { _ in },
             didUpload: @Sendable (String, FileStamp?) async -> Void = { _, _ in },
             didRead: @Sendable (String, Bool) async -> Void = { _, _ in }) async throws -> SyncOutcome {
        let identity = profile.identity(icloud: iCloud)
        let root = profile.root.canonicalDirectory
        var journal = try cacheRecords.read(journalFile, identity: identity)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var expiration = SyncOutcome(remote: [:])
        if (profile.expiresDownloads || capacityPath != nil), uploadSelection == nil {
            expiration = try await expireDownloads(now: now ?? Date(), root: root, journal: &journal, capacityPath: capacityPath, inUse: inUse, allowEviction: allowEviction)
            if !expiration.remote.isEmpty { await didEvict(expiration.remote) }
            try Task.checkCancellation()
        }
        if retentionOnly { return expiration }
        let batch = try uploadSelection.map { try localUploads($0, at: root, logSkipped: true) }
        if let batch, batch.files.isEmpty {
            return SyncOutcome(remote: inventory ?? [:], conflicts: journal.entries.values.filter(\.conflict).count)
        }
        let endpoint = try await endpoint()
        let manualUpload = uploadSelection != nil
        let local = try batch?.files ?? localFiles(at: root)
        var remote = inventory ?? [:]
        var observed = Set<String>()
        if inventory == nil && !manualUpload {
            // Reconcile local contents from their parent listings. Remote-only subtrees are
            // enumerated by the browser, Finder or an explicit folder download.
            let parents = Set(local.compactMap { $0.value.isDirectory == true ? $0.key : nil }).union([""])
            for parent in parents.sorted() {
                try Task.checkCancellation()
                guard parent.isEmpty || remote[parent]?.isDirectory == true else { continue }
                let path = remote.remoteSpelling(of: parent)
                let entries: [String: FileStamp]
                if let directoryListing { entries = try await directoryListing(path) }
                else { entries = try await remoteFiles(endpoint, directory: path) }
                remote.updateListedFiles(entries)
                observed.insert(path)
            }
        }
        var outcome = SyncOutcome(remote: remote, residencyChanges: expiration.residencyChanges, errors: expiration.errors)
        let scope = batch.map { PathSelection($0.selected) }
        let paths = manualUpload ? Set(local.keys) : Set(local.keys).union(outcome.remote.keys)
        try checkNameCollisions(paths.union(scope.map { remote.keys.filter($0.includes) } ?? []), root: root)
        let previousCount = journal.entries.count
        if !manualUpload {
            journal.entries = journal.entries.filter { name, _ in
                if paths.contains(name) { return true }
                if inventory != nil { return false }
                var path = name
                while !path.isEmpty {
                    let parent = RemoteInventory.parent(of: path)
                    if observed.contains(parent) && remote[path]?.isDirectory != true { return false }
                    path = parent
                }
                return true
            }
        }
        var inventoryChanged = journal.entries.count < previousCount
        let receiptNames = Set((try? fm.contentsOfDirectory(atPath: receiptsDirectory.path)) ?? [])
        for (path, localStamp) in local where !receiptNames.isEmpty && localStamp.isDirectory != true {
            let listedPath = remote.remoteSpelling(of: path)
            let file = downloadReceipt(listedPath)
            if receiptNames.contains(file.lastPathComponent),
               let data = try? Data(contentsOf: file), let receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data),
               receipt.path == path, receipt.identity == identity, receipt.local == localStamp {
                journal.entries[path] = .init(local: receipt.local, remote: receipt.remote, downloaded: receipt.downloaded)
                try journal.save(at: journalFile)
                try? fm.removeItem(at: file)
            }
        }
        let transfers = manualUpload ? paths : Set(local.keys.filter { path in
            if local[path]?.isDirectory == true { return outcome.remote[path] == nil && journal.entries[path]?.local != local[path] }
            let old = journal.entries[path]
            return old?.local != local[path] || (outcome.remote[path] != nil && old?.remote != outcome.remote[path])
        })
        var progress = FileTransferProgress(id: UUID(), title: tr("\(profile.title) を同期中", "Syncing \(profile.title)"),
                                            total: transfers.count, priority: 2)

        var failedPaths = Set<String>()
        var failedFolders = Set<String>()
        let ordered = paths.sorted()
        let priority = PathSelection(priorityPaths)
        let prioritized = priorityPaths.isEmpty ? [] : Set(ordered.filter(priority.includes))
        let work = ordered.filter(prioritized.contains) + ordered.filter { !prioritized.contains($0) }
        for (index, name) in work.enumerated() {
            var path = outcome.remote.remoteSpelling(of: name)
            try Task.checkCancellation()
            if failedFolders.contains(where: { path.hasPrefix($0 + "/") }) { continue }
            if transfers.contains(path) {
                await didTransfer(progress)
                progress.completed += 1
            }
            let lhs = local[path]
            do {
                if manualUpload {
                    let stamp = try await remoteStamp(path, endpoint)
                    let composed = path.precomposedStringWithCanonicalMapping
                    if stamp == nil, !path.utf8.elementsEqual(composed.utf8),
                       let alternate = try await remoteStamp(composed, endpoint) {
                        outcome.remote.updateListedFiles([composed: alternate])
                        path = composed
                    } else {
                        outcome.remote[path] = stamp
                    }
                }
                let rhs = outcome.remote[path]
                let old = journal.entries[path]
                let file = try safeFile(in: root, path: path)
                if lhs?.isDirectory == true || rhs?.isDirectory == true {
                    if let lhs, let rhs, lhs.isDirectory != rhs.isDirectory {
                        throw DimhopError(tr("同じパスにファイルとフォルダがあります", "File and folder at the same path"))
                    }
                    if lhs != nil, rhs == nil, manualUpload || old?.local != lhs {
                        try await beforeUpload(path)
                        do {
                            guard let metadata = try localMetadata(file), metadata.st_mode & S_IFMT == S_IFDIR else { throw changed(path) }
                            _ = try await endpoint.client.job("operations/mkdir", ["fs": endpoint.prefix, "remote": path], timeout: 18)
                            outcome.remote[path] = .folder
                            await didUpload(path, .folder)
                        } catch { await didUpload(path, nil); throw error }
                    }
                    if old?.local != lhs || old?.remote != outcome.remote[path] {
                        journal.entries[path] = .init(local: lhs, remote: outcome.remote[path])
                        inventoryChanged = true
                    }
                    continue
                }
                switch (lhs, rhs) {
                case let (local?, remote?):
                    let localChanged = old?.local != local
                    let remoteChanged = old?.remote != remote
                    if old?.conflict == true && !localChanged && !remoteChanged { continue }
                    if old?.conflict == true || (localChanged && remoteChanged) {
                        if local.size == remote.size, try await haveSameContents(file, path: path, endpoint) {
                            guard try await remoteStamp(path, endpoint) == remote, try stamp(file) == local else { throw changed(path) }
                            journal.entries[path] = .init(local: local, remote: remote, downloaded: old?.downloaded)
                        } else {
                            journal.entries[path] = try await saveConflict(path, local: local, remote: remote, endpoint: endpoint)
                        }
                    } else if localChanged {
                        let updated = try await upload(path, file: file, local: local, remote: remote, endpoint,
                                                       beforeUpload: beforeUpload, didUpload: didUpload)
                        outcome.remote[path] = updated
                        journal.entries[path] = .init(local: local, remote: updated, downloaded: old?.downloaded.map { _ in now ?? Date() })
                    } else if remoteChanged && !manualUpload {
                        await didRead(path, true)
                        do {
                            let updated = try await download(path, to: file, from: endpoint, expectedRemote: remote, expectedLocal: local)
                            journal.entries[path] = .init(local: updated, remote: remote, downloaded: now ?? Date())
                            await didRead(path, false)
                        } catch { await didRead(path, false); throw error }
                    }
                case let (local?, nil):
                    if manualUpload || old?.local != local {
                        let updated = try await upload(path, file: file, local: local, remote: nil, endpoint,
                                                       beforeUpload: beforeUpload, didUpload: didUpload)
                        outcome.remote[path] = updated
                        journal.entries[path] = .init(local: local, remote: updated)
                    }
                case let (nil, remote?):
                    if old?.remote != remote || old?.local != nil {
                        journal.entries[path] = .init(remote: remote)
                        inventoryChanged = true
                    }
                case (nil, nil):
                    break
                }
                if journal.entries[path]?.local != nil && (old?.local != journal.entries[path]?.local ||
                    old?.remote != journal.entries[path]?.remote || old?.conflict != journal.entries[path]?.conflict) {
                    try journal.save(at: journalFile)
                    if journal.entries[path]?.conflict == false { outcome.residencyChanges[path] = true }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where error is DownloadSpace.Deferred || error is DownloadSpace.YieldToDownload {
                if inventoryChanged { try journal.save(at: journalFile) }
                throw error
            } catch {
                outcome.errors.append("\(path) · \(error.localizedDescription)")
                if RcloneDaemon.connectionInterrupted(error) {
                    guard manualUpload else { throw error }
                    outcome.connectionInterrupted = true
                    failedPaths.formUnion(work[index...])
                    break
                }
                failedPaths.insert(path)
                if lhs?.isDirectory == true { failedFolders.insert(path) }
            }
        }
        if let batch, !failedPaths.isEmpty {
            let failures = PathSelection(failedPaths)
            outcome.retryUploads = batch.selected.contains("") ? failedPaths : batch.selected.filter(failures.includes)
        }
        if !transfers.isEmpty { await didTransfer(progress) }
        if inventoryChanged { try journal.save(at: journalFile) }
        outcome.conflicts = journal.entries.values.filter(\.conflict).count
        return outcome
    }

    func heldStamp(_ path: String) async throws -> FileStamp? {
        try await remoteStamp(path, endpoint())
    }

    /// Export to an unpublished destination. Preserve locally edited files and fetch missing descendants.
    func exportHeld(_ path: String, stamp expected: FileStamp, to destination: URL) async throws {
        let backend = try await endpoint()
        guard try await remoteStamp(path, backend) == expected else { throw changed(path) }
        let cache = try safeFile(in: profile.root.canonicalDirectory, path: path)
        if fm.fileExists(atPath: cache.path) { try fm.copyItem(at: cache, to: destination) }
        if expected.isDirectory == true {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            _ = try await backend.client.job("sync/copy", ["srcFs": backend.file(path), "dstFs": destination.path,
                "createEmptySrcDirs": true, "_config": ["IgnoreExisting": true]], timeout: nil)
        } else if !fm.fileExists(atPath: destination.path) {
            _ = try await download(path, to: destination, from: backend, expectedRemote: expected, expectedLocal: nil)
        }
    }

    func isUploaded(_ path: String) throws -> Bool {
        let batch = try localUploads([path], at: profile.root.canonicalDirectory, logSkipped: false)
        guard let name = batch.selected.first, batch.files[name] != nil else { return false }
        let journal = try SyncJournal.read(at: journalFile, identity: profile.identity(icloud: iCloud))
        return batch.files.filter { $0.key == name || $0.key.hasPrefix(name + "/") }.allSatisfy { key, stamp in
            guard let record = journal.entries[key] else { return false }
            return !record.conflict && record.local == stamp && record.remote != nil
        }
    }

    func providerFetch(_ path: String, version: FileStamp, to destination: URL) async throws {
        guard Self.validRelative(path), !Self.ignored(path) else { throw ProviderBridge.Failure.unsupported }
        let backend = try await endpoint()
        guard let entry = try await remoteFile(path, backend) else { throw ProviderBridge.Failure.missing }
        guard entry.stamp == version else { throw ProviderBridge.Failure.changed }
        _ = try await download(entry.path, to: destination, from: backend, expectedRemote: version, expectedLocal: nil)
    }

    func providerStamp(_ path: String) async throws -> FileStamp? {
        guard Self.validRelative(path), !Self.ignored(path) else { throw ProviderBridge.Failure.unsupported }
        return try await remoteEntry(path, endpoint())?.stamp
    }

    func providerWrite(_ path: String, input: URL?, directory: Bool, expected: FileStamp?) async throws -> FileStamp {
        guard Self.validRelative(path), !Self.ignored(path) else { throw ProviderBridge.Failure.unsupported }
        let endpoint = try await endpoint()
        guard try await remoteStamp(path, endpoint) == expected else {
            throw expected == nil ? ProviderBridge.Failure.collision : .changed
        }
        if directory {
            _ = try await endpoint.client.job("operations/mkdir", ["fs": endpoint.prefix, "remote": path], timeout: 30)
            return .folder
        }
        guard let input, let local = try stamp(input) else { throw ProviderBridge.Failure.unsupported }
        return try await upload(path, file: input, local: local, remote: expected, endpoint,
                                beforeUpload: { _ in try Task.checkCancellation() }, didUpload: { _, _ in })
    }

    private func upload(_ path: String, file: URL, local: FileStamp, remote: FileStamp?,
                        _ endpoint: Endpoint, beforeUpload: (String) async throws -> Void,
                        didUpload: (String, FileStamp?) async -> Void) async throws -> FileStamp {
        try await beforeUpload(path)
        do {
            guard try await remoteStamp(path, endpoint) == remote, try stamp(file) == local else { throw changed(path) }
            try await transfer(file, path: path, uploading: true, endpoint: endpoint, size: local.size)
            guard let sent = try await remoteStamp(path, endpoint), sent.size == local.size else { throw changed(path) }
            if !sent.matchesCopy(of: local) {
                // Some FTPS servers assign their own timestamp and do not implement MFMT.
                guard try await haveSameContents(file, path: path, endpoint),
                      try await remoteStamp(path, endpoint) == sent else { throw changed(path) }
            }
            guard try stamp(file) == local else { throw changed(path) }
            await didUpload(path, sent)
            return sent
        } catch {
            await didUpload(path, nil)
            throw error
        }
    }
}
