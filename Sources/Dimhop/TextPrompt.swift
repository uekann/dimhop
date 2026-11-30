import AppKit

@MainActor
final class TextPrompt: NSWindowController, NSTextFieldDelegate {
    private let field = NSTextField()
    private let callback: (String) -> Void

    init(title: String, label: String, value: String, button: String, completion: @escaping (String) -> Void) {
        callback = completion
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 425, height: 133),
                            styleMask: [.titled], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = title
        let labelView = NSTextField(labelWithString: label)
        labelView.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        field.stringValue = value
        field.lineBreakMode = .byTruncatingMiddle
        field.cell?.usesSingleLineMode = true
        field.setAccessibilityLabel(label)
        field.delegate = self
        field.target = self
        field.action = #selector(accept)
        let cancel = NSButton(title: tr("キャンセル", "Cancel"), target: self, action: #selector(closeSheet))
        cancel.keyEquivalent = "\u{1b}"
        let submit = NSButton(title: button, target: self, action: #selector(accept))
        submit.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, submit])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let content = NSView()
        for view in [labelView, field, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            labelView.topAnchor.constraint(equalTo: content.topAnchor, constant: 17),
            labelView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            field.topAnchor.constraint(equalTo: labelView.bottomAnchor, constant: 6),
            field.leadingAnchor.constraint(equalTo: labelView.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
        panel.contentView = content
        panel.initialFirstResponder = field
    }

    required init?(coder: NSCoder) { nil }

    func show(attachedTo parent: NSWindow) {
        guard let window else { return }
        parent.beginSheet(window)
        field.selectText(nil)
    }

    @objc private func accept() {
        let input = field.currentEditor()?.string ?? field.stringValue
        closeSheet()
        callback(input)
    }

    @objc private func closeSheet() {
        if let window { window.sheetParent?.endSheet(window) }
    }
}
