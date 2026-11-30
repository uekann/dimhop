import CryptoKit
import Darwin
import Foundation

struct FileStamp: Codable, Equatable, Sendable {
    let size: Int64
    let date: Date
    var isDirectory: Bool? = nil
    static let folder = FileStamp(size: 0, date: .distantPast, isDirectory: true)

    func matchesCopy(of other: Self) -> Bool {
        size == other.size && abs(date.timeIntervalSince(other.date)) <= 1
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

struct SyncJournal: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var local: FileStamp?
        var remote: FileStamp?
        var downloaded: Date?
        var conflict = false
    }

    let identity: String
    var entries: [String: Entry] = [:]
    var inventoried: Date?

    static func read(at file: URL, identity: String) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self(identity: identity) }
        let journal = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        return journal.identity == identity ? journal : Self(identity: identity)
    }

    func save(at file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}

struct SyncOutcome: Sendable {
    var remote: [String: FileStamp]
    var conflicts = 0
    var errors: [String] = []
}

struct RemoteRelocation: Sendable {
    let source: String
    let destination: String?
    let expected: FileStamp
}

struct SyncEngine: Sendable {
    private struct DownloadReceipt: Codable {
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
    var addresses: Set<UInt32> = []
    private var fm: FileManager { .default }
    var journalFile: URL { stateDirectory.appending(path: "\(profile.id).json") }

    static func validRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func ignored(_ path: String) -> Bool {
        path.split(separator: "/").contains {
            $0 == ".DS_Store" || $0 == ".dimhop-trash" || $0 == ".\(LegacyInstall.slug)-trash"
                || $0.hasPrefix(".dimhop-partial-") || $0.hasPrefix(".\(LegacyInstall.slug)-partial-")
        }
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

    private func stamp(_ url: URL) throws -> FileStamp? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if code == .ENOENT { return nil }
            throw POSIXError(code)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw DimhopError(tr("通常ファイルが必要です", "Expected a regular file") + " · " + url.path)
        }
        let time = Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1_000_000_000
        return FileStamp(size: metadata.st_size, date: Date(timeIntervalSince1970: time))
    }

    private static func isInScope(_ path: String, _ scopes: Set<String>) -> Bool {
        scopes.contains { $0.isEmpty || path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/") }
    }

    private func localFiles(at root: URL, scope: Set<String>? = nil) throws -> [String: FileStamp] {
        var failure: Error?
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let sequence = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
            failure = error
            return false
        }) else { throw DimhopError("Could not read \(root.path)") }
        var result: [String: FileStamp] = [:]
        for case let file as URL in sequence {
            try Task.checkCancellation()
            guard let path = file.relativePath(in: root) else { continue }
            if Self.ignored(path) || scope.map({ !Self.isInScope(path, $0) }) == true {
                sequence.skipDescendants()
                continue
            }
            let values = try file.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                sequence.skipDescendants()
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

    private struct Endpoint: Sendable {
        var prefix: String
        var environment: [String: String]

        func file(_ path: String) -> String {
            prefix.hasSuffix("/") || prefix.hasSuffix(":") ? prefix + path : prefix + "/" + path
        }
    }

    private func endpoint() async throws -> Endpoint {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("RCLONE_") }
        environment["COPYFILE_DISABLE"] = "1"
        if profile.type == .icloud {
            let base = iCloud.canonicalDirectory
            guard (try? base.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw DimhopError(tr("iCloud Drive を macOS で有効にしてください。", "Enable iCloud Drive in macOS."))
            }
            let path = profile.remote_path.split(separator: "/").joined(separator: "/")
            let root = path.isEmpty ? base : try safeFile(in: base, path: path)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            return Endpoint(prefix: root.path, environment: environment)
        }

        let stem = "RCLONE_CONFIG_DIMHOP_"
        environment[stem + "TYPE"] = profile.type.rawValue
        let connection = profile.endpoint(on: addresses)
        environment[stem + "HOST"] = connection.host
        environment[stem + "USER"] = profile.user
        if let port = connection.port { environment[stem + "PORT"] = String(port) }
        if profile.type == .sftp {
            let hosts = URL.local(profile.known_hosts ?? "~/.ssh/known_hosts")
            guard fm.isReadableFile(atPath: hosts.path) else {
                throw DimhopError(tr("known_hosts を読み込めません", "Could not read known_hosts") + " · " + hosts.path)
            }
            environment[stem + "KNOWN_HOSTS_FILE"] = hosts.path
            environment[stem + "SHELL_TYPE"] = "none"
            if let key = profile.key_file { environment[stem + "KEY_FILE"] = URL.local(key).path }
            if environment["SSH_AUTH_SOCK"] == nil,
               let launchctl = try? await Subprocess.run(URL(fileURLWithPath: "/bin/launchctl"), ["getenv", "SSH_AUTH_SOCK"], timeLimit: 3),
               launchctl.status == 0, !launchctl.text.isEmpty {
                environment["SSH_AUTH_SOCK"] = launchctl.text
            }
        } else {
            environment[stem + "DOMAIN"] = profile.domain
            environment[stem + "CASE_INSENSITIVE"] = "true"
        }
        if let password = try Credentials.password(for: profile) {
            let result = try await Subprocess.run(executable, ["obscure", "-"], environment: environment,
                                                  input: Data((password + "\n").utf8), timeLimit: 8)
            environment[stem + "PASS"] = try result.checked("rclone obscure").text
        }
        let path = profile.remote_path.split(separator: "/").joined(separator: "/")
        return Endpoint(prefix: "dimhop:" + (profile.remote_path.hasPrefix("/") ? "/" : "") + path, environment: environment)
    }

