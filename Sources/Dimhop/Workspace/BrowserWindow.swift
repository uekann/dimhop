import AppKit
import QuickLookUI

@MainActor
private final class SidebarSplitController: NSSplitViewController {
    private var preferredWidth: NSLayoutConstraint?

    func sizeSidebar(_ sidebar: SidebarController) {
        let width = sidebar.view.widthAnchor.constraint(equalToConstant: sidebar.initialWidth)
        // The file columns can scroll when the window narrows. Keep the sidebar width where possible.
        width.priority = .defaultHigh + 1
        width.isActive = true
        preferredWidth = width
    }

    override func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat,
                            ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0, let item = splitViewItems.first, proposedPosition > 0 {
            preferredWidth?.constant = min(max(proposedPosition, item.minimumThickness), item.maximumThickness)
        }
        return proposedPosition
    }
}

@MainActor
final class BrowserWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation, NSSearchFieldDelegate {
    private static let navigationItem = NSToolbarItem.Identifier("Navigation")
    private static let sidebarToggle = NSToolbarItem.Identifier(Action.toggleSidebar.rawValue)
    private static let sidebarDivider = NSToolbarItem.Identifier("dimhop.SidebarDivider")
    private static let searchID = NSToolbarItem.Identifier("FolderSearch")
    private static let directoryID = NSToolbarItem.Identifier("Directory")
    private static let toolbarActions: [(action: Action, symbol: String)] = [
        (.toggleSidebar, "sidebar.left"), (.newTab, "plus.rectangle.on.rectangle"), (.newWindow, "macwindow.badge.plus"),
        (.newFolder, "folder.badge.plus"), (.newFile, "doc.badge.plus"),
        (.splitRight, "rectangle.split.2x1"), (.splitDown, "rectangle.split.1x2"), (.closePane, "rectangle.split.2x1.slash"),
        (.toggleFileIcons, "photo.on.rectangle"), (.togglePathBar, "point.topleft.down.curvedto.point.bottomright.up"),
        (.toggleStatusBar, "rectangle.bottomthird.inset.filled"), (.viewList, "list.bullet"), (.viewColumns, "rectangle.split.3x1"), (.toggleHidden, "eye"),
        (.preview, "eye.circle"), (.info, "info.circle"), (.refresh, "arrow.clockwise"),
        (.copyPath, "link"), (.download, "arrow.down.circle"), (.uploadNow, "arrow.up.circle")
    ]

    private static let toggleTools: Set<Action> = [.viewList, .viewColumns, .toggleHidden, .toggleFileIcons, .togglePathBar, .toggleStatusBar]
    private unowned let application: DimhopApplication
    private let container = SidebarSplitController()
    private let workspace = WorkspaceHost()
    private var tabs: [PaneWorkspace] = []
    private var tabIndex = 0
    private var appearanceObservation: NSKeyValueObservation?
    private var fullScreenChrome: (sidebarCollapsed: Bool, toolbar: NSToolbar?)?
    private var isNativeFullScreen = false
    private let sidebar = SidebarController()
    private let sidebarItem: NSSplitViewItem
    private let searchItem = NSSearchToolbarItem(itemIdentifier: searchID)
    private var navigator: NSSegmentedControl?
    private weak var directoryLabel: NSTextField?
    private var deleteAlert: NSAlert?
    private var deleteSelected = false
    private var input: TextPrompt?
    private weak var searchPrompt: TextPrompt?
    private var chooser: OpenWithController?
    private(set) weak var sharingPicker: FileSharingPicker?
    private var panePicker: PanePicker?
    private var previewPanel: NSPanel?
    private var previewRequest: Task<Void, Never>?
    private var previewItem: BrowserItem?
    private var releaseQuickLookCopy: (() -> Void)?
    private var infoPanel: NSPanel?
    private var pendingKey: (key: String, timestamp: TimeInterval)?
    private var restoreHiddenSidebar = false
    private var shownError: String?
    private let openSettings: (URL) -> Bool
    private let fileOpening = FileOpeningPreferences()
    private(set) var pathBarVisible = true
    private(set) var statusBarVisible = true

    var sidebarVisible: Bool { !sidebarItem.isCollapsed }
    var currentTab: PaneWorkspace { tabs[tabIndex] }
    var activePane: FilePane { currentTab.activePane }
    var model: BrowserModel { activePane.model }
    private var panes: [FilePane] { currentTab.panes }
    var isTextEditing: Bool { (window?.firstResponder as? NSTextView)?.isEditable == true }

