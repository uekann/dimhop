import AppKit
import CryptoKit
import Foundation
import Security
import TOMLDecoder

func tr(_ japanese: String, _ english: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("ja") == true ? japanese : english
}

struct DimhopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension URL {
    static let dimhopHome = FileManager.default.homeDirectoryForCurrentUser
    static let dimhopSupport = dimhopHome.appending(path: "Library/Application Support/dimhop", directoryHint: .isDirectory)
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

enum LegacyInstall {
    static let name = "Vimder"
    static let slug = name.lowercased()
    static let support = URL.dimhopHome.appending(path: "Library/Application Support/" + name)
    static let config = URL.dimhopHome.appending(path: ".config/" + slug + "/config.toml")

    static func copySupportIfNeeded() throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: URL.dimhopSupport.path), fm.fileExists(atPath: support.path) else { return }
        try fm.copyItem(at: support, to: .dimhopSupport)
    }
}

enum Action: String, Decodable, CaseIterable {
    case none, parent, down, up, open, search, command, jump, help, back, forward, rename, refresh
    case location, copy, paste, trash, duplicate, preview, download
    case removeLocalCopy = "remove_local_copy"
    case uploadNow = "upload_now"
    case firstItem = "first_item", lastItem = "last_item", leaveVisual = "leave_visual", info
    case newWindow = "new_window", moveHere = "move_here"
    case previousTab = "previous_tab", nextTab = "next_tab", firstTab = "first_tab", lastTab = "last_tab"
    case newTab = "new_tab", closeTab = "close_tab", newFolder = "new_folder", toggleHidden = "toggle_hidden"
    case newFile = "new_file", copyPath = "copy_path", openWith = "open_with"
    case splitRight = "split_right", splitDown = "split_down", closePane = "close_pane", focusNextPane = "focus_next_pane"
    case newTabSplitRight = "new_tab_split_right", newTabSplitDown = "new_tab_split_down"
    case openInNewTab = "open_in_new_tab", openInOtherPane = "open_in_other_pane"
    case copyToOtherPane = "copy_to_other_pane", moveToOtherPane = "move_to_other_pane"
    case toggleSidebar = "toggle_sidebar", togglePathBar = "toggle_path_bar", toggleStatusBar = "toggle_status_bar"
    case selectAll = "select_all", deselectAll = "deselect_all", revealInFinder = "reveal_in_finder"
    case paneLeft = "pane_left", paneDown = "pane_down", paneUp = "pane_up", paneRight = "pane_right"
    case focusSidebar = "focus_sidebar", visualSelect = "visual_select", visualMark = "visual_mark"
    case viewList = "view_list", viewColumns = "view_columns", toggleFileIcons = "toggle_file_icons"

    // Each command can have a standard Mac shortcut and an optional command-mode key.
    static let standard: [Action: String] = [
        .newWindow: "Cmd+N", .newTab: "Cmd+T", .closeTab: "Cmd+W",
        .newFolder: "Cmd+Shift+N", .newFile: "Cmd+Option+N", .open: "Cmd+O",
        .openWith: "Cmd+Option+O", .openInNewTab: "Cmd+Shift+T", .duplicate: "Cmd+D", .info: "Cmd+I",
        .trash: "Cmd+Delete", .copy: "Cmd+C", .paste: "Cmd+V", .moveHere: "Cmd+Option+V",
        .copyPath: "Cmd+Option+C", .selectAll: "Cmd+A", .search: "Cmd+F", .location: "Cmd+Shift+G",
        .parent: "Cmd+Up", .back: "Cmd+[", .forward: "Cmd+]", .refresh: "Cmd+R",
        .toggleHidden: "Cmd+Shift+.", .toggleSidebar: "Cmd+Option+S", .togglePathBar: "Cmd+Option+P",
        .toggleStatusBar: "Cmd+/", .splitRight: "Cmd+Ctrl+\\", .splitDown: "Cmd+Ctrl+-",
        .newTabSplitRight: "Cmd+Ctrl+T", .newTabSplitDown: "Cmd+Ctrl+Shift+T",
        .nextTab: "Ctrl+Tab", .previousTab: "Ctrl+Shift+Tab", .closePane: "Cmd+Ctrl+W",
        .focusSidebar: "Cmd+Ctrl+B", .viewList: "Cmd+2", .viewColumns: "Cmd+3"
    ]

