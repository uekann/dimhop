import Foundation

enum Archive {
    private static let suffixes = [".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz2", ".tbz", ".txz", ".tar", ".zip"]

    static func supports(_ file: URL) -> Bool {
        suffixes.contains { file.lastPathComponent.lowercased().hasSuffix($0) }
    }

    static func extract(_ file: URL, in folder: URL) async throws -> URL {
        let name = file.lastPathComponent
        guard let suffix = suffixes.first(where: { name.lowercased().hasSuffix($0) }) else {
            throw DimhopError(tr("対応していないアーカイブ形式です。", "Unsupported archive format."))
        }
        let fm = FileManager.default
        let staging = folder.appending(path: ".dimhop-partial-\(UUID())", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        // bsdtar's default secure extraction rejects '..' and refuses to traverse archive symlinks.
        _ = try await Subprocess.run(URL(fileURLWithPath: "/usr/bin/tar"),
            ["-xf", file.path, "-C", staging.path, "--no-same-owner", "--no-same-permissions", "--no-xattrs", "--no-fflags", "--no-mac-metadata"]).checked("tar")
        try validate(staging)
        let stem = String(name.dropLast(suffix.count))
        let title = ["", ".", ".."].contains(stem) ? "Archive" : stem
        for index in 1...10000 {
            try Task.checkCancellation()
            let target = folder.appending(path: index == 1 ? title : "\(title) \(index)", directoryHint: .isDirectory)
            do {
                try fm.moveItem(at: staging, to: target)
                return target
            } catch let e as CocoaError where e.code == .fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func validate(_ staging: URL) throws {
        let fm = FileManager.default
        var walkError: Error?
        guard let entries = fm.enumerator(at: staging, includingPropertiesForKeys: [.fileResourceTypeKey],
                                          errorHandler: { _, error in walkError = error; return false }) else { throw CocoaError(.fileReadUnknown) }
        let boundary = staging.canonicalDirectory
        for case let entry as URL in entries {
            try Task.checkCancellation()
            let kind = try entry.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType
            if kind == .regular || kind == .directory { continue }
            if kind == .symbolicLink {
                let target = try fm.destinationOfSymbolicLink(atPath: entry.path)
                let resolved = entry.deletingLastPathComponent().appending(path: target).canonicalDirectory
                if !target.hasPrefix("/"), resolved.relativePath(in: boundary) != nil { continue }
            }
            throw DimhopError(tr("展開先の外を指すリンクまたは特殊ファイルがあります。", "The archive contains an external link or special file."))
        }
        if let walkError { throw walkError }
    }
}