    private func rclone(_ arguments: [String], _ endpoint: Endpoint, timeLimit: TimeInterval? = 18) async throws -> Subprocess.Result {
        do {
            return try await Subprocess.run(executable,
                ["--config", "/dev/null", "--retries", "1", "--low-level-retries", "1",
                 "--contimeout", "8s", "--timeout", "30s"] + arguments,
                environment: endpoint.environment, timeLimit: timeLimit)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let command = arguments.starts(with: ["lsjson", "--stat"]) ? "lsjson --stat" :
                arguments.contains("--recursive") ? "lsjson --recursive" : (arguments.first ?? "rclone")
            throw DimhopError("\(command) · \(error.localizedDescription)")
        }
    }

    func listDirectory(_ path: String) async throws -> [String: FileStamp] {
        guard path.isEmpty || Self.validRelative(path) else { throw DimhopError("Invalid directory · \(path)") }
        let endpoint = try await endpoint()
        return try await remoteFiles(endpoint, directory: path)
    }

    func listTree(_ path: String) async throws -> [String: FileStamp] {
        guard Self.validRelative(path) else { throw DimhopError("Invalid directory · \(path)") }
        let endpoint = try await endpoint()
        guard try await remoteStamp(path, endpoint)?.isDirectory == true else { throw changed(path) }
        return try await remoteFiles(endpoint, directory: path, recursive: true)
    }

