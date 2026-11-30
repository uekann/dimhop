import AppKit
import Foundation
import Testing
import TOMLDecoder
@testable import Dimhop

private func withDirectory(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "dimhop-browser-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

@Test func folderSearchMatchesOnlyDirectChildrenIncludingRemoteListings() throws {
    try withDirectory { root in
        let folder = root.appending(path: "Archive")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for path in ["notes.txt", ".notes", "Archive/notes.md"] {
            try Data().write(to: root.appending(path: path))
        }
        let stamp = FileStamp(size: 17, date: Date())
        let cloud = ["cloud-notes.csv": stamp, "Remote/notes.csv": stamp, "notes-folder/document.txt": stamp,
                     "notes.txt": stamp, "empty-notes": .folder]

        let visible = try BrowserModel.list(root, search: "notes", hidden: false, order: .name, ascending: true,
                                            mirror: root, inventory: cloud)
        #expect(visible.count == 4)
        #expect(Set(visible.map(\.name)) == ["notes.txt", "cloud-notes.csv", "notes-folder", "empty-notes"])
        #expect(visible.first(where: { $0.name == "notes.txt" })?.remoteOnly == false)
        #expect(visible.first(where: { $0.name == "notes-folder" })?.directory == true)

        let hidden = try BrowserModel.list(root, search: "notes", hidden: true, order: .name, ascending: true,
                                           mirror: root, inventory: cloud)
        #expect(hidden.contains { $0.name == ".notes" })
    }
}

@Test func creatingAndDuplicatingFilesPreservesExistingData() throws {
    try withDirectory { root in
        let original = root.appending(path: "Draft.txt")
        try BrowserFileOperations.createEmptyFile(original)
        #expect(try Data(contentsOf: original).isEmpty)
        let content = Data("original".utf8)
        try content.write(to: original)
        #expect(throws: NSError.self) { try BrowserFileOperations.createEmptyFile(original) }
        let first = try BrowserFileOperations.duplicate(original)
        let second = try BrowserFileOperations.duplicate(original)
        #expect(first != second)
        #expect(first.pathExtension == "txt")
        #expect(try Data(contentsOf: original) == content)
        #expect(try Data(contentsOf: first) == content)
        #expect(try Data(contentsOf: second) == content)
    }
}

@Test func loadsPaneAndJumpPreferences() throws {
    let template = """
    [tabs]
    new_tab_layout = "right"
    new_window_layout = "down"

    [appearance]
    font_size = 14
    list_text_color = "#333333"
    list_background_color = "#FAFAFA"
    file_icons = false

    [sidebar]
    default_places = ["home", "icloud"]
    [[sidebar.place]]
    name = "Work"
    path = "~/Projects"
    key = "g"

    [jumps]
    "Cmd+Shift+P" = "~/Work"

    [keybindings]
    "Cmd+T" = "new_tab_split_down"
    """
    let settings = try TOMLDecoder().decode(Configuration.self, from: Data(template.utf8))
    try settings.validate()
    #expect(settings.appearance?.font_size == 14)
    #expect(settings.tabs?.new_tab_layout == .right)
    #expect(settings.tabs?.new_window_layout == .down)
    #expect(settings.bindings["Cmd+T"] == .newTabSplitDown)
    #expect(settings.bindings["j"] == .down)
    #expect(settings.bindings["z"] == .jump)
    #expect(settings.destinations["g"]?.lastPathComponent == "Projects")
    #expect(settings.destinations["Cmd+Shift+P"]?.lastPathComponent == "Work")
}

@Test func visualSelectionPinsRangesAndTogglesDisjointItems() {
    let paths = ["a", "b", "c", "d", "e"]
    var mode = VisualSelection(at: "a")
    var selected: Set<String> = ["a"]
    mode.move(1, in: paths, selected: &selected)
    #expect(selected == ["a", "b"])
    mode.mark(selected: &selected)
    #expect(mode.marking)
    mode.move(2, in: paths, selected: &selected)
    #expect(mode.cursor == "d")
    #expect(selected == ["a", "b"])
    mode.mark(selected: &selected)
    #expect(selected == ["a", "b", "d"])
    mode.mark(selected: &selected)
    #expect(selected == ["a", "b"])
}

@Test func nestedPaneNavigationPrefersAdjacentAlignedPanes() {
    let left = CGRect(x: 0, y: 0, width: 100, height: 201)
    let top = CGRect(x: 101, y: 101, width: 100, height: 100)
    let bottom = CGRect(x: 101, y: 0, width: 100, height: 100)
    let far = CGRect(x: 202, y: 0, width: 100, height: 100)
    #expect(PaneDirection.left.neighbor(of: top, among: [left, bottom, far]) == 0)
    #expect(PaneDirection.down.neighbor(of: top, among: [left, bottom, far]) == 1)
    #expect(PaneDirection.up.neighbor(of: bottom, among: [left, top, far]) == 1)
    #expect(PaneDirection.right.neighbor(of: left, among: [far, top, bottom]) == 1)
    #expect(PaneDirection.left.neighbor(of: left, among: [top, bottom]) == nil)
}

@Test func sortCommandsSeparateAddedModifiedAndCreatedDates() throws {
    let first = Date(timeIntervalSince1970: 10)
    let second = Date(timeIntervalSince1970: 20)
    let older = BrowserItem(url: .local("/a"), directory: false, size: 5, modified: second, added: first, created: second)
    let newer = BrowserItem(url: .local("/b"), directory: false, size: 10, modified: first, added: second, created: first)
    let unknown = BrowserItem(url: .local("/c"), directory: false)
    let rows = [older, unknown, newer]

    let added = try #require(BrowserSort.parse("date"))
    let modified = try #require(BrowserSort.parse("date modify"))
    let created = try #require(BrowserSort.parse("date create asc"))
    #expect(rows.sorted(by: added.precedes).map(\.name) == ["b", "a", "c"])
    #expect(rows.sorted(by: modified.precedes).map(\.name) == ["a", "b", "c"])
    #expect(rows.sorted(by: created.precedes).map(\.name) == ["b", "a", "c"])
    #expect(BrowserSort.parse("type desc") == BrowserSort(column: .kind, ascending: false))
    #expect(BrowserSort.parse("date typo") == nil)
}

@Test func documentedDefaultKeysMatchRuntimeBindings() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = root.appending(path: "Sources/Dimhop/Resources/config.toml")
    let template = try String(contentsOf: file, encoding: .utf8)
    let settings = try TOMLDecoder().decode(Configuration.self, from: Data(template.utf8))
    try settings.validate()
    #expect(settings.appearance?.file_icons == true)
    #expect(settings.appearance?.default_view == .list)
    #expect(settings.sidebarPlaces.count == 9)
    #expect(settings.sidebarPlaces.prefix(7).allSatisfy { $0.icon != nil })
    #expect(settings.sidebarPlaces.suffix(2).map(\.source) == [.remotes, .volumes])
    let guide = try String(contentsOf: root.appending(path: "docs/src/keybindings.md"), encoding: .utf8)
    #expect(Action.allCases.allSatisfy { guide.contains("| `\($0.rawValue)` |") })

    let keys = try #require(template.components(separatedBy: "[keybindings]\n").last?.components(separatedBy: "# 既定キーのないアクション").first)
    let assignments = keys.split(separator: "\n").filter { $0.range(of: #"^# ("[^"]+"|\w+) = "[a-z_]+""#, options: .regularExpression) != nil }
    let uncommented = "[keybindings]\n" + assignments.map { $0.dropFirst(2) }.joined(separator: "\n")
    let bindings = try TOMLDecoder().decode(Configuration.self, from: Data(uncommented.utf8))
    #expect(bindings.keybindings == Action.defaults)
    #expect(settings.visualBindings["Space"] == .visualMark)
    #expect(settings.visualBindings["Escape"] == .leaveVisual)
    #expect(settings.visualBindings["Ctrl+["] == .leaveVisual)
}

@Test @MainActor func workspaceUsesFullWidthWhenTabsAreHiddenOrVisible() throws {
    let host = WorkspaceHost()
    let first = PaneWorkspace(first: FilePane())
    let second = PaneWorkspace(first: FilePane())
    host.show(first)
    host.updateTabs(titles: ["Home"], selected: 0)

    func check(_ width: CGFloat, _ tab: PaneWorkspace, showsTabs: Bool = false, showsProgress: Bool = false) throws {
        let content = host.view
        content.frame.size = CGSize(width: width, height: 550)
        content.layoutSubtreeIfNeeded()

        let pane = tab.activePane.view
        let paneBounds = pane.convert(pane.bounds, to: content)
        #expect(abs(paneBounds.minX) < 1)
        #expect(abs(paneBounds.width - width) < 1)
        if showsProgress {
            #expect((12...32).contains(paneBounds.minY))
        } else {
            #expect(abs(paneBounds.minY) < 1)
        }
        let topInset = content.bounds.maxY - paneBounds.maxY
        if showsTabs {
            #expect((25...40).contains(topInset))
        } else {
            #expect(abs(topInset) < 1)
        }

        let list = try #require(tab.activePane.table.enclosingScrollView)
        let listBounds = list.convert(list.bounds, to: content)
        #expect(abs(listBounds.minX) < 1)
        #expect(abs(listBounds.width - width) < 1)
    }

    try check(650, first)
    try check(1530, first)
    host.show(second)
    host.updateTabs(titles: ["Home", "Downloads"], selected: 1)
    try check(1530, second, showsTabs: true)
    host.updateTransfers([FileTransferProgress(id: UUID(), title: "Moving", total: 50, completed: 10)])
    try check(650, second, showsTabs: true, showsProgress: true)
    host.updateTransfers([])
    host.remove(second)
    host.show(first)
    host.updateTabs(titles: ["Home"], selected: 0)
    try check(1530, first)
}

@Test @MainActor func closingMediaRestoresTheOriginalFilePane() {
    let pane = FilePane()
    let tab = PaneWorkspace(first: pane)
    let media = MediaPreviewController(title: "Preview")
    tab.showMedia(media)
    #expect(tab.media === media)
    #expect(tab.panes.count == 1)
    #expect(tab.activePane === pane)
    tab.closeMedia()
    #expect(tab.media == nil)
    #expect(tab.activePane === pane)
    #expect(tab.panes.count == 1)
}

@Test @MainActor func standaloneMediaContainsNoFilePane() {
    let context = FilePane()
    let media = MediaPreviewController(title: "Standalone Preview")
    let tab = PaneWorkspace(media: media, from: context)
    #expect(tab.panes.isEmpty)
    #expect(tab.displaysOnlyMedia)
    #expect(tab.media === media)
    #expect(tab.activePane === context)
    tab.closeMedia()
    #expect(tab.media == nil)
}

@Test @MainActor func nestedSplitBisectsItsOwnPane() {
    let left = FilePane()
    let right = FilePane()
    let bottom = FilePane()
    let tab = PaneWorkspace(first: left)
    tab.view.frame.size = CGSize(width: 960, height: 560)
    tab.split(left, with: right, vertical: true)
    tab.view.layoutSubtreeIfNeeded()
    tab.split(right, with: bottom, vertical: false)
    let outer = tab.view.subviews.first as? NSSplitView
    let inner = outer?.arrangedSubviews.last?.subviews.first as? NSSplitView
    for split in [outer, inner] {
        #expect(split != nil)
        #expect(split?.delegate !== split)
        #expect(split?.responds(to: NSSelectorFromString("toggleSidebar:")) == false)
    }
    for width in [960.0, 1260.0] {
        tab.view.frame.size = CGSize(width: width, height: 560)
        tab.view.layoutSubtreeIfNeeded()
        let l = left.view.convert(left.view.bounds, to: tab.view)
        let r = right.view.convert(right.view.bounds, to: tab.view)
        let b = bottom.view.convert(bottom.view.bounds, to: tab.view)
        #expect(abs(l.width - width / 2) <= 2)
        #expect(abs(r.width - l.width) <= 2)
        #expect(abs(b.width - r.width) <= 2)
        #expect(abs(r.height - b.height) <= 2)
        #expect(abs(l.height - (r.height + b.height)) <= 2)
    }
}
