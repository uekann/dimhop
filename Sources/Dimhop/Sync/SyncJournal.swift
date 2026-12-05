import DimhopCore
import Foundation

struct SyncJournal: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var local: FileStamp?
        var remote: FileStamp?
        var downloaded: Date?
        var locallyEvicted: Bool?
        var conflict = false
    }

    let identity: String
    var entries: [String: Entry] = [:]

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
    var residencyChanges: [String: Bool] = [:]
    var conflicts = 0
    var errors: [String] = []
    var connectionInterrupted = false
    var retryUploads: Set<String> = []
}

struct RemoteRelocation: Sendable {
    let source: String
    let destination: String?
    let expected: FileStamp
    var copiedTo: URL?
    var holdingPath: String?
}
