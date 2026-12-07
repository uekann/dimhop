import Darwin
import Foundation

/// Reserve the unallocated portion of each output on its destination volume.
/// The soft cache target never limits a user-requested transfer.
actor DownloadSpace {
    struct Volume: Sendable {
        let device: dev_t
        let available: Int64
    }
    struct Wait: Sendable {
        let volume: dev_t
        let missing: Int64
        let transfer: String?
    }
    struct Deferred: Error {
        let output: URL
        let bytes: Int64
    }
    struct YieldToDownload: Error {}
    @TaskLocal static var transfer: String?
    @TaskLocal static var holdsSyncWorker = false
    private struct Reservation {
        let volume: dev_t
        let file: URL
        let initial: Int64
        let bytes: Int64
        let creditGrowth: Bool
    }
    private var active: [UUID: Reservation] = [:]
    private var waiting: Set<UUID> = []
    private var cancelled: Set<UUID> = []
    private let inspect: @Sendable (URL) throws -> Volume
    private let retry: Duration
    var changed: @Sendable (UUID, Wait?) async -> Void

    init(retry: Duration = .seconds(2), inspect: @escaping @Sendable (URL) throws -> Volume = { try volume(at: $0) },
         changed: @escaping @Sendable (UUID, Wait?) async -> Void) {
        self.retry = retry
        self.inspect = inspect
        self.changed = changed
    }

    static func volume(at file: URL) throws -> Volume {
        let parent = file.deletingLastPathComponent()
        var fs = statfs(), info = stat()
        guard statfs(parent.path, &fs) == 0, stat(parent.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return Volume(device: info.st_dev, available: Int64(fs.f_bavail) * Int64(fs.f_bsize))
    }

    private func allocated(_ file: URL) -> Int64 {
        var info = stat()
        return lstat(file.path, &info) == 0 ? Int64(info.st_blocks) * 512 : 0
    }

    static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        return (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) ||
            (ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileWriteOutOfSpace.rawValue) ||
            ns.localizedDescription.localizedCaseInsensitiveContains("no space left on device")
    }

    func hasShortfall(for file: URL, bytes: Int64) throws -> Bool { try inspect(file).available < bytes }

    func cancelWait(_ id: UUID) {
        if waiting.contains(id) { cancelled.insert(id) }
    }

    func withSpace<T>(for file: URL, bytes: Int64, creditGrowth: Bool = true, perform: @Sendable () async throws -> T) async throws -> T {
        let id = UUID()
        var reported: Int64?
        defer { active[id] = nil; waiting.remove(id); cancelled.remove(id) }
        do {
            while true {
                try Task.checkCancellation()
                if cancelled.contains(id) { throw CancellationError() }
                let volume = try inspect(file)
                let remaining = active.values.filter { $0.volume == volume.device }.reduce(Int64(0)) { sum, reservation in
                    let written = reservation.creditGrowth ? max(0, allocated(reservation.file) - reservation.initial) : 0
                    return sum + max(0, reservation.bytes - written)
                }
                let missing = bytes - (volume.available - remaining)
                if missing <= 0 {
                    active[id] = Reservation(volume: volume.device, file: file, initial: creditGrowth ? allocated(file) : 0,
                                             bytes: bytes, creditGrowth: creditGrowth)
                    break
                }
                // A journal writer must yield its slot so the same profile can free space.
                if Self.holdsSyncWorker { throw Deferred(output: file, bytes: bytes) }
                waiting.insert(id)
                if reported != missing {
                    reported = missing
                    await changed(id, Wait(volume: volume.device, missing: missing, transfer: Self.transfer))
                }
                try await Task.sleep(for: retry)
            }
        } catch {
            if reported != nil { await changed(id, nil) }
            throw error
        }
        if reported != nil { await changed(id, nil) }
        try Task.checkCancellation()
        return try await perform()
    }
}
