import AppKit
import Testing
@testable import Dimhop

@Test(.enabled(if: ProcessInfo.processInfo.environment["DIMHOP_TEST_SIDEBAR_COMPOSITING"] == "1"))
@MainActor func sidebarCompositesTheBackdropWhileTabsAndFilesStayOpaque() async throws {
    try #require(CGPreflightScreenCaptureAccess(), "Screen recording access is required for the display test.")
    let screen = try #require(NSScreen.screens.first)
    let root = URL.temporaryDirectory.appending(path: "dimhop-sidebar-\(UUID())")
    let files = root.appending(path: "Files")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let settings = root.appending(path: "config.toml")
    try Data("[general]\nzoxide_path = '/usr/bin/true'\n[sidebar]\nplace = []".utf8).write(to: settings)
    let store = ConfigurationStore(file: settings)
    let app = DimhopApplication(configuration: store, sync: SyncCoordinator(stateDirectory: root.appending(path: "State")))
    let browser = BrowserWindow(application: app, directory: files, layout: .single)
    let window = try #require(browser.window)
    let frame = NSRect(x: screen.frame.midX - 360, y: screen.frame.midY - 180, width: 720, height: 360)
    let backdrop = NSWindow(contentRect: frame.insetBy(dx: -18, dy: -18), styleMask: .borderless, backing: .buffered, defer: false)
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
    for width: CGFloat in [215, 290] {
        split.splitViewItems[0].minimumThickness = width
        split.splitView.setPosition(width, ofDividerAt: 0)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let sidebar = split.splitViewItems[0].viewController.view
        let divider = sidebar.convert(sidebar.bounds, to: nil).maxX
        #expect(divider >= width - 1)
        #expect(sidebar.convert(sidebar.bounds, to: nil).maxY <= window.contentLayoutRect.maxY + 1)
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

    // Sample a few pixels inside the test windows after the Window Server composites them.
    func redMinusBlue(_ x: CGFloat, _ y: CGFloat) async throws -> CGFloat {
        let region = "-R\(Int(x)),\(Int(screen.frame.maxY - y)),4,4"
        let result = try await Subprocess.run(URL(fileURLWithPath: "/usr/sbin/screencapture"),
                                              ["-x", region, sampleFile.path], timeLimit: 5)
        _ = try result.checked("screencapture")
        let bitmap = try #require(NSBitmapImageRep(data: Data(contentsOf: sampleFile)))
        let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        return color.redComponent - color.blueComponent
    }

    func sample(over color: NSColor) async throws -> (back: CGFloat, sidebar: CGFloat, list: CGFloat, tabs: CGFloat) {
        backdrop.backgroundColor = color
        backdrop.displayIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        let y = frame.minY + 80
        let tabFrame = window.convertToScreen(strip.convert(strip.bounds, to: nil)).intersection(frame)
        try #require(!strip.isHidden && !tabFrame.isEmpty)
        return (try await redMinusBlue(frame.minX - 12, y), try await redMinusBlue(frame.minX + 65, y),
                try await redMinusBlue(frame.midX, y), try await redMinusBlue(tabFrame.midX, tabFrame.minY + 4))
    }

    for translucent in [true, false, true] {
        let previous = store.value
        try Data("[general]\nzoxide_path = '/usr/bin/true'\n[sidebar]\nplace = []\ntranslucent = \(translucent)".utf8).write(to: settings)
        store.reload()
        browser.updateConfiguration(store.value, previous: previous)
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
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
        let tintedRed = try await sample(over: .red)
        let tintedBlue = try await sample(over: .blue)
        window.backgroundColor = .clear
        let clearRed = try await sample(over: .red)
        let clearBlue = try await sample(over: .blue)
        #expect(tintedRed.sidebar - tintedBlue.sidebar < (clearRed.sidebar - clearBlue.sidebar) * 0.65)
    }
}
