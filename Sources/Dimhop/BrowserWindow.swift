import AppKit
import QuickLookUI

@MainActor
final class BrowserWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation, NSSearchFieldDelegate {
    private static let navigationItem = NSToolbarItem.Identifier("Navigation")
    private static let searchID = NSToolbarItem.Identifier("FolderSearch")
    private static let directoryID = NSToolbarItem.Identifier("Directory")
    private static let toolbarActions: [(action: Action, symbol: String)] = [
        (.newTab, "plus.rectangle.on.rectangle"), (.newWindow, "macwindow.badge.plus"),
        (.newFolder, "folder.badge.plus"), (.newFile, "doc.badge.plus"),
        (.splitRight, "rectangle.split.2x1"), (.splitDown, "rectangle.split.1x2"), (.closePane, "rectangle.split.2x1.slash"),
        (.viewList, "list.bullet"), (.viewColumns, "rectangle.split.3x1"), (.toggleHidden, "eye"),
        (.preview, "eye.circle"), (.info, "info.circle"), (.refresh, "arrow.clockwise"),
        (.copyPath, "link"), (.download, "arrow.down.circle"), (.uploadNow, "arrow.up.circle")
    ]

    private unowned let application: DimhopApplication
    private let container = NSSplitViewController()
    private let workspace = WorkspaceHost()
    private var tabs: [PaneWorkspace] = []
    private var tabIndex = 0
    private var savedSidebarCollapse: Bool?
    private let sidebar = SidebarController()
    private let sidebarItem: NSSplitViewItem
    private let searchItem = NSSearchToolbarItem(itemIdentifier: searchID)
    private var navigator: NSSegmentedControl?
    private weak var directoryLabel: NSTextField?
    private var deleteAlert: NSAlert?
    private var deleteSelected = false
    private var input: TextPrompt?
    private var chooser: OpenWithController?
    private var panePicker: PanePicker?
    private var previewPanel: NSPanel?
    private var previewRequest: Task<Void, Never>?
    private var previewItem: BrowserItem?
    private var infoPanel: NSPanel?
    private var pendingKey: (key: String, timestamp: TimeInterval)?
    private var shownError: String?
    private(set) var pathBarVisible = true
    private(set) var statusBarVisible = true

    var sidebarVisible: Bool { !sidebarItem.isCollapsed }
    private var currentTab: PaneWorkspace { tabs[tabIndex] }
    var activePane: FilePane { currentTab.activePane }
    var model: BrowserModel { activePane.model }
    private var panes: [FilePane] { currentTab.panes }
    var isTextEditing: Bool { (window?.firstResponder as? NSTextView)?.isEditable == true }

    init(application: DimhopApplication, directory: URL?, layout: Configuration.Layout) {
        self.application = application
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        let browser = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 590),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        super.init(window: browser)
        browser.minSize = NSSize(width: 560, height: 345)
        browser.delegate = self
        browser.isReleasedWhenClosed = false
        browser.tabbingMode = .disallowed
        browser.collectionBehavior.insert(.fullScreenPrimary)
        browser.toolbarStyle = .unifiedCompact
        browser.title = "dimhop"
        browser.titleVisibility = .hidden
        browser.setFrameAutosaveName("DimhopBrowser")

        sidebarItem.minimumThickness = 148
        sidebarItem.maximumThickness = 335
        sidebarItem.isCollapsed = application.configuration.value.sidebar?.visible == false
        sidebarItem.canCollapse = true
        let main = NSSplitViewItem(viewController: workspace)
        main.minimumThickness = 285
        container.addSplitViewItem(sidebarItem)
        container.addSplitViewItem(main)
        container.splitView.isVertical = true
        container.splitView.dividerStyle = .thin
        browser.contentViewController = container

        sidebar.onVisit = { [weak self] url in self?.visit(url) }
        sidebar.onDrop = { [weak self] urls, destination in self?.model.receive(urls, at: destination) }

