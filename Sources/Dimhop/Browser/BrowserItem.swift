import Foundation

struct BrowserItem: Identifiable, Equatable, Sendable {
    enum Storage: Sendable { case localOnly, remoteOnly, available, outdated, edited, downloading, uploading, checking }
    let url: URL
    var directory: Bool
    var size: Int64?
    var modified: Date?
    var kind: String?
    var added: Date?
    var created: Date?
    var remoteOnly = false
    var iCloudOnly = false
    var nativeCloud = false
    var managed = false
    var downloading = false
    var uploading = false
    var syncStorage: Storage?

    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var unavailable: Bool { remoteOnly || iCloudOnly }
    var storage: Storage? {
        if !managed { return nil }
        if downloading { return .downloading }
        if uploading { return .uploading }
        if let syncStorage { return syncStorage }
        return unavailable ? .remoteOnly : .available
    }
    var needsDownload: Bool { unavailable || syncStorage == .outdated || (directory && (syncStorage == .remoteOnly || syncStorage == .checking)) }
    var canRemoveLocalCopy: Bool { !directory && !nativeCloud && (storage == .available || storage == .outdated) }

    var storageLabel: String {
        switch storage {
        case .checking: return tr("保存状態を確認中", "Checking availability")
        case .outdated: return tr("同期先に更新があります", "Newer Remote Version Available")
        case .edited: return tr("ローカルに未同期の変更があります", "Unsynced Local Changes")
        case .localOnly: return tr("この Mac のみ", "On This Mac Only")
        case .remoteOnly: return directory && !unavailable ? tr("未取得の項目があります", "Contains Undownloaded Items") : tr("クラウド上のみ", "Cloud Only")
        case .available: return tr("同期先とこの Mac にあります", "Available Locally and Remotely")
        case .downloading: return tr("ダウンロード中…", "Downloading…")
        case .uploading: return tr("アップロード中…", "Uploading…")
        case nil: return tr("この Mac にあります", "Available on This Mac")
        }
    }

    var typeLabel: String {
        if directory { return tr("フォルダ", "Folder") }
        if let kind { return kind }
        if !url.pathExtension.isEmpty { return url.pathExtension.uppercased() }
        return tr("ファイル", "File")
    }

    var sizeLabel: String {
        guard !directory, let size else { return "–" }
        if size == 0 { return tr("0 バイト", "0 bytes") }
        return size.formatted(.byteCount(style: .file))
    }
}
