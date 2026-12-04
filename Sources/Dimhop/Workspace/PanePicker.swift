import AppKit

@MainActor
final class PanePicker: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = KeyboardPickerTable()
    private let choices: [FilePane]
    private let completion: (FilePane) -> Void

    init(title: String, choices: [FilePane], selected: FilePane?, bindings: KeyBindings<PickerAction>?, completion: @escaping (FilePane) -> Void) {
        self.choices = choices
        self.completion = completion
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 465, height: 228),
                            styleMask: [.titled], backing: .buffered, defer: false)
        super.init(window: panel)
        table.bindings = bindings
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        table.headerView = nil
        table.style = .inset
        table.acceptsNumber = true
        table.addTableColumn(NSTableColumn(identifier: .init("pane")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(accept)
        table.onAccept = { [weak self] in self?.accept() }
        table.onCancel = { [weak self] in self?.cancel() }
        table.setAccessibilityLabel(tr("移動先のペイン", "Destination Panes"))
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table

        let cancel = NSButton(title: tr("キャンセル", "Cancel"), target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let select = NSButton(title: tr("選択", "Select"), target: self, action: #selector(accept))
        select.keyEquivalent = "\r"
        let controls = NSStackView(views: [cancel, select])
        let content = NSView()
        for subview in [heading, scroll, controls] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 9),
            scroll.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            scroll.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -12),
            controls.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])
        panel.contentView = content
        panel.initialFirstResponder = table
        let row = choices.firstIndex(where: { $0 === selected }) ?? 0
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    required init?(coder: NSCoder) { nil }

    func show(attachedTo parent: NSWindow, onDismiss: @escaping () -> Void) {
        guard let window else { return }
        parent.beginSheet(window) { _ in onDismiss() }
        window.makeFirstResponder(table)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { choices.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("pane")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? FileCell ?? FileCell(identifier: id)
        let path = choices[row].model.directory.path
        let title = "\(row + 1)  " + path.replacingOccurrences(of: URL.dimhopHome.path, with: "~", options: .anchored)
        cell.configure(title, font: .systemFont(ofSize: NSFont.systemFontSize), color: .labelColor)
        return cell
    }

    @objc private func accept() {
        guard choices.indices.contains(table.selectedRow) else { return }
        let target = choices[table.selectedRow]
        let callback = completion
        cancel()
        callback(target)
    }

    @objc private func cancel() {
        if let window { window.sheetParent?.endSheet(window) }
    }
}