    static let defaults: [String: Action] = {
        var keys = Dictionary(uniqueKeysWithValues: standard.map { ($1, $0) })
        let modal: [String: Action] = [
            "h": .parent, "j": .down, "k": .up, "l": .open, "H": .paneLeft,
            "J": .paneDown, "K": .paneUp, "L": .paneRight, "/": .search, ":": .command,
            "z": .jump, "?": .help, "Return": .rename, "F2": .rename,
            "Up": .up, "Down": .down, "Left": .parent, "Right": .open,
            "Space": .preview, "o": .openWith, "r": .rename, "x": .trash,
            "gg": .firstItem, "G": .lastItem, "y": .copy, "p": .paste, "d": .duplicate,
            "Y": .copyPath, "n": .newFile, "N": .newFolder, "i": .info, "D": .download,
            "m": .moveHere, "M": .moveToOtherPane,
            "v": .splitRight, "s": .splitDown, "w": .focusNextPane, "a": .selectAll,
            "V": .visualSelect, "q": .closePane, "b": .focusSidebar,
            "Cmd+Shift+]": .nextTab, "Cmd+Shift+[": .previousTab
        ]
        keys.merge(modal) { _, replacement in replacement }
        return keys
    }()

    var title: String {
        switch self {
        case .none: return "—"
        case .parent: return tr("上のフォルダ", "Enclosing Folder")
        case .down: return tr("下を選択", "Select Below")
        case .up: return tr("上を選択", "Select Above")
        case .firstItem: return tr("最初の項目を選択", "Select First Item")
        case .lastItem: return tr("最後の項目を選択", "Select Last Item")
        case .open: return tr("開く", "Open")
        case .search: return tr("フォルダ内を検索…", "Find in Folder…")
        case .command: return tr("コマンドを入力…", "Enter Command…")
        case .jump: return tr("zoxide で移動…", "Jump with zoxide…")
        case .help: return tr("キーボードショートカット", "Keyboard Shortcuts")
        case .back: return tr("戻る", "Back")
        case .forward: return tr("進む", "Forward")
        case .rename: return tr("名前を変更…", "Rename…")
        case .refresh: return tr("再読み込み", "Reload")
        case .location: return tr("フォルダへ移動…", "Go to Folder…")
        case .copy: return tr("コピー", "Copy")
        case .paste: return tr("項目をペースト", "Paste Items")
        case .trash: return tr("ゴミ箱に入れる", "Move to Trash")
        case .duplicate: return tr("複製", "Duplicate")
        case .preview: return tr("クイックルック", "Quick Look")
        case .download: return tr("ダウンロード", "Download")
        case .removeLocalCopy: return tr("ローカルのコピーを削除", "Remove Local Copy")
        case .uploadNow: return tr("今すぐアップロード", "Upload Now")
        case .info: return tr("情報を見る", "Get Info")
        case .newWindow: return tr("新規ウインドウ", "New Window")
        case .moveHere: return tr("項目をここに移動", "Move Items Here")
        case .previousTab: return tr("前のタブを表示", "Show Previous Tab")
        case .nextTab: return tr("次のタブを表示", "Show Next Tab")
        case .firstTab: return tr("最初のタブを表示", "Show First Tab")
        case .lastTab: return tr("最後のタブを表示", "Show Last Tab")
        case .newTab: return tr("新規タブ", "New Tab")
        case .closeTab: return tr("閉じる", "Close")
        case .newFolder: return tr("新規フォルダ…", "New Folder…")
        case .toggleHidden: return tr("隠しファイルを表示", "Show Hidden Files")
        case .newFile: return tr("新規ファイル…", "New File…")
        case .copyPath: return tr("パスをコピー", "Copy Path")
        case .openWith: return tr("このアプリケーションで開く…", "Open With…")
        case .splitRight: return tr("右に分割", "Split Right")
        case .splitDown: return tr("下に分割", "Split Down")
        case .closePane: return tr("ペインを閉じる", "Close Pane")
        case .focusNextPane: return tr("次のペインに移動", "Focus Next Pane")
        case .newTabSplitRight: return tr("左右に分割した新規タブ", "New Tab Split Right")
        case .newTabSplitDown: return tr("上下に分割した新規タブ", "New Tab Split Down")
        case .openInNewTab: return tr("新規タブで開く", "Open in New Tab")
        case .openInOtherPane: return tr("別のペインで開く", "Open in Other Pane")
        case .copyToOtherPane: return tr("別のペインにコピー", "Copy to Other Pane")
        case .moveToOtherPane: return tr("別のペインに移動", "Move to Other Pane")
        case .toggleSidebar: return tr("サイドバーを表示", "Show Sidebar")
        case .togglePathBar: return tr("パスバーを表示", "Show Path Bar")
        case .toggleStatusBar: return tr("ステータスバーを表示", "Show Status Bar")
        case .selectAll: return tr("すべてを選択", "Select All")
        case .deselectAll: return tr("選択を解除", "Deselect All")
        case .revealInFinder: return tr("Finder に表示", "Reveal in Finder")
        case .paneLeft: return tr("左のペインへ移動", "Focus Pane Left")
        case .paneDown: return tr("下のペインへ移動", "Focus Pane Below")
        case .paneUp: return tr("上のペインへ移動", "Focus Pane Above")
        case .paneRight: return tr("右のペインへ移動", "Focus Pane Right")
        case .focusSidebar: return tr("サイドバーへ移動", "Focus Sidebar")
        case .visualSelect: return tr("ビジュアル選択", "Visual Selection")
        case .visualMark: return tr("選択を固定／項目を切り替え", "Pin Selection / Toggle Item")
        case .leaveVisual: return tr("ビジュアル選択を終了", "Exit Visual Selection")
        case .viewList: return tr("リスト表示", "As List")
        case .viewColumns: return tr("カラム表示", "As Columns")
        case .toggleFileIcons: return tr("ファイルアイコンを表示", "Show File Icons")
        }
    }
}

