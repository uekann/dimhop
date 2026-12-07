import DimhopCore
import Foundation

/// User activity is separate from the download date used by keep_minutes.
@MainActor
final class CachePolicy {
    private struct Use: Codable, Sendable {
        var lastUsed: Date?
        var protectedUntil: Date?
        var pinned = false
    }
    private struct State: Codable, Sendable {
        var files: [String: [String: Use]] = [:]
        var pausedSeconds: TimeInterval = 0
    }

    static let grace: TimeInterval = 3600
    private let file: URL
    private let writer = DispatchQueue(label: "app.dimhop.cache-usage", qos: .utility)
    private var state = State()
    private var loadError: Error?
    var protectionKnown: Bool { loadError == nil }
    private var saveTask: Task<Void, Never>?
    private var hasChanges = false
    private var foreground = 0
    private var started: Date?

    init(directory: URL) {
        file = directory.appending(path: "CacheUsage.json")
        do { state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { }
        catch {
            loadError = error
            NSLog("dimhop cache usage: %@", error.localizedDescription)
        }
    }

    func lastUse(_ path: String, identity: String, installed: Date) -> Date {
        max(installed, state.files[identity]?[path]?.lastUsed ?? .distantPast)
    }

    func isPinned(_ path: String, identity: String) -> Bool { state.files[identity]?[path]?.pinned == true }

    func pinnedPaths(identity: String) -> [String] {
        state.files[identity]?.compactMap { $0.value.pinned ? $0.key : nil } ?? []
    }

    // One clock for all deadlines, even across overlapping transfers and application restarts.
    private func graceClock(at now: Date) -> Date { (started ?? now).addingTimeInterval(-state.pausedSeconds) }

    func isRecent(_ path: String, identity: String, installed: Date, now: Date) -> Bool {
        installed.addingTimeInterval(Self.grace) > (started ?? now) ||
            (state.files[identity]?[path]?.protectedUntil ?? .distantPast) > graceClock(at: now)
    }

    func used(_ path: String, identity: String, now: Date = .now) {
        state.files[identity, default: [:]][path, default: Use()].lastUsed = now
        let deadline = graceClock(at: now).addingTimeInterval(Self.grace)
        state.files[identity]?[path]?.protectedUntil = deadline
        scheduleSave()
    }

    func beginForeground(now: Date = .now) {
        if foreground == 0 { started = now }
        foreground += 1
    }

    func duringForegroundRead<T>(_ read: @Sendable () async throws -> T) async rethrows -> T {
        beginForeground()
        defer { endForeground() }
        return try await read()
    }

    func endForeground(now: Date = .now) {
        foreground -= 1
        guard foreground == 0, let start = started else { return }
        started = nil
        state.pausedSeconds += max(0, now.timeIntervalSince(start))
        if !state.files.isEmpty { scheduleSave() }
    }

    func setPinned(_ pinned: Bool, paths: [String], identity: String) throws {
        let original = state.files[identity]
        for path in paths { state.files[identity, default: [:]][path, default: Use()].pinned = pinned }
        do { try save() } catch { state.files[identity] = original; throw error }
    }

    func relocate(_ source: String, to destination: String?, identity: String) {
        guard let files = state.files[identity] else { return }
        for (path, use) in files where path == source || path.hasPrefix(source + "/") {
            state.files[identity]?[path] = nil
            if let destination { state.files[identity]?[destination + path.dropFirst(source.count)] = use }
        }
        scheduleSave()
    }

    func keepIdentities(_ identities: Set<String>) {
        let removed = state.files.keys.filter { !identities.contains($0) }
        for id in removed { state.files[id] = nil }
        if !removed.isEmpty { scheduleSave() }
    }

    func forgetEvicted(_ paths: Dictionary<String, FileStamp>.Keys, identity: String) {
        var changed = false
        for path in paths where !isPinned(path, identity: identity) && state.files[identity]?[path] != nil {
            state.files[identity]?[path] = nil
            changed = true
        }
        if changed { scheduleSave() }
    }

    private func scheduleSave() {
        hasChanges = true
        guard protectionKnown, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            while hasChanges {
                hasChanges = false
                let snapshot = snapshotForDisk()
                let destination = file
                await withCheckedContinuation { continuation in
                    self.writer.async {
                        do { try Self.write(snapshot, to: destination) }
                        catch { NSLog("dimhop cache usage: %@", error.localizedDescription) }
                        continuation.resume()
                    }
                }
                if hasChanges { try? await Task.sleep(for: .milliseconds(250)) }
            }
            saveTask = nil
        }
    }

    private func snapshotForDisk() -> State {
        var snapshot = state
        if let started { snapshot.pausedSeconds += max(0, Date().timeIntervalSince(started)) }
        return snapshot
    }

    private nonisolated static func write(_ snapshot: State, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
    }

    func save() throws {
        if let loadError { throw loadError }
        let snapshot = snapshotForDisk()
        try writer.sync { try Self.write(snapshot, to: file) }
        hasChanges = false
    }
}
