import AppKit

enum PaneDirection {
    case left, down, up, right

    func neighbor(of origin: CGRect, among frames: [CGRect]) -> Int? {
        let horizontal = self == .left || self == .right
        let sign: CGFloat = self == .left || self == .down ? -1 : 1
        func projection(_ rect: CGRect) -> (middle: CGFloat, near: CGFloat, far: CGFloat, side: ClosedRange<CGFloat>) {
            if horizontal {
                return (rect.midX * sign, min(rect.minX * sign, rect.maxX * sign),
                        max(rect.minX * sign, rect.maxX * sign), rect.minY...rect.maxY)
            }
            return (rect.midY * sign, min(rect.minY * sign, rect.maxY * sign),
                    max(rect.minY * sign, rect.maxY * sign), rect.minX...rect.maxX)
        }
        let source = projection(origin)
        let ranked = frames.enumerated().compactMap { index, frame -> (Int, CGFloat, CGFloat, CGFloat, CGFloat)? in
            guard !frame.isEmpty else { return nil }
            let target = projection(frame)
            guard target.middle > source.middle, target.near >= source.far - 1 else { return nil }
            let overlap = min(source.side.upperBound, target.side.upperBound) - max(source.side.lowerBound, target.side.lowerBound)
            let sideDistance = abs((source.side.lowerBound + source.side.upperBound) -
                                   (target.side.lowerBound + target.side.upperBound))
            return (index, overlap > 0 ? 0 : 1, max(0, target.near - source.far), max(0, -overlap), sideDistance)
        }
        return ranked.min { ($0.1, $0.2, $0.3, $0.4, $0.0) < ($1.1, $1.2, $1.3, $1.4, $1.0) }?.0
    }
}

@MainActor
final class PaneWorkspace: NSViewController {
    @MainActor private enum Node {
        case pane(FilePane)
        case split(PaneSplit)
        case media(MediaPreviewController)

        var view: NSView {
            switch self {
            case .pane(let pane): return pane.view
            case .split(let split): return split
            case .media(let media): return media.view
            }
        }

        var panes: [FilePane] {
            switch self {
            case .pane(let pane): return [pane]
            case .split(let split): return split.first.panes + split.second.panes
            case .media: return []
            }
        }
    }

    private final class Slot: NSView {
        var node: Node?
        private var constraintsForContent: [NSLayoutConstraint] = []

        var panes: [FilePane] { node?.panes ?? [] }

        func show(_ next: Node?) {
            NSLayoutConstraint.deactivate(constraintsForContent)
            constraintsForContent = []
            node?.view.removeFromSuperview()
            node = next
            if let child = next?.view { constraintsForContent = pin(child) }
        }

        func slot(for pane: FilePane) -> Slot? {
            switch node {
            case .pane(let current): return current === pane ? self : nil
            case .split(let split): return split.first.slot(for: pane) ?? split.second.slot(for: pane)
            case .media, nil: return nil
            }
        }

        func branch(containing pane: FilePane) -> (Slot, Slot)? {
            guard case .split(let split) = node else { return nil }
            if case .pane(let first) = split.first.node, first === pane { return (self, split.second) }
            if case .pane(let second) = split.second.node, second === pane { return (self, split.first) }
            return split.first.branch(containing: pane) ?? split.second.branch(containing: pane)
        }
    }

    private final class PaneSplit: NSSplitView {
        private final class ResizeDelegate: NSObject, NSSplitViewDelegate {
            func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
                (splitView as? PaneSplit)?.sizePanes(oldSize: oldSize)
            }
        }

        let first = Slot()
        let second = Slot()
        private var positionedExtent: CGFloat = 0
        private let resizeDelegate = ResizeDelegate()

