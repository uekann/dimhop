import DimhopCore
import AppKit

/// The pasteboard contains an opaque batch ID. File paths and ownership of remote holding names stay in dimhop.
@MainActor final class DeletionRegister {
    struct Entry: Codable {
        let id: UUID
        let batch: UUID
        let created: Date
        let original: URL
        let directory: Bool
        var trashURL: URL?
        var remote: String?
        var remoteRoot: URL?
        var identity: String?
        var stamp: FileStamp?
        var copiedTo: URL?

        var holdingURL: URL { (remoteRoot ?? original.deletingLastPathComponent()).appending(path: Self.prefix + id.uuidString) }
        static let prefix = ".dimhop-deleted-"
    }

    static let boardType = NSPasteboard.PasteboardType("app.dimhop.deleted-batch")
    static let lifetime: TimeInterval = 24 * 60 * 60
    private let directory: URL
    private var receipts: [UUID: Entry] = [:]
    var entries: [Entry] { receipts.values.sorted { $0.created < $1.created } }
    @Published var pendingPaths: Set<String> = []
    var preparations: [UUID: Task<Void, Never>] = [:]
    var restoring: Set<UUID> = []

    init(directory: URL) {
        self.directory = directory
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "json" {
            if let entry = try? JSONDecoder().decode(Entry.self, from: Data(contentsOf: file)),
               file.deletingPathExtension().lastPathComponent == entry.id.uuidString {
                receipts[entry.id] = entry
            }
        }
    }

    // A large selection writes each small receipt once instead of rewriting all previous receipts.
    func update(_ entry: Entry) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entry).write(to: file(for: entry.id), options: .atomic)
        receipts[entry.id] = entry
    }

    func forget(_ id: UUID) throws {
        guard receipts[id] != nil else { return }
        try FileManager.default.removeItem(at: file(for: id))
        receipts[id] = nil
    }

    private func file(for id: UUID) -> URL { directory.appending(path: id.uuidString + ".json") }

    func begin(on board: NSPasteboard) -> UUID {
        let id = UUID()
        board.clearContents()
        board.setString(id.uuidString, forType: Self.boardType)
        return id
    }
}
