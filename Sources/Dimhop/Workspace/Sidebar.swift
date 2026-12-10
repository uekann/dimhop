import AppKit

@MainActor
final class SidebarController: NSViewController, NSOutlineViewDelegate, NSOutlineViewDataSource {
    private final class Node: NSObject {
        let title: String
        let url: URL?
        let symbol: String?
        let children: [Node]

        init(_ title: String, url: URL? = nil, symbol: String? = nil, children: [Node] = []) {
            self.title = title
            self.url = url
            self.symbol = symbol
            self.children = children
        }
    }

    private var roots: [Node] = []
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private var selecting = false
    private var volumes: [Node] = []
    var onEject: ((URL) -> Void)?

    func ejectableVolume(containing url: URL?) -> URL? {
        guard let url else { return nil }
        return volumes.compactMap(\.url).filter { url.relativePath(in: $0) != nil }.max { $0.path.count < $1.path.count }
    }
    var onVisit: ((URL) -> Void)?
    var onDrop: (([URL], URL) -> Void)?
    var hasFocus: Bool { isViewLoaded && outline.window?.firstResponder === outline }
    var selectedURL: URL? { node(at: outline.selectedRow)?.url }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("place"))
        column.resizingMask = .autoresizingMask
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .default
        outline.backgroundColor = .clear
        outline.focusRingType = .none
        outline.delegate = self
        outline.dataSource = self
        outline.target = self
        outline.action = #selector(openClicked)
        outline.registerForDraggedTypes([.fileURL])
        outline.setAccessibilityLabel(tr("サイドバー", "Sidebar"))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = outline
        // Extend the sidebar material under the window controls while keeping rows below the toolbar.
        let surface = NSVisualEffectView()
        surface.material = .sidebar
        surface.blendingMode = .withinWindow
        surface.state = .active
        scroll.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: surface.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        ])
        view = surface
    }

    var initialWidth: CGFloat {
        let labels = roots.flatMap { [$0.title] + $0.children.map(\.title) }
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(320, max(190, ceil(widest) + 62))
    }

    func update(_ config: Configuration) {
        _ = view
        volumes = mountedVolumes(symbol: nil)
        var groupNames = config.sidebar?.groups ?? [Configuration.favoriteGroup, Configuration.locationGroup]
        var entries: [String: [Node]] = [:]
        for place in config.sidebarPlaces {
            let group = place.group ?? Configuration.favoriteGroup
            if !groupNames.contains(group) { groupNames.append(group) }
            switch place.source {
            case .remotes:
                entries[group, default: []] += config.remotes.filter(\.active).map {
                    Node($0.title, url: $0.root, symbol: place.icon ?? $0.symbol)
                }
            case .trash:
                entries[group, default: []].append(Node(place.name ?? tr("ゴミ箱", "Trash"), url: SystemTrash.home, symbol: place.icon ?? "trash"))
            case .volumes:
                entries[group, default: []] += volumes.map { Node($0.title, url: $0.url, symbol: place.icon ?? $0.symbol) }
            default:
                if let url = config.sidebarURL(place) {
                    entries[group, default: []].append(Node(place.name ?? "iCloud Drive", url: url, symbol: place.icon ?? "folder"))
                }
            }
        }

        selecting = true
        let collapsed = Set(roots.filter { !outline.isItemExpanded($0) }.map(\.title))
        roots = groupNames.compactMap { name in
            guard let children = entries[name], !children.isEmpty else { return nil }
            return Node(name, children: children)
        }
        outline.reloadData()
        for group in roots where !collapsed.contains(group.title) { outline.expandItem(group) }
        selecting = false
    }

    private func mountedVolumes(symbol: String?) -> [Node] {
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeIsBrowsableKey, .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsLocalKey]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? []).compactMap { volume in
            guard volume.path != "/", let values = try? volume.resourceValues(forKeys: Set(keys)),
                  values.volumeIsBrowsable != false,
                  values.volumeIsLocal == false || values.volumeIsRemovable == true || values.volumeIsEjectable == true || (values.volumeIsInternal == false && volume.path.hasPrefix("/Volumes/"))
            else { return nil }
            let defaultSymbol = values.volumeIsLocal == false ? "externaldrive.connected.to.line.below" : "externaldrive"
            return Node(values.volumeLocalizedName ?? volume.lastPathComponent, url: volume, symbol: symbol ?? defaultSymbol)
        }
    }

    func select(_ directory: URL) {
        guard isViewLoaded else { return }
        let selection = roots.lazy.flatMap(\.children).first { $0.url?.standardizedFileURL.path == directory.path }
        let row = selection.map { outline.row(forItem: $0) } ?? -1
        guard row != outline.selectedRow else { return }
        selecting = true
        if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else { outline.deselectAll(nil) }
        selecting = false
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Node)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node)?.children ?? roots)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.url == nil
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? Node)?.url == nil
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Node)?.url != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let identifier = NSUserInterfaceItemIdentifier(node.url == nil ? "section" : "location")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? FileCell ?? FileCell(identifier: identifier)
        let heading = node.url == nil
        cell.configure(node.title, font: heading ? .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                       : .systemFont(ofSize: NSFont.systemFontSize), color: heading ? .secondaryLabelColor : .labelColor,
                       icon: node.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }, iconTint: .controlAccentColor)
        cell.toolTip = node.url?.path
        if let url = node.url, volumes.contains(where: { $0.url == url }), !heading {
            let eject = VolumeEjectButton(url: url, title: node.title) { [weak self] in self?.onEject?($0) }
            let row = NSStackView(views: [cell, eject])
            row.spacing = 3
            cell.setContentHuggingPriority(.defaultLow, for: .horizontal)
            return row
        }
        return cell
    }

    @objc private func openClicked() {
        guard !selecting, let url = node(at: outline.clickedRow)?.url else { return }
        onVisit?(url)
    }

    private func node(at row: Int) -> Node? {
        row >= 0 && row < outline.numberOfRows ? outline.item(atRow: row) as? Node : nil
    }

    func focus() {
        _ = view
        outline.window?.makeFirstResponder(outline)
        if selectedURL == nil { moveSelection(1) }
    }

    func moveSelection(_ offset: Int) {
        let visible = (0..<outline.numberOfRows).filter { node(at: $0)?.url != nil }
        guard !visible.isEmpty else { return }
        let row = visible.firstIndex(of: outline.selectedRow)
        let index = row.map { min(max($0 + offset, 0), visible.count - 1) } ?? (offset < 0 ? visible.count - 1 : 0)
        outline.selectRowIndexes(IndexSet(integer: visible[index]), byExtendingSelection: false)
        outline.scrollRowToVisible(visible[index])
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard let url = (item as? Node)?.url, url.path != SystemTrash.home.path,
              info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard let destination = (item as? Node)?.url, destination.path != SystemTrash.home.path, !urls.isEmpty else { return false }
        onDrop?(urls, destination)
        return true
    }
}

@MainActor
private final class VolumeEjectButton: NSButton {
    private let volume: URL
    private let eject: (URL) -> Void

    init(url: URL, title: String, eject: @escaping (URL) -> Void) {
        self.volume = url
        self.eject = eject
        super.init(frame: .zero)
        target = self
        action = #selector(clicked)
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: "eject", accessibilityDescription: nil)
        toolTip = tr("「\(title)」を取り出す", "Eject \(title)")
        setAccessibilityLabel(toolTip!)
        widthAnchor.constraint(equalToConstant: 23).isActive = true
    }

    required init?(coder: NSCoder) { nil }
    @objc private func clicked() { eject(volume) }
}
