import Foundation

enum Action: String, Decodable, CaseIterable {
    case parent, down, up, open, search, command, jump, help, back, forward, rename, refresh
    case location, cut, copy, paste, share, trash, duplicate, extract, preview, download, eject
    case clearSearch = "clear_search"
    case openTrash = "open_trash", emptyTrash = "empty_trash", keepLocal = "keep_local"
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

    var title: String {
        switch self {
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
        case .share: return tr("共有…", "Share…")
        case .paste: return tr("項目をペースト", "Paste Items")
        case .trash: return tr("ゴミ箱に入れる", "Move to Trash")
        case .duplicate: return tr("複製", "Duplicate")
        case .preview: return tr("クイックルック", "Quick Look")
        case .download: return tr("ダウンロード", "Download")
        case .openTrash: return tr("ゴミ箱を開く", "Open Trash")
        case .emptyTrash: return tr("ゴミ箱を空にする…", "Empty Trash…")
        case .keepLocal: return tr("この Mac に保持", "Keep on This Mac")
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
