import AppKit
import Combine
import SwiftUI

@main
enum DimhopMain {
    @MainActor
    static func main() {
        configureKeyboardRepeat()
        let app = NSApplication.shared
        let delegate = DimhopApplication(configuration: .init(), sync: .init())
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    static func configureKeyboardRepeat() {
        let defaults = UserDefaults.standard
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["ApplePressAndHoldEnabled"] = false
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}

@MainActor
final class DimhopApplication: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let configuration: ConfigurationStore
    let sync: SyncCoordinator
    private lazy var provider = ProviderHost(sync: sync)
    private var browsers: [BrowserWindow] = []
    private var settingsWindow: NSWindow?
    private var shortcutsWindow: NSWindow?
    private var observation = Set<AnyCancellable>()
    private var timer: Timer?
    private var monitor: Any?

    init(configuration: ConfigurationStore, sync: SyncCoordinator) {
        self.configuration = configuration
        self.sync = sync
        super.init()
    }

    private var activeBrowser: BrowserWindow? { NSApp.keyWindow?.windowController as? BrowserWindow }
    private var textEditing: Bool { (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable == true }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.applicationIconImage = configuration.value.appIcon.image
        buildMenus(configuration.value)
        if configuration.issue == nil { sync.configure(configuration.value); provider.configure(configuration.value) }
        sync.$revision.dropFirst().throttle(for: .milliseconds(180), scheduler: DispatchQueue.main, latest: true).sink { [weak self] _ in
            if let self { self.provider.changed(); for browser in self.browsers { browser.syncChanged() } }
        }.store(in: &observation)
        sync.uploadActivity.throttle(for: .milliseconds(150), scheduler: DispatchQueue.main, latest: true).sink { [weak self] in
            guard let self else { return }
            for browser in browsers { browser.uploadActivityChanged() }
        }.store(in: &observation)
        sync.$providerRoots.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            if let self { for browser in self.browsers { browser.syncChanged() } }
        }.store(in: &observation)
        sync.$transfers.map { _ in () }.merge(with: sync.$spaceNeeded.map { _ in () }).receive(on: DispatchQueue.main).sink { [weak self] _ in
            if let self { for browser in self.browsers { browser.updateTransfers() } }
        }.store(in: &observation)
        sync.iCloud.$progress.receive(on: DispatchQueue.main).sink { [weak self] _ in
            if let self { for browser in self.browsers { browser.updateTransfers() } }
        }.store(in: &observation)
        sync.iCloud.$revision.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            if let self { for browser in self.browsers { browser.iCloudChanged() } }
        }.store(in: &observation)
        sync.$gate.receive(on: DispatchQueue.main).sink { [weak self] gate in
            if gate == .open, let self { for browser in self.browsers { browser.syncConnected() } }
        }.store(in: &observation)
        var old = configuration.value
        configuration.$value.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] value in
            guard let self else { return }
            let previous = old
            old = value
            if value.appIcon != previous.appIcon { NSApp.applicationIconImage = value.appIcon.image }
            guard value.withoutAppIcon != previous.withoutAppIcon else { return }
            self.sync.configure(value)
            self.provider.configure(value)
            self.buildMenus(value)
            for browser in self.browsers {
                browser.updateConfiguration(value, previous: previous)
                browser.syncConnected()
            }
        }.store(in: &observation)
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] _ in
                if let self { for browser in self.browsers { browser.volumesChanged(self.configuration.value) } }
            }.store(in: &observation)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.configuration.reload()
                if self.configuration.issue == nil { self.sync.configure(self.configuration.value); self.provider.configure(self.configuration.value) }
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let browser = event.window?.sheetParent?.windowController as? BrowserWindow,
               browser.handleDeleteSheet(event) || browser.handleSearchSheet(event) { return nil }
            guard let window = event.window ?? NSApp.keyWindow, window.attachedSheet == nil,
                  let browser = window.windowController as? BrowserWindow else { return event }
            return browser.handle(event) ? nil : event
        }
        if !CommandLine.arguments.contains("--file-provider-service") {
            if browsers.isEmpty { newWindow() }
            NSApp.activate()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? sync.cachePolicy.save()
        if let monitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
        RemoteInventory.finishPendingWrites()
        RcloneDaemon.stopAll()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        configuration.reload()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        browsers.allSatisfy { $0.canCloseEditors() } ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if browsers.isEmpty { newWindow(); return false }
        if !browsers.contains(where: { $0.window?.isVisible == true && $0.window?.isMiniaturized == false }),
           let browser = browsers.last, let window = browser.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            browser.present()
            return false
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.isFileURL {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                newWindow(directory: url)
            } else {
                newWindow(directory: url.deletingLastPathComponent())
                activeBrowser?.model.selection = [url.path]
            }
        }
    }

    func newWindow(directory: URL? = nil, layout: Configuration.Layout? = nil, adopting tab: PaneWorkspace? = nil) {
        let mode = layout ?? configuration.value.tabs?.new_window_layout ?? .single
        let browser = BrowserWindow(application: self, directory: directory, layout: mode, adopting: tab)
        browsers.append(browser)
        guard let window = browser.window else { return }
        if let foremost = NSApp.mainWindow, foremost.windowController is BrowserWindow {
            window.cascadeTopLeft(from: NSPoint(x: foremost.frame.minX, y: foremost.frame.maxY))
        } else if !window.setFrameUsingName("dimhopBrowser") {
            window.center()
        }
        browser.present()
    }

    func closed(_ browser: BrowserWindow) { browsers.removeAll { $0 === browser } }

    private func buildMenus(_ config: Configuration) {
        let main = NSMenu()
        func menu(_ japanese: String, _ english: String) -> NSMenu {
            let label = tr(japanese, english)
            let item = NSMenuItem()
            let submenu = NSMenu(title: label)
            item.title = label
            item.submenu = submenu
            main.addItem(item)
            return submenu
        }
        func add(_ menu: NSMenu, _ groups: [[Action]]) {
            for (index, group) in groups.enumerated() {
                if index > 0 { menu.addItem(.separator()) }
                for action in group { menu.addItem(item(for: action, config: config)) }
            }
        }

        let appMenu = menu("dimhop", "dimhop")
        appMenu.addItem(systemItem(tr("dimhop について", "About dimhop"), #selector(showAbout), target: self))
        appMenu.addItem(.separator())
        appMenu.addItem(systemItem(tr("設定…", "Settings…"), #selector(showSettings), key: ",", target: self))
        appMenu.addItem(systemItem(tr("TOML 設定を開く", "Open TOML Configuration"), #selector(openConfiguration), target: self))
        appMenu.addItem(systemItem(tr("既定の設定例を開く", "Open Default Configuration"), #selector(openReference), target: self))
        appMenu.addItem(.separator())
        let services = NSMenu()
        let servicesItem = NSMenuItem(title: tr("サービス", "Services"), action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = services
        appMenu.addItem(.separator())
        appMenu.addItem(systemItem(tr("dimhop を隠す", "Hide dimhop"), #selector(NSApplication.hide(_:)), key: "h", target: NSApp))
        let hideOthers = systemItem(tr("ほかを隠す", "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), key: "h", target: NSApp)
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(systemItem(tr("すべてを表示", "Show All"), #selector(NSApplication.unhideAllApplications(_:)), target: NSApp))
        appMenu.addItem(.separator())
        appMenu.addItem(systemItem(tr("dimhop を終了", "Quit dimhop"), #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))

        let file = menu("ファイル", "File")
        add(file, [[.newWindow, .newTab, .newFolder, .newFile], [.open, .openWith, .openInNewTab, .openInOtherPane, .closeTab],
                   [.info, .preview, .share, .download, .extract, .duplicate, .rename, .revealInFinder, .trash], [.keepLocal, .emptyTrash, .eject]])
        file.addItem(systemItem(tr("保存", "Save"), #selector(saveEditor), key: "s", target: self))
        let edit = menu("編集", "Edit")
        edit.addItem(systemItem(tr("取り消す", "Undo"), Selector(("undo:")), key: "z"))
        let redo = systemItem(tr("やり直す", "Redo"), Selector(("redo:")), key: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(systemItem(tr("カット", "Cut"), #selector(NSText.cut(_:)), key: "x"))
        add(edit, [[.cut, .deleteToRegister, .copy, .paste, .moveHere, .copyPath, .copyToOtherPane, .moveToOtherPane],
                   [.selectAll, .deselectAll, .visualSelect, .visualMark], [.search]])

        let view = menu("表示", "View")
        add(view, [[.viewList, .viewColumns, .toggleFileIcons],
                   [.toggleSidebar, .togglePathBar, .toggleStatusBar, .toggleHidden],
                   [.splitRight, .splitDown, .closePane], [.paneToTab, .tabToWindow, .tabToPaneRight, .tabToPaneDown],
                   [.swapPaneLeft, .swapPaneDown, .swapPaneUp, .swapPaneRight], [.narrowPane, .widenPane, .growPane, .shrinkPane], [.refresh]])
        view.addItem(.separator())
        view.addItem(systemItem(tr("サイドバーと外観の設定…", "Sidebar and Appearance Settings…"), #selector(openConfiguration), target: self))
        view.addItem(systemItem(tr("ツールバーをカスタマイズ…", "Customize Toolbar…"), #selector(customizeToolbar), target: self))
        let fullScreen = systemItem(tr("フルスクリーンにする", "Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), key: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        view.addItem(fullScreen)

        let go = menu("移動", "Go")
        add(go, [[.back, .forward, .parent, .openTrash], [.location, .jump, .command],
                 [.focusSidebar, .focusNextPane, .paneLeft, .paneDown, .paneUp, .paneRight]])
        go.addItem(.separator())
        for place in config.sidebarPlaces where place.key == nil && place.source != .trash {
            if let path = config.sidebarURL(place) {
                go.addItem(destinationItem(title: place.name ?? path.lastPathComponent, path: path))
            }
        }
        if !config.destinations.isEmpty {
            go.addItem(.separator())
            for (key, path) in config.destinations.sorted(by: { $0.key < $1.key }) {
                let name = config.sidebarPlaces.first(where: { $0.key == key })?.name
                    ?? (path.path == "/" ? tr("この Mac", "This Mac") : path.lastPathComponent)
                let item = destinationItem(title: name, path: path)
                if let (equivalent, flags) = KeyMonitor.equivalent(for: key) {
                    item.keyEquivalent = equivalent
                    item.keyEquivalentModifierMask = flags
                } else {
                    item.title += "  (\(KeyMonitor.display(key)))"
                }
                go.addItem(item)
            }
        }

        let windows = menu("ウインドウ", "Window")
        windows.addItem(systemItem(tr("しまう", "Minimize"), #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        windows.addItem(systemItem(tr("拡大／縮小", "Zoom"), #selector(NSWindow.performZoom(_:))))
        windows.addItem(.separator())
        add(windows, [[.previousTab, .nextTab, .firstTab, .lastTab], [.newTabSplitRight, .newTabSplitDown]])
        windows.addItem(.separator())
        windows.addItem(systemItem(tr("すべてを手前に移動", "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:)), target: NSApp))

        let help = menu("ヘルプ", "Help")
        add(help, [[.help]])
        NSApp.mainMenu = main
        NSApp.windowsMenu = windows
        NSApp.helpMenu = help
    }

    private func systemItem(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target
        return item
    }

    func item(for action: Action, equivalent: Bool = true, config: Configuration? = nil) -> NSMenuItem {
        let settings = config ?? configuration.value
        let key: String?
        if equivalent {
            key = settings.keybindings?.byAction[action]?.first {
                settings.destinations[$0] == nil && KeyMonitor.equivalent(for: $0) != nil
            }
        } else { key = nil }
        let item = NSMenuItem(title: action.title, action: #selector(invoke(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = action.rawValue
        if let key, let (character, mask) = KeyMonitor.equivalent(for: key) {
            item.keyEquivalent = character
            item.keyEquivalentModifierMask = mask
        }
        return item
    }

    private func destinationItem(title: String, path: URL) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(visit(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = path
        return item
    }

    @objc private func visit(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if let browser = activeBrowser { browser.visit(url) }
        else { newWindow(directory: url) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(saveEditor) { return activeBrowser?.currentTab.media?.plainEditor?.dirty == true }
        if menuItem.action == #selector(customizeToolbar) { return activeBrowser != nil }
        guard let raw = menuItem.representedObject as? String, let action = Action(rawValue: raw) else { return true }
        if textEditing && [.cut, .copy, .paste, .selectAll].contains(action) {
            if action == .paste { menuItem.title = tr("ペースト", "Paste") }
            return true
        }
        if action == .paste { menuItem.title = action.title }
        if action == .newWindow || action == .help { return true }
        guard let browser = activeBrowser, browser.window?.attachedSheet == nil else { return false }
        menuItem.state = browser.state(for: action)
        return browser.canPerform(action)
    }

    @objc private func invoke(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let action = Action(rawValue: raw) else { return }
        if textEditing {
            switch action {
            case .copy: NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: item); return
            case .cut: NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: item); return
            case .paste: NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: item); return
            case .selectAll: NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: item); return
            default: break
            }
        }
        if action == .newWindow { newWindow(); return }
        if action == .help { showShortcuts(); return }
        if let browser = activeBrowser, browser.canPerform(action) { browser.perform(action) }
    }

    @objc private func saveEditor() { activeBrowser?.currentTab.media?.plainEditor?.savePresentingError() }

    @objc private func openConfiguration() { configuration.open() }

    @objc private func openReference() { configuration.openReference() }

    @objc private func customizeToolbar() { activeBrowser?.window?.toolbar?.runCustomizationPalette(nil) }

    @objc private func showAbout() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        options[.applicationIcon] = NSApp.applicationIconImage
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    @objc private func showSettings() {
        if let settingsWindow { settingsWindow.makeKeyAndOrderFront(nil); return }
        let root = SettingsView(openLogs: { [weak self] in self?.showSyncLogs() })
            .environmentObject(configuration).environmentObject(sync)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.title = tr("dimhop 設定", "dimhop Settings")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private func showSyncLogs() {
        do {
            let directory = try sync.openLogsDirectory()
            if browsers.isEmpty { newWindow() }
            if let browser = NSApp.mainWindow?.windowController as? BrowserWindow ?? browsers.last {
                browser.openTab(at: directory)
                browser.present()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func showShortcuts() {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 13, height: 13)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        let config = configuration.value
        let actions = config.bindings.filter { config.destinations[$0.key] == nil }
        text.string = actions.sorted { $0.value.rawValue < $1.value.rawValue || ($0.value == $1.value && $0.key < $1.key) }
            .map { KeyMonitor.display($0.key).padding(toLength: 16, withPad: " ", startingAt: 0) + $0.value.title }
            .joined(separator: "\n")
        text.string += "\n\n" + tr("ビジュアル選択", "Visual Selection") + "\n" +
            config.visualBindings.sorted(by: { $0.key < $1.key }).map {
                KeyMonitor.display($0.key).padding(toLength: 16, withPad: " ", startingAt: 0) + $0.value.title
            }.joined(separator: "\n")
        for (title, keys) in [
            (tr("プレビュー", "Preview"), config.preview_keybindings?.byKey.mapValues(\.title)),
            (tr("選択画面", "Pickers"), config.picker_keybindings?.byKey.mapValues(\.title))
        ] {
            if let keys, !keys.isEmpty {
                text.string += "\n\n" + title + "\n" + keys.keys.sorted().map {
                    KeyMonitor.display($0).padding(toLength: 16, withPad: " ", startingAt: 0) + (keys[$0] ?? "")
                }.joined(separator: "\n")
            }
        }
        if !config.destinations.isEmpty {
            text.string += "\n\n" + config.destinations.sorted(by: { $0.key < $1.key }).map {
                KeyMonitor.display($0.key).padding(toLength: 16, withPad: " ", startingAt: 0) + $0.value.path
            }.joined(separator: "\n")
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = text
        let window = shortcutsWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 465, height: 460),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = Action.help.title
        window.contentView = scroll
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        if shortcutsWindow == nil { window.center() }
        shortcutsWindow = window
        window.makeKeyAndOrderFront(nil)
    }
}
