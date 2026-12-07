import AppKit

@MainActor
final class TransferHoverView: NSView {
    var hoverChanged: ((Bool, NSEvent) -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard area == nil else { return }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                     owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
    }

    override func mouseEntered(with event: NSEvent) { hoverChanged?(true, event) }
    override func mouseExited(with event: NSEvent) { hoverChanged?(false, event) }
    override func mouseMoved(with event: NSEvent) { hoverChanged?(true, event) }
}

@MainActor
final class TransferListController: NSViewController {
    private let rows = NSStackView()
    private let scroll = NSScrollView()
    private var views: [UUID: TransferRow] = [:]
    private var order: [UUID] = []
    var hoverChanged: ((Bool, NSEvent) -> Void)?
    var cancelTransfer: ((UUID) -> Void)?

    override func loadView() {
        let surface = TransferHoverView()
        surface.hoverChanged = { [weak self] inside, event in self?.hoverChanged?(inside, event) }
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 12
        rows.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        let document = FlippedView()
        rows.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: document.trailingAnchor)
        ])
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        surface.pin(scroll)
        view = surface
    }

    func update(_ operations: [FileTransferProgress]) {
        _ = view
        let ids = operations.map(\.id)
        if order != ids {
            order = ids
            let visible = Set(ids)
            views = views.filter { visible.contains($0.key) }
            for row in rows.arrangedSubviews { row.removeFromSuperview() }
            for id in ids {
                let existing = views[id]
                let row = existing ?? TransferRow { [weak self] in self?.cancelTransfer?(id) }
                rows.addArrangedSubview(row)
                // Removing the row also removes its constraints to the stack.
                row.widthAnchor.constraint(equalTo: rows.widthAnchor, constant: -28).isActive = true
                views[id] = row
            }
        }
        for operation in operations { views[operation.id]?.update(operation) }
        let height = CGFloat(operations.count * 45 + 12)
        let canvasSize = NSSize(width: max(1, view.bounds.width), height: height)
        if scroll.documentView?.frame.size != canvasSize { scroll.documentView?.frame.size = canvasSize }
        let popoverSize = NSSize(width: 320, height: min(height, 275))
        if preferredContentSize != popoverSize { preferredContentSize = popoverSize }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let document = scroll.documentView, document.frame.width != scroll.contentSize.width {
            document.frame.size.width = scroll.contentSize.width
        }
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}

@MainActor
final class TransferCancelButton: NSButton {
    private var invoke: (() -> Void)?

    init(action: @escaping () -> Void) {
        invoke = action
        super.init(frame: .zero)
        let title = tr("転送を停止", "Stop Transfer")
        image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: title)
        setAccessibilityLabel(title)
        toolTip = title
        isBordered = false
        imagePosition = .imageOnly
        target = self
        self.action = #selector(cancel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    @objc private func cancel() { invoke?() }
}

@MainActor
private final class TransferRow: NSView {
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private let cancel: TransferCancelButton

    init(onCancel: @escaping () -> Void) {
        cancel = TransferCancelButton(action: onCancel)
        super.init(frame: .zero)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        bar.style = .bar
        bar.controlSize = .small
        for child in [label, bar, cancel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: cancel.leadingAnchor, constant: -6),
            bar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 4),
            bar.heightAnchor.constraint(equalToConstant: 12),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            cancel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            cancel.trailingAnchor.constraint(equalTo: trailingAnchor),
            cancel.widthAnchor.constraint(equalToConstant: 23),
            cancel.heightAnchor.constraint(equalToConstant: 23)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func update(_ operation: FileTransferProgress) {
        label.stringValue = operation.summary
        bar.setAccessibilityLabel(operation.title)
        operation.display(on: bar)
        cancel.isHidden = !operation.cancellable
    }
}

extension FileTransferProgress {
    var summary: String {
        if let missingBytes {
            let size = ByteCountFormatter.string(fromByteCount: missingBytes, countStyle: .file)
            return title + " · " + tr("空き容量を待機中（あと \(size) 必要）", "Waiting for disk space (\(size) more needed)")
        }
        if let fraction { return "\(title) · \(fraction)%" }
        return percentage ? "\(title) · \(completed)%" : "\(title) · \(completed) / \(total)"
    }

    @MainActor func display(on bar: NSProgressIndicator) {
        let indeterminate = total == 1 && completed == 0 && fraction == nil
        if bar.isIndeterminate != indeterminate { bar.isIndeterminate = indeterminate }
        if indeterminate { bar.startAnimation(nil) }
        bar.maxValue = fraction == nil ? Double(total) : 100
        bar.doubleValue = Double(fraction ?? completed)
    }
}