        workspace.onSelect = { [weak self] index in self?.showTab(index) }
        workspace.onNewTab = { [weak self] in self?.newTab() }
        workspace.onCancelTransfer = { [weak self] id in self?.application.sync.cancelTransfer(id) }
        appendTab(at: directory, layout: layout)
        updateConfiguration(application.configuration.value, previous: nil)
        setupToolbar(browser)
        browser.initialFirstResponder = activePane.table
        container.splitView.setPosition(178, ofDividerAt: 0)
        updateChrome()
    }

    required init?(coder: NSCoder) { nil }

    private func setupToolbar(_ window: NSWindow) {
        let toolbar = NSToolbar(identifier: "dimhop.browser.toolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true
        toolbar.displayMode = .iconOnly
        toolbar.autosavesConfiguration = true
        searchItem.label = tr("検索", "Search")
        searchItem.paletteLabel = searchItem.label
        searchItem.toolTip = tr("現在のフォルダ内を検索", "Find in the current folder")
        searchItem.searchField.placeholderString = tr("このフォルダを検索", "Search This Folder")
        searchItem.searchField.sendsWholeSearchString = true
        searchItem.searchField.delegate = self
        searchItem.searchField.target = self
        searchItem.searchField.action = #selector(submitSearch)
        searchItem.searchField.setAccessibilityLabel(searchItem.toolTip ?? searchItem.label)
        window.toolbar = toolbar
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, Self.navigationItem, Self.directoryID, Self.searchID, .space, .flexibleSpace]
            + Self.toolbarActions.map { .init($0.action.rawValue) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, Self.navigationItem, Self.directoryID, .flexibleSpace, Self.searchID]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemID: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if itemID == Self.searchID {
            if flag { return searchItem }
            let copy = NSSearchToolbarItem(itemIdentifier: itemID)
            copy.label = searchItem.label
            return copy
        }
        let item = NSToolbarItem(itemIdentifier: itemID)
        if itemID == Self.navigationItem {
            let labels = [Action.back.title, Action.forward.title]
            let images = zip(["chevron.left", "chevron.right"], labels).map {
                NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1) ?? NSImage()
            }
            let control = NSSegmentedControl(images: images, trackingMode: .momentary, target: self, action: #selector(navigate))
            control.segmentStyle = .automatic
            for (index, label) in labels.enumerated() {
                control.setToolTip(label, forSegment: index)
                control.setWidth(32, forSegment: index)
            }
            item.view = control
            item.label = tr("履歴", "History")
            if flag { navigator = control; updateChrome() }
        } else if itemID == Self.directoryID {
            let name = tabTitle(for: model.directory)
            let label = NSTextField(labelWithString: name)
            label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.frame = NSRect(x: 0, y: 0, width: 148, height: 22)
            label.widthAnchor.constraint(equalToConstant: 148).isActive = true
            label.setAccessibilityLabel(tr("現在のフォルダ", "Current Folder"))
            label.toolTip = model.directory.path
            item.view = label
            item.label = tr("フォルダ名", "Folder Name")
            if flag { directoryLabel = label }
        } else if let tool = Self.toolbarActions.first(where: { $0.action.rawValue == itemID.rawValue }) {
            let action = tool.action
            item.image = NSImage(systemSymbolName: tool.symbol, accessibilityDescription: action.title)
            item.label = action.title
            item.toolTip = action.title
            item.target = self
            item.action = #selector(performToolbarAction(_:))
        } else {
            return nil
        }
        item.paletteLabel = item.label
        return item
    }

    @objc private func navigate(_ sender: NSSegmentedControl) {
        perform(sender.selectedSegment == 0 ? .back : .forward)
    }

    @objc private func performToolbarAction(_ sender: NSToolbarItem) {
        if let action = Action(rawValue: sender.itemIdentifier.rawValue), canPerform(action) { perform(action) }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        Action(rawValue: item.itemIdentifier.rawValue).map(canPerform) ?? true
    }

    private func makePane(at directory: URL?) -> FilePane {
        let pane = FilePane()
        pane.onFocus = { [weak self, weak pane] in
            if let pane { self?.activate(pane) }
        }
        pane.onOpen = { [weak self] item in self?.openItems([item]) }
        pane.onChange = { [weak self, weak pane] in
            guard let self, !tabs.isEmpty else { return }
            if activePane === pane { updateChrome() }
            else { updateTransfers() }
        }
        pane.onError = { [weak self, weak pane] error in
            if let self, !tabs.isEmpty, panes.contains(where: { $0 === pane }) { presentError(error) }
        }
        pane.onMenu = { [weak self] in self?.contextMenu(for: $0) ?? NSMenu() }
        pane.connect(application.configuration.value, sync: application.sync, directory: directory)
        pane.showBars(path: pathBarVisible, status: statusBarVisible)
        return pane
    }

    private func activate(_ pane: FilePane) {
        guard !tabs.isEmpty else { return }
        currentTab.setActive(pane)
        updateChrome()
    }

    private func appendTab(at directory: URL?, layout: Configuration.Layout) {
        let first = makePane(at: directory)
        let tab = PaneWorkspace(first: first)
        tabs.append(tab)
        if layout != .single {
            let second = makePane(at: first.model.directory)
            tab.split(first, with: second, vertical: layout == .right)
        }
        showTab(tabs.count - 1)
    }

    private func showTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        if index != tabIndex { currentTab.media?.pause() }
        pendingKey = nil
        tabIndex = index
        workspace.show(currentTab)
        if currentTab.displaysOnlyMedia {
            if savedSidebarCollapse == nil { savedSidebarCollapse = sidebarItem.isCollapsed }
            sidebarItem.isCollapsed = true
        } else if let saved = savedSidebarCollapse {
            savedSidebarCollapse = nil
            sidebarItem.isCollapsed = saved
        }
        if let media = currentTab.media { media.focus() }
        else { activePane.focus() }
        updateChrome()
    }

    private func closeTab() {
        guard tabs.count > 1 else { window?.performClose(nil); return }
        let closed = tabs.remove(at: tabIndex)
        closed.closeMedia()
        workspace.remove(closed)
        tabIndex = min(tabIndex, tabs.count - 1)
        showTab(min(tabIndex, tabs.count - 1))
    }

    private func split(_ mode: Configuration.Layout, at directory: URL?) {
        guard mode != .single else { return }
        let newPane = makePane(at: model.directory)
        currentTab.split(activePane, with: newPane, vertical: mode == .right)
        if let directory, directory.path != model.directory.path { newPane.model.visit(directory) }
        newPane.focus()
    }

    private func closePane() {
        if currentTab.displaysOnlyMedia { closeTab(); return }
        if currentTab.media?.hasFocus == true || (panes.count == 1 && currentTab.media != nil) {
            currentTab.closeMedia()
            activePane.focus()
            return
        }
        if let next = currentTab.closeActive() { next.focus() }
    }

    private func choosePane(_ choices: [FilePane], for title: String, completion: @escaping (FilePane) -> Void) {
        if choices.count == 1, let target = choices.first { completion(target); return }
        guard choices.count > 1, let window, window.attachedSheet == nil else { return }
        let picker = PanePicker(title: title, choices: choices, selected: activePane, completion: completion)
        panePicker = picker
        picker.show(attachedTo: window) { [weak self] in self?.panePicker = nil }
    }

    private func focusSidebar() {
        if sidebar.hasFocus { activePane.focus(); return }
        if sidebarItem.isCollapsed {
            sidebarItem.isCollapsed = false
            container.view.layoutSubtreeIfNeeded()
        }
        sidebar.focus()
    }

    private func sidebarOpen() {
        guard let destination = sidebar.selectedURL else { return }
        choosePane(panes, for: tr("開くペインを選択", "Open in Pane")) {
            $0.model.visit(destination)
            $0.focus()
        }
    }

    private func direction(_ action: Action) -> PaneDirection? {
        switch action {
        case .paneLeft: return .left
        case .paneDown: return .down
        case .paneUp: return .up
        case .paneRight: return .right
        default: return nil
        }
    }

    func updateConfiguration(_ config: Configuration, previous: Configuration?) {
        if previous?.appearance?.scheme != config.appearance?.scheme || previous == nil {
            let appearance: NSAppearance?
            switch config.appearance?.scheme ?? .system {
            case .light: appearance = NSAppearance(named: .aqua)
            case .dark: appearance = NSAppearance(named: .darkAqua)
            case .system: appearance = nil
            }
            window?.appearance = appearance
        }
        if let previous, previous.sidebar?.visible != config.sidebar?.visible {
            let collapsed = config.sidebar?.visible == false
            if savedSidebarCollapse != nil { savedSidebarCollapse = collapsed }
            else { sidebarItem.isCollapsed = collapsed }
        }
        if previous?.sidebar != config.sidebar || previous?.remotes != config.remotes || previous?.iCloud != config.iCloud || previous == nil {
            updateSidebar(config)
        }
        for tab in tabs {
            for pane in tab.panes { pane.connect(config, sync: application.sync, directory: nil) }
        }
        updateChrome()
    }

    func updateSidebar(_ config: Configuration) {
        sidebar.update(config)
        if !tabs.isEmpty && !sidebar.hasFocus { sidebar.select(model.directory) }
    }

    func syncChanged() {
        for tab in tabs { for pane in tab.panes { pane.model.syncChanged() } }
    }

    func iCloudChanged() {
        for tab in tabs { for pane in tab.panes { pane.model.iCloudChanged() } }
    }

    func syncConnected() {
        for tab in tabs { for pane in tab.panes { pane.model.browseRemote() } }
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        activePane.focus()
    }

    func windowDidBecomeKey(_ notification: Notification) { updateChrome() }

    func windowWillClose(_ notification: Notification) {
        for tab in tabs { tab.closeMedia() }
        previewRequest?.cancel()
        previewPanel?.close()
        infoPanel?.close()
        application.closed(self)
    }

    private func tabTitle(for url: URL) -> String {
        if url.path == URL.dimhopHome.path { return tr("ホーム", "Home") }
        if url.path == application.configuration.value.iCloud.path { return "iCloud Drive" }
        if url.path == "/" { return tr("この Mac", "This Mac") }
        return url.lastPathComponent
    }

    private func updateChrome() {
        guard !tabs.isEmpty, let window else { return }
        let model = activePane.model
        let all = panes
        for pane in all { pane.updateFocus(isActive: pane === activePane, isSplit: all.count > 1) }
        let name = currentTab.displaysOnlyMedia ? currentTab.media?.titleText ?? "" : tabTitle(for: model.directory)
        if window.title != name { window.title = name }
        directoryLabel?.stringValue = name
        directoryLabel?.toolTip = currentTab.displaysOnlyMedia ? name : model.directory.path
        window.toolbar?.validateVisibleItems()
        workspace.updateTabs(titles: tabs.map { $0.media?.titleText ?? tabTitle(for: $0.activePane.model.directory) }, selected: tabIndex)
        updateTransfers()
        navigator?.setEnabled(canPerform(.back), forSegment: 0)
        navigator?.setEnabled(canPerform(.forward), forSegment: 1)
        let search = searchItem.searchField
        search.isEnabled = !currentTab.displaysOnlyMedia
        if search.currentEditor() == nil && search.stringValue != model.query { search.stringValue = model.query }
        if !sidebar.hasFocus { sidebar.select(model.directory) }
        if previewPanel?.isVisible == true { updatePreview() }
    }

    func updateTransfers() {
        let local = tabs.flatMap(\.panes).compactMap { $0.model.transferProgress }
        workspace.updateTransfers(local + application.sync.transfers.values + application.sync.iCloud.windowProgress)
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === searchItem.searchField {
            model.search(searchItem.searchField.stringValue)
        }
    }

    @objc private func submitSearch() {
        model.search(searchItem.searchField.stringValue)
        activePane.focus()
    }

    private func startSearch() {
        guard window?.toolbar?.items.contains(where: { $0.itemIdentifier == Self.searchID }) == true else {
            ask(.search, label: tr("このフォルダを検索", "Search This Folder"), value: model.query,
                button: tr("検索", "Find")) { [weak self] in self?.model.search($0) }
            return
        }
        searchItem.beginSearchInteraction()
        searchItem.searchField.selectText(nil)
    }

    private func clearSearch() {
        model.search("")
        searchItem.searchField.stringValue = ""
        searchItem.endSearchInteraction()
        activePane.focus()
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let rawKey = KeyMonitor.name(event), !tabs.isEmpty else { pendingKey = nil; return false }
        if let media = currentTab.media, currentTab.displaysOnlyMedia || media.hasFocus {
            if rawKey == "Escape", window?.styleMask.contains(.fullScreen) == true {
                window?.toggleFullScreen(nil)
                return true
            }
            if rawKey == "Escape" || rawKey == "Ctrl+[" { closePane(); return true }
            if rawKey == "H", !currentTab.displaysOnlyMedia { activePane.focus(); return true }
            if media.handle(rawKey) { return true }
        }
        let config = application.configuration.value
        let inSidebar = sidebar.hasFocus
        let visual = model.visual != nil && !inSidebar ? config.visualBindings : [:]
        let previous = pendingKey
        pendingKey = nil
        var key = rawKey
        if !isTextEditing, !inSidebar, let previous, event.timestamp - previous.timestamp <= 0.8 {
            let sequence = previous.key + rawKey
            if config.bindings[sequence] != nil || visual[sequence] != nil || config.destinations[sequence] != nil {
                key = sequence
            }
        }
        let action = visual[key] ?? config.bindings[key]
        if inSidebar {
            if rawKey == "Escape" || action == .parent { activePane.focus(); return true }
            if action == .up || action == .down {
                sidebar.moveSelection(action == .up ? -1 : 1)
                return true
            }
            if key == "Return" || action == .open { sidebarOpen(); return true }
        } else if rawKey == "Escape" && action == nil {
            if searchItem.searchField.currentEditor() != nil || (!isTextEditing && !model.query.isEmpty) {
                clearSearch()
                return true
            }
        }

        guard !isTextEditing else { return false }
        if let destination = config.destinations[key] {
            visit(destination)
            return true
        }
        if action == nil, !inSidebar, rawKey.count == 1, !event.isARepeat,
           (config.bindings.keys.contains { $0.count == 2 && $0.hasPrefix(rawKey) } ||
            visual.keys.contains { $0.count == 2 && $0.hasPrefix(rawKey) } ||
            config.destinations.keys.contains { $0.count == 2 && $0.hasPrefix(rawKey) }) {
            pendingKey = (rawKey, event.timestamp)
            return true
        }
        guard let action else { return false }
        // Native arrow selection and range extensions remain available to Full Keyboard Access.
        if ["Up", "Down"].contains(key), model.visual == nil, config.keybindings?[key] == nil { return false }
        if action != .none, canPerform(action) { perform(action) }
        return true
    }

    func state(for action: Action) -> NSControl.StateValue {
        let isOn: Bool
        switch action {
        case .toggleHidden: isOn = model.showHidden
        case .toggleSidebar: isOn = sidebarVisible
        case .togglePathBar: isOn = pathBarVisible
        case .toggleStatusBar: isOn = statusBarVisible
        case .toggleFileIcons: isOn = activePane.fileIcons
        case .viewList: isOn = activePane.viewMode == .list
        case .viewColumns: isOn = activePane.viewMode == .columns
        case .visualSelect: isOn = model.visual != nil
        default: isOn = false
        }
        return isOn ? .on : .off
    }

    func canPerform(_ action: Action) -> Bool {
        if currentTab.displaysOnlyMedia {
            switch action {
            case .newTab, .newWindow, .newTabSplitRight, .newTabSplitDown, .closeTab, .closePane, .help: return true
            case .nextTab, .previousTab, .firstTab, .lastTab: return tabs.count > 1
            default: return false
            }
        }
        let selected = model.selected
        switch action {
        case .none: return false
        case .open: return !selected.isEmpty
        case .rename: return selected.count == 1
        case .trash: return !selected.isEmpty
        case .copy: return !selected.isEmpty
        case .download: return selected.contains(where: \.needsDownload)
        case .uploadNow: return selected.contains(where: model.canUpload)
        case .removeLocalCopy: return !selected.isEmpty && selected.allSatisfy(\.canRemoveLocalCopy)
        case .duplicate, .revealInFinder:
            return selected.contains { !$0.remoteOnly }
        case .openWith: return !selected.isEmpty && selected.allSatisfy { !$0.directory }
        case .preview: return previewPanel?.isVisible == true || selected.contains { !$0.directory || !$0.remoteOnly }
        case .info: return !selected.isEmpty
        case .openInNewTab, .openInOtherPane: return selected.count == 1 && selected[0].directory
        case .copyToOtherPane: return panes.count > 1 && selected.contains { !$0.remoteOnly }
        case .moveToOtherPane: return panes.count > 1 && !selected.isEmpty
        case .paste, .moveHere:
            return model.canPaste
        case .back: return model.canGoBack
        case .forward: return model.canGoForward
        case .parent: return model.directory.path != "/"
        case .nextTab, .previousTab, .firstTab, .lastTab: return tabs.count > 1
        case .closePane, .focusNextPane: return panes.count > 1 || currentTab.media != nil
        case .paneLeft, .paneDown, .paneUp, .paneRight:
            if action == .paneRight, currentTab.media != nil { return true }
            if let direction = direction(action) { return currentTab.neighbor(in: direction) != nil }
            return false
        case .visualSelect: return !model.items.isEmpty
        case .visualMark, .leaveVisual: return model.visual != nil
        case .selectAll: return !model.items.isEmpty
        case .deselectAll: return !model.selection.isEmpty
        default: return true
        }
    }

    func perform(_ action: Action) {
        if [.open, .copy, .duplicate, .trash, .rename, .copyPath, .copyToOtherPane, .moveToOtherPane,
            .selectAll, .deselectAll].contains(action) { model.leaveVisual() }
        let files = model.selected
        switch action {
        case .none: break
        case .up: model.moveSelection(-1)
        case .down: model.moveSelection(1)
        case .firstItem: model.selectBoundary(last: false)
        case .lastItem: model.selectBoundary(last: true)
        case .parent: model.parent()
        case .open: openItems(files)
        case .search: startSearch()
        case .command: ask(.command, label: ":", button: tr("実行", "Run")) { [weak self] in self?.command($0) }
        case .jump: ask(.jump, label: "zoxide", button: tr("移動", "Go")) { [weak self] in self?.model.zoxide($0) }
        case .location:
            ask(.location, label: tr("パス", "Path"), value: model.directory.path, button: tr("移動", "Go")) { [weak self] in self?.go($0) }
        case .help: application.showShortcuts()
        case .back: model.history(-1)
        case .forward: model.history(1)
        case .previousTab: selectTab(offset: -1)
        case .nextTab: selectTab(offset: 1)
        case .firstTab: showTab(0)
        case .lastTab: showTab(tabs.count - 1)
        case .newTab: newTab()
        case .newWindow: application.newWindow()
        case .closeTab: closeTab()
        case .rename:
            guard files.count == 1, let file = files.first else { return }
            let source = model
            ask(.rename, label: tr("名前", "Name"), value: file.name, button: tr("変更", "Rename")) { [weak source] in
                source?.rename(file, to: $0)
            }
        case .refresh: model.refresh()
        case .newFolder, .newFile:
            let source = model
            ask(action, label: tr("名前", "Name"), button: tr("作成", "Create")) { [weak source] name in
                if action == .newFolder { source?.createFolder(name) }
                else { source?.createFile(name) }
            }
        case .toggleHidden: model.toggleHidden()
        case .copy: model.copy(files)
        case .paste: model.paste()
        case .moveHere: model.paste(move: true)
        case .trash: confirmTrash(files)
        case .duplicate: model.duplicate(files)
        case .copyPath: model.copyPaths(files)
        case .openWith: openWith(files)
        case .preview: quickLook()
        case .download: model.download(files.filter(\.needsDownload))
        case .uploadNow: model.uploadNow(files)
        case .removeLocalCopy: model.removeLocalCopies(files)
        case .info: showInfo(files)
        case .selectAll: model.selection = Set(model.items.map(\.id))
        case .deselectAll: model.selection = []
        case .splitRight: split(.right, at: nil)
        case .splitDown: split(.down, at: nil)
        case .focusNextPane:
            if let media = currentTab.media, panes.count == 1 {
                if media.hasFocus { activePane.focus() } else { media.focus() }
            } else { currentTab.nextPane?.focus() }
        case .closePane: closePane()
        case .paneLeft, .paneDown, .paneUp, .paneRight:
            if let direction = direction(action), let pane = currentTab.neighbor(in: direction) { pane.focus() }
            else if action == .paneRight { currentTab.media?.focus() }
        case .focusSidebar: focusSidebar()
        case .visualSelect: model.toggleVisual()
        case .visualMark: model.markVisualItem()
        case .leaveVisual: model.leaveVisual(collapse: true)
        case .viewList: activePane.setViewMode(.list)
        case .viewColumns: activePane.setViewMode(.columns)
        case .toggleFileIcons: activePane.toggleIcons()
        case .newTabSplitRight: newTab(layout: .right)
        case .newTabSplitDown: newTab(layout: .down)
        case .openInNewTab:
            if let folder = files.first, folder.directory { newTab(at: folder.url) }
        case .openInOtherPane:
            if let folder = files.first, folder.directory {
                if panes.count == 1 { split(.right, at: folder.url) }
                else {
                    choosePane(panes.filter { $0 !== activePane }, for: Action.openInOtherPane.title) {
                        $0.model.visit(folder.url)
                        $0.focus()
                    }
                }
            }
        case .copyToOtherPane, .moveToOtherPane:
            choosePane(panes.filter { $0 !== activePane }, for: action.title) {
                let sources = action == .moveToOtherPane ? files : files.filter { !$0.remoteOnly }
                $0.model.receive(sources.map(\.url), at: $0.model.directory, move: action == .moveToOtherPane)
            }
        case .toggleSidebar: container.toggleSidebar(nil)
        case .togglePathBar:
            pathBarVisible.toggle()
            for tab in tabs { for pane in tab.panes { pane.showBars(path: pathBarVisible, status: statusBarVisible) } }
        case .toggleStatusBar:
            statusBarVisible.toggle()
            for tab in tabs { for pane in tab.panes { pane.showBars(path: pathBarVisible, status: statusBarVisible) } }
        case .revealInFinder:
            NSWorkspace.shared.activateFileViewerSelecting(files.filter { !$0.remoteOnly }.map(\.url))
        }
    }

    private func openItems(_ files: [BrowserItem]) {
        guard let selection = MediaSelection(files) else {
            let regular = files.filter { !$0.directory }
            if !regular.isEmpty { model.openFiles(regular) }
            else if let folder = files.first { model.open(folder) }
            return
        }
        let source = activePane
        let controller = MediaPreviewController(title: selection.title)
        let tab: PaneWorkspace
        if selection.isVideo || panes.count > 1 || currentTab.view.bounds.width < 650 {
            tab = PaneWorkspace(media: controller, from: source)
            tabs.append(tab)
            showTab(tabs.count - 1)
        } else {
            tab = currentTab
            tab.showMedia(controller)
        }
        controller.onClose = { [weak self, weak tab] in
            guard let self, let tab, self.currentTab === tab else { return }
            self.closePane()
        }
        controller.load(selection, using: source.model, sync: application.sync)
        controller.focus()
        updateChrome()
    }

    func visit(_ directory: URL) {
        if currentTab.displaysOnlyMedia { newTab(at: directory); return }
        model.visit(directory)
        activePane.focus()
    }
    private func selectTab(offset: Int) {
        showTab((tabIndex + offset + tabs.count) % tabs.count)
    }

    private func newTab(at url: URL? = nil, layout: Configuration.Layout? = nil) {
        let choice = layout ?? application.configuration.value.tabs?.new_tab_layout ?? .single
        appendTab(at: url ?? model.directory, layout: choice)
    }

    private func contextMenu(for item: BrowserItem?) -> NSMenu {
        let menu = NSMenu()
        func add(_ actions: [Action]) {
            for action in actions { menu.addItem(application.item(for: action, equivalent: false)) }
        }
        if let item {
            add(item.directory ? [.open, .openInNewTab, .openInOtherPane] : [.open, .openWith, .preview])
            menu.addItem(.separator())
            add([.info, .rename, .duplicate, .copy, .copyPath])
            if panes.count > 1 { add([.copyToOtherPane, .moveToOtherPane]) }
            if item.needsDownload {
                add([.download])
            } else if item.canRemoveLocalCopy {
                add([.removeLocalCopy])
            } else if item.url.relativePath(in: application.configuration.value.iCloud) != nil && !item.directory {
                let label = item.iCloudOnly ? tr("ダウンロード", "Download") : tr("ダウンロードを削除", "Remove Download")
                menu.addItem(ClosureMenuItem(label) { [weak self] in self?.model.iCloudCopy(item, download: item.iCloudOnly) })
            }
            if model.canUpload(item) { add([.uploadNow]) }
            menu.addItem(.separator())
            add([.revealInFinder])
            let delete = application.item(for: .trash, equivalent: false)
            if model.selected.contains(where: model.isRemote) { delete.title = tr("削除…", "Delete…") }
            menu.addItem(delete)
        } else {
            add([.newFolder, .newFile, .paste, .moveHere, .copyPath, .refresh])
        }
        return menu
    }

    private func ask(_ action: Action, label: String, value: String = "", button: String,
                     completion: @escaping (String) -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        let prompt = TextPrompt(title: action.title, label: label, value: value, button: button, completion: completion)
        input = prompt
        prompt.show(attachedTo: window)
    }

    private func go(_ text: String) {
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let url = path.hasPrefix("/") || path.hasPrefix("~") ? URL.local(path) : model.directory.appending(path: path)
        model.visit(url)
        activePane.focus()
    }

    private func command(_ text: String) {
        let parts = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        guard let name = parts.first else { return }
        let argument = parts.count > 1 ? parts[1] : ""
        switch name {
        case "j", "z": model.zoxide(argument)
        case "cd": go(argument)
        case "tabnew": newTab(at: folderURL(argument))
        case "new", "window": application.newWindow(directory: folderURL(argument))
        case "vsplit": split(.right, at: folderURL(argument))
        case "split": split(.down, at: folderURL(argument))
        case "mkdir": model.createFolder(argument)
        case "touch": model.createFile(argument)
        case "q": perform(panes.count > 1 ? .closePane : .closeTab)
        case "tabclose": perform(.closeTab)
        case "sort":
            if let choice = BrowserSort.parse(argument) { model.changeSort(choice) }
            else {
                presentError("sort name|type|size|date|date modify|date create [asc|desc]")
            }
        case "sync": application.sync.requestSync()
        case "reload": application.configuration.reload(); model.reload()
        case "help", "h": application.showShortcuts()
        default:
            if let action = Action(rawValue: name), canPerform(action) { perform(action) }
            else { presentError(tr("実行できないコマンド", "Command unavailable") + " · " + name) }
        }
    }

    private func folderURL(_ text: String) -> URL? {
        guard !text.isEmpty else { return nil }
        return text.hasPrefix("/") || text.hasPrefix("~") ? URL.local(text) : model.directory.appending(path: text)
    }

    private func openWith(_ files: [BrowserItem]) {
        guard let window, window.attachedSheet == nil, !files.isEmpty else { return }
        let source = model
        let picker = OpenWithController(files: files.map(\.url)) { [weak source] in source?.openFiles(files, with: $0) }
        chooser = picker
        picker.show(attachedTo: window)
    }

    private func quickLook() {
        if let previewPanel, previewPanel.isVisible {
            previewRequest?.cancel()
            previewPanel.orderOut(nil)
            return
        }
        let frame = NSRect(x: 0, y: 0, width: 700, height: 480)
        let panel = previewPanel ?? NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                           backing: .buffered, defer: false)
        if previewPanel == nil {
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.contentView = QLPreviewView(frame: frame, style: .normal)
            panel.center()
            previewPanel = panel
        }
        previewItem = nil
        panel.orderFront(nil)
        updatePreview()
    }

    private func updatePreview() {
        guard let panel = previewPanel, let preview = panel.contentView as? QLPreviewView else { return }
        let item = model.selected.first { !$0.directory || !$0.remoteOnly }
        guard previewItem?.id != item?.id || item == nil else { return }
        previewItem = item
        previewRequest?.cancel()
        preview.previewItem = nil
        guard let item else {
            panel.title = Action.preview.title
            return
        }
        panel.title = item.unavailable ? item.name + " — " + tr("ダウンロード中…", "Downloading…") : item.name
        if !item.unavailable {
            preview.previewItem = item.url as NSURL
            return
        }
        let source = model
        previewRequest = Task { [weak self, weak panel, weak preview] in
            do {
                let file = try await source.localURL(for: item)
                try Task.checkCancellation()
                guard panel?.isVisible == true else { return }
                panel?.title = item.name
                preview?.previewItem = file as NSURL
            } catch is CancellationError {
                if !Task.isCancelled { panel?.orderOut(nil) }
            } catch {
                guard !Task.isCancelled, panel?.isVisible == true else { return }
                panel?.orderOut(nil)
                self?.presentError(error.localizedDescription)
            }
        }
    }

    private func showInfo(_ files: [BrowserItem]) {
        guard let first = files.first else { return }
        let date = Date.FormatStyle(date: .abbreviated, time: .shortened)
        let rows: [(String, String)]
        let title: String
        if files.count == 1 {
            title = first.name
            rows = [
                (tr("種類", "Kind"), first.typeLabel),
                (tr("サイズ", "Size"), first.sizeLabel),
                (tr("場所", "Where"), first.url.deletingLastPathComponent().path),
                (tr("作成日", "Created"), first.created?.formatted(date) ?? "–"),
                (tr("変更日", "Modified"), first.modified?.formatted(date) ?? "–"),
                (tr("保存状態", "Storage"), first.storageLabel)
            ]
        } else {
            title = tr("\(files.count) 項目", "\(files.count) Items")
            rows = [(tr("ファイル", "Files"), String(files.filter { !$0.directory }.count)),
                    (tr("フォルダ", "Folders"), String(files.filter(\.directory).count)),
                    (tr("場所", "Where"), model.directory.path)]
        }
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 15, weight: .semibold)
        header.lineBreakMode = .byTruncatingMiddle
        let grid = NSGridView(views: rows.map { label, value in
            let key = NSTextField(labelWithString: label)
            key.textColor = .secondaryLabelColor
            let text = NSTextField(wrappingLabelWithString: value)
            text.isSelectable = true
            text.preferredMaxLayoutWidth = 320
            return [key, text]
        })
        grid.columnSpacing = 16
        grid.rowSpacing = 8
        let content = NSStackView(views: [header, grid])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 16
        let view = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            content.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -18)
        ])
        let panel = infoPanel ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 220),
                                        styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = Action.info.title
        panel.minSize = NSSize(width: 290, height: 180)
        panel.contentView = view
        panel.isReleasedWhenClosed = false
        if infoPanel == nil { panel.center() }
        infoPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func confirmTrash(_ files: [BrowserItem]) {
        let items = files
        let source = model
        guard let window, window.attachedSheet == nil, let first = items.first else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        let hasRemote = items.contains(where: source.isRemote)
        if hasRemote {
            alert.messageText = items.count == 1 ? tr("「\(first.name)」を削除しますか？", "Delete “\(first.name)”?")
                : tr("\(items.count) 項目を削除しますか？", "Delete \(items.count) items?")
            alert.informativeText = tr("リモートの項目は完全に削除します。この操作は取り消せません。",
                                       "Remote items are permanently deleted. This action cannot be undone.")
        } else if items.count == 1 {
            alert.messageText = tr("「\(first.name)」をゴミ箱に入れますか？", "Move “\(first.name)” to the Trash?")
        } else {
            alert.messageText = tr("\(items.count) 項目をゴミ箱に入れますか？", "Move \(items.count) items to the Trash?")
        }
        let trash = alert.addButton(withTitle: hasRemote ? tr("削除", "Delete") : tr("ゴミ箱に入れる", "Move to Trash"))
        trash.hasDestructiveAction = true
        alert.addButton(withTitle: tr("キャンセル", "Cancel"))
        deleteAlert = alert
        selectDeleteButton(false)
        alert.beginSheetModal(for: window) { [weak self, weak source] result in
            self?.deleteAlert = nil
            if result == .alertFirstButtonReturn { source?.trash(items) }
        }
        selectDeleteButton(false)
    }

    private func selectDeleteButton(_ delete: Bool) {
        guard let alert = deleteAlert else { return }
        deleteSelected = delete
        let primary = alert.buttons[0]
        let cancel = alert.buttons[1]
        primary.keyEquivalent = delete ? "\r" : ""
        cancel.keyEquivalent = delete ? "\u{1B}" : "\r"
        let selected = delete ? primary : cancel
        alert.window.defaultButtonCell = selected.cell as? NSButtonCell
        alert.window.makeFirstResponder(selected)
    }

    func handleDeleteSheet(_ event: NSEvent) -> Bool {
        guard let alert = deleteAlert, alert.window === event.window,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 123, 126: selectDeleteButton(false)
        case 124, 125: selectDeleteButton(true)
        case 36, 76: alert.buttons[deleteSelected ? 0 : 1].performClick(nil)
        case 53: alert.buttons[1].performClick(nil)
        default: return false
        }
        return true
    }

    private func presentError(_ error: String) {
        guard let window, window.attachedSheet == nil, shownError != error else { return }
        shownError = error
        let alert = NSAlert()
        alert.messageText = tr("操作を完了できませんでした", "Could Not Complete the Operation")
        alert.informativeText = error
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { [weak self] _ in self?.shownError = nil }
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let invoke: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        invoke = action
        super.init(title: title, action: #selector(activate), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    @objc private func activate() { invoke() }
}
