import AppKit
import UniformTypeIdentifiers

@MainActor
final class OpenWithController: NSWindowController, NSTableViewDelegate, NSTableViewDataSource {
    private struct Application {
        let url: URL
        let name: String
        let isDefault: Bool
    }

    private let table = KeyboardPickerTable()
    private let applications: [Application]
    private let completion: (URL) -> Void

    init(files: [URL], bindings: KeyBindings<PickerAction>?, completion: @escaping (URL) -> Void) {
        self.completion = completion
        let workspace = NSWorkspace.shared
        let firstDefault = files.first.flatMap { workspace.urlForApplication(toOpen: $0) }
        let commonDefault = firstDefault.flatMap { candidate in
            files.allSatisfy { workspace.urlForApplication(toOpen: $0) == candidate } ? candidate : nil
        }
        let handlers = files.map { Set(workspace.urlsForApplications(toOpen: $0)) }
        let common = handlers.dropFirst().reduce(handlers.first ?? []) { $0.intersection($1) }
        applications = common.map {
            let label = FileManager.default.displayName(atPath: $0.path)
            let name = label.hasSuffix(".app") ? String(label.dropLast(4)) : label
            return Application(url: $0, name: name, isDefault: $0 == commonDefault)
        }.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.url.path < $1.url.path : order == .orderedAscending
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 390, height: 305),
                            styleMask: [.titled], backing: .buffered, defer: false)
        super.init(window: panel)
        table.bindings = bindings
        setup(panel)
    }

    required init?(coder: NSCoder) { nil }

    func show(attachedTo parent: NSWindow) {
        guard let window else { return }
        parent.beginSheet(window)
        window.makeFirstResponder(table)
    }

    private func setup(_ panel: NSPanel) {
        panel.title = Action.openWith.title.replacingOccurrences(of: "…", with: "")
        let heading = NSTextField(labelWithString: tr("アプリケーションを選択", "Choose an application"))
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let column = NSTableColumn(identifier: .init("application"))
        column.width = 330
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(accept)
        table.setAccessibilityLabel(tr("アプリケーション", "Applications"))
        table.onAccept = { [weak self] in self?.accept() }
        table.onCancel = { [weak self] in self?.cancel() }

        let list = NSScrollView()
        list.documentView = table
        list.borderType = .bezelBorder
        list.hasVerticalScroller = true
        list.autohidesScrollers = true

        let cancel = NSButton(title: tr("キャンセル", "Cancel"), target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let open = NSButton(title: Action.open.title, target: self, action: #selector(accept))
        open.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, open])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let content = NSView()
        for view in [heading, list, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 17),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            list.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 10),
            list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            list.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            list.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -14),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
        panel.contentView = content
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { applications.count + 1 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("application")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? FileCell ?? FileCell(identifier: id)
        let application = applications.indices.contains(row) ? applications[row] : nil
        let title = application.map {
            $0.name + ($0.isDefault ? tr("（デフォルト）", " (Default)") : "")
        } ?? tr("その他のアプリケーション…", "Other Application…")
        cell.configure(title, font: .systemFont(ofSize: NSFont.systemFontSize), color: .labelColor)
        return cell
    }

    @objc private func accept() {
        let row = table.selectedRow
        guard row >= 0 else { return }
        if applications.indices.contains(row) {
            let selected = applications[row].url
            cancel()
            completion(selected)
            return
        }
        guard let parent = window?.sheetParent else { return }
        cancel()
        Self.chooseApplication(attachedTo: parent, prompt: Action.open.title) { [completion] url in
            if let url { completion(url) }
        }
    }

    static func chooseApplication(attachedTo parent: NSWindow, prompt: String, completion: @escaping (URL?) -> Void) {
        let browser = NSOpenPanel()
        browser.canChooseFiles = true
        browser.canChooseDirectories = false
        browser.allowedContentTypes = [.applicationBundle]
        browser.directoryURL = .local("/Applications")
        browser.prompt = prompt
        browser.beginSheetModal(for: parent) { response in completion(response == .OK ? browser.url : nil) }
    }

    @objc private func cancel() {
        if let window { window.sheetParent?.endSheet(window) }
    }

}

final class KeyboardPickerTable: NSTableView {
    var onAccept: (() -> Void)?
    var onCancel: (() -> Void)?
    var bindings: KeyBindings<PickerAction>?
    var acceptsNumber = false

    override func keyDown(with event: NSEvent) {
        guard let key = KeyMonitor.name(event) else { return super.keyDown(with: event) }
        switch bindings?.byKey[key] {
        case .down: move(by: 1)
        case .up: move(by: -1)
        case .cancel: onCancel?()
        case .accept: onAccept?()
        case .chooseNumber where acceptsNumber && numberOfRows > 0:
            if let number = Int(key), (1...numberOfRows).contains(number) {
                selectRowIndexes(IndexSet(integer: number - 1), byExtendingSelection: false)
                onAccept?()
            } else {
                super.keyDown(with: event)
            }
        default: super.keyDown(with: event)
        }
    }

    private func move(by offset: Int) {
        guard numberOfRows > 0 else { return }
        let next = min(max(0, selectedRow + offset), numberOfRows - 1)
        selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        scrollRowToVisible(next)
    }
}
