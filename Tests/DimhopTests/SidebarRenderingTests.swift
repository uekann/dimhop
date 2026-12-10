import AppKit
import Testing
@testable import Dimhop

@Test(arguments: [true, false]) @MainActor
func sidebarKeepsItsWidthWhenTheWindowIsResized(initiallyVisible: Bool) async throws {
    let root = URL.temporaryDirectory.appending(path: "dimhop-sidebar-width-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = root.appending(path: "config.toml")
    try Data("""
    [sidebar]
    visible = \(initiallyVisible)
    [[sidebar.place]]
    name = "ダウンロード"
    path = "\(root.path)"
    """.utf8).write(to: settings)
    let app = DimhopApplication(configuration: .init(file: settings), sync: .init(stateDirectory: root))
    let browser = BrowserWindow(application: app, directory: root, layout: .single)
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    let split = try #require(window.contentViewController as? NSSplitViewController)
    let sidebar = try #require(split.splitViewItems.first?.viewController as? SidebarController)
    let files = try #require(split.splitViewItems.last?.viewController.view)
    func resize(to width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: 460))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(abs(window.frame.width - width) <= 1)
    }
    func checkWidth(_ expected: CGFloat, sourceLocation: SourceLocation = #_sourceLocation) {
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(abs(sidebar.view.frame.width - expected) <= 1, sourceLocation: sourceLocation)
        #expect(abs(files.frame.width + expected + split.splitView.dividerThickness - split.splitView.bounds.width) <= 1,
                sourceLocation: sourceLocation)
    }

    resize(to: initiallyVisible ? 950 : 1512)
    browser.present()
    if !initiallyVisible { browser.perform(.focusSidebar) }
    let compact: CGFloat = 190
    checkWidth(compact)
    for width: CGFloat in [1512, 756, 560, 1512] {
        resize(to: width)
        checkWidth(compact)
    }

    for chosen: CGFloat in [265, 178] {
        split.splitView.setPosition(chosen, ofDividerAt: 0)
        checkWidth(chosen)
        resize(to: 756)
        checkWidth(chosen)
        browser.perform(.toggleSidebar)
        try await Task.sleep(for: .milliseconds(350))
        resize(to: 1512)
        browser.perform(.toggleSidebar)
        try await Task.sleep(for: .milliseconds(350))
        checkWidth(chosen)
    }

    split.splitView.setPosition(320, ofDividerAt: 0)
    resize(to: 560)
    #expect(files.frame.width >= split.splitViewItems[1].minimumThickness)
    resize(to: 1512)
    checkWidth(320)
}

