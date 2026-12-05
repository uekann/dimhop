import Foundation

extension RcloneDaemon {
    static func connect(profile: Configuration.Remote, executable: URL, stateDirectory: URL,
                        lookupPassword: @Sendable (Configuration.Remote) throws -> String?) async throws -> RcloneDaemon {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("RCLONE_") }
        environment["COPYFILE_DISABLE"] = "1"
        let stem = "RCLONE_CONFIG_DIMHOP_"
        environment[stem + "TYPE"] = profile.type == .ftps ? "ftp" : profile.type.rawValue
        if !(profile.type == .sftp && profile.authentication == .openssh) {
            environment[stem + "HOST"] = profile.host
            environment[stem + "USER"] = profile.user
            if let port = profile.port { environment[stem + "PORT"] = String(port) }
        }
        switch profile.type {
        case .sftp:
            environment[stem + "SHELL_TYPE"] = "none"
            if profile.authentication == .openssh {
                var args = ["/usr/bin/ssh", "-T", "-oRemoteCommand=none", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes"]
                if let file = profile.ssh_config { args += ["-F", URL.local(file).path] }
                if let user = profile.user { args += ["-l", user] }
                if let port = profile.port { args += ["-p", String(port)] }
                if let key = profile.key_file { args += ["-i", URL.local(key).path] }
                if let hosts = profile.known_hosts {
                    let path = URL.local(hosts).path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                    args += ["-o", "UserKnownHostsFile=\""+path+"\""]
                }
                args += [profile.host ?? ""]
                // The external OpenSSH process enforces StrictHostKeyChecking. rclone's
                // internal SSH client is unused in this mode.
                environment[stem + "KNOWN_HOSTS_FILE"] = "none"
                // rclone reads a space-delimited CSV argument list, without invoking a shell.
                environment[stem + "SSH"] = args.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " ")
            } else {
                let hosts = URL.local(profile.known_hosts ?? "~/.ssh/known_hosts")
                guard FileManager.default.isReadableFile(atPath: hosts.path) else {
                    throw DimhopError(tr("known_hosts を読み込めません", "Could not read known_hosts") + " · " + hosts.path)
                }
                environment[stem + "KNOWN_HOSTS_FILE"] = hosts.path
                if profile.authentication != .password, let key = profile.key_file { environment[stem + "KEY_FILE"] = URL.local(key).path }
                if profile.authentication == .agent { environment[stem + "KEY_USE_AGENT"] = "true" }
            }
            if [.auto, .openssh, .agent].contains(profile.authentication), environment["SSH_AUTH_SOCK"] == nil,
               let result = try? await Subprocess.run(URL(fileURLWithPath: "/bin/launchctl"), ["getenv", "SSH_AUTH_SOCK"], timeLimit: 3),
               result.status == 0, !result.text.isEmpty { environment["SSH_AUTH_SOCK"] = result.text }
        case .smb:
            environment[stem + "DOMAIN"] = profile.domain
            environment[stem + "WORKSTATION"] = profile.workstation
            environment[stem + "SPN"] = profile.spn
            environment[stem + "CASE_INSENSITIVE"] = "true"
            if profile.authentication == .guest { environment[stem + "USER"] = profile.user ?? "guest" }
            if profile.authentication == .kerberos {
                environment[stem + "USE_KERBEROS"] = "true"
                if let cache = profile.kerberos_ccache {
                    environment[stem + "KERBEROS_CCACHE"] = cache.hasPrefix("FILE:") || cache.hasPrefix("DIR:") ? cache : URL.local(cache).path
                }
            }
        case .ftps:
            environment[stem + (profile.tls_mode == .implicit ? "TLS" : "EXPLICIT_TLS")] = "true"
            environment[stem + "PORT"] = String(profile.port ?? profile.defaultPort)
            if let ca = profile.ca_cert { environment["RCLONE_CA_CERT"] = URL.local(ca).path }
        case .icloud, .nfs, .rsync: break
        }
        if profile.usesPassword {
            if let password = try lookupPassword(profile) {
                let result = try await Subprocess.run(executable, ["obscure", "-"], environment: environment,
                                                      input: Data((password + "\n").utf8), timeLimit: 8)
                environment[stem + "PASS"] = try result.checked("rclone obscure").text
            } else if profile.authentication == .password {
                throw DimhopError(tr("同期設定でパスワードをキーチェーンに保存してください。", "Save the password in Sync settings."))
            }
        }
        let log = RemoteLog(stateDirectory: stateDirectory, profileID: profile.id)
        let mount = profile.type == .nfs ? try await NFSShare.mount(profile, under: stateDirectory) : nil
        if let mount {
            environment[stem + "TYPE"] = "alias"
            environment[stem + "REMOTE"] = mount.path
        }
        let daemon: RcloneDaemon
        do { daemon = try RcloneDaemon(executable: executable, environment: environment, trace: log, nfsMount: mount) }
        catch { if let mount { await NFSShare.release(mount) }; throw error }
        try await daemon.ready()
        log.write("INFO", operation: "rcd", messages: ["connected · \(profile.type.rawValue) \(profile.host ?? "")"])
        return daemon
    }
}
