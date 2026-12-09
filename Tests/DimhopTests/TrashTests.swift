import AppKit
import Foundation
import Testing
@testable import Dimhop

@Test @MainActor func trashBrowserCombinesVolumesAndEmptiesOnlyConfirmedEntries() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-trash-test-" + UUID().uuidString)
    let home = root.appending(path: "home-trash"), volume = root.appending(path: "volume-trash")
    let outside = root.appending(path: "outside"), hold = home.appending(path: "held")
    defer { try? fm.removeItem(at: root) }
    for folder in [home, volume.appending(path: "album"), outside] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let contents = Data("fixture".utf8)
    for url in [hold, home.appending(path: ".hidden"), home.appending(path: ".DS_Store"), volume.appending(path: ".localized"),
                volume.appending(path: "album/inside"), home.appending(path: "replace"), outside.appending(path: "untouched")] {
        try contents.write(to: url)
    }
    try fm.createSymbolicLink(at: home.appending(path: "link"), withDestinationURL: outside)
    let store = SystemTrash(primary: home) { [volume, home] }
    let sync = SyncCoordinator(stateDirectory: root.appending(path: "state"))
    let model = BrowserModel(trashStore: store)
    model.showsThumbnails = false
    model.connect(.init(general: .init(zoxide_path: "/usr/bin/true")), sync: sync, at: home)
    for _ in 0..<100 where model.loading { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.isTrash)
    #expect(Set(model.items.map(\.name)) == ["album", "link", "held", "replace"])
    let snapshot = store.snapshot()
    #expect(snapshot.errors.isEmpty)
    #expect(Set(snapshot.entries.map { $0.url.lastPathComponent }) == [".hidden", "album", "link", "held", "replace"])

    let batch = UUID()
    try sync.deletionRegister.update(.init(id: UUID(), batch: batch, created: .now, original: outside.appending(path: "held"), directory: false, trashURL: hold))
    let remote = UUID()
    try sync.deletionRegister.update(.init(id: remote, batch: batch, created: .now, original: outside.appending(path: "remote"), directory: false, remote: "fixture"))
    // Keep the original inode alive while replacing its name, as a concurrent process might do.
    try fm.moveItem(at: home.appending(path: "replace"), to: outside.appending(path: "moved"))
    try contents.write(to: home.appending(path: "replace"))
    try contents.write(to: volume.appending(path: "new"))
    model.emptyTrash(snapshot)
    for _ in 0..<100 where sync.deletionRegister.entries.count != 1 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(sync.deletionRegister.entries.map(\.id) == [remote])
    #expect(model.error?.contains("replace") == true)
    #expect(Set(try fm.contentsOfDirectory(atPath: home.path)) == ["replace", ".DS_Store"])
    #expect(Set(try fm.contentsOfDirectory(atPath: volume.path)) == ["new", ".localized"])
    #expect(try Data(contentsOf: outside.appending(path: "untouched")) == contents)
    #expect(try Data(contentsOf: outside.appending(path: "moved")) == contents)
}

@Test func trashSkipsAnUnmountedOrReplacedRoot() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-trash-mount-test-" + UUID().uuidString)
    let home = root.appending(path: "home"), disk = root.appending(path: "disk"), other = root.appending(path: "other")
    defer { try? fm.removeItem(at: root) }
    for dir in [home, disk, other] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let contents = Data([1])
    for dir in [disk, other] { try contents.write(to: dir.appending(path: "photo")) }
    let mounted = SystemTrash(primary: home) { [disk] }, unmounted = SystemTrash(primary: home) { [] }
    let snapshot = mounted.snapshot()
    #expect(snapshot.entries.count == 1)
    #expect(unmounted.empty(snapshot).removed.isEmpty)
    #expect(try Data(contentsOf: disk.appending(path: "photo")) == contents)
    try fm.moveItem(at: disk, to: root.appending(path: "saved"))
    try fm.createSymbolicLink(at: disk, withDestinationURL: other)
    #expect(mounted.empty(snapshot).removed.isEmpty)
    #expect(mounted.snapshot().readError != nil)
    #expect(mounted.snapshot().readError?.recovery == nil)
    #expect(try Data(contentsOf: other.appending(path: "photo")) == contents)
}

