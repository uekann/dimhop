import AppKit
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

extension Bundle {
    static let dimhopResources = Bundle.main.url(forResource: "Dimhop_Dimhop", withExtension: "bundle")
        .flatMap { Bundle(url: $0) } ?? .module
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

enum Action: String, Decodable, CaseIterable {
    case none, parent, down, up, open, search, command, jump, help, back, forward, rename, refresh
    case location, cut, copy, paste, trash, duplicate, extract, preview, download, eject
    case clearSearch = "clear_search"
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

    case paneToTab = "pane_to_tab"
    case tabToWindow = "tab_to_window"
    case tabToPaneRight = "tab_to_pane_right"
    case tabToPaneDown = "tab_to_pane_down"
    case swapPaneLeft = "swap_pane_left"
    case swapPaneDown = "swap_pane_down"
    case swapPaneUp = "swap_pane_up"
    case swapPaneRight = "swap_pane_right"
    case narrowPane = "narrow_pane"
    case widenPane = "widen_pane"
    case growPane = "grow_pane"
    case shrinkPane = "shrink_pane"
    case deleteToRegister = "delete_to_register"

    static let layoutActions: Set<Action> = [
        .paneToTab, .tabToWindow, .tabToPaneRight, .tabToPaneDown, .swapPaneLeft, .swapPaneDown, .swapPaneUp, .swapPaneRight,
        .narrowPane, .widenPane, .growPane, .shrinkPane
    ]

    // Each command can have a standard Mac shortcut and an optional command-mode key.
    static let standard: [Action: String] = [
        .eject: "Cmd+E", .newWindow: "Cmd+N", .newTab: "Cmd+T", .closeTab: "Cmd+W",
        .newFolder: "Cmd+Shift+N", .newFile: "Cmd+Option+N", .open: "Cmd+O",
        .openWith: "Cmd+Option+O", .openInNewTab: "Cmd+Shift+T", .duplicate: "Cmd+D", .info: "Cmd+I",
        .trash: "Cmd+Delete", .cut: "Cmd+X", .copy: "Cmd+C", .paste: "Cmd+V", .moveHere: "Cmd+Option+V",
        .copyPath: "Cmd+Option+C", .selectAll: "Cmd+A", .search: "Cmd+F", .location: "Cmd+Shift+G",
        .parent: "Cmd+Up", .back: "Cmd+[", .forward: "Cmd+]", .refresh: "Cmd+R",
        .toggleHidden: "Cmd+Shift+.", .toggleSidebar: "Cmd+Option+S", .togglePathBar: "Cmd+Option+P",
        .toggleStatusBar: "Cmd+/", .splitRight: "Cmd+Ctrl+\\", .splitDown: "Cmd+Ctrl+-",
        .newTabSplitRight: "Cmd+Ctrl+T", .newTabSplitDown: "Cmd+Ctrl+Shift+T",
        .nextTab: "Ctrl+Tab", .previousTab: "Ctrl+Shift+Tab", .closePane: "Cmd+Ctrl+W",
        .focusNextPane: "Cmd+Ctrl+]",
        .focusSidebar: "Cmd+Ctrl+B", .viewList: "Cmd+2", .viewColumns: "Cmd+3"
    ]