struct Configuration: Decodable, Equatable {
    enum Layout: String, Decodable { case single, right, down }
    enum Scheme: String, Decodable { case system, light, dark }
    enum ViewMode: String, Decodable { case list, columns }

    struct General: Decodable, Equatable {
        var start_directory: String?
        var show_hidden: Bool?
        var zoxide_path: String?
        var zoxide_data_dir: String?
        var rclone_path: String?
        var icloud_path: String?
    }

    struct Tabs: Decodable, Equatable {
        var new_tab_layout: Layout?
        var new_window_layout: Layout?
    }

    struct Appearance: Decodable, Equatable {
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
        struct Place: Decodable, Equatable {
            enum Source: String, Decodable { case icloud, remotes, volumes }
            var name: String?
            var path: String?
            var key: String?
            var icon: String?
            var group: String?
            var source: Source?
        }
        var visible: Bool?
        var groups: [String]?
        var default_places: [String]?
        var show_remotes: Bool?
        var show_volumes: Bool?
        var place: [Place]?
    }

    struct Sync: Decodable, Equatable {
        var interval_seconds: Int?
    }

    struct Remote: Decodable, Equatable, Identifiable, Sendable {
        enum Kind: String, Decodable, Sendable { case sftp, smb, icloud }

        let id: String
        var name: String?
        var type: Kind
        var host: String?
        var user: String?
        var port: Int?
        var domain: String?
        var remote_path: String
        var local_path: String
        var keep_days: Int?
        var key_file: String?
        var known_hosts: String?
        var enabled: Bool?
        var local_network: String?
        var local_host: String?
        var local_port: Int?

        var root: URL { .local(local_path) }
        var title: String { name ?? id }
        var active: Bool { enabled != false }
        var symbol: String { type == .icloud ? "icloud" : "externaldrive.connected.to.line.below" }

        func endpoint(on addresses: Set<UInt32>) -> (host: String?, port: Int?) {
            guard let local_network, let local_host, let subnet = IPv4Subnet(local_network),
                  addresses.contains(where: subnet.contains) else { return (host, port) }
            return (local_host, local_port ?? port)
        }

        func identity(icloud: URL) -> String {
            [type.rawValue, host ?? "", user ?? "", port.map(String.init) ?? "", domain ?? "",
             remote_path, root.canonicalDirectory.path, type == .icloud ? icloud.canonicalDirectory.path : ""]
                .joined(separator: "\u{001F}")
        }
    }

