import CryptoKit
import Darwin
import Foundation

/// The rsync daemon protocol has no server-side rename or byte-range read.
struct RsyncTransport: RcloneServing {
    static let prefix = "dimhop:"
    let remote: Configuration.Remote
    let password: String?
    let log: RemoteLog
    private var fm: FileManager { .default }
    private var base: String {
        let host = remote.host ?? ""
        let address = host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host
        let module = remote.remote_path.split(separator: "/").first.map(String.init) ?? ""
        let account = remote.user.map { $0 + "@" } ?? ""
        return "rsync://" + account + address + ":" + String(remote.port ?? remote.defaultPort) + "/" + module + "/"
    }
    private var subdirectory: String { remote.remote_path.split(separator: "/").dropFirst().joined(separator: "/") }
    private func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : (b.isEmpty ? a : a + "/" + b) }

    private func execute(_ args: [String], timeout: TimeInterval?) async throws -> String {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("RSYNC_") }
        env["LC_ALL"] = "C"
        env["TZ"] = "UTC"
        env["RSYNC_PASSWORD"] = password
        let command = ["--timeout=30", "-8"] + args
        let result = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/rsync"), command, environment: env, timeLimit: timeout)
        guard let output = String(data: try result.checked("rsync").output, encoding: .utf8) else {
            throw DimhopError("Invalid UTF-8 in rsync output")
        }
        return output
    }

    private func temporaryDirectory() throws -> URL {
        let dir = fm.temporaryDirectory.appending(component: "dimhop-rsync-" + UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// All remote source and destination arguments address the module root. Only anchored
    /// filters select filenames, so a literal wildcard can never expand into sibling files.
    private func filters(_ path: String, children: Bool = false, recursive: Bool = false) -> [String] {
        var rules: [String] = []
        var prefix = ""
        for component in path.split(separator: "/") {
            let literal = component.map { char in
                if char == "\\" { return #"[\\]"# }
                return "*?[".contains(char) ? "\\" + String(char) : String(char)
            }.joined()
            prefix += "/" + literal
            rules.append("--include=" + prefix)
        }
        if children { rules.append("--include=" + prefix + (recursive ? "/**" : "/*")) }
        return rules + ["--exclude=*"]
    }

    private struct Entry {
        let path: String
        let size: Int64
        let date: String
        let directory: Bool
        var json: [String: Any] { ["Path": path, "Size": size, "ModTime": date, "IsDir": directory] }
    }

    // rsync writes a control byte as \#ooo, and escapes a literal backslash before #ooo.
    private func decodeName(_ name: Substring) throws -> String {
        let bytes = Array(name.utf8)
        var decoded: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if i + 4 < bytes.count, bytes[i] == 92, bytes[i + 1] == 35,
               let value = UInt8(String(decoding: bytes[(i + 2)...(i + 4)], as: UTF8.self), radix: 8),
               bytes[(i + 2)...(i + 4)].allSatisfy({ (48...55).contains($0) }) {
                decoded.append(value)
                i += 5
            } else {
                decoded.append(bytes[i])
                i += 1
            }
        }
        guard let value = String(bytes: decoded, encoding: .utf8) else { throw DimhopError("Invalid UTF-8 in rsync filename") }
        return value
    }

    private func entries(_ path: String, children: Bool, recursive: Bool = false, timeout: TimeInterval?) async throws -> [Entry] {
        let dir = try temporaryDirectory()
        defer { try? fm.removeItem(at: dir) }
        // A per-request delimiter preserves whitespace and embedded newlines in names.
        let marker = UUID().uuidString
        let full = join(subdirectory, path)
        let output = try await execute(["-rnt", "--out-format=" + marker + "%i\t%l\t%M\t%n" + marker]
            + filters(full, children: children, recursive: recursive) + ["--", base, dir.path + "/"], timeout: timeout)
        let records = output.components(separatedBy: marker)
        guard !records.count.isMultiple(of: 2) else { throw DimhopError("Invalid rsync file list") }
        var result: [Entry] = []
        var hasFolder = full.isEmpty
        for index in stride(from: 1, to: records.count, by: 2) {
            let fields = records[index].split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, let type = fields[0].dropFirst().first, let size = Int64(fields[1]) else {
                throw DimhopError("Invalid rsync file metadata")
            }
            guard type == "d" || type == "f" else { continue }
            var name = try decodeName(fields[3])
            if name.hasSuffix("/") { name.removeLast() }
            if name == "." { continue }
            guard SyncEngine.validRelative(name) else { throw DimhopError("Invalid rsync path") }
            if name == full && type == "d" { hasFolder = true }
            if children {
                let prefix = full.isEmpty ? "" : full + "/"
                guard name.hasPrefix(prefix), name != full,
                      recursive || !name.dropFirst(prefix.count).contains("/") else { continue }
            } else if name != full { continue }
            if !subdirectory.isEmpty { name = String(name.dropFirst(subdirectory.count + 1)) }
            let time = fields[2].split(separator: "-", maxSplits: 1)
            guard time.count == 2 else { throw DimhopError("Invalid rsync modification time") }
            let date = time[0].replacingOccurrences(of: "/", with: "-") + "T" + time[1] + "Z"
            result.append(Entry(path: name, size: size, date: date, directory: type == "d"))
        }
        if children && !hasFolder { throw CocoaError(.fileNoSuchFile) }
        return result
    }

    private func download(_ path: String, into stage: URL, tree: Bool = false, timeout: TimeInterval?) async throws -> URL {
        let full = join(subdirectory, path)
        _ = try await execute(["-rt"] + filters(full, children: tree, recursive: tree) + ["--", base, stage.path + "/"], timeout: timeout)
        let file = stage.appending(path: full)
        guard fm.fileExists(atPath: file.path) else { throw CocoaError(.fileNoSuchFile) }
        return file
    }

    private func upload(_ source: URL?, to path: String, exclusive: Bool = false, timeout: TimeInterval?) async throws {
        let dir = try temporaryDirectory()
        defer { try? fm.removeItem(at: dir) }
        let full = join(subdirectory, path)
        let target = dir.appending(path: full)
        let components = full.split(separator: "/")
        try stageDirectories(source == nil ? components[...] : components.dropLast(), in: dir)
        if let source {
            let directory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            if directory || Darwin.link(source.path, target.path) != 0 {
                _ = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/rsync"),
                    ["-rt", "--", source.path + (directory ? "/" : ""), target.path], timeLimit: timeout).checked("rsync")
            }
        }
        _ = try await execute(["-rt", "--omit-dir-times", exclusive ? "--ignore-existing" : "--ignore-times", "--", dir.path + "/", base], timeout: timeout)
    }

    // Foundation filesystem APIs may decompose names. The staging tree must spell each
    // ancestor exactly as the remote does, especially for rsync's receiver-side delete.
    private func stageDirectories(_ components: ArraySlice<Substring>, in root: URL) throws {
        var path = root.path
        for component in components {
            path += "/" + component
            guard mkdir(path, 0o777) == 0 || errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private func removeOne(_ path: String, timeout: TimeInterval?) async throws {
        let dir = try temporaryDirectory()
        defer { try? fm.removeItem(at: dir) }
        let full = join(subdirectory, path)
        try stageDirectories(full.split(separator: "/").dropLast(), in: dir)
        _ = try await execute(["-rd", "--delete", "--max-delete=1"] + filters(full) + ["--", dir.path + "/", base], timeout: timeout)
        guard try await entries(path, children: false, timeout: timeout).isEmpty else { throw CocoaError(.fileWriteUnknown) }
    }

    private func remove(_ path: String, tree: Bool, timeout: TimeInterval?) async throws {
        if tree {
            let children = try await entries(path, children: true, recursive: true, timeout: timeout)
            for child in children.sorted(by: { $0.path.count > $1.path.count }) { try await removeOne(child.path, timeout: timeout) }
        }
        try await removeOne(path, timeout: timeout)
    }

    private func hash(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func move(_ source: String, to target: String, tree: Bool, timeout: TimeInterval?) async throws {
        guard try await entries(target, children: false, timeout: timeout).isEmpty else { throw CocoaError(.fileWriteFileExists) }
        let dir = try temporaryDirectory()
        defer { try? fm.removeItem(at: dir) }
        let copy = try await download(source, into: dir, tree: tree, timeout: timeout)
        try await upload(copy, to: target, exclusive: true, timeout: timeout)
        // Compare the two published trees to the snapshot before removing any original.
        let original = tree ? try await entries(source, children: true, recursive: true, timeout: timeout) : []
        let verify = try temporaryDirectory()
        defer { try? fm.removeItem(at: verify) }
        let destination = try await download(target, into: verify, tree: tree, timeout: timeout)
        guard fm.contentsEqual(atPath: copy.path, andPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        let check = try temporaryDirectory()
        defer { try? fm.removeItem(at: check) }
        let latest = try await download(source, into: check, tree: tree, timeout: timeout)
        guard fm.contentsEqual(atPath: copy.path, andPath: latest.path) else { throw DimhopError("rsync source changed") }
        for item in original.sorted(by: { $0.path.count > $1.path.count }) { try await removeOne(item.path, timeout: timeout) }
        try await removeOne(source, timeout: timeout)
    }

    func job(_ method: String, _ params: [String: Any], timeout: TimeInterval?) async throws -> [String: Any] {
        func string(_ key: String) throws -> String {
            guard let s = params[key] as? String else { throw DimhopError("Missing rsync parameter " + key) }
            return s
        }
        func relative(_ path: String) throws -> String {
            guard SyncEngine.validRelative(path) else { throw DimhopError("Invalid rsync item") }
            return path
        }
        let path = params["remote"] as? String ?? ""
        if !path.isEmpty { _ = try relative(path) }
        let operation = "rsync " + method
        let subject = params["remote"] ?? params["dstRemote"] ?? params["srcFs"] ?? ""
        log.write("INFO", operation: operation, messages: ["start · \(subject)"])
        var succeeded = true
        defer { if succeeded { log.write("INFO", operation: operation, messages: ["finished"]) } }
        do {
            switch method {
            case "operations/list":
                let recursive = (params["opt"] as? [String: Bool])?["recurse"] == true
                return ["list": try await entries(path, children: true, recursive: recursive, timeout: timeout).map(\.json)]
            case "operations/stat":
                let item = try await entries(try relative(path), children: false, timeout: timeout).first
                return ["item": item.map { $0.json as Any } ?? NSNull()]
            case "operations/copyfile":
                let source = try relative(string("srcRemote")), target = try relative(string("dstRemote"))
                if try string("dstFs") == Self.prefix {
                    try await upload(URL(fileURLWithPath: try string("srcFs")).appending(path: source), to: target, timeout: timeout)
                } else {
                    let dir = try temporaryDirectory()
                    defer { try? fm.removeItem(at: dir) }
                    let file = try await download(source, into: dir, timeout: timeout)
                    try fm.copyItem(at: file, to: URL(fileURLWithPath: try string("dstFs")).appending(path: target))
                }
            case "operations/mkdir": try await upload(nil, to: relative(path), timeout: timeout)
            case "operations/rmdir", "operations/deletefile", "operations/purge":
                try await remove(relative(path), tree: method == "operations/purge", timeout: timeout)
            case "operations/movefile":
                try await move(relative(string("srcRemote")), to: relative(string("dstRemote")), tree: false, timeout: timeout)
            case "sync/move":
                try await move(relative(String(string("srcFs").dropFirst(Self.prefix.count))),
                               to: relative(String(string("dstFs").dropFirst(Self.prefix.count))), tree: true, timeout: timeout)
            case "sync/copy":
                let folder = try relative(String(string("srcFs").dropFirst(Self.prefix.count)))
                let stage = try temporaryDirectory()
                defer { try? fm.removeItem(at: stage) }
                let copy = try await download(folder, into: stage, tree: true, timeout: timeout)
                let destination = try string("dstFs")
                _ = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/rsync"),
                    ["-rt", "--ignore-existing", "--", copy.path + "/", destination + "/"], timeLimit: timeout).checked("rsync")
            case "operations/hashsum":
                let fs = try string("fs")
                let dir = try temporaryDirectory()
                defer { try? fm.removeItem(at: dir) }
                let file = fs.hasPrefix(Self.prefix) ? try await download(relative(String(fs.dropFirst(Self.prefix.count))), into: dir, timeout: timeout) : URL(fileURLWithPath: fs)
                return ["hashsum": [try hash(file) + "  file"]]
            default: throw DimhopError("Unsupported rsync operation " + method)
            }
            return [:]
        } catch {
            succeeded = false
            log.write(Task.isCancelled ? "INFO" : "ERROR", operation: operation, messages: [error.localizedDescription])
            throw error
        }
    }

    func bytes(fs: String, path: String, offset: Int64, count: Int) async throws -> Data {
        guard SyncEngine.validRelative(path), offset >= 0, count >= 0 else { throw CocoaError(.fileReadInvalidFileName) }
        let dir = try temporaryDirectory()
        defer { try? fm.removeItem(at: dir) }
        let file = try await download(path, into: dir, timeout: nil)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let bytes = try handle.read(upToCount: count) ?? Data()
        guard bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }
}