@Test @MainActor func sidebarFillsTheLeadingColumnIncludingTheTitlebar() async throws {
    let root = URL.temporaryDirectory.appending(path: "dimhop-sidebar-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = root.appending(path: "config.toml")
    try Data("[sidebar]\nvisible = true\ntranslucent = true".utf8).write(to: settings)
    let app = DimhopApplication(configuration: .init(file: settings), sync: .init(stateDirectory: root))
    let browser = BrowserWindow(application: app, directory: root, layout: .single)
    let window = try #require(browser.window)
    let split = try #require(window.contentViewController as? NSSplitViewController)
    let sidebar = split.splitViewItems[0].viewController.view
    let rows = try #require(sidebar.subviews.compactMap { $0 as? NSScrollView }.first)
    let controls = try #require(window.standardWindowButton(.zoomButton))
    let toolbar = try #require(window.toolbar)
    let history = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "Navigation" }?.view)
    let toggle = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == Action.toggleSidebar.rawValue })
    window.setFrame(NSRect(x: 0, y: 0, width: 820, height: 460), display: false)

    window.orderFront(nil)
    defer { window.orderOut(nil) }
    for width: CGFloat in [215, 290] {
        split.splitViewItems[0].minimumThickness = width
        split.splitView.setPosition(width, ofDividerAt: 0)
        split.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let column = sidebar.convert(sidebar.bounds, to: nil)
        let content = split.view.convert(split.view.bounds, to: nil)
        #expect(abs(column.minX - content.minX) < 1)
        #expect(abs(column.minY - content.minY) < 1)
        #expect(abs(column.maxY - content.maxY) < 1)
        #expect(abs(column.width - width) < 1)
        #expect(column.contains(controls.convert(controls.bounds, to: nil)))
        #expect(abs(rows.convert(rows.bounds, to: nil).maxY - window.contentLayoutRect.maxY) < 1)
        #expect(history.convert(history.bounds, to: nil).minX >= column.maxX)
    }
    let frame = window.frame
    #expect(browser.validateToolbarItem(toggle))
    let action = try #require(toggle.action)
    let sent = NSApp.sendAction(action, to: toggle.target, from: toggle)
    #expect(sent)
    try await Task.sleep(for: .milliseconds(350))
    #expect(!browser.sidebarVisible)
    let sentAgain = NSApp.sendAction(action, to: toggle.target, from: toggle)
    #expect(sentAgain)
    try await Task.sleep(for: .milliseconds(350))
    #expect(browser.sidebarVisible)
    #expect(window.frame == frame)
    // Restore the existing user's position even when AppKit also inserted the new default.
    let restored = NSToolbar(identifier: UUID().uuidString)
    restored.delegate = browser
    window.toolbar = restored
    restored.insertItem(withItemIdentifier: .toggleSidebar, at: 2)
    let saved = restored.items.map(\.itemIdentifier).filter { $0 != toggle.itemIdentifier }
    BrowserWindow.restoreSidebarToolbarItems(in: restored)
    #expect(restored.items.map(\.itemIdentifier) == saved.map { $0 == .toggleSidebar ? toggle.itemIdentifier : $0 })
    withExtendedLifetime(app) {}
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DIMHOP_TEST_SIDEBAR_COMPOSITING"] == "1"))
@MainActor func sidebarCompositesTheBackdropWhileTabsAndFilesStayOpaque() async throws {
    try #require(CGPreflightScreenCaptureAccess(), "Screen recording access is required for the display test.")
    let screen = try #require(NSScreen.screens.first)
    let root = URL.temporaryDirectory.appending(path: "dimhop-sidebar-\(UUID())")
    let files = root.appending(path: "Files")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let settings = root.appending(path: "config.toml")
    func writeSettings(translucent: Bool) throws {
        try Data("""
        [general]
        zoxide_path = '/usr/bin/true'
        [sidebar]
        visible = true
        translucent = \(translucent)
        groups = ["場所", "お気に入り"]
        [[sidebar.place]]
        group = "場所"
        name = "書類"
        path = "\(root.appending(path: "書類").path)"
        [[sidebar.place]]
        group = "お気に入り"
        name = "写真"
        path = "\(root.appending(path: "写真").path)"
        """.utf8).write(to: settings)
    }
    try writeSettings(translucent: true)
    let store = ConfigurationStore(file: settings)
    let app = DimhopApplication(configuration: store, sync: SyncCoordinator(stateDirectory: root.appending(path: "State")))
    let browser = BrowserWindow(application: app, directory: files, layout: .single)
    let window = try #require(browser.window)
    let frame = NSRect(x: screen.frame.midX - 360, y: screen.frame.midY - 180, width: 720, height: 360)
    // Keep even the top of the sidebar inside a uniform backdrop across the material's blur radius.
    let backgroundFrame = frame.insetBy(dx: -100, dy: -100).intersection(screen.frame)
    let backdrop = NSWindow(contentRect: backgroundFrame, styleMask: .borderless, backing: .buffered, defer: false)
    backdrop.level = .floating
    window.level = NSWindow.Level(rawValue: backdrop.level.rawValue + 1)
    window.setFrame(frame, display: true)
    backdrop.orderFrontRegardless()
    window.orderFrontRegardless()
    defer { window.orderOut(nil); backdrop.orderOut(nil) }
    browser.openTab(at: files)
    window.contentView?.layoutSubtreeIfNeeded()
    let split = try #require(window.contentViewController as? NSSplitViewController)
    let host = try #require(split.splitViewItems.last?.viewController as? WorkspaceHost)
    let strip = try #require(host.view.subviews.first { $0.accessibilityIdentifier() == "dimhop.tabs" })
    let navigation = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "Navigation" }?.view)
    let sidebar = split.splitViewItems[0].viewController.view
    let scroll = try #require(sidebar.subviews.compactMap { $0 as? NSScrollView }.first)
    let outline = try #require(scroll.documentView as? NSOutlineView)
    let zoom = try #require(window.standardWindowButton(.zoomButton))
    for width: CGFloat in [215, 290] {
        split.splitViewItems[0].minimumThickness = width
        split.splitView.setPosition(width, ofDividerAt: 0)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let divider = sidebar.convert(sidebar.bounds, to: nil).maxX
        #expect(divider >= width - 1)
        #expect(sidebar.convert(sidebar.bounds, to: nil).contains(zoom.convert(zoom.bounds, to: nil)))
        #expect(abs(scroll.convert(scroll.bounds, to: nil).maxY - window.contentLayoutRect.maxY) < 1)
        let history = navigation.convert(navigation.bounds, to: nil)
        #expect(history.minX >= divider, "History starts at \(history.minX) while the sidebar ends at \(divider)")
    }
    let expandedX = navigation.convert(navigation.bounds, to: nil).minX
    browser.perform(.toggleSidebar)
    try await Task.sleep(for: .milliseconds(350))
    #expect(!browser.sidebarVisible && navigation.convert(navigation.bounds, to: nil).minX < expandedX)
    browser.perform(.toggleSidebar)
    try await Task.sleep(for: .milliseconds(350))
    #expect(browser.sidebarVisible)
    let sampleFile = root.appending(path: "sample.png")

    // One composited frame keeps even single-pixel separators observable at either display scale.
    func capture(over color: NSColor) async throws -> NSBitmapImageRep {
        backdrop.backgroundColor = color
        backdrop.displayIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        let bounds = backdrop.frame
        let region = "-R\(Int(bounds.minX)),\(Int(screen.frame.maxY - bounds.maxY)),\(Int(bounds.width)),\(Int(bounds.height))"
        let result = try await Subprocess.run(URL(fileURLWithPath: "/usr/sbin/screencapture"),
                                              ["-x", region, sampleFile.path], timeLimit: 5)
        _ = try result.checked("screencapture")
        return try #require(NSBitmapImageRep(data: Data(contentsOf: sampleFile)))
    }

    func pixel(_ bitmap: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) throws -> NSColor {
        let bounds = backdrop.frame
        let column = Int((x - bounds.minX) * CGFloat(bitmap.pixelsWide) / bounds.width)
        let row = Int((bounds.maxY - y) * CGFloat(bitmap.pixelsHigh) / bounds.height)
        return try #require(bitmap.colorAt(x: column, y: row)?.usingColorSpace(.sRGB),
                            "Screen point (\(x), \(y)) in window \(window.frame) fell outside capture \(bounds).")
    }

    func sample(over color: NSColor) async throws -> (back: CGFloat, sidebar: CGFloat, list: CGFloat, tabs: CGFloat) {
        let bitmap = try await capture(over: color)
        func redMinusBlue(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
            let value = try pixel(bitmap, x, y)
            return value.redComponent - value.blueComponent
        }
        let y = frame.minY + 80
        let tabFrame = window.convertToScreen(strip.convert(strip.bounds, to: nil)).intersection(frame)
        try #require(!strip.isHidden && !tabFrame.isEmpty)
        return try (redMinusBlue(frame.minX - 12, y), redMinusBlue(frame.minX + 65, y),
                    redMinusBlue(frame.midX, y), redMinusBlue(tabFrame.midX, tabFrame.minY + 4))
    }

    func applyTranslucency(_ translucent: Bool) throws {
        let previous = store.value
        try writeSettings(translucent: translucent)
        store.reload()
        browser.updateConfiguration(store.value, previous: previous)
    }

    func checkContinuousBackground() async throws {
        let bitmap = try await capture(over: .blue)
        let button = window.convertToScreen(zoom.convert(zoom.bounds, to: nil))
        let y = button.midY
        let controls = try pixel(bitmap, button.maxX + 6, y)
        let pixelHeight = backdrop.frame.height / CGFloat(bitmap.pixelsHigh)
        func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
        }
        if browser.sidebarVisible {
            // Cross the toolbar edge and both section headings through the empty trailing part of the sidebar.
            try #require(outline.numberOfRows == 4)
            let lastRow = window.convertToScreen(outline.convert(outline.rect(ofRow: 3), to: nil))
            let x = lastRow.maxX - 50
            let rows = stride(from: lastRow.midY, through: y, by: pixelHeight)
            let colors = try rows.map { try pixel(bitmap, x, $0) }
            let largestStep = zip(colors, colors.dropFirst()).map(difference).max() ?? 0
            #expect(largestStep < 0.02, "Unexpected horizontal line in the sidebar.")
            #expect(try difference(controls, pixel(bitmap, x, lastRow.midY)) < 0.03, "The controls should share the sidebar material.")
            // An inset panel leaves a vertical border in the empty area below the last row on Tahoe.
            let emptyY = frame.minY + 35
            let columns = stride(from: frame.minX + 3, through: x, by: backdrop.frame.width / CGFloat(bitmap.pixelsWide))
            let emptyColors = try columns.map { try pixel(bitmap, $0, emptyY) }
            #expect((zip(emptyColors, emptyColors.dropFirst()).map(difference).max() ?? 0) < 0.02)
        } else {
            let directory = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "Directory" }?.view)
            let title = window.convertToScreen(directory.convert(directory.bounds, to: nil))
            #expect(try difference(controls, pixel(bitmap, title.maxX - 7, y)) < 0.02, "The controls should share the toolbar background.")
        }
        let edge = window.convertToScreen(window.contentLayoutRect).maxY
        let x = window.convertToScreen(host.view.convert(host.view.bounds, to: nil)).intersection(frame).midX
        let toolbar = try pixel(bitmap, x, edge + 5)
        let nearEdge = stride(from: edge, through: edge + 3, by: pixelHeight)
        let border = try nearEdge.map { try difference(toolbar, pixel(bitmap, x, $0)) }.max() ?? 0
        #expect(border > 0.03, "The workspace should have a separator under its toolbar.")
    }

    for translucent in [true, false, true] {
        try applyTranslucency(translucent)
        let red = try await sample(over: .red)
        let blue = try await sample(over: .blue)
        #expect(red.back > 0.5 && blue.back < -0.5)
        if translucent && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let contrast = red.sidebar - blue.sidebar
            #expect(contrast > 0.03 && contrast < (red.back - blue.back) * 0.25)
        } else {
            #expect(abs(red.sidebar - blue.sidebar) < 0.02)
        }
        #expect(abs(red.list - blue.list) < 0.02)
        #expect(abs(red.tabs - blue.tabs) < 0.02)
    }
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        window.appearance = NSAppearance(named: appearance)
        for translucent in [false, true] {
            try applyTranslucency(translucent)
            try await checkContinuousBackground()
            browser.perform(.toggleSidebar)
            try await checkContinuousBackground()
            browser.perform(.toggleSidebar)
        }
    }
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
        let tintedRed = try await sample(over: .red)
        let tintedBlue = try await sample(over: .blue)
        window.backgroundColor = .clear
        let clearRed = try await sample(over: .red)
        let clearBlue = try await sample(over: .blue)
        #expect(tintedRed.sidebar - tintedBlue.sidebar < (clearRed.sidebar - clearBlue.sidebar) * 0.65)
    }
}
