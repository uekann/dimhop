import AppKit
import Foundation
import TOMLDecoder

func tr(_ japanese: String, _ english: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("ja") == true ? japanese : english
}

struct DimhopError: LocalizedError {
    enum Recovery: Sendable {
        case fullDiskAccess

        var settingsURL: URL {
            switch self {
            case .fullDiskAccess:
                return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!
            }
        }
    }

    let message: String
    let recovery: Recovery?
    init(_ message: String, recovery: Recovery? = nil) {
        self.message = message
        self.recovery = recovery
    }
    var errorDescription: String? { message }
}

extension Bundle {
    static let dimhopResources: Bundle = {
        if let url = Bundle.main.url(forResource: "Dimhop_Dimhop", withExtension: "bundle"), let bundle = Bundle(url: url) {
            return bundle
        }
        #if DIMHOP_APP_BUNDLE
        preconditionFailure("The app is missing its Dimhop_Dimhop resource bundle.")
        #else
        return .module
        #endif
    }()
}

extension URL {
    static let dimhopHome = FileManager.default.homeDirectoryForCurrentUser
    static let dimhopSupport = dimhopHome.appending(path: "Library/Application Support/dimhop", directoryHint: .isDirectory)
    static let fileProviderStorage = dimhopHome.appending(path: "Library/CloudStorage", directoryHint: .isDirectory)
    static let dimhopConflicts = dimhopSupport.appending(path: "Conflicts", directoryHint: .isDirectory)
    static let dimhopConfig = dimhopHome.appending(path: ".config/dimhop/config.toml", directoryHint: .notDirectory)

    static func local(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    }

    var canonicalDirectory: URL { standardizedFileURL.resolvingSymlinksInPath() }

    func relativePath(in root: URL) -> String? {
        let base = root.standardizedFileURL.path
        let candidate = standardizedFileURL.path
        if candidate == base { return "" }
        let prefix = base == "/" ? "/" : base + "/"
        return candidate.hasPrefix(prefix) ? String(candidate.dropFirst(prefix.count)) : nil
    }
}

struct Configuration: Decodable, Equatable {
    enum CodingKeys: String, CodingKey, CaseIterable { case general, sync, keybindings, visual_keybindings, preview_keybindings, picker_keybindings, jumps, sidebar, appearance, app_icon, tabs, preview, editor, remote }

    enum Layout: String, Decodable { case single, right, down }
    enum Scheme: String, Decodable { case system, light, dark }
    enum ViewMode: String, Decodable { case list, columns }
    enum PreviewLayout: String, Decodable { case paged, continuous }

    enum QuickPreview: String, Decodable { case panel, gallery }
    enum PreviewPlacement: String, Decodable { case tab, split }

