import DimhopCore
import AppKit
import AVKit
import CoreText
import Foundation
import PDFKit
import Testing
import TOMLDecoder
@testable import Dimhop

private func withDirectory(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "dimhop-browser-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

@Test @MainActor func fileContextMenuSharesTheSelectionAndCanBeDismissedWithoutSending() async throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let files = root.appending(path: "files")
    try fm.createDirectory(at: files, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    for name in ["a.txt", "b.txt"] { try Data(name.utf8).write(to: files.appending(path: name)) }
    let config = root.appending(path: "config.toml")
    try Data("[general]\nzoxide_path = \"/usr/bin/true\"".utf8).write(to: config)
    let app = DimhopApplication(configuration: .init(file: config), sync: .init(stateDirectory: root.appending(path: "state")))
    let browser = BrowserWindow(application: app, directory: files, layout: .single)
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    window.makeKeyAndOrderFront(nil)
    let table = browser.activePane.table
    for _ in 0..<100 where table.numberOfRows != 2 { try await Task.sleep(for: .milliseconds(20)) }
    try #require(table.numberOfRows == 2)
    browser.perform(.selectAll)
    let rect = table.rect(ofRow: 1)
    let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown,
        location: table.convert(NSPoint(x: rect.minX + 8, y: rect.midY), to: nil), modifierFlags: [],
        timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    for _ in 0..<100 where table.selectedRowIndexes.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
    let menu = try #require(table.menu(for: event))
    let share = try #require(menu.items.firstIndex { $0.representedObject as? String == Action.share.rawValue })
    #expect(browser.model.selected.count == 2)
    #expect(browser.sharingPicker == nil)
    menu.performActionForItem(at: share)
    for _ in 0..<100 where browser.sharingPicker == nil { try await Task.sleep(for: .milliseconds(20)) }
    try #require(browser.sharingPicker != nil)
    browser.sharingPicker?.dismiss()
    for _ in 0..<120 where browser.sharingPicker != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(browser.sharingPicker == nil)
    browser.perform(.deselectAll)
    #expect(!browser.canPerform(.share))
}

@Test func packagedRcloneIsTheDefaultAndAnExplicitPathTakesPrecedence() throws {
    try withDirectory { root in
        let fm = FileManager.default
        let app = root.appending(path: "dimhop Test.app")
        let macos = app.appending(path: "Contents/MacOS")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "app.dimhop.test", "CFBundleExecutable": "dimhop", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let bundled = macos.appending(path: "rclone")
        let other = URL(fileURLWithPath: "/usr/bin/true")
        try fm.copyItem(at: other, to: bundled)
        let bundle = try #require(Bundle(url: app))
        let selected = try Executable.locate("rclone", bundle: bundle)
        #expect(selected.resolvingSymlinksInPath().path == bundled.resolvingSymlinksInPath().path)
        #expect(try Executable.locate("rclone", configured: other.path, bundle: bundle) == other)
        #expect(throws: DimhopError.self) { try Executable.locate("rclone", configured: root.appending(path: "missing").path, bundle: bundle) }
        try fm.removeItem(at: bundled)
        #expect(throws: DimhopError.self) { try Executable.locate("rclone", bundle: bundle) }
    }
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

@Test @MainActor func remotePathBarWorksWithoutResolvingFileProviderFolders() throws {
    try withDirectory { root in
        let mirror = root.appending(path: "mirror", directoryHint: .isDirectory)
        let provider = root.appending(path: "CloudStorage/test-domain", directoryHint: .isDirectory)
        let state = root.appending(path: "state")
        let profile = Configuration.Remote(id: "test", name: "Test SFTP", type: .sftp, host: "127.0.0.1",
                                           remote_path: "", backingRoot: mirror)
        let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: root.appending(path: "cloud").path),
                                   appearance: .init(file_icons: true), remote: [profile])
        let parent = "資料 #1"
        let child = "100%2F"
        let relative = parent + "/" + child
        let inventory = RemoteInventory(identity: profile.identity(icloud: config.iCloud),
                                       files: [parent: .folder, relative: .folder], directories: [:], trees: ["": .now])
        inventory.save(state.appending(path: "Listings/test.json"))
        let sync = SyncCoordinator(stateDirectory: state)
        sync.stopSync(profile.id)
        sync.configure(config)
        sync.providerRoots = [profile.id: provider]

        let pane = FilePane()
        let directory = provider.appending(path: relative, directoryHint: .isDirectory)
        pane.connect(config, sync: sync, directory: directory)
        #expect(pane.model.visibleDirectory.path == directory.path)
        #expect(!FileManager.default.fileExists(atPath: pane.model.directory.path))
        let bar = pane.pathBar
        try #require(bar.url == nil)
        #expect(!bar.isEditable)
        try #require(bar.pathItems.map(\.title) == [profile.title, parent, child])
        #expect(bar.pathItems.allSatisfy { $0.url == nil && $0.image != nil })
        #expect(bar.pathItems.map { bar.destination(for: $0)?.path } == [
            mirror.path, mirror.appending(path: parent).path, mirror.appending(path: relative).path
        ])

        let parentTarget = try #require(bar.destination(for: bar.pathItems[1]))
        pane.model.visit(parentTarget)
        #expect(pane.model.directory.path == mirror.appending(path: parent).path)
        pane.toggleIcons()
        #expect(bar.url == nil && bar.pathItems.map(\.title) == [profile.title, parent])
        #expect(bar.pathItems.allSatisfy { $0.image == nil })

        pane.model.visit(root)
        pane.connect(config, sync: sync, directory: nil)
        #expect(bar.url?.path == root.standardizedFileURL.path)
        let nativeItem = try #require(bar.pathItems.last)
        #expect(bar.destination(for: nativeItem)?.path == root.standardizedFileURL.path)

        sync.providerRoots = [:]
        pane.model.visit(mirror)
        pane.toggleIcons()
        #expect(bar.url == nil && bar.pathItems.map(\.title) == [profile.title])
        let rootItem = try #require(bar.pathItems.first)
        #expect(bar.destination(for: rootItem)?.path == mirror.path)

        var renamed = config
        renamed.remote?[0].name = "Renamed SFTP"
        pane.connect(renamed, sync: sync, directory: nil)
        #expect(bar.pathItems.map(\.title) == ["Renamed SFTP"])
    }
}

