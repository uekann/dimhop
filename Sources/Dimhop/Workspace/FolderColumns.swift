import AppKit

@MainActor
final class FolderColumns: NSScrollView {
    private let content = FlippedView()
    private var columns: [AncestorColumn] = []
    private weak var currentFolder: NSScrollView?
    private var scrollToEnd = false
    private let width: CGFloat = 220

    override init(frame: NSRect) {
        super.init(frame: frame)
        hasHorizontalScroller = true
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
        documentView = content
        setAccessibilityLabel(tr("フォルダ階層", "Folder Hierarchy"))
    }

    required init?(coder: NSCoder) { nil }

    func attachCurrentFolder(_ scroll: NSScrollView) {
        currentFolder = scroll
        scroll.translatesAutoresizingMaskIntoConstraints = true
        content.addSubview(scroll)
        scrollToEnd = true
        needsLayout = true
    }

    func update(ancestors: [URL], current: URL, model: BrowserModel, font: NSFont, icons: Bool,
                onSelect: @escaping (URL, BrowserItem) -> Void) {
        let old = Dictionary(uniqueKeysWithValues: columns.map { ($0.folder.path, $0) })
        let new = ancestors.enumerated().map { index, url -> AncestorColumn in
            let column = old[url.path] ?? AncestorColumn(folder: url)
            let selected = index + 1 < ancestors.count ? ancestors[index + 1] : current
            column.update(selected: selected, model: model, font: font, icons: icons, onSelect: onSelect)
            if column.scroll.superview !== content { content.addSubview(column.scroll) }
            return column
        }
        let kept = Set(new.map { $0.folder.path })
        for column in columns where !kept.contains(column.folder.path) { column.scroll.removeFromSuperview() }
        columns = new
        scrollToEnd = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func clear() {
        for column in columns { column.scroll.removeFromSuperview() }
        columns = []
    }

    override func layout() {
        super.layout()
        let visible = contentView.bounds.size
        let previousX = contentView.bounds.minX
        let lastX = CGFloat(columns.count) * width
        let lastWidth = max(width, visible.width - lastX)
        content.frame.size = NSSize(width: lastX + lastWidth, height: visible.height)
        for (index, column) in columns.enumerated() {
            column.scroll.frame = NSRect(x: CGFloat(index) * width, y: 0, width: width, height: visible.height)
        }
        currentFolder?.frame = NSRect(x: lastX, y: 0, width: lastWidth, height: visible.height)
        if scrollToEnd {
            scrollToEnd = false
            let last = max(0, content.bounds.width - visible.width)
            if previousX != last {
                contentView.scroll(to: NSPoint(x: last, y: 0))
                reflectScrolledClipView(contentView)
            }
        }
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}

@MainActor
private final class AncestorColumn: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let folder: URL
    let scroll = NSScrollView()
    private let table = NSTableView()
    private var items: [BrowserItem] = []
    private weak var thumbnailModel: BrowserModel?
    private var selected: URL?
    private var read: Task<[BrowserItem], Error>?
    private var work: Task<Void, Never>?
    private var font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private var showsIcons = true
    private var lastSort: BrowserSort?
    private var lastHidden: Bool?
    private var lastInventory = 0
    private var onSelect: ((URL, BrowserItem) -> Void)?

    init(folder: URL) {
        self.folder = folder
        super.init()
        table.style = .plain
        table.rowSizeStyle = .custom
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(clicked)
        table.setAccessibilityLabel(folder.lastPathComponent.isEmpty ? "/" : folder.lastPathComponent)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .lineBorder
        scroll.documentView = table
    }

    deinit { read?.cancel(); work?.cancel() }

    func update(selected: URL, model: BrowserModel, font: NSFont, icons: Bool,
                onSelect: @escaping (URL, BrowserItem) -> Void) {
        let needsRead = lastSort != model.sort || lastHidden != model.showHidden || selected.path != self.selected?.path ||
                        lastInventory != model.inventoryRevision
        let styleChanged = font != self.font || icons != showsIcons
        self.selected = selected
        self.font = font
        showsIcons = icons
        self.onSelect = onSelect
        if styleChanged {
            table.rowHeight = max(20, ceil(font.pointSize * 1.55))
            table.reloadData()
        }
        applySelection()
        guard needsRead else { return }
        lastSort = model.sort
        lastHidden = model.showHidden
        lastInventory = model.inventoryRevision
        read?.cancel()
        work?.cancel()
        thumbnailModel = model
        let read = model.ancestorRead(folder)
        self.read = read
        work = Task { [weak self] in
            guard let result = try? await read.value, !Task.isCancelled, let self else { return }
            items = result
            table.reloadData()
            applySelection()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("ancestorFile")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? FileCell ?? FileCell(identifier: id)
        let item = items[row]
        cell.configure(item.name, font: font, color: .labelColor, icon: showsIcons ? item.icon : nil,
                       storage: item.managed ? item.storageBadge : nil)
        if showsIcons, let model = thumbnailModel { cell.showThumbnail(item, model: model) }
        cell.alphaValue = BrowserModel.isCut(item.url) ? 0.55 : 1
        return cell
    }

    private func applySelection() {
        if let row = items.firstIndex(where: { $0.name == selected?.lastPathComponent }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
    }

    @objc private func clicked() {
        let row = table.clickedRow
        guard items.indices.contains(row) else { return }
        let item = items[row]
        // The callback can replace this column. Let AppKit finish handling the click first.
        Task { @MainActor in onSelect?(folder, item) }
    }
}
