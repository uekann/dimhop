import AppKit
import DimhopCore
import Foundation
import Testing
@testable import Dimhop

@MainActor
private final class PreviewStorage: PreviewFileAccess {
    var revision = 1
    var refresh: () async throws -> Void = {}
    func cachedRevision(at file: URL) -> Int? { revision }
    func refreshPreview(at file: URL) async throws -> URL { try await refresh(); return file }
}

@Test @MainActor func cachedPreviewPublishesBeforeCheckingAndReplacesOnlyChangedContent() async throws {
    let storage = PreviewStorage()
    let file = URL(fileURLWithPath: "/test/diagram.pdf")
    var displayed: [Int] = []
    storage.refresh = {
        #expect(displayed == [1])
        storage.revision = 2
    }
    let first = try #require(CachedPreview(file, access: storage))
    try await first.present { _ in displayed.append(storage.revision) }
    #expect(displayed == [1, 2])

    storage.refresh = {}
    let unchanged = try #require(CachedPreview(file, access: storage))
    displayed.removeAll()
    try await unchanged.present { _ in displayed.append(storage.revision) }
    #expect(displayed == [2])
    storage.refresh = { throw URLError(.notConnectedToInternet) }
    displayed.removeAll()
    try await unchanged.present { _ in displayed.append(storage.revision) }
    #expect(displayed == [2])

    // Navigating away must stop a late refresh from reaching the replacement pane.
    storage.refresh = {
        withUnsafeCurrentTask { $0?.cancel() }
        storage.revision = 3
    }
    displayed.removeAll()
    let pending = Task { try await unchanged.present { _ in displayed.append(storage.revision) } }
    await #expect(throws: CancellationError.self) { try await pending.value }
    #expect(displayed == [2])
}

@Test func keysAreExplicitAndConflictsRejectTheWholeFile() throws {
    let config = try Configuration.decode(Data("""
    [keybindings]
    open = ["l", "Return"]
    search = "/"
    copy = []
    [visual_keybindings]
    visual_mark = "l"
    [preview_keybindings]
    play_pause = "l"
    """.utf8))
    #expect(config.bindings == ["l": .open, "Return": .open, "/": .search])
    #expect(config.visualBindings == ["l": .visualMark])
    #expect(config.preview_keybindings?.byKey["l"] == .playPause)
    for body in ["open = 'l'\nup = 'l'", "unknown = 'a'", "l = 'open'", "open = ['']", "up = 1"] {
        #expect(throws: (any Error).self) { try Configuration.decode(Data(("[keybindings]\n" + body).utf8)) }
    }
    for body in ["[preview_keybindings]\nfit = 'gg'", "[picker_keybindings]\naccept = 'Ctrl+W v'",
                 "[picker_keybindings]\nchoose_number = ['Return']"] {
        #expect(throws: (any Error).self) { try Configuration.decode(Data(body.utf8)) }
    }
}

@Test @MainActor func eachTabOwnsItsCloseTargetInsideTheSelectionBackground() throws {
    let host = WorkspaceHost()
    host.updateTabs(titles: ["Output", "Output", "A long title that can truncate"], selected: 1)
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    let tabs = descendants(host.view).compactMap { $0 as? WorkspaceTabView }
    #expect(tabs.count == 3)
    var selected: [Int] = [], closed: [Int] = []
    host.onSelect = { selected.append($0) }
    host.onCloseTab = { closed.append($0) }
    for (index, tab) in tabs.enumerated() {
        tab.layoutSubtreeIfNeeded()
        #expect(tab.activeTab == (index == 1))
        #expect(tab.bounds.contains(tab.closeButton.frame))
        #expect(tab.closeButton.frame.minX >= tab.selectButton.frame.maxX && tab.closeButton.frame.width >= 20)
        #expect(tab.closeButton.accessibilityLabel()?.contains(tab.title) == true)
        tab.closeButton.performClick(nil)
        #expect(closed.last == index && selected.isEmpty)
    }
    tabs.first?.selectButton.performClick(nil)
    #expect(selected == [0])
}
