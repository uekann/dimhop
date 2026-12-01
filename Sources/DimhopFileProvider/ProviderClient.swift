import AppKit
import FileProvider
import ProviderBridge

final class ProviderClient: @unchecked Sendable {
    let domain: NSFileProviderDomain
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var invalid = false

    let channel: ProviderChannel
    init(domain: NSFileProviderDomain, channel: ProviderChannel) { self.domain = domain; self.channel = channel }
    var id: String { domain.identifier.rawValue }

    func run<T>(_ body: @escaping () async throws -> T, completion: @escaping (Result<T, Error>) -> Void) -> Progress {
        let token = UUID()
        let progress = Progress(totalUnitCount: 1)
        lock.lock()
        let task = Task {
            do {
                try Task.checkCancellation()
                let value = try await body()
                try Task.checkCancellation()
                progress.completedUnitCount = 1
                completion(.success(value))
            } catch { completion(.failure(Self.mapped(error))) }
            _ = lock.withLock { tasks.removeValue(forKey: token) }
        }
        tasks[token] = task
        if invalid { task.cancel() }
        lock.unlock()
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func invalidate() {
        lock.withLock {
            invalid = true
            for task in tasks.values { task.cancel() }
        }
    }

    static func mapped(_ error: Error) -> Error {
        if error is CancellationError { return CocoaError(.userCancelled) }
        guard let failure = error as? ProviderBridge.Failure else { return error }
        let code: NSFileProviderError.Code
        switch failure {
        case .unavailable: code = .serverUnreachable
        case .missing: code = .noSuchItem
        case .collision: code = .filenameCollision
        case .changed: code = .versionNoLongerAvailable
        case .unsupported: code = .cannotSynchronize
        case .expired: code = .syncAnchorExpired
        }
        return NSFileProviderError(code)
    }

    func send(_ request: ProviderBridge.Request, input: URL? = nil, output: URL? = nil) async throws -> [ProviderBridge.Entry] {
        let connection = try await channel.backend()
        let token = UUID()
        let inputHandle = try input.map(FileHandle.init(forReadingFrom:))
        defer { try? inputHandle?.close() }
        let outputHandle = try output.map { url in
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return try FileHandle(forWritingTo: url)
        }
        defer { try? outputHandle?.close() }
        let payload = try JSONEncoder().encode(request)
        let response: Data = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let proxy = connection.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
                guard let backend = proxy as? ProviderBackend else { continuation.resume(throwing: ProviderBridge.Failure.unavailable); return }
                backend.perform(token, request: payload, input: inputHandle, output: outputHandle) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            (connection.remoteObjectProxyWithErrorHandler { _ in } as? ProviderBackend)?.cancel(token)
        }
        try Task.checkCancellation()
        let reply = try JSONDecoder().decode(ProviderBridge.Reply.self, from: response)
        if let failure = reply.failure { throw failure }
        return reply.entries
    }
}

extension NSFileProviderItemIdentifier {
    var wire: String {
        if self == .rootContainer { return ProviderBridge.rootID }
        if self == .workingSet { return ProviderBridge.workingSetID }
        return rawValue
    }
    init(wire: String) { self = wire == ProviderBridge.rootID ? .rootContainer : .init(rawValue: wire) }
}