    init(application: DimhopApplication, directory: URL?, layout: Configuration.Layout, adopting moved: PaneWorkspace? = nil,
         openSettings: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.application = application
        self.openSettings = openSettings
        // A system sidebar item puts its content inside an inset glass panel on Tahoe.
        // Use a full-height split column so the sidebar can own the surface under the window controls.
        sidebarItem = NSSplitViewItem(viewController: sidebar)
        let browser = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 590),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        super.init(window: browser)
        browser.minSize = NSSize(width: 560, height: 345)
        browser.delegate = self
        browser.acceptsMouseMovedEvents = true
        browser.isReleasedWhenClosed = false
        browser.tabbingMode = .disallowed
        browser.collectionBehavior.insert(.fullScreenPrimary)
        browser.titlebarAppearsTransparent = true
        browser.titlebarSeparatorStyle = .none
        browser.toolbarStyle = .unifiedCompact
        browser.title = "dimhop"
        browser.titleVisibility = .hidden
        browser.setFrameAutosaveName("dimhopBrowser")
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateSidebarBackdrop(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        appearanceObservation = browser.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateSidebarBackdrop(nil) }
        }

        sidebarItem.minimumThickness = 160
        sidebarItem.maximumThickness = 335
        sidebarItem.isCollapsed = application.configuration.value.sidebar?.visible != true
        sidebarItem.canCollapse = true
        sidebarItem.canCollapseFromWindowResize = true
        sidebarItem.isSpringLoaded = true
        sidebarItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        sidebarItem.titlebarSeparatorStyle = .none
        let main = NSSplitViewItem(viewController: workspace)
        main.minimumThickness = 285
        container.addSplitViewItem(sidebarItem)
        container.addSplitViewItem(main)
        container.splitView.isVertical = true
        container.splitView.dividerStyle = .thin
        browser.contentViewController = container

        sidebar.onVisit = { [weak self] url in self?.visit(url) }
        sidebar.onEject = { [weak self] volume in self?.eject(volume) }
        sidebar.onDrop = { [weak self] urls, destination in self?.model.receive(urls, at: destination) }

        workspace.onSelect = { [weak self] index in self?.showTab(index) }
        workspace.onCloseTab = { [weak self] index in self?.closeTab(at: index) }
        workspace.onNewTab = { [weak self] in self?.newTab() }
        workspace.onCancelTransfer = { [weak self] id in self?.application.sync.cancelTransfer(id) }
        if let moved {
            for pane in moved.panes { wire(pane) }
            for preview in moved.previews { wire(preview) }
            tabs.append(moved)
            showTab(0)
        } else { appendTab(at: directory, layout: layout) }
        updateConfiguration(application.configuration.value, previous: nil)
        setupToolbar(browser)
        if !currentTab.displaysOnlyMedia { browser.initialFirstResponder = activePane.table }
        container.sizeSidebar(sidebar)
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
        Self.restoreSidebarToolbarItems(in: toolbar)
        toolbar.isVisible = true
    }

    static func restoreSidebarToolbarItems(in toolbar: NSToolbar) {
        for (previous, current) in [(NSToolbarItem.Identifier.toggleSidebar, sidebarToggle),
                                    (.sidebarTrackingSeparator, sidebarDivider)] {
            guard toolbar.items.contains(where: { $0.itemIdentifier == previous }) else { continue }
            // AppKit may have inserted the new default in addition to the user's saved item.
            if let added = toolbar.items.firstIndex(where: { $0.itemIdentifier == current }) {
                toolbar.removeItem(at: added)
            }
            guard let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == previous }) else { continue }
            toolbar.removeItem(at: index)
            toolbar.insertItem(withItemIdentifier: current, at: index)
        }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarDivider, Self.navigationItem, Self.directoryID, Self.searchID, .space, .flexibleSpace]
            + Self.toolbarActions.map { .init($0.action.rawValue) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarToggle, Self.sidebarDivider, Self.navigationItem, Self.directoryID, .flexibleSpace, Self.searchID]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemID: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if itemID == Self.sidebarDivider {
            return NSTrackingSeparatorToolbarItem(identifier: itemID, splitView: container.splitView, dividerIndex: 0)
        }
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
            if Self.toggleTools.contains(action) {
                let button = NSButton(image: item.image ?? NSImage(), target: self, action: #selector(toggleTool(_:)))
                button.bezelStyle = .texturedRounded
                button.setButtonType(.pushOnPushOff)
                button.identifier = .init(action.rawValue)
                button.setAccessibilityLabel(action.title)
                item.view = button
                updateTool(item, action)
            }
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

    @objc private func toggleTool(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let action = Action(rawValue: raw), canPerform(action) else { return }
        perform(action)
    }

    private func updateTool(_ item: NSToolbarItem, _ action: Action) {
        guard !tabs.isEmpty, let button = item.view as? NSButton else { return }
        button.state = state(for: action)
        let on = button.state == .on
        button.contentTintColor = on ? .controlAccentColor : nil
        button.toolTip = action.title + (on ? tr("（オン）", " (On)") : tr("（オフ）", " (Off)"))
        button.setAccessibilityValue(on ? 1 : 0)
        button.isEnabled = canPerform(action)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let action = Action(rawValue: item.itemIdentifier.rawValue) else { return true }
        if action == .toggleSidebar {
            item.toolTip = sidebarVisible ? tr("サイドバーを隠す", "Hide Sidebar") : action.title
        }
        updateTool(item, action)
        return canPerform(action)
    }

    private func makePane(at directory: URL?) -> FilePane {
        let pane = FilePane()
        wire(pane)
        pane.connect(application.configuration.value, sync: application.sync, directory: directory)
        pane.showBars(path: pathBarVisible, status: statusBarVisible)
        return pane
    }

    private func wire(_ pane: FilePane) {
        pane.onFocus = { [weak self, weak pane] in
            if let pane { self?.activate(pane) }
        }
        pane.onOpen = { [weak self] item in self?.openItems([item]) }
        pane.onChange = { [weak self, weak pane] in
            guard let self, !tabs.isEmpty else { return }
            if activePane === pane { updateChrome() }
            else { updateTransfers() }
        }
        pane.onError = { [weak self, weak pane] issue in
            if let self, !tabs.isEmpty, panes.contains(where: { $0 === pane }) { presentError(issue.message, recovery: issue.recovery) }
        }
        pane.onMenu = { [weak self] in self?.contextMenu(for: $0) ?? NSMenu() }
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
        if fullScreenChrome != nil { setMediaFullScreen(false) }
        if index != tabIndex { currentTab.rememberFocus(); for preview in currentTab.previews { preview.pause() } }
        pendingKey = nil
        tabIndex = index
        workspace.show(currentTab)
        uploadActivityChanged()
        currentTab.focus()
        updateChrome()
    }

    private func closeTab() {
        if fullScreenChrome != nil { window?.toggleFullScreen(nil); return }
        closeTab(at: tabIndex)
    }

    private func closeTab(at index: Int) {
        guard tabs.count > 1 else { window?.performClose(nil); return }
        guard tabs[index].previews.allSatisfy({ $0.plainEditor?.canClose() != false }) else { return }
        let wasSelected = index == tabIndex
        let closed = tabs.remove(at: index)
        for preview in closed.previews { closed.closeMedia(preview) }
        workspace.remove(closed)
        if index < tabIndex { tabIndex -= 1 }
        tabIndex = min(tabIndex, tabs.count - 1)
        if wasSelected { showTab(tabIndex) }
        else { updateChrome() }
    }

    private func split(_ mode: Configuration.Layout, at directory: URL?) {
        guard mode != .single else { return }
        let newPane = makePane(at: model.directory)
        currentTab.split(activePane, with: newPane, vertical: mode == .right)
        if let directory, directory.path != model.directory.path { newPane.model.visit(directory) }
        newPane.focus()
    }

    private func closePane() {
        if fullScreenChrome != nil { window?.toggleFullScreen(nil); return }
        if currentTab.displaysOnlyMedia && currentTab.leafCount == 1 { closeTab(); return }
        if let media = currentTab.media, media.hasFocus || currentTab.displaysOnlyMedia {
            guard media.plainEditor?.canClose() != false else { return }
            currentTab.closeMedia(media)
        } else { _ = currentTab.closeActive() }
        currentTab.focus()
        updateChrome()
    }

    private func choosePane(_ choices: [FilePane], for title: String, completion: @escaping (FilePane) -> Void) {
        if choices.count == 1, let target = choices.first { completion(target); return }
        guard choices.count > 1, let window, window.attachedSheet == nil else { return }
        let picker = PanePicker(title: title, choices: choices, selected: activePane, bindings: application.configuration.value.picker_keybindings, completion: completion)
        panePicker = picker
        picker.show(attachedTo: window) { [weak self] in self?.panePicker = nil }
    }

    private func focusSidebar() {
        if sidebar.hasFocus { leaveSidebar(); return }
        restoreHiddenSidebar = sidebarItem.isCollapsed
        if sidebarItem.isCollapsed {
            sidebarItem.isCollapsed = false
            container.view.layoutSubtreeIfNeeded()
        }
        sidebar.focus()
    }

    private func leaveSidebar() {
        if restoreHiddenSidebar { sidebarItem.isCollapsed = true }
        restoreHiddenSidebar = false
        currentTab.focus(activePane)
    }

    private func sidebarOpen() {
        guard let destination = sidebar.selectedURL else { return }
        choosePane(panes, for: tr("開くペインを選択", "Open in Pane")) { [weak self] in
            self?.leaveSidebar()
            $0.model.visit(destination)
            $0.focus()
        }
    }

    private func direction(_ action: Action) -> PaneDirection? {
        switch action {
        case .paneLeft, .swapPaneLeft: return .left
        case .paneDown, .swapPaneDown: return .down
        case .paneUp, .swapPaneUp: return .up
        case .paneRight, .swapPaneRight: return .right
        default: return nil
        }
    }

    func updateConfiguration(_ config: Configuration, previous: Configuration?) {
        if previous == nil || previous?.sidebar?.translucent != config.sidebar?.translucent {
            setSidebarBackdrop(translucent: config.sidebar?.translucent == true)
        }
        if previous?.appearance?.scheme != config.appearance?.scheme || previous == nil {
            let appearance: NSAppearance?
            switch config.appearance?.scheme ?? .system {
            case .light: appearance = NSAppearance(named: .aqua)
            case .dark: appearance = NSAppearance(named: .darkAqua)
            case .system: appearance = nil
            }
            window?.appearance = appearance
        }
        if let previous, previous.preview?.quick_mode != config.preview?.quick_mode {
            hideQuickLook()
            for tab in tabs {
                for gallery in tab.previews where gallery.gallerySource != nil && tab.leafCount > 1 { tab.closeMedia(gallery) }
            }
        }
        if let previous, previous.sidebar?.visible != config.sidebar?.visible {
            restoreHiddenSidebar = false
            let collapsed = config.sidebar?.visible != true
            if fullScreenChrome != nil { fullScreenChrome?.sidebarCollapsed = collapsed }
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

    @objc private func updateSidebarBackdrop(_ notification: Notification?) {
        setSidebarBackdrop(translucent: application.configuration.value.sidebar?.translucent == true)
    }

    private func setSidebarBackdrop(translucent: Bool) {
        guard let window else { return }
        let blend = translucent && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        window.isOpaque = !blend
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .windowBackgroundColor
            window.backgroundColor = base.withAlphaComponent(blend ? 0.72 : 1)
        }
    }

    func updateSidebar(_ config: Configuration) {
        sidebar.update(config)
        if !tabs.isEmpty && !sidebar.hasFocus { sidebar.select(model.directory) }
    }

    func volumesChanged(_ config: Configuration) {
        updateSidebar(config)
        for tab in tabs { for pane in tab.panes { pane.model.trashVolumesChanged() } }
    }

    func uploadActivityChanged() {
        guard tabs.indices.contains(tabIndex) else { return }
        for pane in currentTab.panes { pane.model.uploadActivityChanged() }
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
        currentTab.focus()
    }

    func windowDidBecomeKey(_ notification: Notification) { updateChrome() }
    func windowWillEnterFullScreen(_ notification: Notification) {
        isNativeFullScreen = true
        setMediaFullScreen(true)
    }

    func windowDidEnterFullScreen(_ notification: Notification) { updateChrome() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { restoreWindowedChrome(); updateChrome() }
    func windowWillExitFullScreen(_ notification: Notification) { restoreWindowedChrome() }
    func windowDidExitFullScreen(_ notification: Notification) { restoreWindowedChrome(); updateChrome() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { isNativeFullScreen = true; updateChrome() }

    private func restoreWindowedChrome() {
        isNativeFullScreen = false
        setMediaFullScreen(false)
    }

    private func setMediaFullScreen(_ enabled: Bool) {
        guard !tabs.isEmpty, let window else { return }
        if enabled {
            guard fullScreenChrome == nil, let media = currentTab.media else { return }
            fullScreenChrome = (sidebarItem.isCollapsed, window.toolbar)
            sidebarItem.isCollapsed = true
            window.toolbar = nil
            currentTab.setMediaFullScreen(true)
            workspace.updateTabs(titles: [], selected: 0)
            workspace.setImmersive(true)
            workspace.updateTransfers([])
            media.focus()
        } else if let chrome = fullScreenChrome {
            currentTab.setMediaFullScreen(false)
            workspace.setImmersive(false)
            sidebarItem.isCollapsed = chrome.sidebarCollapsed
            window.toolbar = chrome.toolbar
            fullScreenChrome = nil
            currentTab.media?.focus()
        }
    }

    func canCloseEditors() -> Bool { tabs.flatMap(\.previews).allSatisfy { $0.plainEditor?.canClose() != false } }
    func windowShouldClose(_ sender: NSWindow) -> Bool { canCloseEditors() }

    func windowWillClose(_ notification: Notification) {
        for tab in tabs { for preview in tab.previews { tab.closeMedia(preview) } }
        previewRequest?.cancel()
        previewPanel?.close()
        sharingPicker?.dismiss()
        infoPanel?.close()
        application.closed(self)
    }

    private func tabTitle(for url: URL) -> String {
        if url.path == SystemTrash.home.path { return tr("ゴミ箱", "Trash") }
        if url.path == URL.dimhopHome.path { return tr("ホーム", "Home") }
        if url.path == application.configuration.value.iCloud.path { return "iCloud Drive" }
        if url.path == "/" { return tr("この Mac", "This Mac") }
        return url.lastPathComponent
    }

    private func updateChrome() {
        guard !tabs.isEmpty, let window else { return }
        if isNativeFullScreen { setMediaFullScreen(true) }
        if fullScreenChrome != nil { return }
        let model = activePane.model
        let all = panes
        for pane in all { pane.updateFocus(isActive: pane === activePane, isSplit: all.count > 1) }
        let name = currentTab.displaysOnlyMedia ? currentTab.media?.titleText ?? "" : tabTitle(for: model.directory)
        if window.title != name { window.title = name }
        directoryLabel?.stringValue = name
        directoryLabel?.toolTip = currentTab.displaysOnlyMedia ? name : model.directory.path
        for item in window.toolbar?.items ?? [] {
            if let action = Action(rawValue: item.itemIdentifier.rawValue) { updateTool(item, action) }
        }
        window.toolbar?.validateVisibleItems()
        workspace.updateTabs(titles: tabs.map { $0.displaysOnlyMedia ? $0.media?.titleText ?? "" : tabTitle(for: $0.activePane.model.directory) }, selected: tabIndex)
        for preview in currentTab.previews {
            if let source = preview.gallerySource {
                preview.updateGallery(using: source.model, sync: application.sync, settings: application.configuration.value.preview)
            }
        }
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
        guard fullScreenChrome == nil else { return }
        let local = tabs.flatMap(\.panes).compactMap { $0.model.transferProgress }
        workspace.updateTransfers(local + application.sync.displayedTransfers + application.sync.iCloud.windowProgress)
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
        if let toolbar = window?.toolbar, toolbar.isVisible,
           toolbar.visibleItems?.contains(where: { $0.itemIdentifier == Self.searchID }) == true {
            searchItem.beginSearchInteraction()
            searchItem.searchField.selectText(nil)
            if searchItem.searchField.currentEditor() != nil { return }
            searchItem.endSearchInteraction()
        }
        ask(.search, label: tr("このフォルダを検索", "Search This Folder"), value: model.query,
            button: tr("検索", "Find")) { [weak self] in self?.model.search($0) }
    }

    private func clearSearch() {
        model.search("")
        searchItem.searchField.stringValue = ""
        searchItem.endSearchInteraction()
        activePane.focus()
    }

    func handleSearchSheet(_ event: NSEvent) -> Bool {
        guard let prompt = searchPrompt, prompt.window === event.window,
              let key = KeyMonitor.name(event), application.configuration.value.bindings[key] == .clearSearch else { return false }
        prompt.closeSheet()
        clearSearch()
        return true
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let rawKey = KeyMonitor.name(event), !tabs.isEmpty else { pendingKey = nil; return false }
        if let editor = currentTab.media, editor.editorHasInput {
            pendingKey = nil
            switch rawKey {
            case "Cmd+C" where editor.plainEditor == nil: editor.copyEditorSelection(); return true
            case "Cmd+V" where editor.plainEditor == nil: editor.pasteIntoEditor(); return true
            case "Cmd+S" where editor.plainEditor != nil: editor.plainEditor?.savePresentingError(); return true
            default: break
            }
            if let action = application.configuration.value.bindings[rawKey],
               event.modifierFlags.contains(.command) || ["Ctrl+Tab", "Ctrl+Shift+Tab"].contains(rawKey) || (event.modifierFlags.contains(.control) && Action.layoutActions.contains(action)),
               Action.layoutActions.contains(action) || [.newWindow, .newTab, .closePane, .closeTab, .nextTab, .previousTab, .firstTab, .lastTab, .focusNextPane].contains(action),
               canPerform(action) {
                perform(action)
                return true
            }
            return false
        }
        let config = application.configuration.value
        let previewAction = config.preview_keybindings?.byKey[rawKey]
        if fullScreenChrome != nil {
            if previewAction == .close { window?.toggleFullScreen(nil); return true }
            if let previewAction, currentTab.media?.handle(previewAction) == true { return true }
            return event.modifierFlags.intersection([.command, .control]).isEmpty
        }
        let inSidebar = sidebar.hasFocus
        let visual = model.visual != nil && !inSidebar ? config.visualBindings : [:]
        let keys = Set(config.bindings.keys)
            .union(visual.keys).union(config.destinations.keys)
        let previous = pendingKey
        pendingKey = nil
        let sequence = previous.flatMap { event.timestamp - $0.timestamp <= 0.8 ? KeyMonitor.sequence($0.key, rawKey, in: keys) : nil }
        let key = sequence ?? rawKey
        let action = visual[key] ?? config.bindings[key]
        if !inSidebar, !isTextEditing, sequence == nil, action == nil, config.destinations[key] == nil,
           !event.isARepeat, KeyMonitor.isPrefix(rawKey, in: keys) {
            pendingKey = (rawKey, event.timestamp)
            return true
        }
        if let media = currentTab.media, !inSidebar, currentTab.displaysOnlyMedia || media.hasFocus,
           sequence == nil, !(action.map(Action.layoutActions.contains) ?? false) {
            if previewAction == .close, window?.styleMask.contains(.fullScreen) == true {
                window?.toggleFullScreen(nil)
                return true
            }
            if previewAction == .close { closePane(); return true }
            if let action = config.bindings[rawKey], direction(action) != nil || action == .focusNextPane {
                if canPerform(action) { perform(action) }
                return true
            }
            if let previewAction, media.handle(previewAction) { return true }
            if event.modifierFlags.intersection([.command, .control]).isEmpty, rawKey != "Tab" {
                switch application.configuration.value.bindings[rawKey] {
                case .closePane: closePane(); return true
                default: return false
                }
            }
        }
        if inSidebar {
            if config.picker_keybindings?.byKey[rawKey] == .cancel || action == .parent { leaveSidebar(); return true }
            if action == .up || action == .down {
                sidebar.moveSelection(action == .up ? -1 : 1)
                return true
            }
            if config.picker_keybindings?.byKey[key] == .accept || action == .open { sidebarOpen(); return true }
        } else if action == .clearSearch || (searchItem.searchField.currentEditor() != nil && config.bindings[key] == .clearSearch) {
            if searchItem.searchField.currentEditor() != nil || (!isTextEditing && !model.query.isEmpty) {
                clearSearch()
                return true
            }
            return false
        }

        guard !isTextEditing else { return false }
        if let destination = config.destinations[key] {
            visit(destination)
            return true
        }
        guard let action else { return false }
        // Native arrow selection and range extensions remain available to Full Keyboard Access.
        if ["Up", "Down"].contains(key), model.visual == nil, ((key == "Up" && action == .up) || (key == "Down" && action == .down)) { return false }
        if action == .deleteToRegister && event.isARepeat { return true }
        if canPerform(action) { perform(action) }
        return true
    }

    func state(for action: Action) -> NSControl.StateValue {
        let isOn: Bool
        switch action {
        case .keepLocal: isOn = !model.selected.isEmpty && model.selected.allSatisfy(model.isPinned)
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
        guard !tabs.isEmpty else { return false }
        if Action.layoutActions.contains(action) {
            guard fullScreenChrome == nil else { return false }
            switch action {
            case .paneToTab: return currentTab.leafCount > 1
            case .tabToWindow, .tabToPaneRight, .tabToPaneDown: return tabs.count > 1
            case .widenPane, .narrowPane: return currentTab.canResize(vertical: true)
            case .growPane, .shrinkPane: return currentTab.canResize(vertical: false)
            default: return direction(action).flatMap { currentTab.adjacent(in: $0) } != nil
            }
        }
        if action == .focusNextPane { return currentTab.leafCount > 1 }
        if let direction = direction(action) { return currentTab.adjacent(in: direction) != nil }
        if currentTab.displaysOnlyMedia {
            switch action {
            case .openTrash, .newTab, .newWindow, .newTabSplitRight, .newTabSplitDown, .closeTab, .closePane, .toggleSidebar, .help: return true
            case .nextTab, .previousTab, .firstTab, .lastTab: return tabs.count > 1
            default: return false
            }
        }
        if model.isTrash, [.newFolder, .newFile, .paste, .moveHere, .duplicate, .extract, .rename, .deleteToRegister].contains(action) { return false }
        let selected = model.selected
        switch action {
        case .clearSearch: return !model.query.isEmpty || searchItem.searchField.currentEditor() != nil
        case .open: return !selected.isEmpty
        case .rename: return selected.count == 1
        case .trash: return !model.isTrash && !selected.isEmpty
        case .emptyTrash: return model.isTrash
        case .keepLocal: return !selected.isEmpty && selected.allSatisfy(model.canPin)
        case .eject: return volumeToEject != nil
        case .cut, .copy, .share, .deleteToRegister: return !selected.isEmpty
        case .extract: return !selected.isEmpty && selected.allSatisfy { !$0.directory && Archive.supports($0.url) }
        case .download: return selected.contains(where: \.needsDownload)
        case .uploadNow: return selected.contains(where: model.canUpload)
        case .removeLocalCopy: return !selected.isEmpty && selected.allSatisfy { $0.canRemoveLocalCopy && !model.isPinned($0) }
        case .revealInFinder: return selected.contains { !$0.remoteOnly || application.sync.visibleURL($0.url) != nil }
        case .duplicate:
            return selected.contains { !$0.remoteOnly }
        case .openWith: return !selected.isEmpty && selected.allSatisfy { !$0.directory }
        case .preview: return currentTab.previews.contains { $0.gallerySource === activePane } || previewPanel?.isVisible == true || selected.contains { !$0.directory || !$0.remoteOnly }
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
        case .closePane: return currentTab.leafCount > 1
        case .visualSelect: return !model.items.isEmpty
        case .visualMark, .leaveVisual: return model.visual != nil
        case .selectAll: return !model.items.isEmpty
        case .deselectAll: return !model.selection.isEmpty
        default: return true
        }
    }

    func perform(_ action: Action) {
        if [.open, .cut, .copy, .extract, .duplicate, .trash, .rename, .copyPath, .copyToOtherPane, .moveToOtherPane,
            .selectAll, .deselectAll].contains(action) { model.leaveVisual() }
        let files = model.selected
        switch action {
        case .up: model.moveSelection(-1)
        case .down: model.moveSelection(1)
        case .firstItem: model.selectBoundary(last: false)
        case .lastItem: model.selectBoundary(last: true)
        case .parent: model.parent()
        case .open: openItems(files)
        case .search: startSearch()
        case .clearSearch: clearSearch()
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
        case .deleteToRegister: model.deleteToRegister(files)
        case .cut: model.cut(files)
        case .eject: if let volume = volumeToEject { eject(volume) }
        case .extract: model.extract(files)
        case .copy: model.copy(files)
        case .share: share(files, in: activePane)
        case .paste: model.paste()
        case .moveHere: model.paste(move: true)
        case .openTrash: visit(model.trashStore.primary)
        case .emptyTrash: if model.isTrash { confirmEmptyTrash() }
        case .keepLocal: model.togglePin(files)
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
        case .focusNextPane: currentTab.focusNext()
        case .paneToTab, .tabToWindow, .tabToPaneRight, .tabToPaneDown, .swapPaneLeft, .swapPaneRight, .swapPaneUp, .swapPaneDown,
             .growPane, .shrinkPane, .narrowPane, .widenPane: rearrange(action)
        case .closePane: closePane()
        case .paneLeft, .paneDown, .paneUp, .paneRight:
            if let direction = direction(action), let leaf = currentTab.adjacent(in: direction) { currentTab.focus(leaf) }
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
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                self.model.copy(files, to: board)
                $0.model.paste(move: action == .moveToOtherPane, from: board)
            }
        case .toggleSidebar:
            restoreHiddenSidebar = false
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                sidebarItem.isCollapsed.toggle()
            } else {
                sidebarItem.animator().isCollapsed = !sidebarItem.isCollapsed
            }
        case .togglePathBar:
            pathBarVisible.toggle()
            for tab in tabs { for pane in tab.panes { pane.showBars(path: pathBarVisible, status: statusBarVisible) } }
        case .toggleStatusBar:
            statusBarVisible.toggle()
            for tab in tabs { for pane in tab.panes { pane.showBars(path: pathBarVisible, status: statusBarVisible) } }
        case .revealInFinder:
            NSWorkspace.shared.activateFileViewerSelecting(files.compactMap { application.sync.visibleURL($0.url) ?? ($0.remoteOnly ? nil : $0.url) })
        }
    }

    private var volumeToEject: URL? {
        if sidebar.hasFocus { return sidebar.ejectableVolume(containing: sidebar.selectedURL) }
        return sidebar.ejectableVolume(containing: model.selected.first?.url) ?? sidebar.ejectableVolume(containing: model.directory)
    }

    private func eject(_ volume: URL) {
        Task { [weak self, application] in
            do {
                try await Task.detached(priority: .userInitiated) { try NSWorkspace.shared.unmountAndEjectDevice(at: volume) }.value
                guard let self else { return }
                for tab in tabs {
                    for pane in tab.panes where pane.model.directory.relativePath(in: volume) != nil {
                        pane.model.visit(.dimhopHome)
                    }
                }
                updateSidebar(application.configuration.value)
            } catch { self?.presentError(error.localizedDescription) }
        }
    }

    private func openItems(_ files: [BrowserItem]) {
        let source = activePane
        let regular = files.filter { !$0.directory }
        guard !regular.isEmpty else {
            if let folder = files.first { source.model.open(folder) }
            return
        }
        let targets = regular.map { (item: $0, handler: fileOpening.handler(for: $0.url)) }
        let groups = Dictionary(grouping: targets, by: \.handler)
        var used = Set<FileOpening>()
        let config = application.configuration.value
        for target in targets where used.insert(target.handler).inserted {
            let items = groups[target.handler]?.map(\.item) ?? []
            switch target.handler {
            case .extract: source.model.extract(items)
            case .system: source.model.openFiles(items)
            case .application(let app): source.model.openFiles(items, with: app)
            case .editor:
                for (index, item) in items.enumerated() {
                    let controller = MediaPreviewController(title: item.name, isEditor: true)
                    display(controller, from: source, inNewTab: index > 0 || (config.preview?.open_in ?? .tab) == .tab)
                    controller.loadEditor(item, using: source.model, settings: config.editor)
                }
            case .preview:
                for (selection, newTab) in MediaSelection.presentations(for: items, placement: config.preview?.open_in ?? .tab) {
                    let controller = MediaPreviewController(title: selection.title)
                    display(controller, from: source, inNewTab: newTab)
                    controller.load(selection, using: source.model, sync: application.sync, settings: config.preview)
                }
            }
        }
    }

    private func display(_ controller: MediaPreviewController, from source: FilePane, inNewTab: Bool) {
        let tab: PaneWorkspace
        // During tiling the pane can still report its width from before the window resize.
        let view = currentTab.view
        let visibleWidth = view.window.map { window in
            window.convertToScreen(view.convert(view.visibleRect, to: nil)).intersection(window.frame).width
        } ?? 0
        if inNewTab || currentTab.media != nil || panes.count > 1 || visibleWidth < 650 {
            tab = PaneWorkspace(media: controller, from: source)
            tabs.append(tab)
            showTab(tabs.count - 1)
        } else {
            tab = currentTab
            tab.showMedia(controller)
        }
        wire(controller)
        tab.focus(controller)
        updateChrome()
    }

    private func wire(_ controller: MediaPreviewController) {
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller, let index = tabs.firstIndex(where: { $0.previews.contains(controller) }) else { return }
            let tab = tabs[index]
            if currentTab === tab, fullScreenChrome != nil { setMediaFullScreen(false) }
            if tab.leafCount == 1 { closeTab(at: index) }
            else {
                guard controller.plainEditor?.canClose() != false else { return }
                tab.closeMedia(controller)
                if currentTab === tab { tab.focus() }
                updateChrome()
            }
        }
    }

    private func rearrange(_ action: Action) {
        guard canPerform(action) else { return }
        let tab = currentTab
        switch action {
        case .paneToTab:
            guard let next = tab.detachToTab() else { return }
            tabs.insert(next, at: tabIndex + 1)
            showTab(tabIndex + 1)
        case .tabToWindow, .tabToPaneRight, .tabToPaneDown:
            tab.rememberFocus()
            let target = max(0, tabIndex - 1)
            workspace.remove(tab)
            tabs.remove(at: tabIndex)
            tabIndex = target
            showTab(target)
            if action == .tabToWindow { application.newWindow(adopting: tab) }
            else { currentTab.merge(tab, vertical: action == .tabToPaneRight); currentTab.focus() }
        case .swapPaneLeft, .swapPaneRight, .swapPaneUp, .swapPaneDown:
            if let direction = direction(action) { tab.swap(in: direction) }
        case .narrowPane, .widenPane, .growPane, .shrinkPane:
            tab.resize(vertical: action == .narrowPane || action == .widenPane, grow: action == .widenPane || action == .growPane)
        default: break
        }
        updateChrome()
    }

    func visit(_ directory: URL) {
        if currentTab.displaysOnlyMedia { newTab(at: directory); return }
        model.visit(directory)
        activePane.focus()
    }

    func openTab(at directory: URL) { newTab(at: directory, layout: .single) }
    private func selectTab(offset: Int) {
        showTab((tabIndex + offset + tabs.count) % tabs.count)
    }

    private func newTab(at url: URL? = nil, layout: Configuration.Layout? = nil) {
        let choice = layout ?? application.configuration.value.tabs?.new_tab_layout ?? .single
        appendTab(at: url ?? model.directory, layout: choice)
    }

    private func share(_ files: [BrowserItem], in pane: FilePane) {
        Task { [weak self] in
            do {
                try await pane.model.share(files) { urls in
                    guard let self, !self.tabs.isEmpty, self.activePane === pane, pane.table.window?.isVisible == true else { return }
                    let picker = FileSharingPicker(urls: urls)
                    self.sharingPicker?.dismiss()
                    self.sharingPicker = picker
                    defer { if self.sharingPicker === picker { self.sharingPicker = nil } }
                    try await picker.show(atSelectionIn: pane.table)
                }
            } catch is CancellationError {
                return
            } catch let error as CocoaError where error.code == .userCancelled {
                return
            } catch {
                pane.model.error = error.localizedDescription
            }
        }
    }

    private func contextMenu(for item: BrowserItem?) -> NSMenu {
        let menu = NSMenu()
        func add(_ actions: [Action]) {
            for action in actions { menu.addItem(application.item(for: action, equivalent: false)) }
        }
        if let item {
            add(item.directory ? [.open, .openInNewTab, .openInOtherPane] : [.open, .openWith, .preview])
            menu.addItem(.separator())
            if !item.directory && Archive.supports(item.url) { add([.extract]) }
            add([.info, .rename, .duplicate, .cut, .deleteToRegister, .copy, .copyPath])
            if panes.count > 1 { add([.copyToOtherPane, .moveToOtherPane]) }
            if item.needsDownload {
                add([.download])
            }
            if model.canPin(item) { add([.keepLocal]) }
            if item.canRemoveLocalCopy {
                add([.removeLocalCopy])
            } else if !item.needsDownload, item.url.relativePath(in: application.configuration.value.iCloud) != nil && !item.directory {
                let label = item.iCloudOnly ? tr("ダウンロード", "Download") : tr("ダウンロードを削除", "Remove Download")
                menu.addItem(ClosureMenuItem(label) { [weak self] in self?.model.iCloudCopy(item, download: item.iCloudOnly) })
            }
            if model.canUpload(item) { add([.uploadNow]) }
            menu.addItem(.separator())
            let pane = activePane
            let files = pane.model.selected
            let shareItem = ClosureMenuItem(Action.share.title) { [weak self] in self?.share(files, in: pane) }
            shareItem.representedObject = Action.share.rawValue
            menu.addItem(shareItem)
            add([.revealInFinder])
            let delete = application.item(for: .trash, equivalent: false)
            if model.selected.contains(where: model.isRemote) { delete.title = tr("削除…", "Delete…") }
            menu.addItem(delete)
        } else {
            add([.newFolder, .newFile, .paste, .moveHere, .copyPath, .refresh])
        }
        if model.isTrash { menu.addItem(.separator()); add([.emptyTrash]) }
        return menu
    }

    private func ask(_ action: Action, label: String, value: String = "", button: String,
                     completion: @escaping (String) -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        let prompt = TextPrompt(title: action.title, label: label, value: value, button: button, completion: completion)
        input = prompt
        if action == .search { searchPrompt = prompt }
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
        case "extract": perform(.extract)
        case "mkdir": model.createFolder(argument)
        case "touch": model.createFile(argument)
        case "q": perform(panes.count > 1 || currentTab.media != nil ? .closePane : .closeTab)
        case "tabclose": perform(.closeTab)
        case "sort":
            if let choice = BrowserSort.parse(argument) { model.changeSort(choice) }
            else {
                presentError("sort name|type|size|date|date modify|date create [asc|desc]")
            }
        case "sync": application.sync.syncNow()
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
        let picker = OpenWithController(files: files.map(\.url), bindings: application.configuration.value.picker_keybindings) { [weak source] in source?.openFiles(files, with: $0) }
        chooser = picker
        picker.show(attachedTo: window)
    }

    private func quickLook() {
        if let previewPanel, previewPanel.isVisible {
            hideQuickLook()
            return
        }
        if let gallery = currentTab.previews.first(where: { $0.gallerySource === activePane }) {
            currentTab.closeMedia(gallery)
            currentTab.focus(activePane)
            updateChrome()
            return
        }
        if application.configuration.value.preview?.quick_mode == .gallery {
            let source = activePane
            let gallery = MediaPreviewController(title: Action.preview.title)
            gallery.gallerySource = source
            currentTab.setActive(source)
            currentTab.showMedia(gallery)
            wire(gallery)
            currentTab.focus(source)
            updateChrome()
            return
        }
        let frame = NSRect(x: 0, y: 0, width: 700, height: 480)
        let panel = previewPanel ?? NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                           backing: .buffered, defer: false)
        if previewPanel == nil {
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.contentView = QLPreviewView(frame: frame, style: .normal)
            NotificationCenter.default.addObserver(self, selector: #selector(endQuickLook(_:)),
                                                   name: NSWindow.willCloseNotification, object: panel)
            panel.center()
            previewPanel = panel
        }
        previewItem = nil
        panel.orderFront(nil)
        updatePreview()
    }

    @objc private func endQuickLook(_ notification: Notification? = nil) {
        previewRequest?.cancel()
        releaseQuickLookCopy?()
        releaseQuickLookCopy = nil
        previewItem = nil
    }

    private func hideQuickLook() {
        endQuickLook()
        previewPanel?.orderOut(nil)
    }

    private func updatePreview() {
        guard let panel = previewPanel, let preview = panel.contentView as? QLPreviewView else { return }
        let item = model.selected.first { !$0.directory || !$0.remoteOnly }
        let sameItem = item != nil && previewItem?.id == item?.id
        if sameItem, let previous = previewItem, let item {
            guard preview.previewItem != nil, previous.modified != item.modified || previous.size != item.size else { return }
        }
        previewItem = item
        previewRequest?.cancel()
        if !sameItem {
            releaseQuickLookCopy?()
            releaseQuickLookCopy = item.flatMap { model.retainLocalCopies([$0]) }
            preview.previewItem = nil
        }
        guard let item else {
            panel.title = Action.preview.title
            return
        }
        panel.title = item.unavailable ? item.name + " — " + tr("ダウンロード中…", "Downloading…") : item.name
        if !model.requiresRemoteRead(item) && !item.nativeCloud {
            preview.previewItem = item.url as NSURL
            return
        }
        let source = model
        previewRequest = Task { [weak self, weak panel, weak preview] in
            do {
                try await source.presentReadOnlyPreview(item) { [weak self, weak panel, weak preview] file in
                    try Task.checkCancellation()
                    guard panel?.isVisible == true, self?.previewItem?.id == item.id else { throw CancellationError() }
                    panel?.title = item.name
                    if preview?.previewItem != nil { preview?.refreshPreviewItem() }
                    else { preview?.previewItem = file as NSURL }
                }
            } catch is CancellationError {
                if !Task.isCancelled { self?.hideQuickLook() }
            } catch {
                guard !Task.isCancelled, panel?.isVisible == true else { return }
                self?.hideQuickLook()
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
        var sections: [NSView] = [header, grid]
        if files.count == 1, !first.directory {
            let picker = FileOpeningPicker(file: first.url, preferences: fileOpening)
            let key = FileOpeningPreferences.typeKey(first.url)
            let label = NSTextField(labelWithString: tr("\(key) を開くアプリ", "Open \(key) Files With"))
            let choice = NSStackView(views: [label, picker])
            choice.orientation = .horizontal
            choice.spacing = 10
            sections.append(choice)
        }
        let content = NSStackView(views: sections)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 16
        let view = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            content.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -18),
            content.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -16)
        ])
        let panel = infoPanel ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 220),
                                        styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = Action.info.title
        panel.minSize = NSSize(width: 290, height: 180)
        panel.contentView = view
        panel.setContentSize(NSSize(width: max(450, content.fittingSize.width + 36),
                                    height: max(180, content.fittingSize.height + 32)))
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
        let title = hasRemote ? tr("削除", "Delete") : tr("ゴミ箱に入れる", "Move to Trash")
        showDeletionSheet(alert, window: window, primary: title) { [weak source] in source?.trash(items) }
    }

    private func confirmEmptyTrash() {
        guard let window, window.attachedSheet == nil else { return }
        let source = model, trash = source.trashStore
        Task {
            let snapshot = await Task.detached(priority: .userInitiated) { trash.snapshot() }.value
            guard model === source, source.isTrash, window.attachedSheet == nil else { return }
            if let issue = snapshot.readError { source.issue = issue; return }
            guard !snapshot.entries.isEmpty else { source.reload(); return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = tr("ゴミ箱の \(snapshot.entries.count) 項目を完全に削除しますか？",
                                   "Permanently delete \(snapshot.entries.count) items in the Trash?")
            alert.informativeText = tr("ローカルで d した項目も含まれます。この操作は取り消せません。",
                                       "This includes local items held for paste with d. This action cannot be undone.")
            showDeletionSheet(alert, window: window, primary: tr("ゴミ箱を空にする", "Empty Trash")) { source.emptyTrash(snapshot) }
        }
    }

    private func showDeletionSheet(_ alert: NSAlert, window: NSWindow, primary title: String, confirmed: @escaping () -> Void) {
        let trash = alert.addButton(withTitle: title)
        trash.hasDestructiveAction = true
        alert.addButton(withTitle: tr("キャンセル", "Cancel"))
        deleteAlert = alert
        selectDeleteButton(false)
        alert.beginSheetModal(for: window) { [weak self] result in
            self?.deleteAlert = nil
            if result == .alertFirstButtonReturn { confirmed() }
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

    private func presentError(_ error: String, recovery: DimhopError.Recovery? = nil) {
        guard let window, window.attachedSheet == nil, shownError != error else { return }
        shownError = error
        let alert = NSAlert()
        alert.messageText = tr("操作を完了できませんでした", "Could Not Complete the Operation")
        alert.informativeText = error
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if recovery != nil { alert.addButton(withTitle: tr("キャンセル", "Cancel")) }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            shownError = nil
            if response == .alertFirstButtonReturn, let recovery, !openSettings(recovery.settingsURL) {
                presentError(tr("システム設定を開けませんでした。「プライバシーとセキュリティ → フルディスクアクセス」を開いてください。",
                                "Could not open System Settings. Open Privacy & Security → Full Disk Access."))
            }
        }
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
