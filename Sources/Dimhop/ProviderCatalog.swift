import Foundation
import ProviderBridge

/// SFTP/SMB listings expose paths. Finder needs an identifier that survives an in-app or Finder rename.
struct ProviderCatalog: Codable, Equatable {
    typealias Entry = ProviderBridge.Entry
    var identity: String
    private var records: [String: Entry] = [:]
    private var enumerated: Set<String>?

    init(identity: String) { self.identity = identity }

    func path(for id: String) throws -> String {
        if id == ProviderBridge.rootID { return "" }
        guard let pair = records.first(where: { $0.value.id == id }) else { throw ProviderBridge.Failure.missing }
        return pair.key
    }

    func entry(_ id: String, title: String) throws -> Entry {
        if id == ProviderBridge.rootID {
            return Entry(id: id, parent: id, name: title, directory: true, size: 0, modified: .distantPast)
        }
        guard let entry = records[try path(for: id)] else { throw ProviderBridge.Failure.missing }
        return entry
    }

    mutating func observe(_ path: String, stamp: FileStamp) -> Entry {
        let parts = path.split(separator: "/")
        let parent = parts.dropLast().joined(separator: "/")
        let parentID = parent.isEmpty ? ProviderBridge.rootID : (records[parent] ?? observe(parent, stamp: .folder)).id
        let entry = Entry(id: records[path]?.id ?? UUID().uuidString, parent: parentID, name: String(parts.last!),
                          directory: stamp.isDirectory == true, size: stamp.size, modified: stamp.date)
        if records[path] != entry { records[path] = entry }
        return entry
    }

    mutating func apply(_ files: [String: FileStamp], in folder: String?, complete: Bool) -> [Entry] {
        if let folder {
            if enumerated == nil { enumerated = [] }
            enumerated?.insert(folder)
        }
        let prefix = folder.map { $0.isEmpty ? "" : $0 + "/" }
        if complete {
            let missing = records.keys.filter { path in
                let isChild = prefix.map { path.hasPrefix($0) && !path.dropFirst($0.count).contains("/") } ?? true
                return isChild && files[path] == nil
            }
            for path in missing { remove(path) }
        }
        return files.sorted { $0.key < $1.key }.map { observe($0.key, stamp: $0.value) }
    }

    /// Finder's working set tracks browsed directories. A recursive NAS inventory can contain millions of unrelated entries.
    mutating func workingSet(_ files: [String: FileStamp], complete: Bool) -> [Entry] {
        let folders = enumerated ?? []
        let visible = files.filter { path, _ in
            if records[path] != nil { return true }
            let parent = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            return folders.contains(parent)
        }
        if complete {
            // Prune in one pass, even when a large directory disappeared between enumerations.
            records = records.filter { files[$0.key] != nil }
            enumerated = enumerated?.filter { $0.isEmpty || files[$0]?.isDirectory == true }
        }
        return apply(visible, in: nil, complete: false)
    }

    mutating func move(_ source: String, to target: String) {
        let affected = records.filter { $0.key == source || $0.key.hasPrefix(source + "/") }.sorted { $0.key.count < $1.key.count }
        let movedDirectories = (enumerated ?? []).filter { $0 == source || $0.hasPrefix(source + "/") }
        remove(source)
        for path in movedDirectories { enumerated?.insert(target + path.dropFirst(source.count)) }
        for (old, entry) in affected {
            let path = target + old.dropFirst(source.count)
            records[path] = entry
            _ = observe(path, stamp: FileStamp(size: entry.size, date: entry.modified, isDirectory: entry.directory))
        }
    }

    mutating func remove(_ path: String) {
        records = records.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
        enumerated = enumerated?.filter { $0 != path && !$0.hasPrefix(path + "/") }
    }

    static func read(_ file: URL, identity: String) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self(identity: identity) }
        let catalog = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        return catalog.identity == identity ? catalog : Self(identity: identity)
    }

    func save(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