        init(vertical: Bool, before: Node, after: Node) {
            super.init(frame: .zero)
            isVertical = vertical
            dividerStyle = .thin
            addArrangedSubview(first)
            addArrangedSubview(second)
            first.show(before)
            second.show(after)
            // AppKit asks the delegate about toolbar actions while walking the responder chain.
            delegate = resizeDelegate
        }

        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            if positionedExtent < 40 && (isVertical ? bounds.width : bounds.height) >= 40 { sizePanes(oldSize: .zero) }
        }

        private func sizePanes(oldSize: NSSize) {
            let extent = isVertical ? bounds.width : bounds.height
            let available = max(0, extent - dividerThickness)
            let oldExtent = isVertical ? oldSize.width : oldSize.height
            let firstExtent = isVertical ? first.frame.width : first.frame.height
            let oldAvailable = max(1, oldExtent - dividerThickness)
            let atCenter = abs(firstExtent - oldAvailable / 2) <= 1
            let fraction = oldExtent >= 40 && positionedExtent >= 40 && !atCenter
                ? min(1, max(0, firstExtent / oldAvailable)) : 0.5
            let leading = (available * fraction).rounded()
            let trailing = available - leading
            if isVertical {
                first.frame = NSRect(x: 0, y: 0, width: leading, height: bounds.height)
                second.frame = NSRect(x: leading + dividerThickness, y: 0, width: trailing, height: bounds.height)
            } else {
                first.frame = NSRect(x: 0, y: 0, width: bounds.width, height: leading)
                second.frame = NSRect(x: 0, y: leading + dividerThickness, width: bounds.width, height: trailing)
            }
            positionedExtent = extent
        }
    }

    private let root = Slot()
    private(set) var activePane: FilePane
    private(set) var media: MediaPreviewController?
    var displaysOnlyMedia: Bool {
        if case .media = root.node { return true }
        return false
    }
    var panes: [FilePane] { root.panes }

    init(first pane: FilePane) {
        activePane = pane
        super.init(nibName: nil, bundle: nil)
        addChild(pane)
        root.show(.pane(pane))
    }

    init(media controller: MediaPreviewController, from pane: FilePane) {
        activePane = pane
        media = controller
        super.init(nibName: nil, bundle: nil)
        addChild(controller)
        root.show(.media(controller))
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() { view = root }

    func showMedia(_ controller: MediaPreviewController) {
        closeMedia()
        guard let original = root.node else { return }
        root.show(nil)
        addChild(controller)
        media = controller
        root.show(.split(PaneSplit(vertical: true, before: original, after: .media(controller))))
    }

    func closeMedia() {
        guard let media else { return }
        media.stop()
        switch root.node {
        case .split(let split):
            let files = split.first.node
            split.first.show(nil)
            root.show(files)
        case .media:
            root.show(nil)
        default:
            break
        }
        media.removeFromParent()
        self.media = nil
    }

    func setActive(_ pane: FilePane) {
        if panes.contains(where: { $0 === pane }) { activePane = pane }
    }

    func split(_ pane: FilePane, with next: FilePane, vertical: Bool) {
        guard let slot = root.slot(for: pane) else { return }
        slot.show(nil)
        addChild(next)
        slot.show(.split(PaneSplit(vertical: vertical, before: .pane(pane), after: .pane(next))))
    }

    func closeActive() -> FilePane? {
        guard let (parent, sibling) = root.branch(containing: activePane),
              let survivor = sibling.node, let next = survivor.panes.first else { return nil }
        let removed = activePane
        sibling.show(nil)
        parent.show(nil)
        parent.show(survivor)
        removed.removeFromParent()
        activePane = next
        return next
    }

    func neighbor(in direction: PaneDirection) -> FilePane? {
        let choices = panes.filter { $0 !== activePane }
        let frames = choices.map { $0.view.convert($0.view.bounds, to: view) }
        let origin = activePane.view.convert(activePane.view.bounds, to: view)
        return direction.neighbor(of: origin, among: frames).map { choices[$0] }
    }

    var nextPane: FilePane? {
        let choices = panes
        guard choices.count > 1, let index = choices.firstIndex(where: { $0 === activePane }) else { return nil }
        return choices[(index + 1) % choices.count]
    }
}