    var general: General?
    var sync: Sync?
    var keybindings: [String: Action]?
    var visual_keybindings: [String: Action]?
    var jumps: [String: String]?
    var sidebar: Sidebar?
    var appearance: Appearance?
    var tabs: Tabs?
    var remote: [Remote]?

    var interval: TimeInterval { TimeInterval(sync?.interval_seconds ?? 30) }
    var bindings: [String: Action] { Action.defaults.merging(keybindings ?? [:]) { _, value in value } }
    var visualBindings: [String: Action] {
        ["Space": .visualMark, "Escape": .leaveVisual, "Ctrl+[": .leaveVisual]
            .merging(visual_keybindings ?? [:]) { _, value in value }
    }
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
        place.source == .icloud ? iCloud : place.path.map(URL.local)
    }

    private var builtInPlaces: [String: Sidebar.Place] {
        return [
            "home": .init(name: tr("ホーム", "Home"), path: "~", icon: "house"),
            "desktop": .init(name: tr("デスクトップ", "Desktop"), path: "~/Desktop", icon: "desktopcomputer"),
            "documents": .init(name: tr("書類", "Documents"), path: "~/Documents", icon: "doc.text"),
            "downloads": .init(name: tr("ダウンロード", "Downloads"), path: "~/Downloads", icon: "arrow.down.circle"),
            "applications": .init(name: tr("アプリケーション", "Applications"), path: "/Applications", icon: "square.grid.2x2"),
            "computer": .init(name: tr("この Mac", "This Mac"), path: "/", icon: "laptopcomputer", group: Self.locationGroup),
            "icloud": .init(name: "iCloud Drive", icon: "icloud", group: Self.locationGroup, source: .icloud)
        ]
    }

    var sidebarPlaces: [Sidebar.Place] {
        if sidebar?.default_places == nil, let explicit = sidebar?.place { return explicit }
        let ids = sidebar?.default_places ?? ["home", "desktop", "documents", "downloads", "applications", "icloud", "computer"]
        let builtIn = builtInPlaces
        var places = ids.compactMap { builtIn[$0] } + (sidebar?.place ?? [])
        if sidebar?.show_remotes != false { places.append(.init(group: Self.locationGroup, source: .remotes)) }
        if sidebar?.show_volumes != false { places.append(.init(group: Self.locationGroup, source: .volumes)) }
        return places
    }

    var zoxideEnvironment: [String: String]? {
        guard let directory = general?.zoxide_data_dir else { return nil }
        var environment = ProcessInfo.processInfo.environment
        environment["_ZO_DATA_DIR"] = URL.local(directory).path
        return environment
    }
    var iCloud: URL {
        .local(general?.icloud_path ?? "~/Library/Mobile Documents/com~apple~CloudDocs")
    }

    func validate() throws {
        guard (1...3600).contains(interval) else {
            throw DimhopError("sync.interval_seconds は 1〜3600 の範囲で指定してください。")
        }
        if let size = appearance?.font_size, !(9...30).contains(size) {
            throw DimhopError(tr("フォントサイズは 9〜30 pt で指定してください。", "Set the font size to 9–30 pt."))
        }
        for color in [appearance?.list_text_color, appearance?.list_background_color].compactMap({ $0 }) {
            guard Appearance.color(color) != nil else { throw DimhopError("Invalid color · \(color) (#RRGGBB)") }
        }
        let defaults = sidebar?.default_places ?? []
        guard Set(defaults).count == defaults.count, defaults.allSatisfy({ builtInPlaces[$0] != nil }) else {
            throw DimhopError("Invalid or duplicate sidebar.default_places entry.")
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
        var ids = Set<String>()
        var roots: [URL] = []
        for profile in remotes {
            func invalid(_ field: String) -> DimhopError { DimhopError("\(profile.id) · \(field)") }
            guard profile.id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$"#, options: .regularExpression) != nil,
                  ids.insert(profile.id.lowercased()).inserted else { throw invalid("id が重複しているか無効です") }
            guard profile.local_path.hasPrefix("/") || profile.local_path.hasPrefix("~/"),
                  profile.root.path != "/" else { throw invalid("local_path は専用フォルダの絶対パスを指定してください") }
            guard profile.keep_days.map({ (0...36500).contains($0) }) ?? true else {
                throw invalid("keep_days は 0〜36500 の範囲で指定してください")
            }
            guard profile.port.map({ (1...65535).contains($0) }) ?? true else {
                throw invalid("port は 1〜65535 の範囲で指定してください")
            }
            if profile.local_network != nil || profile.local_host != nil || profile.local_port != nil {
                guard profile.type != .icloud, let cidr = profile.local_network, IPv4Subnet(cidr) != nil,
                      let host = profile.local_host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      profile.local_port.map({ (1...65535).contains($0) }) ?? true else {
                    throw invalid("local_network は IPv4 の CIDR、local_host は LAN アドレスを指定してください")
                }
            }

            let components = profile.remote_path.split(separator: "/")
            guard !components.contains("."), !components.contains(".."), !profile.remote_path.contains("\0") else {
                throw invalid("remote_path に . または .. は使用できません")
            }
            if profile.type == .icloud {
                guard !profile.remote_path.hasPrefix("/") else { throw invalid("remote_path は iCloud Drive からの相対パスです") }
            } else {
                guard let host = profile.host, !host.isEmpty, let user = profile.user, !user.isEmpty else {
                    throw invalid("host と user が必要です")
                }
                if profile.type == .smb && (components.isEmpty || profile.remote_path.hasPrefix("/")) {
                    throw invalid("remote_path は共有名から始めてください")
                }
                if profile.type == .sftp, let knownHosts = profile.known_hosts,
                   knownHosts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || knownHosts.lowercased() == "none" {
                    throw invalid("known_hosts に OpenSSH のファイルを指定してください")
                }
            }

            guard profile.active else { continue }
            let root = profile.root.canonicalDirectory
            let prohibited = [URL.dimhopSupport, URL.dimhopConfig.deletingLastPathComponent(), iCloud]
            guard (roots + prohibited.map(\.canonicalDirectory)).allSatisfy({
                root.relativePath(in: $0) == nil && $0.relativePath(in: root) == nil
            }) else {
                throw invalid("local_path が別の同期フォルダ、iCloud Drive、または設定フォルダと重複しています")
            }
            roots.append(root)
        }
    }
}

