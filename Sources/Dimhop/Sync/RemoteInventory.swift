import DimhopCore
import Foundation

/// Directory observations have their own lifetime. Upload receipts and cache eviction
/// describe file contents and cannot tell us whether a remote-only sibling exists.
struct RemoteInventory: Codable, Sendable {
    let identity: String
    let files: [String: FileStamp]
    let directories: [String: Date]
    let trees: [String: Date]

    private static let io = DispatchQueue(label: "app.dimhop.directory-index", qos: .utility)

    static func parent(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    static func finishPendingWrites() { io.sync {} }

    static func read(_ url: URL, identity: String) -> Self? {
        io.sync {
            guard let data = try? Data(contentsOf: url), let index = try? JSONDecoder().decode(Self.self, from: data),
                  index.identity == identity else { return nil }
            return index
        }
    }

    func save(_ url: URL) {
        Self.io.async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(self).write(to: url, options: .atomic)
            } catch { NSLog("dimhop directory index: %@", error.localizedDescription) }
        }
    }
}
