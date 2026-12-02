import Foundation

/// A session is shared by the browser, sync worker and media reader of one remote.
protocol RcloneServing: Sendable {
    func job(_ method: String, _ parameters: [String: Any], timeout: TimeInterval?) async throws -> [String: Any]
    func bytes(fs: String, path: String, offset: Int64, count: Int) async throws -> Data
}

actor RcloneSession {
    typealias Configure = @Sendable (any RcloneServing) -> any RcloneServing
    private let configure: Configure
    private var pending: Task<RcloneDaemon, Error>?
    private var closed = false
    private var current: (RcloneDaemon, any RcloneServing)?
    private var rsync: (any RcloneServing)?

    init(configure: @escaping Configure = { $0 }) { self.configure = configure }

    func connectRsync(_ create: @Sendable () throws -> RsyncTransport) throws -> any RcloneServing {
        guard !closed else { throw CancellationError() }
        if let rsync { return rsync }
        let client = configure(try create())
        rsync = client
        return client
    }

    func connect(_ start: @escaping @Sendable () async throws -> RcloneDaemon) async throws -> any RcloneServing {
        guard !closed else { throw CancellationError() }
        if let (daemon, client) = current, daemon.running { return client }
        if pending == nil { pending = Task { try await start() } }
        let task = pending!
        do {
            let daemon = try await task.value
            guard !closed else { daemon.stop(); throw CancellationError() }
            if current?.0 !== daemon { current = (daemon, configure(daemon)) }
            if pending == task { pending = nil }
            return current!.1
        } catch {
            if pending == task { pending = nil }
            throw error
        }
    }
    func shutdown() async {
        closed = true
        rsync = nil
        let starting = pending
        pending = nil
        starting?.cancel()
        current?.0.stop()
        current = nil
        if let daemon = try? await starting?.value { daemon.stop() }
    }

}

final class RcloneDaemon: RcloneServing, @unchecked Sendable {
    private let process = Process()
    private let lifetime = Pipe()
    private let session: URLSession
    private let authorization: String
    private let nfsMount: URL?
    private let trace: RemoteLog
    private let startup = NSLock()
    private var address: URL?
    private var lastMessage = ""
    private static let processes = NSHashTable<Process>.weakObjects()
    private static let processLock = NSLock()

    var running: Bool { process.isRunning }

    static func stopAll() {
        let children = processLock.withLock { processes.allObjects }
        for child in children where child.isRunning { child.terminate() }
    }

