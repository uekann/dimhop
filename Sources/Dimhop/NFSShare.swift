import Darwin
import Foundation

/// Only the remote side of the mirror is mounted. The empty underlying directory is read-only.
enum NFSShare {
    static func isMounted(_ directory: URL) -> Bool {
        // The kernel records /private/var even when Foundation supplies /var.
        guard let parent = realpath(directory.deletingLastPathComponent().path, nil) else { return false }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + directory.lastPathComponent
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return false }
        defer { free(mounts) }
        return UnsafeBufferPointer(start: mounts, count: Int(count)).contains { entry in
            var entry = entry
            let name = withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name == path else { return false }
            return withUnsafeBytes(of: &entry.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == "nfs"
        }
    }

    static func checkReadable(_ directory: URL) throws {
        guard let handle = opendir(directory.path) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            throw DimhopError("NFS · " + error.localizedDescription + " · " + tr(
                "エクスポートの権限と、macOS の「ファイルとフォルダ」のネットワークボリューム許可を確認してください。",
                "Check the export permissions and Network Volumes access in macOS Files and Folders settings."))
        }
        closedir(handle)
    }

    static func mount(_ remote: Configuration.Remote, under state: URL) async throws -> URL {
        guard let host = remote.host else { throw DimhopError("NFS host is missing") }
        let parent = state.canonicalDirectory.appending(path: "NFSMounts", directoryHint: .isDirectory)
        let directory = parent.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        var options = ["tcp", "soft", "timeo=30", "retrans=3", "nosuid", "nodev", "nobrowse", "retrycnt=1"]
        if let version = remote.nfs_version { options.append("vers=" + String(version)) }
        if let port = remote.port { options.append("port=" + String(port)) }
        if let port = remote.mount_port { options.append("mountport=" + String(port)) }
        let server = host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host
        do {
            let result = try await Subprocess.run(URL(fileURLWithPath: "/sbin/mount_nfs"),
                ["-o", options.joined(separator: ","), server + ":" + remote.remote_path, directory.path], timeLimit: 30)
            _ = try result.checked("mount_nfs")
            guard isMounted(directory) else { throw DimhopError("NFS mount is unavailable") }
            try checkReadable(directory)
            return directory
        } catch {
            await Task.detached { await release(directory) }.value
            throw error
        }
    }

    static func release(_ directory: URL) async {
        if isMounted(directory) {
            let unmount = try? await Subprocess.run(URL(fileURLWithPath: "/sbin/umount"), [directory.path], timeLimit: 8)
            if unmount?.status != 0 && isMounted(directory) {
                _ = try? await Subprocess.run(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmount", directory.path], timeLimit: 30)
            }
        }
        _ = rmdir(directory.path)
    }
}
