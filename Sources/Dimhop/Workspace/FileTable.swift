import AppKit
import UniformTypeIdentifiers
import Combine

@MainActor
final class FilePane: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    let model: BrowserModel

    init(trashStore: SystemTrash = .system) {
        model = BrowserModel(trashStore: trashStore)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    let table = FileListView()
    let pathBar = FolderPathControl()
    private let pathSeparator = NSBox()
    private let statusBar = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let folderColumns = FolderColumns()
    private let content = NSView()
    private let header = NSTableHeaderView()
    private var constraintsForView: [NSLayoutConstraint] = []
    private var columnRoot: URL?
    private var columnState: ColumnState?
    private var cursorRow: Int?
    private var initializedAppearance = false
    private(set) var viewMode: Configuration.ViewMode = .list
    private(set) var fileIcons = false { didSet { model.showsThumbnails = fileIcons } }

    private struct ColumnState: Equatable {
        let path: String
        let sort: BrowserSort
        let hidden: Bool
        let inventory: Int
        let icons: Bool
        let font: NSFont
    }
    private let message = NSTextField(labelWithString: "")
    private var cutObservation: AnyCancellable?
    private var observation: AnyCancellable?
    private var appearance = Configuration.Appearance()
    private var rows: [BrowserItem] = []
    private var renderedDirectory: URL?
    private var rendering = false

    var onFocus: (() -> Void)?
    var onOpen: ((BrowserItem) -> Void)?
    var onChange: (() -> Void)?
    var onError: ((DimhopError) -> Void)?
    var onMenu: ((BrowserItem?) -> NSMenu)?

    override func loadView() {
        table.style = .plain
        table.rowSizeStyle = .custom
        table.intercellSpacing = NSSize(width: 5, height: 1)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(itemClicked)
        table.doubleAction = #selector(openClicked)
        table.onFocus = { [weak self] in self?.onFocus?() }
        table.menuForRow = { [weak self] row in
            guard let self else { return nil }
            return self.onMenu?(self.rows.indices.contains(row) ? self.rows[row] : nil)
        }
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setAccessibilityLabel(tr("ファイル一覧", "Files"))

        for (column, title, width, minimum) in [
            (BrowserModel.Column.name, tr("名前", "Name"), 310.0, 124.0),
            (.modified, tr("変更日", "Date Modified"), 143.0, 108.0),
            (.size, tr("サイズ", "Size"), 77.0, 62.0),
            (.kind, tr("種類", "Kind"), 150.0, 75.0),
            (.added, BrowserSort.Column.added.title, 143.0, 108.0),
            (.created, BrowserSort.Column.created.title, 143.0, 108.0)
        ] {
            let id = NSUserInterfaceItemIdentifier(column.rawValue)
            let tableColumn = NSTableColumn(identifier: id)
            tableColumn.title = title
            tableColumn.width = width
            tableColumn.minWidth = minimum
            tableColumn.resizingMask = column == .name ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: column.defaultAscending)
            tableColumn.isHidden = column == .added || column == .created
            table.addTableColumn(tableColumn)
        }
        table.headerView = header
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]

        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .noBorder
        scroll.documentView = table

        pathSeparator.boxType = .separator
        pathBar.pathStyle = .standard
        pathBar.controlSize = .small
        pathBar.isEditable = false
        pathBar.target = self
        pathBar.action = #selector(pathClicked)
        pathBar.setAccessibilityLabel(tr("パスバー", "Path Bar"))
        statusBar.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusBar.textColor = .secondaryLabelColor
        statusBar.alignment = .left
        statusBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusBar.lineBreakMode = .byTruncatingTail

        let pathRow = footerRow(pathBar, height: 23, leading: 8)
        let statusRow = footerRow(statusBar, height: 20, leading: 11)

        let footer = NSStackView(views: [pathSeparator, pathRow, statusRow])
        footer.orientation = .vertical
        footer.alignment = .leading
        footer.spacing = 0
        footer.setAccessibilityElement(false)
        for row in [pathSeparator, pathRow, statusRow] {
            row.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true
        }

        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: NSFont.systemFontSize)
        message.alignment = .center
        message.isHidden = true
        let container = NSView()
        for subview in [content, footer, message] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            message.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 8),
            message.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -8)
        ])
        self.pathRow = pathRow
        self.statusRow = statusRow
        view = container
        constraintsForView = content.pin(scroll)
    }

    private func footerRow(_ view: NSView, height: CGFloat, leading: CGFloat) -> NSView {
        let row = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(view)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: height),
            view.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: leading),
            view.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8),
            view.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    private weak var pathRow: NSView?
    private weak var statusRow: NSView?

    func connect(_ configuration: Configuration, sync: SyncCoordinator, directory: URL?) {
        _ = view
        if observation == nil {
            cutObservation = NotificationCenter.default.publisher(for: .dimhopCutChanged).sink { [weak self] _ in self?.table.reloadData() }
            observation = model.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.render() }
        }
        let updated = configuration.appearance ?? .init()
        let modeChanged = !initializedAppearance || appearance.default_view != updated.default_view
        if !initializedAppearance || appearance.file_icons != updated.file_icons {
            fileIcons = updated.file_icons == true
            renderedDirectory = nil
        }
        if appearance != updated || !initializedAppearance {
            appearance = updated
            let background = Configuration.Appearance.color(updated.list_background_color) ?? .textBackgroundColor
            table.backgroundColor = background
            scroll.backgroundColor = background
            table.rowHeight = max(20, ceil(updated.resolvedFont.pointSize * 1.55))
            table.usesAlternatingRowBackgroundColors = viewMode == .list &&
                updated.alternating_rows == true
            table.reloadData()
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<table.numberOfRows))
        }
        initializedAppearance = true
        let previousProfile = model.directoryProfile
        model.connect(configuration, sync: sync, at: directory)
        if previousProfile != model.directoryProfile { renderedDirectory = nil }
        if modeChanged { setViewMode(updated.default_view ?? .list) }
        render()
    }

    func toggleIcons() {
        fileIcons.toggle()
        renderedDirectory = nil
        table.reloadData()
        render()
    }

    func setViewMode(_ mode: Configuration.ViewMode) {
        guard mode != viewMode else { return }
        let wasFocused = view.window?.firstResponder === table
        viewMode = mode
        NSLayoutConstraint.deactivate(constraintsForView)
        scroll.removeFromSuperview()
        folderColumns.removeFromSuperview()
        columnRoot = nil
        columnState = nil
        table.headerView = mode == .list ? header : nil
        scroll.hasHorizontalScroller = mode == .list
        table.usesAlternatingRowBackgroundColors = mode == .list &&
            appearance.alternating_rows == true
        if mode == .columns {
            constraintsForView = content.pin(folderColumns)
            folderColumns.attachCurrentFolder(scroll)
        } else {
            folderColumns.clear()
            constraintsForView = content.pin(scroll)
        }
        render()
        table.sizeLastColumnToFit()
        if wasFocused { focus() }
    }

    private func updateColumns() {
        guard viewMode == .columns else { return }
        let directory = model.directory
        let state = ColumnState(path: directory.path, sort: model.sort, hidden: model.showHidden, inventory: model.inventoryRevision,
                                icons: fileIcons, font: appearance.resolvedFont)
        guard state != columnState else { return }
        columnState = state
        if columnRoot.map({ directory.relativePath(in: $0) == nil }) ?? true {
            columnRoot = directory.path == "/" ? directory : directory.deletingLastPathComponent()
        }
        var ancestors: [URL] = []
        var current = directory
        while current.path != columnRoot?.path && current.path != "/" {
            current = current.deletingLastPathComponent()
            ancestors.append(current)
        }
        folderColumns.update(ancestors: ancestors.reversed(), current: directory, model: model,
                             font: appearance.resolvedFont, icons: fileIcons) { [weak self] folder, item in
            guard let self else { return }
            if item.directory { model.visit(item.url) }
            else { model.visit(folder, selecting: item.url) }
            focus()
        }
    }

    func showBars(path: Bool, status: Bool) {
        pathRow?.isHidden = !path
        statusRow?.isHidden = !status
        pathSeparator.isHidden = !path && !status
    }

    func updateFocus(isActive: Bool, isSplit: Bool) {
        statusBar.textColor = isSplit && !isActive ? .tertiaryLabelColor : .secondaryLabelColor
        pathBar.alphaValue = isSplit && !isActive ? 0.72 : 1
        table.setAccessibilityLabel(isSplit && isActive ? tr("操作中のファイル一覧", "Active Files") : tr("ファイル一覧", "Files"))
    }

    func focus() {
        view.window?.makeFirstResponder(table)
        onFocus?()
    }

    private func render() {
        if !isViewLoaded { return }
        if let issue = model.issue {
            model.issue = nil
            onError?(issue)
        }
        rendering = true
        let sort = model.sort
        let descriptor = NSSortDescriptor(key: sort.column.rawValue, ascending: sort.ascending)
        if table.sortDescriptors != [descriptor] { table.sortDescriptors = [descriptor] }
        for column in table.tableColumns {
            let id = BrowserSort.Column(rawValue: column.identifier.rawValue)
            let hide = viewMode == .columns ? id != .name : (id == .added || id == .created) && id != sort.column
            if column.isHidden != hide { column.isHidden = hide }
        }
        if rows != model.items {
            let next = model.items
            if rows.count == next.count && zip(rows, next).allSatisfy({ $0.id == $1.id }) {
                updateRows(next)
            } else {
                rows = next
                table.reloadData()
            }
        }
        let selection = model.selection
        let indices = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
        if table.selectedRowIndexes != indices {
            table.selectRowIndexes(indices, byExtendingSelection: false)
            if model.visual == nil, let first = indices.first { table.scrollRowToVisible(first) }
        }
        let nextCursor = model.visual.flatMap { visual in rows.firstIndex { $0.id == visual.cursor } }
        if cursorRow != nextCursor {
            if let cursorRow, rows.indices.contains(cursorRow) {
                (table.rowView(atRow: cursorRow, makeIfNecessary: false) as? FileRowView)?.withCursor = false
            }
            cursorRow = nextCursor
            if let nextCursor {
                table.scrollRowToVisible(nextCursor)
                (table.rowView(atRow: nextCursor, makeIfNecessary: false) as? FileRowView)?.withCursor = true
            }
        }
        if renderedDirectory != model.directory {
            renderedDirectory = model.directory
            pathBar.show(model.directory, in: model.directoryProfile, icons: fileIcons)
            table.scroll(NSPoint(x: 0, y: 0))
        }
        let listing = model.listingStatus
        if let listing, !model.hasDisplayedListing { message.stringValue = listing.label }
        else if model.loading && !model.hasDisplayedListing { message.stringValue = tr("項目を確認中…", "Checking folder…") }
        else { message.stringValue = model.query.isEmpty ? tr("項目がありません", "No items") : tr("一致する項目がありません", "No matches") }
        message.toolTip = listing?.detail
        message.isHidden = !rows.isEmpty
        let count = rows.count
        let selected = indices.count
        let total = tr("\(count) 項目", count == 1 ? "1 item" : "\(count) items")
        let countLabel = selected > 0 ? tr("\(total)、\(selected) 件選択", "\(selected) of \(total) selected") : total
        let sync = model.syncStatus
        statusBar.toolTip = sync?.detail
        if let visual = model.visual {
            let label = visual.marking ? tr("個別選択", "Visual Marks") : tr("範囲選択", "Visual Range")
            statusBar.stringValue = label + "   " + countLabel
        } else {
            if count == 0, let listing { statusBar.stringValue = listing.label }
            else { statusBar.stringValue = sync.map { countLabel + "   ·   " + $0.label } ?? countLabel }
        }
        updateColumns()
        rendering = false
        onChange?()
    }

    private func updateRows(_ next: [BrowserItem]) {
        let old = rows
        rows = next
        var changed = IndexSet()
        let nameColumn = table.column(withIdentifier: .init(BrowserSort.Column.name.rawValue))
        for i in old.indices where old[i] != next[i] {
            var previous = old[i]
            previous.uploading = next[i].uploading
            previous.downloading = next[i].downloading
            previous.syncStorage = next[i].syncStorage
            if previous == next[i] {
                if nameColumn >= 0, let cell = table.view(atColumn: nameColumn, row: i, makeIfNecessary: false) as? FileCell {
                    cell.setStorage(next[i].managed ? next[i].storageBadge : nil)
                }
            } else { changed.insert(i) }
        }
        if !changed.isEmpty {
            table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let id = column?.identifier, let field = BrowserModel.Column(rawValue: id.rawValue),
              rows.indices.contains(row) else { return nil }
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? FileCell ?? FileCell(identifier: id)
        let item = rows[row]
        let label: String
        switch field {
        case .name: label = item.name
        case .kind:
            label = item.typeLabel
        case .size: label = item.sizeLabel
        case .modified: label = item.modified.map { Self.dateFormatter.string(from: $0) } ?? "–"
        case .added: label = item.added.map { Self.dateFormatter.string(from: $0) } ?? "–"
        case .created: label = item.created.map { Self.dateFormatter.string(from: $0) } ?? "–"
        }
        cell.configure(label, font: appearance.resolvedFont,
                       color: Configuration.Appearance.color(appearance.list_text_color)
                           ?? (field == .name ? .labelColor : .secondaryLabelColor),
                       icon: field == .name && fileIcons ? item.icon : nil,
                       storage: field == .name && item.managed ? item.storageBadge : nil)
        cell.alphaValue = BrowserModel.isCut(item.url) ? 0.55 : 1
        if field == .name && fileIcons { cell.showThumbnail(item, model: model) }
        if field == .size { cell.textField?.alignment = .right }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !rendering else { return }
        model.leaveVisual()
        model.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !rendering, let sort = tableView.sortDescriptors.first,
              let key = sort.key, let column = BrowserModel.Column(rawValue: key) else { return }
        model.changeSort(BrowserSort(column: column, ascending: sort.ascending))
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("fileRow")
        let view = tableView.makeView(withIdentifier: id, owner: self) as? FileRowView ?? FileRowView()
        view.identifier = id
        view.withCursor = rows.indices.contains(row) && rows[row].id == model.visual?.cursor
        return view
    }

    @objc private func itemClicked() {
        let row = table.clickedRow
        guard viewMode == .columns, rows.indices.contains(row), rows[row].directory,
              table.numberOfSelectedRows == 1, let event = NSApp.currentEvent,
              event.type == .leftMouseUp || event.type == .leftMouseDown,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return }
        let folder = model.directory
        let item = rows[row]
        Task { @MainActor [weak self] in
            guard let self, model.directory == folder, model.selection == [item.id] else { return }
            model.visit(item.url)
        }
    }

    @objc private func openClicked() {
        if rows.indices.contains(table.clickedRow) {
            let item = rows[table.clickedRow]
            if let onOpen { onOpen(item) }
            else { model.open(item) }
        }
    }

    @objc private func pathClicked() {
        if let item = pathBar.clickedPathItem, let url = pathBar.destination(for: item) {
            model.visit(url)
            focus()
        }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard rows.indices.contains(row), !rows[row].remoteOnly else { return nil }
        return rows[row].url as NSURL
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        guard info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        if rows.indices.contains(row), rows[row].directory {
            tableView.setDropRow(row, dropOperation: .on)
        } else if info.draggingSource as? NSTableView !== tableView {
            tableView.setDropRow(-1, dropOperation: .on)
        } else {
            return []
        }
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        let destination = rows.indices.contains(row) && rows[row].directory ? rows[row].url : model.directory
        model.receive(urls, at: destination)
        return true
    }
}