    static let defaults: [String: Action] = {
        var keys = Dictionary(uniqueKeysWithValues: standard.map { ($1, $0) })
        let modal: [String: Action] = [
            "Ctrl+W v": .splitRight, "Ctrl+W s": .splitDown, "Ctrl+W c": .closePane, "Ctrl+W q": .closePane,
            "Ctrl+W h": .paneLeft, "Ctrl+W j": .paneDown, "Ctrl+W k": .paneUp, "Ctrl+W l": .paneRight,
            "Ctrl+W w": .focusNextPane, "Ctrl+W T": .paneToTab,
            "Ctrl+W H": .swapPaneLeft, "Ctrl+W J": .swapPaneDown, "Ctrl+W K": .swapPaneUp, "Ctrl+W L": .swapPaneRight,
            "Ctrl+W <": .narrowPane, "Ctrl+W >": .widenPane, "Ctrl+W +": .growPane, "Ctrl+W -": .shrinkPane,
            "gt": .nextTab, "gT": .previousTab, "gW": .tabToWindow, "gv": .tabToPaneRight, "gs": .tabToPaneDown,
            "Ctrl+O": .back, "Ctrl+I": .forward,
            "h": .parent, "j": .down, "k": .up, "l": .open, "/": .search, ":": .command,
            "z": .jump, "?": .help, "Return": .rename, "F2": .rename,
            "Up": .up, "Down": .down, "Left": .parent, "Right": .open,
            "Space": .preview, "o": .openWith, "r": .rename,
            "Escape": .clearSearch, "Ctrl+[": .clearSearch,
            "gg": .firstItem, "G": .lastItem, "y": .copy, "p": .paste, "d": .deleteToRegister,
            "Y": .copyPath, "n": .newFile, "N": .newFolder, "i": .info, "D": .download,
            "m": .moveHere, "M": .moveToOtherPane,
            "v": .visualSelect, "a": .selectAll,
            "V": .visualSelect, "b": .focusSidebar,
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
        case .clearSearch: return tr("検索を解除", "Clear Search")
        case .command: return tr("コマンドを入力…", "Enter Command…")
        case .jump: return tr("zoxide で移動…", "Jump with zoxide…")
        case .help: return tr("キーボードショートカット", "Keyboard Shortcuts")
        case .back: return tr("戻る", "Back")
        case .forward: return tr("進む", "Forward")
        case .rename: return tr("名前を変更…", "Rename…")
        case .refresh: return tr("再読み込み", "Reload")
        case .location: return tr("フォルダへ移動…", "Go to Folder…")
        case .paneToTab: return tr("ペインを新規タブに移す", "Move Pane to New Tab")
        case .tabToWindow: return tr("タブを新規ウインドウに移す", "Move Tab to New Window")
        case .tabToPaneRight: return tr("タブを隣のタブの右ペインにする", "Merge Tab to the Right")
        case .tabToPaneDown: return tr("タブを隣のタブの下ペインにする", "Merge Tab Below")
        case .swapPaneLeft: return tr("左のペインと入れ替える", "Swap with Pane on Left")
        case .swapPaneDown: return tr("下のペインと入れ替える", "Swap with Pane Below")
        case .swapPaneUp: return tr("上のペインと入れ替える", "Swap with Pane Above")
        case .swapPaneRight: return tr("右のペインと入れ替える", "Swap with Pane on Right")
        case .narrowPane: return tr("ペインの幅を縮める", "Make Pane Narrower")
        case .widenPane: return tr("ペインの幅を広げる", "Make Pane Wider")
        case .growPane: return tr("ペインの高さを広げる", "Make Pane Taller")
        case .shrinkPane: return tr("ペインの高さを縮める", "Make Pane Shorter")
        case .deleteToRegister: return tr("削除してペースト用に保持", "Delete and Keep for Paste")
        case .cut: return tr("移動する項目を切り取る", "Cut Items")
        case .eject: return tr("取り出す", "Eject")
        case .extract: return tr("ここに展開", "Extract Here")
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
    enum CodingKeys: String, CodingKey, CaseIterable { case general, sync, keybindings, visual_keybindings, jumps, sidebar, appearance, app_icon, tabs, preview, editor, remote }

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

            enum Source: String, Decodable { case icloud, remotes, volumes }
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
        enum CodingKeys: String, CodingKey, CaseIterable { case interval_seconds }

        var interval_seconds: Int?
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
    var keybindings: [String: Action]?
    var visual_keybindings: [String: Action]?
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

    private static let defaultSidebarPlaces: [Sidebar.Place] = {
        guard let url = Bundle.dimhopResources.url(forResource: "config", withExtension: "toml"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? TOMLDecoder().decode(Configuration.self, from: data))?.sidebar?.place ?? []
    }()

    var sidebarPlaces: [Sidebar.Place] { sidebar?.place ?? Self.defaultSidebarPlaces }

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
        guard (1...3600).contains(interval) else {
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

@MainActor
final class ConfigurationStore: ObservableObject {
    @Published private(set) var value = Configuration()
    @Published private(set) var issue: String?
    private var previous: Data?
    private let file: URL

    init(file: URL = .dimhopConfig) {
        self.file = file
        reload()
    }

    private static func template() throws -> Data {
        guard let template = Bundle.dimhopResources.url(forResource: "config", withExtension: "toml") else {
            throw DimhopError("config.toml template is missing.")
        }
        return try Data(contentsOf: template)
    }

    func ensureFile() throws {
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.template().write(to: file, options: .withoutOverwriting)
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
        do {
            try ensureFile()
            let data = try Data(contentsOf: file)
            guard data != previous else { return }
            let decoded = try Configuration.decode(data)
            previous = data
            if decoded != value { value = decoded }
            issue = nil
        } catch {
            previous = nil
            if issue != error.localizedDescription { issue = error.localizedDescription }
        }
    }

    func setAppIcon(_ icon: AppIcon) throws {
        try ensureFile()
        let original = try Data(contentsOf: file)
        let installed = try Configuration.decode(original)
        guard installed.appIcon != icon else { reload(); return }

        let source = String(decoding: original, as: UTF8.self)
        let literal = "\"" + icon.rawValue + "\""
        var expected = installed
        expected.app_icon = icon
        let updated = try Self.settingAppIcon(literal, in: source, expecting: expected,
                                             replacing: installed.app_icon != nil)
        _ = try Configuration.decode(updated)
        guard try Data(contentsOf: file) == original else {
            throw DimhopError(tr("設定が別のアプリから変更されました。再読み込みしてください。",
                                 "The configuration changed in another app. Reload and try again."))
        }
        try updated.write(to: file, options: .atomic)
        reload()
    }

    private static func settingAppIcon(_ literal: String, in source: String,
                                       expecting expected: Configuration, replacing: Bool) throws -> Data {
        if !replacing {
            let newline = source.contains("\r\n") ? "\r\n" : "\n"
            return Data(("app_icon = " + literal + newline + source).utf8)
        }

        // Match string assignments, then let the TOML decoder distinguish the top-level
        // setting from occurrences inside comments, multiline strings, or other tables.
        let pattern = #"""
        (?m)^[\t\x20]*
        ([A-Za-z0-9_-]+|"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*')
        [\t\x20]*=[\t\x20]*
        ("{3}(?s:.*?)"{3}|'{3}(?s:.*?)'{3}|"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*')
        (?=[\t\x20]*(?:\x23|$))
        """#
        let assignments = try NSRegularExpression(pattern: pattern, options: .allowCommentsAndWhitespace)
        let decoder = TOMLDecoder()
        for match in assignments.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let key = Range(match.range(at: 1), in: source),
                  let value = Range(match.range(at: 2), in: source),
                  (try? decoder.decode(Configuration.self, from: "\(source[key]) = \(literal)"))?.app_icon
                    == expected.app_icon else { continue }
            let updated = Data(source.replacingCharacters(in: value, with: literal).utf8)
            if (try? decoder.decode(Configuration.self, from: updated)) == expected { return updated }
        }
        throw DimhopError(tr("app_icon を更新できませんでした。TOML ファイルから変更してください。",
                             "Could not update app_icon. Edit it in the TOML file."))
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

enum Credentials {
    private static func query(_ profile: Configuration.Remote) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dimhop.\(profile.type.rawValue).\(profile.host ?? "").\(profile.port ?? profile.defaultPort)",
         kSecAttrAccount as String: profile.user ?? profile.id]
    }

    static func password(for profile: Configuration.Remote) throws -> String? {
        try read(query(profile))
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
            let status = SecItemDelete(attributes as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw DimhopError("Keychain · \(status)") }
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