@MainActor
final class ConfigurationStore: ObservableObject {
    @Published private(set) var value = Configuration()
    @Published private(set) var issue: String?
    @Published private(set) var legacyRemoteNames: [String] = []
    private var previous: Data?
    private let file: URL
    private let legacyFile: URL

    init(file: URL = .dimhopConfig, legacyFile: URL = LegacyInstall.config) {
        self.file = file
        self.legacyFile = legacyFile
        reload()
    }

    private static let previousDefaults: Set<String> = [
        "22c7389212362d09f79506ca847d66dadfe2fccb8b28d726111adc386c992ff8",
        "5fd6f48290baf16389b900237aac4f49c96ed11164ee1af15f2bdff651c84432",
        "6ea64faf9167a35073d981ae1837ac9b6f0c462df874eff2729e70563873ccca",
        "2193dd0d0f9ab4725d540a9611741f234e03581cf8ca995fa0e8c048d4c1067b",
        "1d159d33d387220436557a9d9eedef698cca5748c6c69a900ceee943a2991531",
        "1ad3551466fab0cfe15aaeddf6ca848a14c6c7896eebb13809c9fdc7e40323ca"
    ]

    private static func template() throws -> Data {
        guard let template = Bundle.module.url(forResource: "config", withExtension: "toml") else {
            throw DimhopError("config.toml template is missing.")
        }
        return try Data(contentsOf: template)
    }

