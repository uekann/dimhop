import Foundation

struct RemoteLog: Sendable {
    private static let lock = NSLock()
    private static let limit = 512 * 1024
    let file: URL

    init(stateDirectory: URL, profileID: String) {
        file = Self.directory(for: stateDirectory).appending(path: profileID + ".log")
    }

    static func directory(for stateDirectory: URL) -> URL {
        stateDirectory.deletingLastPathComponent().appending(path: "Logs", directoryHint: .isDirectory)
    }

    func write(_ level: String, operation: String, messages: [String]) {
        let date = Date().ISO8601Format()
        append(messages.map { "\(date) · \(level) · \(operation) · \(Self.line($0))" })
    }

    static func line(_ text: String) -> String {
        String(text.prefix(4096)).replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        Self.lock.withLock {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: file.path) {
                    guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                let end = try handle.seekToEnd()
                if end + UInt64(data.count) > Self.limit {
                    try rotate(appending: data)
                } else {
                    try handle.write(contentsOf: data)
                }
            } catch { NSLog("Dimhop sync log: %@", error.localizedDescription) }
        }
    }

    private func rotate(appending data: Data) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let keep = min(Self.limit / 2, max(0, Self.limit - data.count))
        let end = try handle.seekToEnd()
        let offset = end > UInt64(keep) ? end - UInt64(keep) : 0
        try handle.seek(toOffset: offset)
        var tail = try handle.readToEnd() ?? Data()
        tail.append(data)
        if tail.count > Self.limit { tail = Data(tail.suffix(Self.limit)) }
        if offset > 0 || data.count > Self.limit, let first = tail.firstIndex(of: 10) {
            tail.removeSubrange(...first)
        }
        try tail.write(to: file, options: .atomic)
    }
}