@Test @MainActor func pathBarCanDisplayACloudStoragePathBeforeDomainRegistration() {
    let root = URL.fileProviderStorage
    let domain = root.appending(component: "Test Domain", directoryHint: .isDirectory)
    let child = domain.appending(component: "Remote Only", directoryHint: .isDirectory)
    let bar = FolderPathControl()
    bar.show(child, in: nil, icons: false)
    #expect(bar.url == nil)
    #expect(bar.pathItems.map(\.title) == [root.lastPathComponent, "Test Domain", "Remote Only"])
    #expect(bar.pathItems.map { bar.destination(for: $0)?.path } == [root.path, domain.path, child.path])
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
    groups = ["Workspaces"]
    [[sidebar.place]]
    name = "Work"
    path = "~/Projects"
    key = "g"

    [jumps]
    "Cmd+Shift+P" = "~/Work"

    [keybindings]
    new_tab_split_down = ["Cmd+T"]
    """
    let settings = try Configuration.decode(Data(template.utf8))
    #expect(settings.appearance?.font_size == 14)
    #expect(settings.tabs?.new_tab_layout == .right)
    #expect(settings.tabs?.new_window_layout == .down)
    #expect(settings.bindings["Cmd+T"] == .newTabSplitDown)
    #expect(settings.bindings["j"] == nil)
    #expect(settings.bindings["z"] == nil)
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
    #expect(settings.app_icon == .standard)
    #expect(settings.preview?.image_layout == .paged)
    #expect(settings.preview?.pdf_layout == .paged)
    #expect(settings.editor?.command == "builtin")
    #expect(settings.sidebarPlaces.count == 10)
    #expect(settings.sidebarPlaces.contains { $0.source == .trash && $0.icon == "trash" })
    #expect(settings.sync?.cacheTargetBytes == 20_000_000_000)
    #expect(settings.sidebarPlaces.prefix(7).allSatisfy { $0.icon != nil })
    #expect(settings.sidebarPlaces.suffix(2).map(\.source) == [.remotes, .volumes])
    let guide = try String(contentsOf: root.appending(path: "docs/src/keybindings.md"), encoding: .utf8)
    #expect(Action.allCases.allSatisfy { guide.contains("| `\($0.rawValue)` |") })
    let configGuide = try String(contentsOf: root.appending(path: "docs/src/configuration.md"), encoding: .utf8)
    func checkKeys<K: CodingKey & CaseIterable>(_ keys: K.Type) {
        for key in K.allCases.map(\.stringValue) {
            #expect(template.contains(key), "Template is missing \(key)")
            #expect(configGuide.contains(key), "Configuration guide is missing \(key)")
        }
    }
    checkKeys(Configuration.CodingKeys.self)
    checkKeys(Configuration.General.CodingKeys.self)
    checkKeys(Configuration.Sync.CodingKeys.self)
    checkKeys(Configuration.Sidebar.CodingKeys.self)
    checkKeys(Configuration.Sidebar.Place.CodingKeys.self)
    checkKeys(Configuration.Appearance.CodingKeys.self)
    checkKeys(Configuration.Preview.CodingKeys.self)
    checkKeys(Configuration.Editor.CodingKeys.self)
    checkKeys(Configuration.Tabs.CodingKeys.self)
    checkKeys(Configuration.Remote.CodingKeys.self)
    checkKeys(Configuration.Remote.Retention.CodingKeys.self)

    #expect(settings.bindings["j"] == .down && settings.bindings["Down"] == .down)
    #expect(settings.bindings["Ctrl+W v"] == .splitRight)
    #expect(settings.bindings["d"] == .deleteToRegister && settings.bindings["Cmd+X"] == .cut)
    #expect(settings.bindings["p"] == .paste && settings.bindings["x"] == nil)
    #expect(settings.preview_keybindings?.byKey["Space"] == .playPause)
    #expect(settings.picker_keybindings?.byKey["l"] == .accept)
    let commented = template.components(separatedBy: .newlines).map { "# " + $0 }.joined(separator: "\n")
    let empty = try Configuration.decode(Data(commented.utf8))
    #expect(empty.bindings.isEmpty && empty.visualBindings.isEmpty && empty.destinations.isEmpty)
    #expect(empty.sidebarPlaces.isEmpty && empty.remotes.isEmpty)
    #expect(empty.preview_keybindings == nil && empty.picker_keybindings == nil)
    #expect(settings.visualBindings["Space"] == .visualMark)
    #expect(settings.visualBindings["Escape"] == .leaveVisual)
    #expect(settings.visualBindings["Ctrl+["] == .leaveVisual)
    #expect(settings.bindings["Ctrl+["] == .clearSearch)
}

@Test func guideExamplesLoadWithTheApplicationConfigurationDecoder() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let directory = root.appending(path: "docs/src")
    let pages = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    for page in pages where page.pathExtension == "md" && page.lastPathComponent != "defaults.md" {
        // defaults.md embeds the shipping template, covered by documentedDefaultKeysMatchRuntimeBindings.
        let markdown = try String(contentsOf: page, encoding: .utf8)
        for match in markdown.matches(of: #/(?ms)^```toml\n(.*?)^```$/#) {
            do {
                _ = try Configuration.decode(Data(match.1.utf8))
            } catch {
                Issue.record("\(page.lastPathComponent) contains an invalid configuration example: \(error)")
            }
        }
    }
}

@Test @MainActor func defaultOpeningIsStoredPerFileType() throws {
    let suite = "DimhopTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = FileOpeningPreferences(defaults: defaults)
    let png = URL.local("/tmp/chart.png")
    let svg = URL.local("/tmp/diagram.svg")
    let app = URL.local("/tmp/External Editor.app")
    #expect(preferences.handler(for: png) == .preview)
    #expect(preferences.handler(for: svg) == .preview)
    #expect(preferences.handler(for: .local("/tmp/config.toml")) == .editor)
    #expect(preferences.handler(for: .local("/tmp/config.json")) == .editor)
    preferences.set(.application(app), for: png)
    #expect(FileOpeningPreferences(defaults: defaults).handler(for: .local("/tmp/other.PNG")) == .application(app))
    #expect(preferences.handler(for: svg) == .preview)
    preferences.set(.system, for: svg)
    #expect(preferences.handler(for: svg) == .system)
    preferences.set(.preview, for: svg)
    #expect(preferences.handler(for: svg) == .preview)
}

@Test func previewFitsAndUsesLayoutSpecificKeys() {
    let viewport = CGSize(width: 600, height: 400)
    #expect(PreviewNavigation.fit(CGSize(width: 400, height: 800), in: viewport) == 376.0 / 800)
    #expect(PreviewNavigation.fit(CGSize(width: 1200, height: 400), in: viewport) == 576.0 / 1200)
    #expect(PreviewNavigation.step(for: .left, layout: .paged) == -1)
    #expect(PreviewNavigation.step(for: .down, layout: .paged) == 1)
    #expect(PreviewNavigation.step(for: .up, layout: .paged) == -1)
    #expect(PreviewNavigation.step(for: .right, layout: .paged) == 1)
    #expect(PreviewNavigation.step(for: .down, layout: .continuous) == 1)
    #expect(PreviewNavigation.step(for: .up, layout: .continuous) == -1)
    #expect(PreviewNavigation.zoom(1, action: .zoomIn) == 1.25)
    #expect(PreviewNavigation.zoom(1.25, action: .zoomOut) == 1)
}

@Test func previewReadsLooseSVGFiles() throws {
    try withDirectory { root in
        let file = root.appending(path: "portrait.svg")
        try """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 45 120">
          <rect width="45" height="120" fill="#225588"/>
        </svg>
        """.write(to: file, atomically: true, encoding: .utf8)
        let image = try PreviewImage.load(file)
        #expect(image.size == CGSize(width: 45, height: 120))
    }
}

@Test @MainActor func editorFontSupportsPowerlineAndJapaneseFallback() throws {
    let editor = try EditorSession(settings: .init(command: "/usr/bin/vim", font_name: "Menlo", font_size: 15))
    let primary = editor.terminal.font as CTFont
    #expect(CTFontGetSize(primary) == 15)
    for character: UniChar in [0xe0b0, 0x65e5] {
        let text = String(UnicodeScalar(character)!) as CFString
        let fallback = CTFontCreateForString(primary, text, CFRange(location: 0, length: 1))
        var code = character
        var glyph: CGGlyph = 0
        #expect(CTFontGetGlyphsForCharacters(fallback, &code, &glyph, 1))
        #expect(glyph != 0)
    }
}

@Test @MainActor func appIconSelectionPreservesTOMLAndPersists() throws {
    try withDirectory { root in
        let file = root.appending(path: "config.toml")
        let original = "# Keep this comment\r\n[appearance]\r\nfont_size = 14 # keep me\r\n"
        try original.write(to: file, atomically: true, encoding: .utf8)

        let store = ConfigurationStore(file: file)
        #expect(store.value.appIcon == .standard)
        let first = AppIcon(palette: .blueGray, background: .white)
        try store.setAppIcon(first)
        #expect(store.value.appIcon == first)
        #expect(try String(contentsOf: file, encoding: .utf8) == "app_icon = \"blue-gray-white\"\r\n" + original)

        let quoted = #""app\u005ficon""#
        let otherSettings = "\r\n[jumps]\r\napp_icon = '~/rose-black'\r\n"
        let source = quoted + " = \"\"\"\r\nblue-gray-white\"\"\" # keep this\r\n" + original + otherSettings
        try source.write(to: file, atomically: true, encoding: .utf8)
        let second = AppIcon(palette: .sage, background: .black)
        try store.setAppIcon(second)
        #expect(try String(contentsOf: file, encoding: .utf8)
            == quoted + " = \"sage-black\" # keep this\r\n" + original + otherSettings)
        #expect(ConfigurationStore(file: file).value.appIcon == second)
    }
}

@Test @MainActor func allAppIconsLoadFromTheBundle() throws {
    for palette in AppIcon.Palette.allCases {
        for background in AppIcon.Background.allCases {
            let icon = AppIcon(palette: palette, background: background)
            let decoded = try TOMLDecoder().decode(Configuration.self, from: "app_icon = \"\(icon.rawValue)\"")
            #expect(decoded.appIcon == icon)
            let image = try #require(icon.image)
            #expect(image.representations.contains { $0.pixelsWide == 1024 && $0.pixelsHigh == 1024 })
        }
    }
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
    tab.setMediaFullScreen(true)
    #expect(tab.view.subviews.first === media.view)
    #expect(!pane.view.isDescendant(of: tab.view))
    tab.setMediaFullScreen(false)
    #expect(media.view.isDescendant(of: tab.view))
    #expect(pane.view.isDescendant(of: tab.view))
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

@Test func eachPDFAndVideoGetsItsOwnTabWhileImagesStayTogether() {
    func files(_ names: [String]) -> [BrowserItem] {
        names.map { BrowserItem(url: URL(fileURLWithPath: "/fixture/" + $0), directory: false) }
    }
    let pdf = MediaSelection.presentations(for: files(["A.pdf", "B.pdf", "C.pdf"]))
    #expect(pdf.map { $0.selection.title } == ["A.pdf", "B.pdf", "C.pdf"])
    #expect(pdf.map(\.newTab) == [true, true, true])
    #expect(MediaSelection.presentations(for: files(["A.pdf"])).first?.newTab == true)
    let videos = MediaSelection.presentations(for: files(["A.mov", "B.mp4"]))
    #expect(videos.map(\.newTab) == [true, true])
    let images = MediaSelection.presentations(for: files(["A.png", "B.svg"]))
    #expect(images.count == 1)
    #expect(images.first?.newTab == true)
}

@Test @MainActor func editorDeliversRepeatedKeyDownsToVim() async throws {
    DimhopMain.configureKeyboardRepeat()
    #expect(UserDefaults.standard.object(forKey: "ApplePressAndHoldEnabled") as? Bool == false)
    let file = FileManager.default.temporaryDirectory.appending(path: "dimhop-repeat-\(UUID()).txt")
    try Data("\n".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let editor = try EditorSession(settings: .init(command: "/usr/bin/vim", args: ["-u", "NONE", "-n", "-i", "NONE"]))
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 400), styleMask: .titled, backing: .buffered, defer: false)
    window.contentView = editor.terminal
    window.makeFirstResponder(editor.terminal)
    editor.start(file)
    defer { editor.stop() }
    func press(_ char: String, code: UInt16, repeated: Bool = false) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: char, charactersIgnoringModifiers: char, isARepeat: repeated, keyCode: code))
        editor.terminal.keyDown(with: event)
    }
    try press("i", code: 34)
    try press("l", code: 37)
    for _ in 0..<5 { try press("l", code: 37, repeated: true) }
    editor.terminal.send(txt: "\u{1b}:wq\r")
    let deadline = ContinuousClock.now + .seconds(4)
    while (try? String(contentsOf: file, encoding: .utf8)) != "llllll\n", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(try String(contentsOf: file, encoding: .utf8) == "llllll\n")
}

@Test @MainActor func previewReportsPositionZoomAndRevealsChromeOnlyAtFullScreenEdge() async throws {
    let preview = MediaPreviewController(title: "Fixture")
    let document = PDFDocument()
    for index in 0..<3 {
        let page = PDFPage()
        page.setBounds(NSRect(x: 0, y: 0, width: 400, height: 600), for: .mediaBox)
        document.insert(page, at: index)
    }
    for layout in [Configuration.PreviewLayout.paged, .continuous] {
        let reader = PDFDocumentPreview(document, layout: layout)
        var page = 0, count = 0
        var zoom: CGFloat = 0
        reader.onPosition = { page = $0; count = $1; zoom = $2 }
        reader.frame = NSRect(x: 0, y: 0, width: 550, height: 520)
        reader.layoutSubtreeIfNeeded()
        reader.reportPosition()
        #expect(page == 1 && count == 3 && zoom == 1)
        #expect(reader.handle(.down))
        reader.reportPosition()
        #expect(page == 2)
        #expect(reader.handle(.up))
        #expect(reader.handle(.zoomIn))
        #expect(page == 1 && zoom == 1.25)
        #expect(reader.handle(.fit))
        #expect(zoom == 1)
    }
    let chrome = try #require(preview.view.subviews.first { $0 is NSVisualEffectView })
    preview.setFullScreenAppearance(true)
    #expect(chrome.isHidden)
    preview.view.mouseEntered(with: NSEvent())
    #expect(!chrome.isHidden)
    let deadline = ContinuousClock.now + .seconds(4)
    while !chrome.isHidden, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
    #expect(chrome.isHidden)
    preview.view.mouseEntered(with: NSEvent())
    #expect(!chrome.isHidden)
    preview.view.mouseExited(with: NSEvent())
    #expect(chrome.isHidden)
    final class PreviewWindow: NSWindow {
        var toggles = 0
        override func toggleFullScreen(_ sender: Any?) { toggles += 1 }
    }
    let window = PreviewWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
                               styleMask: [.titled], backing: .buffered, defer: true)
    window.contentViewController = preview
    #expect(preview.handle(.fullscreen))
    #expect(window.toggles == 1)
    #expect(!MediaPreviewController(title: "Vim", isEditor: true).handle(.fullscreen))
    preview.setFullScreenAppearance(false)
    #expect(!chrome.isHidden)
}

@Test @MainActor func continuousImagesCanReachBothEndsWithShortPanoramas() {
    let items = ["A", "B", "C"].map { (URL.local("/" + $0), PreviewImage.svg(NSImage(size: .init(width: 600, height: 45)))) }
    let view = ImageDocumentPreview(items, layout: .continuous)
    var position = 0
    view.onPosition = { current, _, _ in position = current }
    view.frame = .init(x: 0, y: 0, width: 800, height: 600)
    view.layoutSubtreeIfNeeded()
    view.reportPosition()
    #expect(position == 1)
    for (key, expected) in [(PreviewAction.down, 2), (.down, 3), (.up, 2), (.up, 1)] {
        #expect(view.handle(key))
        view.reportPosition()
        #expect(position == expected)
    }
}

@Test @MainActor func toolbarReflectsTheCurrentPaneAndStaysAboveTheSplit() throws {
    try withDirectory { root in
        let settings = root.appending(path: "config.toml")
        try """
        [sidebar]
        visible = true
        [[sidebar.place]]
        name = "日本語のフォルダ名表示テスト"
        path = "\(root.path)"
        """.write(to: settings, atomically: true, encoding: .utf8)
        let app = DimhopApplication(configuration: .init(file: settings), sync: .init(stateDirectory: root))
        let browser = BrowserWindow(application: app, directory: root, layout: .single)
        let window = try #require(browser.window)
        let toolbar = try #require(window.toolbar)
        let controller = try #require(window.contentViewController)
        let split = try #require(controller as? NSSplitViewController)
        window.setContentSize(.init(width: 900, height: 540))
        @MainActor func button(_ action: Action) throws -> (NSToolbarItem, NSButton) {
            let built = browser.toolbar(toolbar, itemForItemIdentifier: .init(action.rawValue), willBeInsertedIntoToolbar: true)
            let item = try #require(built)
            let control = item.view as? NSButton
            return (item, try #require(control))
        }
        let (hiddenItem, hiddenButton) = try button(.toggleHidden)
        let (listItem, listButton) = try button(.viewList)
        let (columnsItem, columnsButton) = try button(.viewColumns)
        #expect(toolbar.isVisible && hiddenButton.state == .off && listButton.state == .on && columnsButton.state == .off)
        browser.perform(.toggleHidden)
        browser.perform(.viewColumns)
        for item in [hiddenItem, listItem, columnsItem] { _ = browser.validateToolbarItem(item) }
        #expect(hiddenButton.state == .on && listButton.state == .off && columnsButton.state == .on)
        browser.perform(.splitRight)
        controller.view.layoutSubtreeIfNeeded()
        #expect(window.toolbar === toolbar)
        let sidebar = try #require(split.splitViewItems.first?.viewController as? SidebarController)
        #expect(sidebar.initialWidth >= 220 && abs(sidebar.view.frame.width - sidebar.initialWidth) <= 1)
        #expect(abs(split.view.convert(split.view.bounds, to: nil).maxY - window.contentView!.bounds.maxY) < 1)
        browser.openTab(at: root)
        controller.view.layoutSubtreeIfNeeded()
        let host = try #require(split.splitViewItems.last?.viewController as? WorkspaceHost)
        let strip = try #require(host.view.subviews.first { $0.accessibilityIdentifier() == "dimhop.tabs" })
        let tabFrame = strip.convert(strip.bounds, to: nil)
        #expect(!strip.isHidden && abs(tabFrame.maxY - window.contentLayoutRect.maxY) < 1)
        #expect(abs(tabFrame.minY - browser.currentTab.view.convert(browser.currentTab.view.bounds, to: nil).maxY) < 1)
        #expect(window.contentView?.hitTest(strip.convert(.init(x: 8, y: 8), to: window.contentView))?.isDescendant(of: strip) == true)
        withExtendedLifetime(app) {}
    }
}

@Test @MainActor func transferDetailsExpireAndFollowThePointerWithOneOrMoreJobs() async throws {
    let host = WorkspaceHost()
    host.view.frame = .init(x: 0, y: 0, width: 900, height: 500)
    let bar = try #require(host.view.subviews.compactMap { $0 as? TransferHoverView }.first)
    let panel = try #require(host.view.subviews.compactMap { $0 as? NSVisualEffectView }.first)
    let list = try #require(host.children.compactMap { $0 as? TransferListController }.first?.view as? TransferHoverView)
    @MainActor func waitForPanelToHide(within timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while !panel.isHidden, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    var first = FileTransferProgress(id: UUID(), title: "First", total: 100)
    let second = FileTransferProgress(id: UUID(), title: "Second", total: 3)
    host.updateTransfers([first])
    #expect(!panel.isHidden)
    let deadline = ContinuousClock.now + .milliseconds(1700)
    while !panel.isHidden, ContinuousClock.now < deadline {
        first.completed += 1
        host.updateTransfers([first])
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(panel.isHidden)
    let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
    bar.mouseEntered(with: event)
    #expect(!panel.isHidden)
    bar.mouseExited(with: event)
    list.mouseEntered(with: event)
    try await Task.sleep(for: .milliseconds(180))
    #expect(!panel.isHidden)
    list.mouseExited(with: event)
    try await waitForPanelToHide(within: .seconds(1))
    #expect(panel.isHidden)
    host.updateTransfers([first, second])
    #expect(!panel.isHidden)
    try await waitForPanelToHide(within: .seconds(2))
    #expect(panel.isHidden)
    bar.mouseEntered(with: event)
    #expect(!panel.isHidden)
    host.updateTransfers([])
    #expect(panel.isHidden && bar.isHidden)
}

@Test @MainActor func cuttingAcrossPanesDefersMovingAndKeepsFailedItems() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-cut-\(UUID())")
    let dest = root.appending(path: "out")
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let sync = SyncCoordinator(stateDirectory: root.appending(path: "state"))
    let from = BrowserModel(), to = BrowserModel()
    from.connect(Configuration(), sync: sync, at: root)
    to.connect(Configuration(), sync: sync, at: dest)
    let board = NSPasteboard(name: .init("dimhop.cut.\(UUID())"))
    defer { board.releaseGlobally() }
    let a = root.appending(path: "a"), b = root.appending(path: "b")
    let copy = dest.appending(path: "b")
    try Data("A".utf8).write(to: a)
    try Data("B".utf8).write(to: b)
    try Data("existing".utf8).write(to: copy)
    let ino = try fm.attributesOfItem(atPath: a.path)[.systemFileNumber] as? NSNumber
    from.cut([a, b].map { BrowserItem(url: $0, directory: false) }, to: board)
    #expect(fm.fileExists(atPath: a.path))
    to.paste(from: board)
    for _ in 0..<100 where to.error == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(to.error != nil)
    #expect(!fm.fileExists(atPath: a.path))
    #expect(try fm.attributesOfItem(atPath: dest.appending(path: "a").path)[.systemFileNumber] as? NSNumber == ino)
    #expect(try Data(contentsOf: copy) == Data("existing".utf8))
    #expect(fm.fileExists(atPath: b.path))
    try fm.removeItem(at: copy)
    to.paste(from: board)
    for _ in 0..<100 where board.pasteboardItems?.isEmpty == false { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!fm.fileExists(atPath: b.path))
    #expect(try Data(contentsOf: copy) == Data("B".utf8))
    #expect(board.pasteboardItems?.isEmpty != false)
}

@Test func expandsZipAndCompressedTarWithoutOverwritingOrEscaping() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-extract-\(UUID())")
    let src = root.appending(path: "src")
    try fm.createDirectory(at: src, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    try Data("hello".utf8).write(to: src.appending(path: "image name.txt"))
    let tar = URL(fileURLWithPath: "/usr/bin/tar")
    for (name, args) in [("test.zip", ["--format", "zip", "-cf"]), ("test.tar.gz", ["-czf"])] {
        let file = root.appending(path: name)
        _ = try await Subprocess.run(tar, args + [file.path, "-C", src.path, "image name.txt"]).checked("tar")
        let output = try await Archive.extract(file, in: root)
        #expect(FileOpening.internalHandler(for: file) == .extract)
        #expect(output.lastPathComponent == (name == "test.zip" ? "test" : "test 2"))
        #expect(try Data(contentsOf: output.appending(path: "image name.txt")) == Data("hello".utf8))
    }
    let invalid = root.appending(path: "unsafe.tar")
    try fm.createSymbolicLink(atPath: src.appending(path: "bad-link").path, withDestinationPath: "../../outside")
    _ = try await Subprocess.run(tar, ["-cf", invalid.path, "-C", src.path, "bad-link"]).checked("tar")
    await #expect(throws: (any Error).self) { try await Archive.extract(invalid, in: root) }
    #expect(!fm.fileExists(atPath: root.appending(path: "unsafe").path))
    #expect(try !fm.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".dimhop-partial-") })
}

@Test @MainActor func sidebarVisibilitySurvivesStandaloneMediaTabs() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "dimhop-tab-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "config.toml")
    try Data("[sidebar]\nvisible = true".utf8).write(to: config)
    for name in ["a.pdf", "b.pdf"] {
        let pdf = PDFDocument()
        pdf.insert(PDFPage(), at: 0)
        try #require(pdf.write(to: root.appending(path: name)))
    }
    let app = DimhopApplication(configuration: .init(file: config), sync: .init(stateDirectory: root.appending(path: "state")))
    let browser = BrowserWindow(application: app, directory: root, layout: .single)
    for _ in 0..<100 where browser.model.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    browser.model.selection = Set(browser.model.items.filter { $0.url.pathExtension == "pdf" }.map(\.id))
    browser.perform(.open)
    #expect(browser.sidebarVisible)
    #expect(browser.canPerform(.nextTab) && browser.canPerform(.toggleSidebar))
    browser.perform(.toggleSidebar)
    browser.perform(.firstTab)
    #expect(!browser.sidebarVisible)
    browser.perform(.lastTab)
    #expect(!browser.sidebarVisible)
    browser.perform(.toggleSidebar)
    browser.perform(.firstTab)
    #expect(browser.sidebarVisible)
    browser.window?.orderOut(nil)
}


@MainActor private func playerView(in view: NSView) -> AVPlayerView? {
    if let player = view as? AVPlayerView { return player }
    for child in view.subviews {
        if let player = playerView(in: child) { return player }
    }
    return nil
}

@MainActor private func layoutTestFrame(_ width: CGFloat, _ height: CGFloat, on screen: NSScreen) -> NSRect {
    // WindowServer limits window height to the usable area, including on a CI virtual display.
    let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
    return NSRect(x: visible.minX, y: visible.minY, width: width, height: min(height, floor(visible.height)))
}

@Test @MainActor func narrowMovieTabKeepsWindowSizeAndCentersTheVideo() async throws {
    let sample = try #require(Bundle.module.url(forResource: "landscape", withExtension: "mp4"))
    let root = URL.temporaryDirectory.appending(path: "dimhop-video-layout-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let movie = root.appending(path: "Clip.mp4")
    try FileManager.default.copyItem(at: sample, to: movie)
    let app = DimhopApplication(configuration: .init(file: root.appending(path: "config.toml")),
                                sync: SyncCoordinator(stateDirectory: root.appending(path: "state")))
    let browser = BrowserWindow(application: app, directory: root, layout: .single)
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    let screen = try #require(window.screen ?? NSScreen.main)
    window.setFrame(layoutTestFrame(770, 850, on: screen), display: true)
    window.orderBack(nil)
    let before = window.frame
    let deadline = ContinuousClock.now + .seconds(8)
    while !browser.model.items.contains(where: { $0.id == movie.path }), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    browser.model.selection = [movie.path]
    browser.perform(.open)
    let preview = try #require(browser.currentTab.media)
    while playerView(in: preview.view)?.isReadyForDisplay != true, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    let player = try #require(playerView(in: preview.view))
    for size in [before.size, layoutTestFrame(600, 780, on: screen).size, layoutTestFrame(960, 530, on: screen).size] {
        if size != before.size { window.setFrame(NSRect(origin: before.origin, size: size), display: true) }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.frame.size == size)
        let rect = player.convert(player.bounds, to: preview.view)
        #expect(abs(rect.width - preview.view.bounds.width) < 1)
        #expect(abs(rect.height - (preview.view.bounds.height - 35)) < 1)
        // AVKit reports the previous frame until its video layer finishes the resize.
        let resizeDeadline = ContinuousClock.now + .seconds(3)
        while (player.videoBounds.isEmpty || abs(player.videoBounds.midX - player.bounds.midX) >= 2 ||
               abs(player.videoBounds.midY - player.bounds.midY) >= 32), ContinuousClock.now < resizeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!player.videoBounds.isEmpty)
        #expect(abs(player.videoBounds.midX - player.bounds.midX) < 2)
        // The inline transport may reserve a strip at the bottom of the picture.
        #expect(abs(player.videoBounds.midY - player.bounds.midY) < 32)
    }
}

@Test(arguments: [false, true], [false, true]) @MainActor
func builtinEditorFillsTheViewportAndKeepsTheWindowFrame(longLog: Bool, split: Bool) async throws {
    let root = URL.temporaryDirectory.appending(path: "dimhop-editor-layout-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: longLog ? "Remote.log" : "Note.txt")
    let line = "operations/list · 取得中 · " + String(repeating: "path/", count: 42) + "\n"
    let contents = longLog ? String(repeating: line, count: 2700) : "First line"
    try Data(contents.utf8).write(to: file)
    let config = root.appending(path: "config.toml")
    let settings = "[sidebar]\nvisible = true\n[preview]\nopen_in = \"\(split ? "split" : "tab")\""
    try Data(settings.utf8).write(to: config)
    let app = DimhopApplication(configuration: .init(file: config), sync: .init(stateDirectory: root.appending(path: "state")))
    let browser = BrowserWindow(application: app, directory: root, layout: .single)
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    // Exercise the preferred split when wide, and its dedicated-tab fallback when tiled.
    let wide = split && !longLog
    window.orderBack(nil)
    let deadline = ContinuousClock.now + .seconds(6)
    while !browser.model.items.contains(where: { $0.id == file.path }), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    let screen = try #require(window.screen ?? NSScreen.main)
    let tiled = layoutTestFrame(wide ? 1200 : 770, 850, on: screen)
    window.setFrame(tiled, display: true)
    window.contentView?.layoutSubtreeIfNeeded()
    let before = window.frame
    browser.model.selection = [file.path]
    let availableWidth = browser.currentTab.view.bounds.width
    #expect(before.size == tiled.size)
    browser.perform(.open)
    let controller = try #require(browser.currentTab.media)
    while controller.plainEditor == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let editor = try #require(controller.plainEditor)
    #expect(browser.currentTab.displaysOnlyMedia == !wide, "Window \(before.size), workspace width \(availableWidth)")
    #expect(browser.sidebarVisible)
    #expect(editor.textView.string == contents)
    for size in [before.size, layoutTestFrame(wide ? 1050 : 615, 740, on: screen).size,
                 layoutTestFrame(920, 550, on: screen).size] {
        if size != before.size { window.setFrame(NSRect(origin: before.origin, size: size), display: true) }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.frame.size == size)
        let clip = editor.scroll.contentView
        let text = editor.textView
        let rect = editor.scroll.convert(editor.scroll.bounds, to: controller.view)
        #expect(abs(rect.width - controller.view.bounds.width) < 1)
        #expect(abs(rect.height - (controller.view.bounds.height - 35)) < 1)
        #expect(abs(text.frame.width - clip.bounds.width) < 1)
        #expect(text.frame.height >= clip.bounds.height - 1)
        if size == before.size {
            #expect(abs(text.visibleRect.minY) < 1, "Initial visible text origin: \(text.visibleRect.minY)")
        }
        let first = text.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
        let viewport = window.convertToScreen(clip.convert(clip.bounds, to: nil))
        #expect(viewport.maxY - first.maxY >= 0 && viewport.maxY - first.maxY < 35)
    }
    if longLog {
        let end = (contents as NSString).length
        editor.textView.scrollRangeToVisible(NSRange(location: end, length: 0))
        #expect(editor.textView.visibleRect.minY > 0)
    }
}

@Test @MainActor func videoKeysUseOneNativeAVKitTransportInWindowAndFullScreen() async throws {
    let sync = SyncCoordinator(stateDirectory: FileManager.default.temporaryDirectory.appending(path: "dimhop-player-test-" + UUID().uuidString))
    let model = BrowserModel()
    let file = try #require(Bundle.module.url(forResource: "landscape", withExtension: "mp4"))
    let controller = MediaPreviewController(title: "Movie")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentViewController = controller
    defer { window.orderOut(nil) }
    controller.load(.video(.init(url: file, directory: false)), using: model, sync: sync, settings: nil)
    for _ in 0..<75 where playerView(in: controller.view) == nil { try await Task.sleep(for: .milliseconds(20)) }
    let native = try #require(playerView(in: controller.view))
    #expect(controller.handle(.playPause))
    #expect(controller.handle(.right))
    #expect(native.controlsStyle == .inline)
    controller.setFullScreenAppearance(true)
    #expect(controller.handle(.left))
    #expect(native.controlsStyle == .floating)
    #expect(playerView(in: controller.view) === native)
}

@Test func browsingSiblingCloudProvidersDoesNotEnqueueICloudActivity() throws {
    try withDirectory { root in
        let actualCloud = root.appending(path: "Mobile Documents/iCloud")
        let providers = root.appending(path: "CloudStorage")
        let nextcloud = providers.appending(path: "Nextcloud")
        try FileManager.default.createDirectory(at: actualCloud, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nextcloud, withIntermediateDirectories: true)
        try Data("third party".utf8).write(to: nextcloud.appending(path: "file.txt"))
        try FileManager.default.createSymbolicLink(at: actualCloud.appending(path: "alias"), withDestinationURL: nextcloud)
        for folder in [providers, nextcloud, actualCloud.appending(path: "alias")] {
            let rows = try BrowserModel.list(folder, search: "", hidden: true, order: .name, ascending: true,
                                             mirror: nil, inventory: [:], iCloud: actualCloud)
            #expect(!rows.isEmpty)
            #expect(rows.allSatisfy { !$0.nativeCloud && !$0.managed && !$0.uploading })
        }
        let linked = try BrowserModel.list(actualCloud, search: "", hidden: true, order: .name, ascending: true,
                                           mirror: nil, inventory: [:], iCloud: actualCloud)
        #expect(linked.first(where: { $0.name == "alias" })?.nativeCloud == false)
    }
}

@Test @MainActor func oneDeleteHidesImmediatelyAndPasteRetriesWithoutOverwriting() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-delete-\(UUID())")
    let source = root.appending(path: "in")
    let destination = root.appending(path: "out")
    for folder in [source, destination] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: root) }
    let name = "dimhop-test-\(UUID()).txt"
    let file = source.appending(path: name), target = destination.appending(path: name)
    try Data("original".utf8).write(to: file)
    try Data("collision".utf8).write(to: target)
    let inode = try fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
    let sync = SyncCoordinator(stateDirectory: root.appending(path: "state"))
    let origin = BrowserModel(), secondPane = BrowserModel(), otherWindow = BrowserModel()
    for pane in [origin, secondPane] { pane.connect(Configuration(), sync: sync, at: source) }
    otherWindow.connect(Configuration(), sync: sync, at: destination)
    let board = NSPasteboard(name: .init("dimhop.deleted.\(UUID())"))
    defer {
        board.releaseGlobally()
        for entry in sync.deletionRegister.entries where entry.original == file {
            if let held = entry.trashURL { try? fm.moveItem(at: held, to: file) }
        }
    }
    for _ in 0..<100 where origin.items.isEmpty || secondPane.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    let row = try #require(origin.items.first)
    origin.deleteToRegister([row], to: board)
    #expect(origin.items.isEmpty && secondPane.items.isEmpty)
    #expect(board.string(forType: DeletionRegister.boardType) != nil && board.string(forType: .fileURL) == nil)
    otherWindow.paste(from: board)
    for _ in 0..<150 where otherWindow.error == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!fm.fileExists(atPath: file.path))
    #expect(try Data(contentsOf: target) == Data("collision".utf8))
    let entry = try #require(sync.deletionRegister.entries.first)
    #expect(entry.original.path == file.path)
    let reopened = DeletionRegister(directory: root.appending(path: "state/DeletedItems"))
    #expect(reopened.entries.first?.id == entry.id)
    try fm.removeItem(at: target)
    otherWindow.paste(from: board)
    for _ in 0..<150 where board.string(forType: DeletionRegister.boardType) != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(try Data(contentsOf: target) == Data("original".utf8))
    #expect(try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber == inode)
    #expect(sync.deletionRegister.entries.isEmpty)
}

@Test @MainActor func keyboardRearrangesNestedPanesWithoutReopeningTheirContents() throws {
    try withDirectory { root in
        let child = root.appending(path: "nested")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let app = DimhopApplication(configuration: .init(file: root.appending(path: "config.toml")), sync: .init(stateDirectory: root.appending(path: "state")))
        let browser = BrowserWindow(application: app, directory: root, layout: .single)
        let window = try #require(browser.window)
        window.setContentSize(.init(width: 1100, height: 650))
        defer { window.orderOut(nil) }
        var timestamp = 1.0
        @MainActor func key(_ character: String, flags: NSEvent.ModifierFlags = [], code: UInt16 = 5) throws {
            timestamp += 0.1
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: timestamp,
                windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: code))
            #expect(browser.handle(event))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        @MainActor func paneKey(_ keyName: String, flags: NSEvent.ModifierFlags = []) throws {
            try key("w", flags: .control, code: 13)
            try key(keyName, flags: flags)
        }
        let first = browser.activePane
        try paneKey("v")
        let right = browser.activePane
        try paneKey("s")
        let moved = browser.activePane
        moved.model.visit(child)
        #expect(browser.currentTab.leafCount == 3 && moved !== right && right !== first)
        let before = moved.view.bounds.size
        try paneKey(">", flags: .shift)
        #expect(moved.view.bounds.width > before.width)
        try paneKey("+", flags: .shift)
        #expect(moved.view.bounds.height > before.height)
        let originalX = moved.view.convert(moved.view.bounds, to: nil).midX
        try paneKey("H", flags: .shift)
        #expect(browser.activePane === moved && moved.view.convert(moved.view.bounds, to: nil).midX < originalX)
        try paneKey("T", flags: .shift)
        #expect(browser.currentTab.leafCount == 1 && browser.activePane === moved)
        try key("g"); try key("v")
        #expect(browser.currentTab.leafCount == 3 && browser.activePane === moved)
        try paneKey("T", flags: .shift)
        try key("g"); try key("W", flags: .shift)
        let new = try #require(NSApplication.shared.windows.compactMap { $0.windowController as? BrowserWindow }.first { $0 !== browser && $0.activePane === moved })
        defer { new.window?.close() }
        #expect(browser.currentTab.leafCount == 2 && new.currentTab.leafCount == 1)
        #expect(new.model === moved.model && new.model.canGoBack && new.model.directory.path == child.path)
    }
}

@Test @MainActor func movingMediaBetweenTabAndPaneKeepsItsControllerAndFocus() {
    let context = FilePane()
    let base = PaneWorkspace(first: context)
    let media = MediaPreviewController(title: "Document")
    let separate = PaneWorkspace(media: media, from: context)
    base.merge(separate, vertical: true)
    #expect(base.leafCount == 2 && base.media === media)
    let moved = base.detachToTab()
    #expect(moved?.displaysOnlyMedia == true && moved?.media === media && base.media == nil)
    #expect(base.activePane === context && base.leafCount == 1)
}

@Test @MainActor func failedDeletionRestoresTheListingInBothPanes() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-rollback-\(UUID())")
    let source = root.appending(path: "source"), state = root.appending(path: "state")
    for url in [source, state] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: root) }
    let file = source.appending(path: "dimhop-test-\(UUID()).txt")
    try Data("original".utf8).write(to: file)
    // An unwritable receipt must roll a Trash move back and clear the pending selection in every browser.
    try Data().write(to: state.appending(path: "DeletedItems"))
    let sync = SyncCoordinator(stateDirectory: state)
    let from = BrowserModel(), other = BrowserModel()
    for model in [from, other] { model.connect(Configuration(), sync: sync, at: source) }
    let board = NSPasteboard(name: .init("dimhop.rollback.\(UUID())"))
    defer { board.releaseGlobally() }
    for _ in 0..<100 where from.items.isEmpty || other.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    from.deleteToRegister([try #require(from.items.first)], to: board)
    #expect(from.items.isEmpty && other.items.isEmpty)
    for _ in 0..<150 where from.error == nil || other.items.isEmpty || from.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    #expect(from.error != nil)
    #expect(from.items.first?.url.path == file.path && other.items.first?.url.path == file.path)
    #expect(try Data(contentsOf: file) == Data("original".utf8))
}

@Test @MainActor func sidebarUsesTheSystemMaterialAndCanBeMadeOpaque() throws {
    try withDirectory { root in
        let settings = root.appending(path: "config.toml")
        try Data("[sidebar]\nvisible = true\ntranslucent = true".utf8).write(to: settings)
        let store = ConfigurationStore(file: settings)
        let app = DimhopApplication(configuration: store, sync: .init(stateDirectory: root))
        let browser = BrowserWindow(application: app, directory: root, layout: .single)
        let window = try #require(browser.window)
        #expect(store.value.sidebarPlaces == Configuration().sidebarPlaces)
        #expect(window.isOpaque == NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        let previous = store.value
        try Data("[sidebar]\nvisible = true\ntranslucent = false".utf8).write(to: settings)
        store.reload()
        browser.updateConfiguration(store.value, previous: previous)
        #expect(window.isOpaque)
        withExtendedLifetime(app) {}
    }
}

@Test func nestedRetentionSettingsRejectAmbiguousPathsAndUnits() throws {
    let base = "[[remote]]\nid = 'fixture'\ntype = 'sftp'\nhost = 'example.test'\nuser = 'fixture'\nremote_path = '/data'\nkeep_days = 30\n"
    let rule = "[[remote.retention]]\npath = 'drafts'\nkeep_minutes = 5\n"
    let config = try Configuration.decode(Data((base + rule).utf8))
    let profile = try #require(config.remotes.first)
    #expect(profile.retentionInterval(for: "drafts/client/file.pdf") == 300)
    #expect(profile.retentionInterval(for: "drafts-old/file.pdf") == 2_592_000.0)
    for bad in [rule + "keep_days = 1", rule + rule, rule + "unknown = 1",
                rule.replacingOccurrences(of: "drafts", with: "../drafts")] {
        #expect(throws: Error.self) { try Configuration.decode(Data((base + bad).utf8)) }
    }
}

@Test @MainActor func imageQueuePublishesBeforeAllFilesAndReprioritizesAnUnfinishedPage() async throws {
    let queue = ImagePreviewQueue(count: 5)
    var started: [Int] = []
    var displayed: [Int] = []
    let task = Task {
        try await queue.run { index in
            started.append(index)
            if index == 2 && started.filter({ $0 == 2 }).count == 1 { try await Task.sleep(for: .seconds(20)) }
            displayed.append(index)
        } failed: { _, error in Issue.record(error) }
    }
    let deadline = ContinuousClock.now + .seconds(3)
    while started.last != 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(displayed == [0, 1])
    queue.select(3)
    try await task.value
    #expect(started == [0, 1, 2, 3, 4, 2])
    #expect(displayed == [0, 1, 3, 4, 2])
}

@Test @MainActor func nativeEditorSavesBOMAndLineEndingsAndRefusesToOverwriteExternalEdits() throws {
    try withDirectory { directory in
        let url = directory.appending(path: "example.json")
        let bom = Data([0xef, 0xbb, 0xbf])
        let original = "{\r\n  \"value\": true\r\n}\r\n"
        try (bom + Data(original.utf8)).write(to: url)
        let editor = try PlainTextEditor(document: EditorDocument(file: url), settings: nil)
        #expect(!editor.dirty)
        let manager = try #require(editor.textView.layoutManager)
        #expect(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 6, effectiveRange: nil) != nil)
        let edited = original.replacingOccurrences(of: "true", with: "false")
        editor.textView.string = edited
        #expect(editor.dirty)
        try editor.save()
        #expect(try Data(contentsOf: url) == bom + Data(edited.utf8))
        #expect(!editor.dirty)
        try Data("other editor".utf8).write(to: url)
        editor.textView.string = "my edits"
        #expect(throws: Error.self) { try editor.save() }
        #expect(editor.dirty)
        #expect(try Data(contentsOf: url) == Data("other editor".utf8))
    }
}

@Test @MainActor func galleryFollowsSelectionAndNormalPreviewUsesAClosableTab() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = root.appending(path: "config.toml")
    try "[sidebar]\nvisible=false\n[preview]\nquick_mode='gallery'".write(to: settings, atomically: true, encoding: .utf8)
    let svg = root.appending(path: "a.svg"), txt = root.appending(path: "b.txt")
    try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20"/></svg>"#.utf8).write(to: svg)
    try Data("text".utf8).write(to: txt)
    let app = DimhopApplication(configuration: .init(file: settings), sync: .init(stateDirectory: root.appending(path: "state")))
    let browser = BrowserWindow(application: app, directory: root, layout: .single)
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    window.contentView?.layoutSubtreeIfNeeded()
    for _ in 0..<100 where browser.model.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    browser.perform(.focusSidebar)
    #expect(browser.sidebarVisible)
    browser.perform(.focusSidebar)
    #expect(!browser.sidebarVisible)
    browser.perform(.toggleSidebar)
    window.contentView?.layoutSubtreeIfNeeded()
    browser.perform(.focusSidebar)
    browser.perform(.focusSidebar)
    #expect(browser.sidebarVisible)
    let tab = browser.currentTab
    browser.model.selection = [svg.path]
    browser.perform(.preview)
    let gallery = try #require(tab.media)
    #expect(gallery.gallerySource === tab.activePane && gallery.titleText == "a.svg" && tab.leafCount == 2)
    browser.perform(.down)
    for _ in 0..<100 where gallery.titleText != "b.txt" { try await Task.sleep(for: .milliseconds(10)) }
    #expect(gallery.titleText == "b.txt" && !gallery.isEditor && browser.currentTab === tab)
    browser.perform(.preview)
    #expect(tab.leafCount == 1)
    browser.model.selection = [svg.path]
    browser.perform(.open)
    #expect(browser.currentTab !== tab && browser.currentTab.displaysOnlyMedia)
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    let close = try #require(descendants(window.contentView!).compactMap { $0 as? NSButton }.first {
        $0.tag == 1 && $0.toolTip?.contains("a.svg") == true && !$0.isHidden && $0.image != nil
    })
    close.performClick(nil)
    #expect(browser.currentTab === tab)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DIMHOP_TEST_EJECT_IMAGE"] == "1"))
@MainActor func ejectActionUnmountsItsOwnDisposableVolume() async throws {
    let name = "dimhop-eject-" + UUID().uuidString
    let image = FileManager.default.temporaryDirectory.appending(path: name + ".dmg")
    let mount = URL(fileURLWithPath: "/Volumes/" + name, isDirectory: true)
    let tool = URL(fileURLWithPath: "/usr/bin/hdiutil")
    @Sendable func diskImage(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw DimhopError("hdiutil \(arguments[0]) · \(process.terminationStatus)") }
    }
    defer { try? FileManager.default.removeItem(at: image) }
    // Mounting a test volume can take seconds. Other windows need the main actor for their timers.
    try await Task.detached {
        try diskImage(["create", "-size", "16m", "-fs", "HFS+", "-volname", name, image.path])
        try diskImage(["attach", "-noautoopen", "-mountpoint", mount.path, image.path])
    }.value
    defer { if FileManager.default.fileExists(atPath: mount.path) { try? diskImage(["detach", mount.path]) } }
    let state = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: state) }
    let app = DimhopApplication(configuration: .init(file: state.appending(path: "config.toml")), sync: .init(stateDirectory: state))
    let browser = BrowserWindow(application: app, directory: mount, layout: .single)
    defer { browser.window?.close(); withExtendedLifetime(app) {} }
    #expect(browser.canPerform(.eject))
    browser.perform(.eject)
    let deadline = ContinuousClock.now + .seconds(12)
    while FileManager.default.fileExists(atPath: mount.path), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(!FileManager.default.fileExists(atPath: mount.path))
}