    func prepareFolders(_ paths: [String]) throws {
        for path in paths {
            let url = try safeFile(in: profile.root.canonicalDirectory, path: path)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private func remoteFiles(_ endpoint: Endpoint, directory: String? = nil, recursive: Bool = false) async throws -> [String: FileStamp] {
        let flags = directory == nil || recursive ? ["--recursive"] : []
        let location = directory.map { $0.isEmpty ? endpoint.prefix : endpoint.file($0) } ?? endpoint.prefix
        let result = try await rclone(["lsjson", "--no-mimetype", "--exclude", "/.dimhop-trash/**",
                                      "--exclude", "/.\(LegacyInstall.slug)-trash/**"] + flags + ["--", location], endpoint,
                                      timeLimit: flags.isEmpty ? 18 : 180)
        if !recursive, let directory, !directory.isEmpty, [3, 4].contains(result.status) { return [:] }
        let output = try result.checked("rclone lsjson").output
        let items = try JSONDecoder().decode([RemoteItem].self, from: output)
        let parser = ISO8601DateFormatter()
        var files: [String: FileStamp] = [:]
        for item in items where !Self.ignored(item.Path) {
            let path = directory.flatMap { $0.isEmpty ? nil : $0 + "/" + item.Path } ?? item.Path
            guard Self.validRelative(path), files.updateValue(try item.stamp(using: parser), forKey: path) == nil else {
                throw DimhopError("Invalid or duplicate remote path · \(item.Path)")
            }
        }
        return files
    }

    private func remoteStamp(_ path: String, _ endpoint: Endpoint) async throws -> FileStamp? {
        let output = try await rclone(["lsjson", "--stat", "--no-mimetype", "--", endpoint.file(path)], endpoint)
        if [3, 4].contains(output.status) { return nil }
        let data = try output.checked("rclone lsjson").output
        guard let item = try JSONDecoder().decode(RemoteItem?.self, from: data) else { return nil }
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

    private func remoteFile(_ path: String, _ endpoint: Endpoint) async throws -> (path: String, stamp: FileStamp)? {
        if let stamp = try await remoteStamp(path, endpoint), stamp.isDirectory != true { return (path, stamp) }
        guard let listed = try await findListedFile(path, endpoint), listed.stamp.isDirectory != true else { return nil }
        return listed
    }

    func videoSource(_ path: String) async throws -> RemoteVideoSource {
        guard Self.validRelative(path), !Self.ignored(path) else { throw changed(path) }
        let endpoint = try await endpoint()
        guard let (name, stamp) = try await remoteFile(path, endpoint), stamp.size > 0 else { throw changed(path) }
        return RemoteVideoSource(length: stamp.size) { offset, count in
            let result = try await rclone(["cat", "--offset", String(offset), "--count", String(count),
                                           "--", endpoint.file(name)], endpoint, timeLimit: 45)
            return try result.checked("rclone cat").output
        }
    }

    private func transfer(_ source: String, to destination: String, _ endpoint: Endpoint, size: Int64) async throws {
        _ = try await rclone(["copyto", "--ignore-times", "--no-check-dest", "--", source, destination], endpoint,
                             timeLimit: size < 1_048_576 ? 35 : nil)
            .checked("rclone copyto")
    }

    private func download(_ path: String, to file: URL, from endpoint: Endpoint,
                          expectedRemote: FileStamp, expectedLocal: FileStamp?) async throws -> FileStamp {
        let dir = file.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temporary = dir.appending(path: ".dimhop-partial-\(UUID())")
        defer { try? fm.removeItem(at: temporary) }
        try await transfer(endpoint.file(path), to: temporary.path, endpoint, size: expectedRemote.size)
        guard let received = try stamp(temporary), received.size == expectedRemote.size,
              try await remoteStamp(path, endpoint) == expectedRemote else { throw changed(path) }
        try Task.checkCancellation()
        // Create new files with an exclusive link. Replace existing files only after checking their stamp.
        guard try stamp(file) == expectedLocal else { throw changed(path) }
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
        let result = try await rclone(["hashsum", "sha256", "--download", "--", source], endpoint,
                                      timeLimit: nil).checked("rclone hashsum")
        guard let hash = result.text.split(separator: " ", maxSplits: 1).first,
              hash.count == 64, hash.allSatisfy(\.isHexDigit) else {
            throw DimhopError("Unable to verify file contents · \(source)")
        }
        return String(hash)
    }

    private func haveSameContents(_ file: URL, path: String, _ endpoint: Endpoint) async throws -> Bool {
        let local = try await checksum(file.path, endpoint)
        return try await checksum(endpoint.file(path), endpoint) == local
    }

    private func removeVerifiedLocalCopy(_ file: URL, path: String, local: FileStamp, remote: FileStamp,
                                         endpoint: Endpoint, record: () throws -> Void = {}) async throws -> Bool {
        guard local.size == remote.size, try await haveSameContents(file, path: path, endpoint) else { return false }
        guard try await remoteStamp(path, endpoint) == remote, try stamp(file) == local else { throw changed(path) }
        try Task.checkCancellation()
        try record()
        try fm.removeItem(at: file)
        return true
    }

    func removeLocalCopy(_ requested: String) async throws -> (path: String, stamp: FileStamp) {
        let file = try safeFile(in: profile.root.canonicalDirectory, path: requested)
        let endpoint = try await endpoint()
        guard let (path, remote) = try await remoteFile(requested, endpoint) else {
            throw DimhopError(tr("同期先のコピーを確認できません。", "Could not verify the remote copy.") + " · " + requested)
        }
        guard let local = try stamp(file) else { return (path, remote) }
        let identity = profile.identity(icloud: iCloud)
        var journal = try SyncJournal.read(at: journalFile, identity: identity)
        guard try await removeVerifiedLocalCopy(file, path: path, local: local, remote: remote, endpoint: endpoint, record: {
            // Save the verified state before removing the payload. The next scan records the missing local copy.
            journal.entries.removeValue(forKey: path)
            journal.entries[path] = .init(local: local, remote: remote)
            try journal.save(at: journalFile)
        }) else {
            throw DimhopError(tr("ローカルの内容が同期先と異なります。", "The local copy differs from the remote copy.") + " · " + path)
        }
        try? fm.removeItem(at: downloadReceipt(path))
        try? fm.removeItem(at: downloadReceipt(path, legacy: true))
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

    private func downloadReceipt(_ path: String, legacy: Bool = false) -> URL {
        let name = legacy ? path : path.decomposedStringWithCanonicalMapping
        let key = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        return receiptsDirectory.appending(path: key + ".json")
    }

    func fetch(_ path: String, now: Date = Date()) async throws -> URL {
        let file = try safeFile(in: profile.root.canonicalDirectory, path: path)
        if try stamp(file) != nil { return file }
        let endpoint = try await endpoint()
        guard let (remotePath, remote) = try await remoteFile(path, endpoint) else {
            throw DimhopError(tr("同期先にファイルがありません。", "The remote file is unavailable.") + " · " + path)
        }
        let local = try await download(remotePath, to: file, from: endpoint, expectedRemote: remote, expectedLocal: nil)
        let receipt = DownloadReceipt(identity: profile.identity(icloud: iCloud), path: remotePath, local: local, remote: remote, downloaded: now)
        let location = downloadReceipt(path)
        try fm.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(receipt).write(to: location, options: .atomic)
        return file
    }

    func relocate(_ change: RemoteRelocation) async throws {
        let root = profile.root.canonicalDirectory
        let source = try safeFile(in: root, path: change.source)
        let endpoint = try await endpoint()
        guard try await remoteStamp(change.source, endpoint) == change.expected else { throw changed(change.source) }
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
        guard target != change.source, !target.hasPrefix(change.source + "/"), !Self.ignored(target) else {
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
        try await moveRemote(change.source, to: staged, endpoint: endpoint)
        do {
            if staged != target { try await moveRemote(staged, to: target, endpoint: endpoint) }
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
            try? await moveRemote(rollback, to: change.source, endpoint: endpoint)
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
        let command = change.expected.isDirectory == true ? "purge" : "deletefile"
        do {
            _ = try await rclone([command, "--", endpoint.file(change.source)], endpoint, timeLimit: nil).checked("rclone " + command)
        } catch {
            if present, !fm.fileExists(atPath: source.path), (try? fm.moveItem(at: staged, to: source)) != nil {
                try? fm.removeItem(at: folder)
            }
            throw error
        }
        if present, (try? fm.trashItem(at: staged, resultingItemURL: nil)) != nil { try? fm.removeItem(at: folder) }
    }

    private func moveRemote(_ source: String, to target: String, endpoint: Endpoint) async throws {
        _ = try await rclone(["moveto", "--immutable", "--", endpoint.file(source), endpoint.file(target)],
                             endpoint, timeLimit: nil).checked("rclone moveto")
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

    func run(now: Date = Date(), inventory: [String: FileStamp]? = nil, protectedPaths: Set<String> = [],
             priorityPaths: Set<String> = [], uploadSelection: Set<String>? = nil,
             didList: @Sendable ([String: FileStamp]) async -> Void = { _ in },
             didTransfer: @Sendable (FileTransferProgress) async -> Void = { _ in },
             beforeUpload: @Sendable (String) async throws -> Void = { _ in },
             didUpload: @Sendable (String, FileStamp?) async -> Void = { _, _ in },
             didRead: @Sendable (String, Bool) async -> Void = { _, _ in }) async throws -> SyncOutcome {
        let identity = profile.identity(icloud: iCloud)
        let root = profile.root.canonicalDirectory
        var journal = try SyncJournal.read(at: journalFile, identity: identity)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let endpoint = try await endpoint()
        let manualUpload = uploadSelection != nil
        let remote: [String: FileStamp]
        if let inventory { remote = inventory }
        else if manualUpload { remote = [:] }
        else { remote = try await remoteFiles(endpoint); await didList(remote) }
        var outcome = SyncOutcome(remote: remote)
        let local = try localFiles(at: root, scope: uploadSelection)
        if let uploadSelection, !uploadSelection.contains(""), !uploadSelection.contains(where: { local[$0] != nil }) {
            throw DimhopError(tr("アップロードするローカル項目が見つかりません。", "The selected items are no longer available locally."))
        }
        let paths = manualUpload ? Set(local.keys) : Set(local.keys).union(outcome.remote.keys)
        try checkNameCollisions(paths.union(manualUpload ? remote.keys.filter { Self.isInScope($0, uploadSelection ?? []) } : []), root: root)
        let previousCount = journal.entries.count
        if !manualUpload { journal.entries = journal.entries.filter { paths.contains($0.key) } }
        var inventoryChanged = journal.entries.count < previousCount || (!manualUpload && inventory == nil)
        if !manualUpload && inventory == nil { journal.inventoried = now }
        let receiptNames = Set((try? fm.contentsOfDirectory(atPath: receiptsDirectory.path)) ?? [])
        for (path, localStamp) in local where !receiptNames.isEmpty && localStamp.isDirectory != true {
            let listedPath = remote.remoteSpelling(of: path)
            let locations = [downloadReceipt(listedPath), downloadReceipt(listedPath, legacy: true)]
            if let file = locations.first(where: { receiptNames.contains($0.lastPathComponent) }),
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

        let ordered = paths.sorted()
        let prioritized = Set(ordered.filter { Self.isInScope($0, priorityPaths) })
        for name in ordered.filter(prioritized.contains) + ordered.filter({ !prioritized.contains($0) }) {
            var path = outcome.remote.remoteSpelling(of: name)
            try Task.checkCancellation()
            if transfers.contains(path) {
                await didTransfer(progress)
                progress.completed += 1
            }
            let lhs = local[path]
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
            do {
                let file = try safeFile(in: root, path: path)
                if lhs?.isDirectory == true || rhs?.isDirectory == true {
                    if let lhs, let rhs, lhs.isDirectory != rhs.isDirectory {
                        throw DimhopError(tr("同じパスにファイルとフォルダがあります", "File and folder at the same path"))
                    }
                    if lhs != nil, rhs == nil, manualUpload || old?.local != lhs {
                        try await beforeUpload(path)
                        do {
                            _ = try await rclone(["mkdir", "--", endpoint.file(path)], endpoint).checked("rclone mkdir")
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
                    if localChanged && remoteChanged {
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
                        journal.entries[path] = .init(local: local, remote: updated)
                    } else if remoteChanged && !manualUpload {
                        await didRead(path, true)
                        do {
                            let updated = try await download(path, to: file, from: endpoint, expectedRemote: remote, expectedLocal: local)
                            journal.entries[path] = .init(local: updated, remote: remote, downloaded: now)
                            await didRead(path, false)
                        } catch { await didRead(path, false); throw error }
                    } else if !manualUpload, !protectedPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
                              let days = profile.keep_days, let downloaded = old?.downloaded,
                              now.timeIntervalSince(downloaded) >= max(2, Double(days) * 86_400) {
                        if try await !removeVerifiedLocalCopy(file, path: path, local: local, remote: remote, endpoint: endpoint) {
                            journal.entries[path] = try await saveConflict(path, local: local, remote: remote, endpoint: endpoint)
                        }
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
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                outcome.errors.append("\(path) · \(error.localizedDescription)")
            }
        }
        if !transfers.isEmpty { await didTransfer(progress) }
        if inventoryChanged { try journal.save(at: journalFile) }
        outcome.conflicts = journal.entries.values.filter(\.conflict).count
        return outcome
    }

    private func upload(_ path: String, file: URL, local: FileStamp, remote: FileStamp?,
                        _ endpoint: Endpoint, beforeUpload: (String) async throws -> Void,
                        didUpload: (String, FileStamp?) async -> Void) async throws -> FileStamp {
        try await beforeUpload(path)
        do {
            guard try await remoteStamp(path, endpoint) == remote, try stamp(file) == local else { throw changed(path) }
            try await transfer(file.path, to: endpoint.file(path), endpoint, size: local.size)
            guard let sent = try await remoteStamp(path, endpoint), sent.matchesCopy(of: local), try stamp(file) == local else {
                throw changed(path)
            }
            await didUpload(path, sent)
            return sent
        } catch {
            await didUpload(path, nil)
            throw error
        }
    }
}