@Test(.enabled(if: geteuid() != 0)) @MainActor func trashPermissionSheetOpensFullDiskAccessOnlyOnOK() async throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let bin = root.appending(path: "bin")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    defer {
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        try? fm.removeItem(at: root)
    }
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: bin.path)
    let config = root.appending(path: "config.toml")
    try Data("[general]\nzoxide_path = \"/usr/bin/true\"".utf8).write(to: config)
    let app = DimhopApplication(configuration: .init(file: config), sync: .init(stateDirectory: root.appending(path: "state")))
    let pane = FilePane(trashStore: SystemTrash(primary: bin) { [] })
    pane.connect(app.configuration.value, sync: app.sync, directory: root)
    var opened: [URL] = []
    let browser = BrowserWindow(application: app, directory: nil, layout: .single, adopting: PaneWorkspace(first: pane)) {
        opened.append($0)
        return true
    }
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    window.orderBack(nil)
    @MainActor func respond(_ response: NSApplication.ModalResponse) async throws {
        for _ in 0..<120 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try #require(window.attachedSheet)
        if response == .alertFirstButtonReturn {
            let ok = try #require(sheet.defaultButtonCell)
            #expect(ok.title == "OK")
            ok.performClick(nil)
        } else {
            window.endSheet(sheet, returnCode: response)
        }
        for _ in 0..<120 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
    }

    browser.perform(.openTrash)
    try await respond(.alertSecondButtonReturn)
    #expect(opened.isEmpty)
    browser.perform(.emptyTrash)
    try await respond(.alertFirstButtonReturn)
    #expect(opened.map(\.absoluteString) == ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"])
    pane.model.error = "Unrelated error"
    try await respond(.alertFirstButtonReturn)
    #expect(opened.count == 1)
}

@Test @MainActor func trashWindowRequiresConfirmationAndSupportsKeyboardCancellation() async throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "dimhop-trash-window-" + UUID().uuidString)
    let bin = root.appending(path: "bin"), item = bin.appending(path: "receipt")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    try Data("delete me".utf8).write(to: item)
    let config = root.appending(path: "config.toml")
    try Data("[general]\nzoxide_path = \"/usr/bin/true\"".utf8).write(to: config)
    let app = DimhopApplication(configuration: .init(file: config), sync: .init(stateDirectory: root.appending(path: "state")))
    let pane = FilePane(trashStore: SystemTrash(primary: bin) { [] })
    pane.connect(app.configuration.value, sync: app.sync, directory: root)
    let browser = BrowserWindow(application: app, directory: nil, layout: .single, adopting: PaneWorkspace(first: pane))
    let window = try #require(browser.window)
    defer { window.close(); withExtendedLifetime(app) {} }
    window.orderBack(nil)
    #expect(!browser.canPerform(.emptyTrash))
    browser.perform(.openTrash)
    #expect(browser.model.isTrash)
    #expect(browser.canPerform(.emptyTrash))
    @MainActor func showConfirmation() async throws -> NSWindow {
        browser.perform(.emptyTrash)
        for _ in 0..<120 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        return try #require(window.attachedSheet)
    }
    @MainActor func key(_ code: UInt16, _ sheet: NSWindow) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        #expect(browser.handleDeleteSheet(event))
    }
    let cancelled = try await showConfirmation()
    try key(36, cancelled)
    for _ in 0..<120 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(fm.fileExists(atPath: item.path))
    let confirmed = try await showConfirmation()
    let newer = bin.appending(path: "new after confirmation")
    try Data([2]).write(to: newer)
    try key(124, confirmed)
    try key(36, confirmed)
    for _ in 0..<120 where fm.fileExists(atPath: item.path) { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!fm.fileExists(atPath: item.path))
    #expect(try Data(contentsOf: newer) == Data([2]))
}