private final class FileRowView: NSTableRowView {
    var withCursor = false { didSet { if withCursor != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if withCursor {
            let rect = NSRect(x: 0, y: 2, width: 3, height: max(0, bounds.height - 4))
            (isSelected ? NSColor.alternateSelectedControlTextColor : NSColor.controlAccentColor).setFill()
            rect.fill()
        }
    }
}

extension BrowserItem {
    @MainActor var icon: NSImage {
        if remoteOnly {
            let type = directory ? UTType.folder : (UTType(filenameExtension: url.pathExtension) ?? .data)
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    @MainActor var storageBadge: (symbol: NSImage?, description: String) {
        let glyph = switch storage {
        case .uploading: "arrow.up.circle.fill"
        case .downloading: "arrow.down.circle.fill"
        case .remoteOnly: "icloud.and.arrow.down"
        case .outdated: "arrow.triangle.2.circlepath.icloud"
        case .edited: "pencil.circle"
        case .checking: "icloud"
        case .localOnly: "laptopcomputer"
        case .available, nil: "checkmark.icloud"
        }
        return (NSImage(systemSymbolName: glyph, accessibilityDescription: storageLabel), storageLabel)
    }
}

final class FileListView: NSTableView {
    var onFocus: (() -> Void)?
    var menuForRow: ((Int) -> NSMenu?)?

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocus?()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onFocus?()
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 && !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return menuForRow?(row)
    }
}

final class FileCell: NSTableCellView {
    private var thumbnail: Task<Void, Never>?
    func showThumbnail(_ item: BrowserItem, model: BrowserModel) {
        guard !item.directory, MediaSelection.Kind(item.url) != nil else { return }
        if let cached = model.cachedThumbnail(item) { glyph.image = cached; return }
        thumbnail = Task { [weak self] in
            if let image = await model.thumbnail(item), !Task.isCancelled { self?.glyph.image = image }
        }
    }
    private let glyph = NSImageView()
    private let badge = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var normalColor = NSColor.labelColor
    private var iconTint: NSColor?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        textField = label
        imageView = glyph
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        glyph.imageScaling = .scaleProportionallyDown
        glyph.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([glyph.widthAnchor.constraint(equalToConstant: 16), glyph.heightAnchor.constraint(equalToConstant: 16)])
        badge.imageScaling = .scaleProportionallyDown
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([badge.widthAnchor.constraint(equalToConstant: 17), badge.heightAnchor.constraint(equalToConstant: 14)])
        let row = NSStackView(views: [glyph, label, badge])
        row.alignment = .centerY
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColor() }
    }

    func configure(_ text: String, font: NSFont, color: NSColor, icon: NSImage? = nil, iconTint: NSColor? = nil,
                   storage: (symbol: NSImage?, description: String)? = nil) {
        thumbnail?.cancel()
        label.stringValue = text
        label.font = font
        normalColor = color
        glyph.image = icon
        self.iconTint = iconTint
        glyph.isHidden = icon == nil
        setStorage(storage)
        updateColor()
    }

    func setStorage(_ storage: (symbol: NSImage?, description: String)?) {
        badge.image = storage?.symbol
        badge.isHidden = storage?.symbol == nil
        badge.toolTip = storage?.description
        badge.setAccessibilityLabel(storage?.description)
    }

    private func updateColor() {
        label.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : normalColor
        glyph.contentTintColor = backgroundStyle == .emphasized ? (iconTint == nil ? nil : .alternateSelectedControlTextColor) : iconTint
        badge.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }
}