@MainActor
final class WorkspaceHost: NSViewController {
    private let surface = NSView()
    private let area = NSView()
    private lazy var paneTop = area.topAnchor.constraint(equalTo: surface.topAnchor)
    private lazy var paneTopBelowTabs = area.topAnchor.constraint(equalTo: strip.bottomAnchor)
    private lazy var paneBottom = area.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
    private lazy var paneBottomAboveProgress = area.bottomAnchor.constraint(equalTo: transferStrip.topAnchor)
    private let segments = NSSegmentedControl()
    private let strip = NSView()
    private let tabScroll = NSScrollView()
    private let tabPosition = NSTextField(labelWithString: "")
    private let transferStrip = TransferHoverView()
    private let transferLabel = NSTextField(labelWithString: "")
    private let transferBar = NSProgressIndicator()
    private lazy var cancelDownload = TransferCancelButton { [weak self] in
        guard let self, let transfer = transfers.first, transfer.cancellable else { return }
        onCancelTransfer?(transfer.id)
    }
    private let transferList = TransferListController()
    private let transferPopover = NSPopover()
    private var transfers: [FileTransferProgress] = []
    private var closePopover: Task<Void, Never>?
    private var mounted: PaneWorkspace?
    private var constraintsForWorkspace: [NSLayoutConstraint] = []
    var onSelect: ((Int) -> Void)?
    var onNewTab: (() -> Void)?
    var onCancelTransfer: ((UUID) -> Void)?

