import DimhopCore
import Foundation
import ProviderBridge

/// SFTP/SMB listings expose paths. Finder needs an identifier that survives an in-app or Finder rename.
struct ProviderCatalog: Codable, Equatable {
    typealias Entry = ProviderBridge.Entry
    var identity: String
    private var records: [String: Entry] = [:]
    private var enumerated: Set<String>?
    private(set) var reset: ProviderBridge.CatalogReset?

    init(identity: String) { self.identity = identity }

    func path(for id: String) throws -> String {
        if id == ProviderBridge.rootID { return "" }
        guard let pair = records.first(where: { $0.value.id == id }) else { throw ProviderBridge.Failure.missing }
        return pair.key
    }

    func files(matching versions: [String: Data]) -> [String: FileStamp] {
        guard !versions.isEmpty else { return [:] }
        return records.compactMapValues { entry in
            guard !entry.directory, versions[entry.id] == entry.contentVersion else { return nil }
            return FileStamp(size: entry.size, date: entry.modified)
        }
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
            remove(Set(missing))
        }
        return files.sorted { $0.key < $1.key }.map { observe($0.key, stamp: $0.value) }
    }

    /// macOS can ask for the working set before it ever enumerates the root.
    /// Include root children and browsed branches without exporting the whole NAS.
    mutating func workingSet(_ files: [String: FileStamp], complete: Bool, folderIsListed: (String) -> Bool = { _ in false }) -> [Entry] {
        func parent(_ path: String) -> String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "" }
        if complete {
            records = records.filter { files[$0.key] != nil }
            enumerated = enumerated?.filter { $0.isEmpty || files[$0]?.isDirectory == true }
        } else {
            // A partial inventory can't establish that an item in an unlisted folder was deleted.
            let missing = records.keys.filter { files[$0] == nil && folderIsListed(parent($0)) }
            remove(Set(missing))
        }
        let folders = (enumerated ?? []).union([""])
        for (path, stamp) in files where records[path] != nil || folders.contains(parent(path)) {
            _ = observe(path, stamp: stamp)
        }
        // A working-set batch can introduce a parent and its children together.
        return records.sorted { $0.key < $1.key }.map(\.value)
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

    mutating func remove(_ path: String) { remove([path]) }

    private mutating func remove(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        func retained(_ path: String) -> Bool {
            var ancestor = path[...]
            while !paths.contains(String(ancestor)) {
                guard let slash = ancestor.lastIndex(of: "/") else { return true }
                ancestor = ancestor[..<slash]
            }
            return false
        }
        records = records.filter { retained($0.key) }
        enumerated = enumerated?.filter(retained)
    }

    mutating func acknowledgeReset(_ id: UUID?) {
        if let id, reset?.id == id { reset = nil }
    }

    func changedFolderIDs(since previous: Self) -> Set<String> {
        let browsed = Set((enumerated ?? []).compactMap { records[$0]?.id })
        guard !browsed.isEmpty else { return [] }
        var parents = Set<String>()
        for (path, entry) in records where previous.records[path] != entry && browsed.contains(entry.parent) { parents.insert(entry.parent) }
        for (path, entry) in previous.records where records[path] == nil && browsed.contains(entry.parent) { parents.insert(entry.parent) }
        return parents
    }

    static func read(_ file: URL, identity: String) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self(identity: identity) }
        let catalog = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        if catalog.identity == identity { return catalog }
        var current = Self(identity: identity)
        // Finder can still have placeholders from the old endpoint even with an empty working-set anchor.
        let removed = Set(catalog.records.values.map(\.id)).union(catalog.reset?.removed ?? [])
        if !removed.isEmpty { current.reset = .init(removed: removed.sorted()) }
        try current.save(file)
        return current
    }

    func save(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