    init(executable: URL, environment: [String: String], trace: RemoteLog, nfsMount: URL? = nil) throws {
        self.nfsMount = nfsMount
        self.trace = trace
        let password = UUID().uuidString + UUID().uuidString
        authorization = "Basic " + Data(("dimhop:" + password).utf8).base64EncodedString()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 12
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration)
        // The pipe closes on parent death, including a crash or SIGKILL. The shell passes
        // arguments verbatim and reaps both children when rcd or dimhop exits first.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let supervise = """
        mountpoint=$1; shift
        exec 3<&0
        "$@" </dev/null 3<&- & daemon=$!
        (IFS= read -r ignored <&3; kill "$daemon" 2>/dev/null) & watcher=$!
        exec 3<&-
        trap 'kill "$daemon" 2>/dev/null' TERM HUP INT
        wait "$daemon"; status=$?
        wait "$daemon" 2>/dev/null
        kill "$watcher" 2>/dev/null
        wait "$watcher" 2>/dev/null
        if [ -n "$mountpoint" ]; then
            { /sbin/umount "$mountpoint" || /usr/sbin/diskutil unmount "$mountpoint"; } && /bin/rmdir "$mountpoint"
        fi
        exit "$status"
        """
        process.environment = environment.merging(["RCLONE_RC_USER": "dimhop", "RCLONE_RC_PASS": password]) { _, new in new }
        process.arguments = ["-c", supervise, "dimhop-rcd", nfsMount?.path ?? "", executable.path, "rcd", "--config", "/dev/null", "--rc-addr", "127.0.0.1:0", "--rc-serve",
                             "--retries", "1", "--low-level-retries", "1", "--contimeout", "8s", "--timeout", "30s",
                             "--log-level", "INFO", "--use-json-log"]
        let diagnostics = Pipe()
        process.standardError = diagnostics
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = lifetime
        try process.run()
        Self.processLock.withLock { Self.processes.add(process) }
        let reader = diagnostics.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    self?.receive(Data(buffer[..<end]))
                    buffer.removeSubrange(...end)
                }
            }
            if !buffer.isEmpty { self?.receive(buffer) }
        }
    }

    deinit { stop() }

    private let stopLock = NSLock()
    private var stopped = false
    func stop() {
        stopLock.lock()
        defer { stopLock.unlock() }
        guard !stopped else { return }
        stopped = true
        try? lifetime.fileHandleForWriting.close()
        session.invalidateAndCancel()
        if process.isRunning { process.terminate() }
    }

    private func receive(_ data: Data) {
        let entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = entry?["msg"] as? String ?? String(decoding: data, as: UTF8.self)
        let level = (entry?["level"] as? String)?.uppercased() ?? "INFO"
        startup.withLock {
            lastMessage = message
            if message.hasPrefix("Serving remote control on "), let url = URL(string: String(message.dropFirst("Serving remote control on ".count))),
               url.scheme == "http", url.host == "127.0.0.1", url.port != nil { address = url }
        }
        // rclone's RC error record can include all request parameters. Never log its input dictionary.
        trace.write(level, operation: "rcd", messages: [message])
    }

    func ready() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while startup.withLock({ address == nil }) {
            guard running, ContinuousClock.now < deadline else {
                throw DimhopError("rclone rcd · " + startup.withLock { lastMessage.isEmpty ? "起動できませんでした" : lastMessage })
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func request(_ path: String) throws -> URLRequest {
        guard let base = startup.withLock({ address }), running,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw DimhopError("rclone rcd · 接続が終了しました") }
        components.path = "/" + path
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private func post(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        var request = try request(method)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        let (data, response) = try await session.data(for: request)
        let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw DimhopError("\(method) · " + (result["error"] as? String ?? "rclone HTTP error"))
        }
        return result
    }

    private func checkMount() throws {
        if let nfsMount, !NFSShare.isMounted(nfsMount) { stop(); throw DimhopError("NFS mount disconnected") }
    }

    static func connectionInterrupted(_ error: Error) -> Bool {
        if let code = (error as? URLError)?.code,
           [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(code) { return true }
        let message = error.localizedDescription.lowercased()
        return ["timeout", "timed out", "タイムアウト", "connection reset by peer", "no route to host", "network is unreachable"]
            .contains(where: message.contains)
    }

    func job(_ method: String, _ parameters: [String: Any], timeout: TimeInterval?) async throws -> [String: Any] {
        try Task.checkCancellation()
        try checkMount()
        if let mount = nfsMount, method == "operations/list", let path = parameters["remote"] as? String {
            try NFSShare.checkReadable(path.isEmpty ? mount : mount.appending(path: path))
        }
        // Obtain the job ID even if our caller is cancelled while rcd accepts the request.
        let accepted = try await Task { try await post(method, parameters.merging(["_async": true]) { _, n in n }) }.value
        guard let id = accepted["jobid"] as? Int else { throw DimhopError("\(method) · missing job ID") }
        let label = "rcd[\(id)] \(method)"
        let path = parameters["remote"] ?? parameters["srcRemote"] ?? parameters["srcFs"] ?? ""
        trace.write("INFO", operation: label, messages: ["start · \(path)"])
        let started = ProcessInfo.processInfo.systemUptime
        do {
            var delay = 10
            while true {
                try Task.checkCancellation()
                let status = try await post("job/status", ["jobid": id])
                if status["finished"] as? Bool == true {
                    guard status["success"] as? Bool == true else { throw DimhopError("\(method) · " + (status["error"] as? String ?? "failed")) }
                    try checkMount()
                    trace.write("INFO", operation: label, messages: ["finished"])
                    return status["output"] as? [String: Any] ?? [:]
                }
                if let timeout, ProcessInfo.processInfo.systemUptime - started > timeout {
                    throw DimhopError("\(method) · リモート操作がタイムアウトしました。")
                }
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(delay * 2, 180)
            }
        } catch {
            // Stop server-side work before the caller removes its partial file or frees its worker slot.
            _ = await Task { try? await post("job/stop", ["jobid": id]) }.value
            trace.write(Task.isCancelled ? "INFO" : "ERROR", operation: label, messages: [Task.isCancelled ? "cancelled" : error.localizedDescription])
            if Task.isCancelled { throw CancellationError() }
            // After a network interruption, reconnect instead of reusing the failed SMB session.
            if Self.connectionInterrupted(error) { _ = try? await post("fscache/clear", [:]) }
            throw error
        }
    }

    func bytes(fs: String, path: String, offset: Int64, count: Int) async throws -> Data {
        try checkMount()
        let end = offset + Int64(count) - 1
        var request = try request("[\(fs)]/" + path)
        request.timeoutInterval = 45
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(offset)-\(end)/") == true,
              data.count == count else { throw DimhopError("rclone Range · \(path) · invalid byte range") }
        trace.write("INFO", operation: "rcd Range", messages: ["\(path) · bytes \(offset)-\(end)"])
        return data
    }
}