    override func loadView() {
        segments.trackingMode = .selectOne
        segments.segmentStyle = .rounded
        segments.controlSize = .small
        segments.target = self
        segments.action = #selector(selectTab)
        segments.setAccessibilityLabel(tr("タブ", "Tabs"))
        tabScroll.drawsBackground = false
        tabScroll.autohidesScrollers = true
        tabScroll.hasHorizontalScroller = true
        tabScroll.documentView = segments
        tabScroll.scrollerStyle = .overlay

        let add = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: Action.newTab.title) ?? NSImage(),
                           target: self, action: #selector(addTab))
        add.bezelStyle = .accessoryBarAction
        add.setAccessibilityLabel(Action.newTab.title)
        add.toolTip = Action.newTab.title
        tabPosition.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        tabPosition.textColor = .labelColor
        tabPosition.setContentCompressionResistancePriority(.required, for: .horizontal)
        tabPosition.setContentHuggingPriority(.required, for: .horizontal)
        for child in [tabScroll, tabPosition, add] {
            child.translatesAutoresizingMaskIntoConstraints = false
            strip.addSubview(child)
            child.centerYAnchor.constraint(equalTo: strip.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            strip.heightAnchor.constraint(equalToConstant: 32),
            tabPosition.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 10),
            tabScroll.leadingAnchor.constraint(equalTo: tabPosition.trailingAnchor, constant: 9),
            tabScroll.heightAnchor.constraint(equalToConstant: 25),
            tabScroll.trailingAnchor.constraint(equalTo: add.leadingAnchor, constant: -8),
            add.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -9)
        ])
        strip.isHidden = true

        transferLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        transferLabel.textColor = .secondaryLabelColor
        transferLabel.lineBreakMode = .byTruncatingTail
        transferLabel.alignment = .right
        transferBar.style = .bar
        transferBar.controlSize = .small
        transferBar.setAccessibilityLabel(tr("ファイル転送の進捗", "File Transfer Progress"))
        transferPopover.behavior = .transient
        transferPopover.contentViewController = transferList
        transferStrip.hoverChanged = { [weak self] inside in self?.hoverTransfers(inside) }
        transferList.hoverChanged = { [weak self] inside in self?.hoverTransfers(inside) }
        transferList.cancelTransfer = { [weak self] id in self?.onCancelTransfer?(id) }
        for child in [transferLabel, transferBar, cancelDownload] {
            child.translatesAutoresizingMaskIntoConstraints = false
            transferStrip.addSubview(child)
            child.centerYAnchor.constraint(equalTo: transferStrip.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            transferStrip.heightAnchor.constraint(equalToConstant: 27),
            transferLabel.leadingAnchor.constraint(greaterThanOrEqualTo: transferStrip.leadingAnchor, constant: 11),
            transferLabel.trailingAnchor.constraint(equalTo: transferBar.leadingAnchor, constant: -10),
            transferBar.widthAnchor.constraint(equalToConstant: 120),
            transferBar.heightAnchor.constraint(equalToConstant: 14),
            transferBar.trailingAnchor.constraint(equalTo: cancelDownload.leadingAnchor, constant: -6),
            cancelDownload.trailingAnchor.constraint(equalTo: transferStrip.trailingAnchor, constant: -8),
            cancelDownload.widthAnchor.constraint(equalToConstant: 23),
            cancelDownload.heightAnchor.constraint(equalToConstant: 23)
        ])
        transferStrip.isHidden = true

        for child in [strip, area, transferStrip] {
            child.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: surface.trailingAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: surface.safeAreaLayoutGuide.topAnchor),
            transferStrip.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            paneTop, paneBottom
        ])
        view = surface
    }

    func show(_ workspace: PaneWorkspace) {
        _ = view
        guard mounted !== workspace else { return }
        NSLayoutConstraint.deactivate(constraintsForWorkspace)
        mounted?.view.removeFromSuperview()
        if workspace.parent == nil { addChild(workspace) }
        mounted = workspace
        constraintsForWorkspace = area.pin(workspace.view)
    }

    func remove(_ workspace: PaneWorkspace) {
        if mounted === workspace {
            NSLayoutConstraint.deactivate(constraintsForWorkspace)
            constraintsForWorkspace = []
            workspace.view.removeFromSuperview()
            mounted = nil
        }
        workspace.removeFromParent()
    }

    func updateTabs(titles: [String], selected: Int) {
        _ = view
        let showsTabs = titles.count > 1
        if showsTabs == strip.isHidden {
            (showsTabs ? paneTop : paneTopBelowTabs).isActive = false
            (showsTabs ? paneTopBelowTabs : paneTop).isActive = true
            strip.isHidden = !showsTabs
        }
        guard showsTabs else { return }
        let position = "\(selected + 1) / \(titles.count)"
        tabPosition.stringValue = tr("タブ \(position)", "Tab \(position)")
        let changed = segments.segmentCount != titles.count ||
            titles.indices.contains { segments.label(forSegment: $0) != titles[$0] }
        if changed {
            segments.segmentCount = titles.count
            for (index, title) in titles.enumerated() {
                segments.setLabel(title, forSegment: index)
                segments.setToolTip(title, forSegment: index)
                segments.setWidth(min(175, max(90, CGFloat(title.count) * 8 + 24)), forSegment: index)
            }
            segments.sizeToFit()
            let width = (0..<segments.segmentCount).reduce(CGFloat.zero) { $0 + segments.width(forSegment: $1) + 1 }
            segments.setFrameSize(NSSize(width: width + 12, height: max(segments.frame.height, 23)))
        }
        if segments.selectedSegment != selected || changed {
            segments.selectedSegment = selected
            let preceding = (0..<selected).reduce(CGFloat.zero) { $0 + segments.width(forSegment: $1) + 1 }
            let bounds = NSRect(x: preceding, y: 0, width: segments.width(forSegment: selected), height: 22)
            segments.scrollToVisible(bounds)
        }
    }

    func updateTransfers(_ operations: [FileTransferProgress]) {
        _ = view
        let ordered = operations.sorted(by: FileTransferProgress.precedes)
        guard transfers != ordered else { return }
        transfers = ordered
        if operations.isEmpty != transferStrip.isHidden {
            (operations.isEmpty ? paneBottomAboveProgress : paneBottom).isActive = false
            (operations.isEmpty ? paneBottom : paneBottomAboveProgress).isActive = true
            transferStrip.isHidden = operations.isEmpty
        }
        guard let current = ordered.first else { transferBar.stopAnimation(nil); transferPopover.close(); return }
        let more = ordered.count > 1 ? "  (+\(ordered.count - 1))" : ""
        transferLabel.stringValue = current.summary + more
        cancelDownload.isHidden = !current.cancellable
        current.display(on: transferBar)
        if transferPopover.isShown {
            if ordered.count == 1 { transferPopover.close() }
            else { updateTransferList() }
        }
    }

    private func updateTransferList() {
        transferList.update(transfers)
        transferPopover.contentSize = transferList.preferredContentSize
    }

    private func hoverTransfers(_ inside: Bool) {
        closePopover?.cancel()
        if inside {
            guard transfers.count > 1, !transferPopover.isShown, transferBar.window != nil else { return }
            updateTransferList()
            transferPopover.show(relativeTo: transferBar.bounds, of: transferBar, preferredEdge: .maxY)
        } else {
            closePopover = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
                self?.transferPopover.close()
            }
        }
    }

    @objc private func selectTab() { onSelect?(segments.selectedSegment) }
    @objc private func addTab() { onNewTab?() }
}

extension NSView {
    @discardableResult func pin(_ content: NSView) -> [NSLayoutConstraint] {
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let edges = [
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ]
        NSLayoutConstraint.activate(edges)
        return edges
    }
}