    func ensureFile() throws {
        if file == .dimhopConfig { try LegacyInstall.copySupportIfNeeded() }
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: legacyFile.path) {
            try FileManager.default.copyItem(at: legacyFile, to: file)
        } else {
            try Self.template().write(to: file, options: .withoutOverwriting)
        }
    }

    static func isPreviousDefault(_ data: Data) -> Bool {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return previousDefaults.contains(digest)
    }

    func openReference() {
        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "dimhop Configuration")
            let file = folder.appending(path: "dimhop defaults.toml")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.template().write(to: file, options: .atomic)
            NSWorkspace.shared.open(file)
        } catch {
            issue = error.localizedDescription
        }
    }

    func reload() {
        defer {
            let names = missingLegacyRemotes(in: value).map(\.title)
            if legacyRemoteNames != names { legacyRemoteNames = names }
        }
        do {
            try ensureFile()
            var data = try Data(contentsOf: file)
            guard data != previous else { return }
            if Self.isPreviousDefault(data) {
                let template = try Self.template()
                if try Data(contentsOf: file) == data {
                    try template.write(to: file, options: .atomic)
                    data = template
                }
            }
            let decoded = try TOMLDecoder().decode(Configuration.self, from: data)
            try decoded.validate()
            previous = data
            if decoded != value { value = decoded }
            issue = nil
        } catch {
            previous = nil
            if issue != error.localizedDescription { issue = error.localizedDescription }
        }
    }

    func importLegacyRemotes() {
        do {
            let original = try Data(contentsOf: file)
            let installed = try TOMLDecoder().decode(Configuration.self, from: original)
            let missing = missingLegacyRemotes(in: installed)
            guard !missing.isEmpty else { reload(); return }
            var combined = original
            combined.append(Data(("\n\n" + (try missing.map { try $0.tomlBlock() }).joined(separator: "\n\n") + "\n").utf8))
            try TOMLDecoder().decode(Configuration.self, from: combined).validate()
            guard try Data(contentsOf: file) == original else {
                throw DimhopError(tr("設定が別のアプリから変更されました。再読み込みしてください。",
                                     "The configuration changed in another app. Reload and try again."))
            }
            try combined.write(to: file, options: .atomic)
            reload()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func missingLegacyRemotes(in configuration: Configuration) -> [Configuration.Remote] {
        guard let data = try? Data(contentsOf: legacyFile),
              let legacy = try? TOMLDecoder().decode(Configuration.self, from: data) else { return [] }
        let existing = Set(configuration.remotes.map { $0.id.lowercased() })
        return legacy.remotes.filter { !existing.contains($0.id.lowercased()) }
    }

    func open() {
        do {
            try ensureFile()
            NSWorkspace.shared.open(file)
        } catch {
            issue = error.localizedDescription
        }
    }
}

private extension Configuration.Remote {
    func tomlBlock() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let strings = [
            ("id", id), ("name", name), ("type", type.rawValue), ("host", host), ("user", user), ("domain", domain),
            ("remote_path", remote_path), ("local_path", local_path), ("key_file", key_file), ("known_hosts", known_hosts),
            ("local_network", local_network), ("local_host", local_host)
        ]
        var lines = ["[[remote]]"]
        for (key, value) in strings {
            if let value { lines.append("\(key) = " + (try String(decoding: encoder.encode(value), as: UTF8.self))) }
        }
        for (key, value) in [("port", port), ("keep_days", keep_days), ("local_port", local_port)] {
            if let value { lines.append("\(key) = \(value)") }
        }
        if let enabled { lines.append("enabled = \(enabled)") }
        return lines.joined(separator: "\n")
    }
}

enum Credentials {
    private static func query(_ profile: Configuration.Remote, service: String = "dimhop") -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "\(service).\(profile.type.rawValue).\(profile.host ?? "").\(profile.port ?? (profile.type == .smb ? 445 : 22))",
         kSecAttrAccount as String: profile.user ?? profile.id]
    }

    static func password(for profile: Configuration.Remote) throws -> String? {
        if let password = try read(query(profile)) { return password }
        guard let password = try read(query(profile, service: LegacyInstall.name)) else { return nil }
        try save(password, for: profile)
        return password
    }

    private static func read(_ query: [String: Any]) throws -> String? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw DimhopError("Keychain · \(status)")
        }
        return password
    }

    static func save(_ password: String, for profile: Configuration.Remote) throws {
        let attributes = query(profile)
        if password.isEmpty {
            for entry in [attributes, query(profile, service: LegacyInstall.name)] {
                let status = SecItemDelete(entry as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw DimhopError("Keychain · \(status)") }
            }
            return
        }
        let data = Data(password.utf8)
        guard data.count <= 3000, !password.contains("\n"), !password.contains("\r") else {
            throw DimhopError(tr("パスワードを 3,000 バイト以下の単一行で入力してください。", "Enter a single-line password of at most 3,000 bytes."))
        }
        let updated = SecItemUpdate(attributes as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw DimhopError("Keychain · \(updated)") }
        var entry = attributes
        entry[kSecValueData as String] = data
        let added = SecItemAdd(entry as CFDictionary, nil)
        guard added == errSecSuccess else { throw DimhopError("Keychain · \(added)") }
    }
}
