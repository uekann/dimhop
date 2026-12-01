import Darwin
import Foundation

enum Executable {
    static func locate(_ name: String, configured: String? = nil, bundle: Bundle = .main) throws -> URL {
        let manager = FileManager.default
        if let configured, !configured.isEmpty {
            let url = URL.local(configured)
            guard manager.isExecutableFile(atPath: url.path) else {
                throw DimhopError(tr("実行ファイルが見つかりません", "Executable not found") + " · " + url.path)
            }
            return url
        }
        if name == "rclone", bundle.bundleURL.pathExtension == "app" {
            guard let url = bundle.url(forAuxiliaryExecutable: name), manager.isExecutableFile(atPath: url.path) else {
                throw DimhopError(tr("同梱の rclone が見つかりません。dimhop.app を入れ直してください。",
                                    "Bundled rclone is missing. Reinstall dimhop.app."))
            }
            return url
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = path.split(separator: ":").map(String.init) +
            ["/opt/homebrew/bin", "/usr/local/bin", "~/.local/bin", "/usr/bin"]
        for directory in directories {
            let url = URL.local(directory).appending(path: name)
            if manager.isExecutableFile(atPath: url.path) { return url }
        }
        throw DimhopError(tr("\(name) が見つかりません。インストールするか TOML で実行パスを指定してください。",
                            "Install \(name) or set its executable path in TOML."))
    }
}

enum Subprocess {
    struct Result: Sendable {
        let status: Int32
        let output: Data
        let diagnostics: String

        var text: String {
            String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        func checked(_ command: String) throws -> Self {
            guard status == 0 else {
                let detail = diagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DimhopError(detail.isEmpty ? "\(command) · \(status)" : detail)
            }
            return self
        }
    }

    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    input: Data? = nil, timeLimit: TimeInterval? = nil,
                    onDiagnostics: (@Sendable (Data) -> Void)? = nil) async throws -> Result {
        let child = Child()
        let expiration = DispatchWorkItem { child.expire() }
        if let timeLimit { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeLimit, execute: expiration) }
        defer { expiration.cancel() }
        return try await withTaskCancellationHandler {
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Swift.Result {
                        try child.run(executable, arguments, environment: environment, input: input,
                                      onDiagnostics: onDiagnostics)
                    })
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            child.cancel()
        }
    }

    private final class DiagnosticsTail: @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.dimhop.process.diagnostics", qos: .utility)
        private let handle: FileHandle
        private let timer: DispatchSourceTimer
        private let deliver: @Sendable (Data) -> Void
        private var pending = Data()

        init(file: URL, deliver: @escaping @Sendable (Data) -> Void) throws {
            handle = try FileHandle(forReadingFrom: file)
            self.deliver = deliver
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.drain() }
            timer.resume()
        }

        private func drain() {
            while let chunk = try? handle.read(upToCount: 16 * 1024), !chunk.isEmpty {
                pending.append(chunk)
                guard let end = pending.lastIndex(of: 10) else { continue }
                deliver(pending.prefix(through: end))
                pending.removeSubrange(...end)
            }
        }

        func finish() {
            timer.cancel()
            queue.sync {
                drain()
                if !pending.isEmpty { deliver(pending) }
                try? handle.close()
            }
        }
    }

    private final class Child: @unchecked Sendable {
        private let lock = NSLock()
        private var process: pid_t?
        private var cancelled = false
        private var expired = false

        func cancel() {
            let running = lock.withLock { () -> pid_t? in
                cancelled = true
                if let process { Darwin.kill(process, SIGTERM) }
                return process
            }
            guard let running else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in
                lock.withLock {
                    // A command can inherit an ignored signal. Do not let it hold up the next operation.
                    if process == running { Darwin.kill(running, SIGKILL) }
                }
            }
        }

        func expire() {
            lock.withLock {
                expired = true
                if let process { Darwin.kill(process, SIGKILL) }
            }
        }

        func run(_ executable: URL, _ arguments: [String], environment: [String: String]?,
                 input: Data?, onDiagnostics: (@Sendable (Data) -> Void)?) throws -> Result {
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appending(path: "dimhop-process-\(UUID())")
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: work) }
            let output = work.appending(path: "stdout")
            let diagnostics = work.appending(path: "stderr")
            try Data().write(to: output)
            try Data().write(to: diagnostics)
            let tail = onDiagnostics.flatMap { try? DiagnosticsTail(file: diagnostics, deliver: $0) }
            defer { tail?.finish() }
            let stdout = try FileHandle(forWritingTo: output)
            let stderr = try FileHandle(forWritingTo: diagnostics)
            defer {
                try? stdout.close()
                try? stderr.close()
            }

            let pipe = input.map { _ in Pipe() }
            if let pipe, fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }

            var actions: posix_spawn_file_actions_t?
            try Self.check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try Self.check(posix_spawn_file_actions_adddup2(&actions, stdout.fileDescriptor, STDOUT_FILENO))
            try Self.check(posix_spawn_file_actions_adddup2(&actions, stderr.fileDescriptor, STDERR_FILENO))
            if let pipe {
                try Self.check(posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForReading.fileDescriptor, STDIN_FILENO))
            } else {
                try Self.check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
            }
            var attributes: posix_spawnattr_t?
            try Self.check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            try Self.check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))

            // Foundation's Process normalizes arguments to the local filesystem's Unicode spelling.
            // A remote path must arrive as the original UTF-8 bytes returned by its server.
            var argv = try Self.cStrings([executable.path] + arguments)
            defer { argv.forEach { free($0) } }
            var envp = try Self.cStrings((environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" })
            defer { envp.forEach { free($0) } }
            let pid = try lock.withLock {
                if cancelled { throw CancellationError() }
                if expired { throw Self.timeout }
                var pid: pid_t = 0
                let code = executable.withUnsafeFileSystemRepresentation { path in
                    posix_spawn(&pid, path, &actions, &attributes, &argv, &envp)
                }
                try Self.check(code)
                process = pid
                return pid
            }

            if let pipe, let input {
                try? pipe.fileHandleForReading.close()
                // Credentials are written through the pipe and never go to disk or argv.
                try? pipe.fileHandleForWriting.write(contentsOf: input)
                try? pipe.fileHandleForWriting.close()
            }
            var status = siginfo_t()
            var waited: Int32
            repeat { waited = waitid(P_PID, id_t(pid), &status, WEXITED | WNOWAIT) } while waited == -1 && errno == EINTR
            let waitError = waited == -1 ? errno : 0
            let timedOut = lock.withLock {
                // Reap under the same lock as signaling so a reused PID cannot be targeted.
                if waited == 0 {
                    while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
                }
                process = nil
                return expired
            }
            if timedOut { throw Self.timeout }
            try Self.check(waitError)
            return Result(status: status.si_status,
                          output: try Data(contentsOf: output),
                          diagnostics: String(decoding: try Data(contentsOf: diagnostics), as: UTF8.self))
        }

        private static func cStrings(_ strings: [String]) throws -> [UnsafeMutablePointer<CChar>?] {
            guard strings.allSatisfy({ !$0.utf8.contains(0) }) else { throw POSIXError(.EINVAL) }
            let result = strings.map { value in value.utf8CString.withUnsafeBufferPointer { strdup($0.baseAddress!) } }
            guard result.allSatisfy({ $0 != nil }) else {
                result.forEach { free($0) }
                throw POSIXError(.ENOMEM)
            }
            return result + [nil]
        }

        private static func check(_ code: Int32) throws {
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }

        private static let timeout = DimhopError(tr("リモート操作がタイムアウトしました。", "The remote operation timed out."))
    }
}