    struct Preview: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case image_layout, pdf_layout, open_in, quick_mode }

        var image_layout: PreviewLayout?
        var pdf_layout: PreviewLayout?
        var open_in: PreviewPlacement?
        var quick_mode: QuickPreview?
    }

    struct Editor: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case command, args, font_name, font_size }

        var command: String?
        var args: [String]?
        var font_name: String?
        var font_size: Double?
    }

    struct General: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case start_directory, show_hidden, zoxide_path, zoxide_data_dir, rclone_path, icloud_path }

        var start_directory: String?
        var show_hidden: Bool?
        var zoxide_path: String?
        var zoxide_data_dir: String?
        var rclone_path: String?
        var icloud_path: String?
    }

    struct Tabs: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case new_tab_layout, new_window_layout }

        var new_tab_layout: Layout?
        var new_window_layout: Layout?
    }

    struct Appearance: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case scheme, font_name, font_size, list_text_color, list_background_color, alternating_rows, file_icons, default_view }

        var scheme: Scheme?
        var font_name: String?
        var font_size: Double?
        var list_text_color: String?
        var list_background_color: String?
        var alternating_rows: Bool?
        var file_icons: Bool?
        var default_view: ViewMode?

        var resolvedFont: NSFont {
            let size = CGFloat(font_size ?? Double(NSFont.systemFontSize))
            return font_name.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
        }

        static func color(_ string: String?) -> NSColor? {
            guard let string, string.count == 7, string.hasPrefix("#"),
                  let value = UInt32(string.dropFirst(), radix: 16) else { return nil }
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }

    struct Sidebar: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case visible, translucent, groups, place }

        struct Place: Decodable, Equatable {
            enum CodingKeys: String, CodingKey, CaseIterable { case name, path, key, icon, group, source }

            enum Source: String, Decodable { case icloud, remotes, volumes, trash }
            var name: String?
            var path: String?
            var key: String?
            var icon: String?
            var group: String?
            var source: Source?
        }
        var visible: Bool?
        var translucent: Bool?
        var groups: [String]?
        var place: [Place]?
    }

    struct Sync: Decodable, Equatable {
        enum CodingKeys: String, CodingKey, CaseIterable { case interval_seconds, cache_target_gb }

        var interval_seconds: Int?
        var cache_target_gb: Double?

        var cacheTargetBytes: Int64? {
            guard let gb = cache_target_gb, let bytes = Int64(exactly: (gb * 1_000_000_000).rounded(.down)), bytes > 0 else { return nil }
            return bytes
        }
    }

    struct Remote: Decodable, Equatable, Identifiable, Sendable {
        enum CodingKeys: String, CodingKey, CaseIterable { case id, name, type, host, user, port, domain, remote_path, keep_days, keep_minutes, retention, key_file, known_hosts, enabled, auth, ssh_config, kerberos_ccache, spn, workstation, tls_mode, ca_cert, mount_port, nfs_version }

        enum Kind: String, Decodable, Sendable { case sftp, smb, icloud, nfs, ftps, rsync }
        enum Auth: String, Decodable, Sendable { case auto, password, key, agent, openssh, guest, kerberos }
        enum TLSMode: String, Decodable, Sendable { case explicit, implicit }

        let id: String
        var name: String?
        var type: Kind
        var host: String?
        var user: String?
        var port: Int?
        var domain: String?
        var remote_path: String
        // Direct construction in tests can supply an isolated backing store. TOML never chooses this path.
        var backingRoot: URL? = nil
        struct Retention: Decodable, Equatable, Sendable {
            enum CodingKeys: String, CodingKey, CaseIterable { case path, keep_days, keep_minutes }
            let path: String
            var keep_days: Int?
            var keep_minutes: Int?
        }
        var keep_days: Int?
        var keep_minutes: Int?
        var retention: [Retention]?

        var expiresDownloads: Bool {
            keep_days != nil || keep_minutes != nil || retention?.contains { $0.keep_days != nil || $0.keep_minutes != nil } == true
        }

        func retentionInterval(for file: String) -> TimeInterval? {
            // Match ancestors by component so "work" never matches "workshop".
            let parents = file.split(separator: "/").dropLast()
            func interval(_ days: Int?, _ minutes: Int?) -> TimeInterval? {
                minutes.map { Double($0) * 60 } ?? days.map { Double($0) * 86_400 }
            }
            if let rule = retention?.filter({ parents.starts(with: $0.path.split(separator: "/")) })
                .max(by: { $0.path.count < $1.path.count }) {
                return interval(rule.keep_days, rule.keep_minutes)
            }
            return interval(keep_days, keep_minutes)
        }
        var key_file: String?
        var known_hosts: String?
        var enabled: Bool?

        var auth: Auth?
        var ssh_config: String?
        var kerberos_ccache: String?
        var spn: String?
        var workstation: String?
        var tls_mode: TLSMode?
        var ca_cert: String?
        var mount_port: Int?
        var nfs_version: Int?
        var authentication: Auth { auth ?? (ssh_config == nil ? .auto : .openssh) }
        var usesPassword: Bool {
            switch type {
            case .sftp, .smb, .ftps, .rsync: return [.auto, .password].contains(authentication)
            case .icloud, .nfs: return false
            }
        }
        var defaultPort: Int {
            switch type {
            case .sftp: 22
            case .smb: 445
            case .ftps: tls_mode == .implicit ? 990 : 21
            case .rsync: 873
            case .nfs: 2049
            case .icloud: 0
            }
        }

        static var mirrors: URL { URL.dimhopSupport.appending(path: "Mirrors", directoryHint: .isDirectory) }
        var root: URL { backingRoot ?? Self.mirrors.appending(path: id, directoryHint: .isDirectory) }
        var title: String { name ?? id }
        var active: Bool { enabled != false }
        var symbol: String { type == .icloud ? "icloud" : "externaldrive.connected.to.line.below" }

        func identity(icloud: URL) -> String {
            var parts = [type.rawValue, host ?? "", user ?? "", port.map(String.init) ?? "", domain ?? "",
             remote_path, root.canonicalDirectory.path, type == .icloud ? icloud.canonicalDirectory.path : ""]
            if authentication == .openssh { parts.append(ssh_config ?? "~/.ssh/config") }
            if [.guest, .kerberos].contains(authentication) { parts.append(authentication.rawValue) }
            if type == .ftps { parts.append((tls_mode ?? .explicit).rawValue) }
            return parts.joined(separator: "\u{001F}")
        }
    }

    var general: General?
    var sync: Sync?
    var keybindings: KeyBindings<Action>?
    var visual_keybindings: KeyBindings<Action>?
    var preview_keybindings: KeyBindings<PreviewAction>?
    var picker_keybindings: KeyBindings<PickerAction>?
    var jumps: [String: String]?
    var sidebar: Sidebar?
    var appearance: Appearance?
    var app_icon: AppIcon?
    var tabs: Tabs?
    var preview: Preview?
    var editor: Editor?
    var remote: [Remote]?

    var appIcon: AppIcon { app_icon ?? .standard }
    var withoutAppIcon: Configuration {
        var settings = self
        settings.app_icon = nil
        return settings
    }
    var interval: TimeInterval? { sync?.interval_seconds.map { TimeInterval($0) } }
    var bindings: [String: Action] { keybindings?.byKey ?? [:] }
    var visualBindings: [String: Action] { visual_keybindings?.byKey ?? [:] }
    var remotes: [Remote] { remote ?? [] }
    var destinations: [String: URL] {
        var result = (jumps ?? [:]).mapValues(URL.local)
        for place in sidebar?.place ?? [] {
            if let key = place.key, let url = sidebarURL(place) { result[key] = url }
        }
        return result
    }

    static var favoriteGroup: String { tr("よく使う項目", "Favorites") }
    static var locationGroup: String { tr("場所", "Locations") }

    func sidebarURL(_ place: Sidebar.Place) -> URL? {
        if place.source == .trash { return SystemTrash.home }
        return place.source == .icloud ? iCloud : place.path.map(URL.local)
    }

    var sidebarPlaces: [Sidebar.Place] { sidebar?.place ?? [] }

    var zoxideEnvironment: [String: String]? {
        guard let directory = general?.zoxide_data_dir else { return nil }
        var environment = ProcessInfo.processInfo.environment
        environment["_ZO_DATA_DIR"] = URL.local(directory).path
        return environment
    }
    var iCloud: URL {
        .local(general?.icloud_path ?? "~/Library/Mobile Documents/com~apple~CloudDocs")
    }

    static func decode(_ data: Data) throws -> Self {
        let table = try TOMLTable(source: data)
        func check<K: CodingKey & CaseIterable>(_ table: TOMLTable, _ keys: K.Type, _ prefix: String) throws {
            let known = Set(K.allCases.map(\.stringValue))
            if let unknown = table.keys.sorted().first(where: { !known.contains($0) }) {
                throw DimhopError(tr("未対応の設定項目", "Unknown setting") + " · " + prefix + unknown)
            }
        }
        try check(table, CodingKeys.self, "")
        if let t = try? table.table(forKey: "general") { try check(t, General.CodingKeys.self, "general.") }
        if let t = try? table.table(forKey: "sync") { try check(t, Sync.CodingKeys.self, "sync.") }
        if let t = try? table.table(forKey: "tabs") { try check(t, Tabs.CodingKeys.self, "tabs.") }
        if let t = try? table.table(forKey: "editor") { try check(t, Editor.CodingKeys.self, "editor.") }
        if let t = try? table.table(forKey: "preview") { try check(t, Preview.CodingKeys.self, "preview.") }
        if let t = try? table.table(forKey: "appearance") { try check(t, Appearance.CodingKeys.self, "appearance.") }
        if let t = try? table.table(forKey: "sidebar") { try check(t, Sidebar.CodingKeys.self, "sidebar.") }
        if let places = try? table.table(forKey: "sidebar").array(forKey: "place") {
            for i in 0..<places.count { try check(places.table(atIndex: i), Sidebar.Place.CodingKeys.self, "sidebar.place[\(i)].") }
        }
        if let remotes = try? table.array(forKey: "remote") {
            for i in 0..<remotes.count {
                let remote = try remotes.table(atIndex: i)
                try check(remote, Remote.CodingKeys.self, "remote[\(i)].")
                if let rules = try? remote.array(forKey: "retention") {
                    for j in 0..<rules.count { try check(rules.table(atIndex: j), Remote.Retention.CodingKeys.self, "remote.retention.") }
                }
            }
        }
        let value = try TOMLDecoder().decode(Self.self, from: data)
        try value.validate()
        return value
    }

    func validate() throws {
        let singleKeys = Set(preview_keybindings?.byKey.keys.map { $0 } ?? [])
            .union(picker_keybindings?.byKey.keys.map { $0 } ?? [])
        if let invalid = singleKeys.sorted().first(where: { !KeyMonitor.isSingleStroke($0) }) {
            throw DimhopError(tr("プレビューと選択画面には一打のキーを指定してください。", "Preview and picker shortcuts take a single keystroke.") + " · " + invalid)
        }
        if let invalid = picker_keybindings?.byAction[.chooseNumber]?.first(where: { !("1"..."9").contains($0) || $0.count != 1 }) {
            throw DimhopError("choose_number · " + tr("1〜9 を指定してください。", "Use the digits 1–9.") + " · " + invalid)
        }
        if sync?.cache_target_gb != nil, sync?.cacheTargetBytes == nil {
            throw DimhopError("sync.cache_target_gb · " + tr("1 バイト以上で表現可能な容量を GB で指定してください。", "Specify a representable size of at least one byte in GB."))
        }
        if let interval, !(1...3600).contains(interval) {
            throw DimhopError("sync.interval_seconds は 1〜3600 の範囲で指定してください。")
        }
        if [appearance?.font_size, editor?.font_size].compactMap({ $0 }).contains(where: { !(9...30).contains($0) }) {
            throw DimhopError(tr("フォントサイズは 9〜30 pt で指定してください。", "Set the font size to 9–30 pt."))
        }
        for color in [appearance?.list_text_color, appearance?.list_background_color].compactMap({ $0 }) {
            guard Appearance.color(color) != nil else { throw DimhopError("Invalid color · \(color) (#RRGGBB)") }
        }
        var jumpKeys = Set((jumps ?? [:]).keys)
        let places = sidebar?.place ?? []
        let paths = Array((jumps ?? [:]).values) + places.compactMap(\.path)
        guard paths.allSatisfy({ $0 == "~" || $0.hasPrefix("~/") || $0.hasPrefix("/") }) else {
            throw DimhopError(tr("移動先には絶対パスまたは ~/ を指定してください。", "Use absolute paths or ~/ for jump destinations."))
        }
        for place in places {
            let dynamic = place.source == .remotes || place.source == .volumes
            guard (place.path == nil) != (place.source == nil),
                  !dynamic || (place.key == nil && place.name == nil),
                  place.path == nil || place.name?.isEmpty == false else {
                throw DimhopError("sidebar.place · Specify name and path, or source.")
            }
            if let key = place.key, !jumpKeys.insert(key).inserted {
                throw DimhopError("Duplicate jump key · \(key)")
            }
        }
        if let groups = sidebar?.groups, groups.contains(where: \.isEmpty) || Set(groups).count != groups.count {
            throw DimhopError("sidebar.groups · Group names must be unique and nonempty.")
        }
        let cloud = iCloud.canonicalDirectory
        let providers = URL.fileProviderStorage.canonicalDirectory
        guard cloud.relativePath(in: providers) == nil, providers.relativePath(in: cloud) == nil else {
            throw DimhopError("general.icloud_path · " + tr("iCloud Drive 自体の場所を指定してください。", "Use the iCloud Drive directory."))
        }
        var ids = Set<String>()
        var roots: [URL] = []
        for profile in remotes {
            func invalid(_ field: String) -> DimhopError { DimhopError("\(profile.id) · \(field)") }
            guard profile.id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$"#, options: .regularExpression) != nil,
                  ids.insert(profile.id.lowercased()).inserted else { throw invalid("id が重複しているか無効です") }
            func validateRetention(_ days: Int?, _ minutes: Int?) throws {
                guard (days == nil || minutes == nil), days.map({ (0...36500).contains($0) }) ?? true,
                      minutes.map({ (0...52560000).contains($0) }) ?? true else {
                    throw invalid("keep_days (0–36500) / keep_minutes (0–52560000) · どちらか一方を指定してください")
                }
            }
            try validateRetention(profile.keep_days, profile.keep_minutes)
            var directories = Set<String>()
            for rule in profile.retention ?? [] {
                let parts = rule.path.components(separatedBy: "/")
                guard !parts.contains(""), !parts.contains("."), !parts.contains(".."), !rule.path.contains("\0"),
                      directories.insert(rule.path).inserted else { throw invalid("remote.retention.path · 一意の相対ディレクトリを指定してください") }
                try validateRetention(rule.keep_days, rule.keep_minutes)
            }
            guard profile.port.map({ (1...65535).contains($0) }) ?? true else {
                throw invalid("port は 1〜65535 の範囲で指定してください")
            }
            let components = profile.remote_path.split(separator: "/")
            guard !components.contains("."), !components.contains(".."), !profile.remote_path.contains("\0") else {
                throw invalid("remote_path に . または .. は使用できません")
            }
            if profile.type != .sftp && (profile.key_file != nil || profile.known_hosts != nil || profile.ssh_config != nil) {
                throw invalid("key_file、known_hosts、ssh_config は SFTP 用です")
            }
            if profile.type != .smb && (profile.domain != nil || profile.workstation != nil || profile.kerberos_ccache != nil || profile.spn != nil) {
                throw invalid("domain、workstation、kerberos_ccache、spn は SMB 用です")
            }
            if profile.type != .ftps && (profile.ca_cert != nil || profile.tls_mode != nil) { throw invalid("ca_cert と tls_mode は FTPS 用です") }
            if let version = profile.nfs_version, profile.type != .nfs || ![3, 4].contains(version) { throw invalid("nfs_version は 3 または 4 です") }
            if let port = profile.mount_port, profile.type != .nfs || !(1...65535).contains(port) { throw invalid("mount_port は NFS の mountd ポートです") }
            if profile.type == .icloud {
                guard profile.auth == nil || profile.auth == .auto else { throw invalid("iCloud の認証は macOS が管理します") }
                guard !profile.remote_path.hasPrefix("/") else { throw invalid("remote_path は iCloud Drive からの相対パスです") }
            } else {
                guard let host = profile.host, !host.isEmpty, !host.hasPrefix("-"),
                      host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                      !host.contains("/"), !host.contains("@") else { throw invalid("host にホスト名を指定してください") }
                let allowed: [Remote.Auth]
                switch profile.type {
                case .sftp: allowed = [.auto, .password, .agent, .key, .openssh]
                case .smb: allowed = [.auto, .password, .guest, .kerberos]
                case .ftps, .rsync: allowed = [.auto, .password]
                case .nfs, .icloud: allowed = [.auto]
                }
                guard allowed.contains(profile.authentication) else { throw invalid("この接続で使えない auth です") }
                if (profile.type == .sftp && profile.authentication != .openssh) || profile.type == .ftps {
                    guard profile.user?.isEmpty == false else { throw invalid("user が必要です") }
                }
                if profile.authentication == .key && profile.key_file == nil { throw invalid("auth = key には key_file が必要です") }
                if profile.ssh_config != nil && profile.authentication != .openssh { throw invalid("ssh_config は openssh 認証で指定してください") }
                if profile.type == .smb || profile.type == .rsync {
                    guard !components.isEmpty, !profile.remote_path.hasPrefix("/") else { throw invalid("remote_path は共有名またはモジュール名から始めてください") }
                }
                if profile.type == .rsync, let user = profile.user,
                   user.rangeOfCharacter(from: CharacterSet(charactersIn: "@:/").union(.whitespacesAndNewlines).union(.controlCharacters)) != nil {
                    throw invalid("rsync の user にはログイン名を指定してください")
                }
                if profile.type == .nfs && !profile.remote_path.hasPrefix("/") { throw invalid("NFS の remote_path はエクスポートの絶対パスです") }
                if profile.kerberos_ccache != nil && profile.authentication != .kerberos { throw invalid("kerberos_ccache は Kerberos 用です") }
                if profile.type == .sftp, let knownHosts = profile.known_hosts,
                   knownHosts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || knownHosts.lowercased() == "none" {
                    throw invalid("known_hosts に OpenSSH のファイルを指定してください")
                }
            }

            guard profile.active else { continue }
            let root = profile.root.canonicalDirectory
            let prohibited = [URL.fileProviderStorage, URL.dimhopConfig.deletingLastPathComponent(), iCloud]
            guard profile.backingRoot != nil || root.path == profile.root.standardizedFileURL.path else { throw invalid("mirror contains a symbolic link") }
            guard (roots + prohibited.map(\.canonicalDirectory)).allSatisfy({
                root.relativePath(in: $0) == nil && $0.relativePath(in: root) == nil
            }) else {
                throw invalid("同期フォルダが別のストレージと重複しています")
            }
            roots.append(root)
        }
    }
}
