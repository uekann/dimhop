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

        var leaves: [NSViewController] {
            switch self {
            case .pane(let pane): return [pane]
            case .split(let split): return split.first.leaves + split.second.leaves
            case .media(let controller): return [controller]
            }
        }
    }

    private final class Slot: NSView {
        var node: Node?
        private var constraintsForContent: [NSLayoutConstraint] = []

        var leaves: [NSViewController] { node?.leaves ?? [] }

        func show(_ next: Node?) {
            NSLayoutConstraint.deactivate(constraintsForContent)
            constraintsForContent = []
            node?.view.removeFromSuperview()
            node = next
            if let child = next?.view { constraintsForContent = pin(child) }
        }

        func slot(for leaf: NSViewController) -> Slot? {
            if case .split(let split) = node { return split.first.slot(for: leaf) ?? split.second.slot(for: leaf) }
            return leaves.first === leaf ? self : nil
        }

        func branch(containing leaf: NSViewController) -> (Slot, Slot)? {
            guard case .split(let split) = node else { return nil }
            if split.first.slot(for: leaf) === split.first { return (self, split.second) }
            if split.second.slot(for: leaf) === split.second { return (self, split.first) }
            return split.first.branch(containing: leaf) ?? split.second.branch(containing: leaf)
        }

        func divider(for leaf: NSViewController, vertical: Bool) -> (PaneSplit, Bool)? {
            guard case .split(let split) = node else { return nil }
            let first = split.first.leaves.contains(leaf)
            let branch = first ? split.first : split.second
            return branch.divider(for: leaf, vertical: vertical) ?? (split.isVertical == vertical ? (split, first) : nil)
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
    private weak var remembered: NSViewController?
    private var fullScreenLayout: (node: Node, slot: Slot, media: MediaPreviewController)?
    private var leaves: [NSViewController] { root.leaves }
    var leafCount: Int { leaves.count }
    var panes: [FilePane] { (fullScreenLayout?.node.leaves ?? leaves).compactMap { $0 as? FilePane } }
    var previews: [MediaPreviewController] { children.compactMap { $0 as? MediaPreviewController } }
    var media: MediaPreviewController? { (focused as? MediaPreviewController) ?? previews.first }
    var displaysOnlyMedia: Bool { panes.isEmpty && !previews.isEmpty }

    private var focused: NSViewController {
        if let preview = previews.first(where: { $0.hasFocus }) { return preview }
        if let remembered, leaves.contains(remembered) { return remembered }
        return leaves.contains(activePane) ? activePane : leaves.first ?? activePane
    }

    init(first pane: FilePane) {
        activePane = pane
        super.init(nibName: nil, bundle: nil)
        addChild(pane)
        root.show(.pane(pane))
    }

    init(media controller: MediaPreviewController, from pane: FilePane) {
        activePane = pane
        super.init(nibName: nil, bundle: nil)
        addChild(controller)
        root.show(.media(controller))
        remembered = controller
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() { view = root }

    func focus(_ controller: NSViewController? = nil) {
        let leaf = controller ?? focused
        remembered = leaf
        if let pane = leaf as? FilePane { activePane = pane; pane.focus() }
        else if let preview = leaf as? MediaPreviewController { preview.focus() }
    }

    func rememberFocus() { remembered = focused }

    func showMedia(_ controller: MediaPreviewController) {
        guard let slot = root.slot(for: focused), let original = slot.node else { return }
        slot.show(nil)
        addChild(controller)
        slot.show(.split(PaneSplit(vertical: true, before: original, after: .media(controller))))
        remembered = controller
    }

    func closeMedia(_ controller: MediaPreviewController? = nil) {
        guard let preview = controller ?? media else { return }
        setMediaFullScreen(false)
        preview.stop()
        _ = detach(preview)
    }

    func setMediaFullScreen(_ enabled: Bool) {
        if enabled {
            guard fullScreenLayout == nil, let media, let slot = root.slot(for: media), let layout = root.node else { return }
            media.setFullScreenAppearance(true)
            if slot !== root {
                fullScreenLayout = (layout, slot, media)
                slot.show(nil)
                root.show(.media(media))
            }
        } else if let saved = fullScreenLayout {
            root.show(nil)
            saved.slot.show(.media(saved.media))
            root.show(saved.node)
            fullScreenLayout = nil
            saved.media.setFullScreenAppearance(false)
        } else { media?.setFullScreenAppearance(false) }
    }

    func setActive(_ pane: FilePane) {
        if panes.contains(pane) { activePane = pane; remembered = pane }
    }

    func split(_ pane: FilePane, with next: FilePane, vertical: Bool) {
        guard let slot = root.slot(for: pane), let original = slot.node else { return }
        slot.show(nil)
        addChild(next)
        slot.show(.split(PaneSplit(vertical: vertical, before: original, after: .pane(next))))
    }

    @discardableResult private func detach(_ leaf: NSViewController) -> Node? {
        guard let slot = root.slot(for: leaf), let node = slot.node else { return nil }
        if let (parent, sibling) = root.branch(containing: leaf), let survivor = sibling.node {
            sibling.show(nil)
            slot.show(nil)
            parent.show(nil)
            parent.show(survivor)
            remembered = survivor.leaves.first
        } else { root.show(nil); remembered = nil }
        leaf.removeFromParent()
        if !panes.contains(activePane), let next = panes.first { activePane = next }
        return node
    }

    func closeActive() -> FilePane? {
        guard leafCount > 1, detach(activePane) != nil else { return nil }
        return panes.contains(activePane) ? activePane : nil
    }

    func detachToTab() -> PaneWorkspace? {
        guard leafCount > 1 else { return nil }
        let context = activePane
        switch detach(focused) {
        case .pane(let pane): return PaneWorkspace(first: pane)
        case .media(let preview): return PaneWorkspace(media: preview, from: context)
        default: return nil
        }
    }

    func merge(_ other: PaneWorkspace, vertical: Bool) {
        guard other !== self, let incoming = other.root.node, let slot = root.slot(for: focused), let original = slot.node else { return }
        let selected = other.focused
        other.root.show(nil)
        for child in incoming.leaves { child.removeFromParent(); addChild(child) }
        slot.show(nil)
        slot.show(.split(PaneSplit(vertical: vertical, before: original, after: incoming)))
        remembered = selected
        if let file = selected as? FilePane { activePane = file }
    }

    func adjacent(in direction: PaneDirection) -> NSViewController? {
        let origin = focused
        let choices = leaves.filter { $0 !== origin }
        let frames = choices.map { $0.view.convert($0.view.bounds, to: view) }
        return direction.neighbor(of: origin.view.convert(origin.view.bounds, to: view), among: frames).map { choices[$0] }
    }

    func neighbor(in direction: PaneDirection) -> FilePane? { adjacent(in: direction) as? FilePane }

    func swap(in direction: PaneDirection) {
        let leaf = focused
        guard let other = adjacent(in: direction), let a = root.slot(for: leaf), let b = root.slot(for: other),
              let first = a.node, let second = b.node else { return }
        a.show(nil); b.show(nil)
        a.show(second); b.show(first)
        focus(leaf)
    }

    func canResize(vertical: Bool) -> Bool { root.divider(for: focused, vertical: vertical) != nil }

    func resize(vertical: Bool, grow: Bool) {
        guard let (split, inFirst) = root.divider(for: focused, vertical: vertical) else { return }
        let available = (vertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
        guard available > 1 else { return }
        let leading = vertical ? split.first.frame.width : split.first.frame.height
        let minimum = min(vertical ? 100 : 64, available / 2)
        let step = max(16, (available * 0.08).rounded())
        let position = min(available - minimum, max(minimum, leading + (grow == inFirst ? step : -step)))
        split.setPosition(position, ofDividerAt: 0)
    }

    func focusNext() {
        guard let index = leaves.firstIndex(of: focused), !leaves.isEmpty else { return }
        focus(leaves[(index + 1) % leaves.count])
    }

    var nextPane: FilePane? {
        guard panes.count > 1, let index = panes.firstIndex(of: activePane) else { return nil }
        return panes[(index + 1) % panes.count]
    }
}

@MainActor
final class WorkspaceHost: NSViewController {
    private let surface = WorkspaceBackground()
    private let toolbarSeparator = NSBox()
    private let area = NSView()
    private lazy var paneTop = area.topAnchor.constraint(equalTo: surface.safeAreaLayoutGuide.topAnchor)
    private lazy var immersiveTop = area.topAnchor.constraint(equalTo: surface.topAnchor)
    private lazy var paneTopBelowTabs = area.topAnchor.constraint(equalTo: strip.bottomAnchor)
    private lazy var paneBottom = area.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
    private lazy var paneBottomAboveProgress = area.bottomAnchor.constraint(equalTo: transferStrip.topAnchor)
    private let tabRow = NSView()
    private var tabButtons: [WorkspaceTabView] = []
    private let strip = TabStripSurface()
    private let tabScroll = NSScrollView()
    private let transferStrip = TransferHoverView()
    private let transferLabel = NSTextField(labelWithString: "")
    private let transferBar = NSProgressIndicator()
    private lazy var cancelDownload = TransferCancelButton { [weak self] in
        guard let self, let transfer = transfers.first, transfer.cancellable else { return }
        onCancelTransfer?(transfer.id)
    }
    private let transferList = TransferListController()
    private let transferPanel = NSVisualEffectView()
    private lazy var panelHeight = transferPanel.heightAnchor.constraint(equalToConstant: 1)
    private var transfers: [FileTransferProgress] = []
    private var transferNotice: Task<Void, Never>?
    private var pendingHide: Task<Void, Never>?
    private var overBar = false
    private var overList = false
    private var pointerAtReveal: NSPoint?
    private var mounted: PaneWorkspace?
    private var constraintsForWorkspace: [NSLayoutConstraint] = []
    var onSelect: ((Int) -> Void)?
    var onCloseTab: ((Int) -> Void)?
    var onNewTab: (() -> Void)?
    var onCancelTransfer: ((UUID) -> Void)?

    override func loadView() {
        tabRow.setAccessibilityElement(true)
        tabRow.setAccessibilityRole(.tabGroup)
        tabRow.setAccessibilityLabel(tr("タブ", "Tabs"))
        tabScroll.automaticallyAdjustsContentInsets = false
        tabScroll.contentInsets = .init()
        tabScroll.drawsBackground = false
        tabScroll.autohidesScrollers = true
        tabScroll.hasHorizontalScroller = false
        tabScroll.documentView = tabRow
        tabScroll.scrollerStyle = .overlay

        let add = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: Action.newTab.title) ?? NSImage(),
                           target: self, action: #selector(addTab))
        add.bezelStyle = .accessoryBarAction
        add.setAccessibilityLabel(Action.newTab.title)
        add.toolTip = Action.newTab.title
        for child in [tabScroll, add] {
            child.translatesAutoresizingMaskIntoConstraints = false
            strip.addSubview(child)
            child.centerYAnchor.constraint(equalTo: strip.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            strip.heightAnchor.constraint(equalToConstant: 32),
            tabScroll.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 6),
            tabScroll.heightAnchor.constraint(equalToConstant: 25),
            tabScroll.trailingAnchor.constraint(equalTo: add.leadingAnchor, constant: -8),
            add.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -9)
        ])
        strip.setAccessibilityIdentifier("dimhop.tabs")
        strip.isHidden = true

        transferLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        transferLabel.textColor = .secondaryLabelColor
        transferLabel.lineBreakMode = .byTruncatingTail
        transferLabel.alignment = .right
        transferBar.style = .bar
        transferBar.controlSize = .small
        transferBar.setAccessibilityLabel(tr("ファイル転送の進捗", "File Transfer Progress"))
        transferStrip.hoverChanged = { [weak self] inside, _ in
            guard let self, overBar != inside else { return }
            overBar = inside
            if inside { pointerAtReveal = nil }
            updateTransferPanel()
        }
        transferList.hoverChanged = { [weak self] inside, event in
            guard let self else { return }
            let point = event.window?.convertPoint(toScreen: event.locationInWindow)
            let entered = inside && (pointerAtReveal == nil || point != pointerAtReveal)
            guard overList != entered else { return }
            overList = entered
            if overList { pointerAtReveal = nil }
            updateTransferPanel()
        }
        transferList.cancelTransfer = { [weak self] id in self?.onCancelTransfer?(id) }
        for child in [transferLabel, transferBar, cancelDownload] {
            child.translatesAutoresizingMaskIntoConstraints = false
            transferStrip.addSubview(child)
            child.centerYAnchor.constraint(equalTo: transferStrip.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            transferStrip.heightAnchor.constraint(equalToConstant: 27),
            transferLabel.leadingAnchor.constraint(equalTo: transferStrip.leadingAnchor, constant: 11),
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
            child.trailingAnchor.constraint(equalTo: surface.trailingAnchor).isActive = true
            if child === transferStrip {
                child.leadingAnchor.constraint(greaterThanOrEqualTo: surface.leadingAnchor).isActive = true
            } else {
                child.leadingAnchor.constraint(equalTo: surface.leadingAnchor).isActive = true
            }
        }
        toolbarSeparator.boxType = .separator
        toolbarSeparator.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(toolbarSeparator)
        NSLayoutConstraint.activate([
            toolbarSeparator.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            toolbarSeparator.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            toolbarSeparator.bottomAnchor.constraint(equalTo: surface.safeAreaLayoutGuide.topAnchor),
            toolbarSeparator.heightAnchor.constraint(equalToConstant: 1),
            strip.topAnchor.constraint(equalTo: surface.safeAreaLayoutGuide.topAnchor),
            transferStrip.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            paneTop, paneBottom
        ])
        addChild(transferList)
        transferPanel.material = .popover
        transferPanel.blendingMode = .withinWindow
        transferPanel.wantsLayer = true
        transferPanel.layer?.cornerRadius = 10
        transferPanel.layer?.borderWidth = 1
        transferPanel.layer?.borderColor = NSColor.separatorColor.cgColor
        transferPanel.pin(transferList.view)
        transferPanel.setAccessibilityElement(true)
        transferPanel.setAccessibilityRole(.group)
        transferPanel.setAccessibilityLabel(tr("転送一覧", "Transfers"))
        transferPanel.translatesAutoresizingMaskIntoConstraints = false
        transferPanel.isHidden = true
        surface.addSubview(transferPanel)
        let idealWidth = transferPanel.widthAnchor.constraint(equalToConstant: 320)
        idealWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            transferPanel.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -6),
            transferPanel.leadingAnchor.constraint(greaterThanOrEqualTo: surface.leadingAnchor, constant: 4),
            transferPanel.bottomAnchor.constraint(equalTo: transferStrip.topAnchor),
            panelHeight, idealWidth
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

    func setImmersive(_ enabled: Bool) {
        // The full-screen player owns the entire surface, including the auto-hiding title bar area.
        toolbarSeparator.isHidden = enabled
        if enabled { paneTop.isActive = false; immersiveTop.isActive = true }
        else { immersiveTop.isActive = false; paneTop.isActive = true }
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
        let changed = tabButtons.map(\.title) != titles
        if changed {
            for child in tabRow.subviews { child.removeFromSuperview() }
            var x: CGFloat = 0
            tabButtons = titles.enumerated().map { index, title in
                let button = WorkspaceTabView(title: title, index: index, target: self,
                                              select: #selector(selectTab(_:)), close: #selector(closeTabButton(_:)))
                let width = button.preferredWidth
                button.frame = .init(x: x, y: 2, width: width, height: 21)
                tabRow.addSubview(button)
                x += width + 4
                return button
            }
            tabRow.setFrameSize(.init(width: x, height: 25))
        }
        guard tabButtons.indices.contains(selected) else { return }
        let active = tabButtons[selected]
        if changed || !active.activeTab {
            for button in tabButtons { button.activeTab = button === active }
            tabRow.scrollToVisible(active.frame)
        }
    }

    func updateTransfers(_ operations: [FileTransferProgress]) {
        _ = view
        let ordered = operations.sorted(by: FileTransferProgress.precedes)
        guard transfers != ordered else { return }
        let previous = Set(transfers.map(\.id))
        let added = ordered.contains { !previous.contains($0.id) }
        transfers = ordered
        if operations.isEmpty != transferStrip.isHidden {
            (operations.isEmpty ? paneBottomAboveProgress : paneBottom).isActive = false
            (operations.isEmpty ? paneBottom : paneBottomAboveProgress).isActive = true
            transferStrip.isHidden = operations.isEmpty
        }
        guard let current = ordered.first else {
            transferBar.stopAnimation(nil)
            transferNotice?.cancel()
            transferNotice = nil
            pendingHide?.cancel()
            pendingHide = nil
            overBar = false
            overList = false
            transferPanel.isHidden = true
            return
        }
        let more = ordered.count > 1 ? "  (+\(ordered.count - 1))" : ""
        transferLabel.stringValue = current.summary + more
        cancelDownload.isHidden = !current.cancellable
        current.display(on: transferBar)
        if added {
            pointerAtReveal = NSEvent.mouseLocation
            transferNotice?.cancel()
            let deadline = ContinuousClock.now + .seconds(1)
            transferNotice = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self else { return }
                transferNotice = nil
                if !overBar && !overList { transferPanel.isHidden = true }
            }
        }
        if added || !transferPanel.isHidden { updateTransferPanel() }
    }

    private func updateTransferPanel() {
        guard !transfers.isEmpty else { return }
        if overBar || overList || transferNotice != nil {
            pendingHide?.cancel()
            pendingHide = nil
            transferList.update(transfers)
            panelHeight.constant = transferList.preferredContentSize.height
            transferPanel.isHidden = false
        } else if !transferPanel.isHidden, pendingHide == nil {
            // Allow moving between the bar and the list in either tracking-event order.
            pendingHide = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.transferPanel.isHidden = true
                self?.pendingHide = nil
            }
        }
    }

    @objc private func closeTabButton(_ sender: NSButton) { onCloseTab?(sender.tag) }

    @objc private func selectTab(_ sender: NSButton) {
        onSelect?(sender.tag)
        sender.state = .on
    }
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


final class WorkspaceTabView: NSView {
    let title: String
    let selectButton: NSButton
    let closeButton: NSButton
    var preferredWidth: CGFloat { min(201, max(108, selectButton.intrinsicContentSize.width + 36)) }

    init(title: String, index: Int, target: AnyObject, select: Selector, close: Selector) {
        self.title = title
        selectButton = NSButton(title: title, target: target, action: select)
        let label = tr("「\(title)」を閉じる", "Close \(title)")
        let icon = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil) ?? NSImage()
        closeButton = NSButton(image: icon, target: target, action: close)
        super.init(frame: .zero)
        selectButton.setAccessibilityRole(.radioButton)
        selectButton.toolTip = title
        selectButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        selectButton.cell?.lineBreakMode = .byTruncatingTail
        closeButton.toolTip = label
        closeButton.setAccessibilityLabel(label)
        closeButton.imageScaling = .scaleNone
        closeButton.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        for button in [selectButton, closeButton] {
            button.tag = index
            button.isBordered = false
            addSubview(button)
        }
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let right = bounds.insetBy(dx: 2, dy: 0)
        let (close, title) = right.divided(atDistance: 22, from: .maxXEdge)
        closeButton.frame = close
        selectButton.frame = title
    }

    var activeTab = false {
        didSet {
            selectButton.setAccessibilitySelected(activeTab)
            updateColors()
        }
    }

    private func updateColors() {
        selectButton.contentTintColor = activeTab ? .alternateSelectedControlTextColor : .labelColor
        closeButton.contentTintColor = activeTab ? .alternateSelectedControlTextColor : .secondaryLabelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if activeTab {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
    }
}

private class WorkspaceBackground: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

private final class TabStripSurface: WorkspaceBackground {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1 / (window?.backingScaleFactor ?? 1)).fill()
    }
}
