import DimhopCore
import AppKit
import Combine
import Darwin
import Foundation

@MainActor
final class BrowserModel: ObservableObject {
    typealias Column = BrowserSort.Column

    @Published private(set) var navigation: BrowserNavigation?
    @Published private(set) var items: [BrowserItem] = []
    @Published private(set) var loading = false
    @Published private(set) var hasDisplayedListing = false
    @Published var issue: DimhopError?
    var error: String? {
        get { issue?.message }
        set { issue = newValue.map { DimhopError($0) } }
    }
    @Published var showHidden = false
    @Published private(set) var sort = BrowserSort()
    @Published private(set) var visual: VisualSelection?
    @Published private(set) var transferProgress: FileTransferProgress?

    let trashStore: SystemTrash
    init(trashStore: SystemTrash = .system) { self.trashStore = trashStore }
    var isTrash: Bool { directory.standardizedFileURL.path == trashStore.primary.path }
    private var settings = Configuration()
    private weak var sync: SyncCoordinator?
    private var deletionObservation: AnyCancellable?
    private var prefetch: Task<Void, Never>?
    private var thumbnailItems: [BrowserItem] = []
    var showsThumbnails = true { didSet { if oldValue != showsThumbnails { prefetchThumbnails(items) } } }
    func cachedThumbnail(_ item: BrowserItem) -> NSImage? { sync?.cachedThumbnail(for: item) }
    func thumbnail(_ item: BrowserItem) async -> NSImage? { await sync?.thumbnail(for: item) }
    private func prefetchThumbnails(_ items: [BrowserItem]) {
        let next = showsThumbnails ? items.filter { !$0.directory && $0.remoteOnly && [.image, .video].contains(MediaSelection.Kind($0.url)) } : []
        guard next != thumbnailItems else { return }
        thumbnailItems = next
        prefetch?.cancel()
        prefetch = Task { [weak sync] in
            for item in next {
                if Task.isCancelled { return }
                _ = await sync?.thumbnail(for: item)
            }
        }
    }
    private var scan: Task<Void, Never>?
    private var watches: [DispatchSourceFileSystemObject] = []
    private var debounce: Task<Void, Never>?
    private var visited: Task<Void, Never>?
    private var jump: Task<Void, Never>?
    private var fileOperation: Task<Void, Never>?
    private var selectOnLoad = false
    private let cloudObserver = UUID()
    private struct ClipboardItem: Codable {
        let url: URL
        let directory: Bool
        let remoteOnly: Bool
        let iCloudOnly: Bool
        let nativeCloud: Bool
    }
    private static let remoteClipboard = NSPasteboard.PasteboardType("app.dimhop.remote-items")
    private static let mirrorClipboard = NSPasteboard.PasteboardType("app.dimhop.mirror-url")

    private final class CutSelection {
        var files: [BrowserItem]
        let board: NSPasteboard.Name
        let generation: Int
        var moving = false
        var copied: [URL: URL] = [:]
        init(_ files: [BrowserItem], board: NSPasteboard) {
            self.files = files
            self.board = board.name
            generation = board.changeCount
        }
        func matches(_ pasteboard: NSPasteboard) -> Bool { board == pasteboard.name && generation == pasteboard.changeCount }
    }
    private static var cutSelections: [NSPasteboard.Name: CutSelection] = [:]

    func cut(_ files: [BrowserItem], to board: NSPasteboard = .general) {
        guard !files.isEmpty else { return }
        copy(files, to: board)
        Self.cutSelections[board.name] = CutSelection(files, board: board)
        NotificationCenter.default.post(name: .dimhopCutChanged, object: nil)
    }

    static func isCut(_ file: URL) -> Bool {
        guard let selection = cutSelections[NSPasteboard.general.name], selection.matches(.general) else { return false }
        return selection.files.contains { $0.url == file }
    }

    var directory: URL { navigation?.directory ?? .dimhopHome }
    var directoryProfile: Configuration.Remote? { remoteProfile(for: directory) }
    var visibleDirectory: URL { sync?.visibleURL(directory) ?? directory }
    var query: String { navigation?.search ?? "" }
    var canGoBack: Bool { (navigation?.index ?? 0) > 0 }
    var canGoForward: Bool { navigation.map { $0.index + 1 < $0.history.count } ?? false }
    var selected: [BrowserItem] {
        let chosen = selection
        return chosen.isEmpty ? [] : items.filter { chosen.contains($0.id) }
    }
    var selection: Set<String> {
        get { navigation?.selection ?? [] }
        set {
            if navigation?.selection != newValue { navigation?.selection = newValue }
        }
    }

    deinit {
        let owner = cloudObserver
        Task { @MainActor [weak sync] in sync?.iCloud.observe([], in: owner) }
        prefetch?.cancel()
        scan?.cancel()
        for source in watches { source.cancel() }
        debounce?.cancel()
        visited?.cancel()
        jump?.cancel()
    }

    func connect(_ config: Configuration, sync: SyncCoordinator, at initialDirectory: URL? = nil) {
        let hiddenChanged = config.general?.show_hidden != settings.general?.show_hidden
        let remoteChanged = config.remotes != settings.remotes || config.iCloud != settings.iCloud
        let mirrorRemoved = remoteProfile(for: directory) != nil && !config.remotes.contains { directory.relativePath(in: $0.root) != nil }
        settings = config
        if self.sync !== sync {
            var previousPaths = sync.deletionRegister.pendingPaths
            deletionObservation = sync.deletionRegister.$pendingPaths.dropFirst().sink { [weak self] paths in
                guard let self else { return }
                let finished = previousPaths.subtracting(paths)
                previousPaths = paths
                if finished.contains(where: { ($0 as NSString).deletingLastPathComponent == self.directory.path }) { reload() }
                let removed = items.filter { paths.contains($0.id) }
                if !removed.isEmpty {
                    let next = items.firstIndex { paths.contains($0.id) } ?? 0
                    leaveVisual()
                    items.removeAll { paths.contains($0.id) }
                    selection.subtract(paths)
                    if selection.isEmpty, !items.isEmpty { selection = [items[min(next, items.count - 1)].id] }
                }
            }
        }
        self.sync = sync
        if navigation == nil {
            showHidden = config.general?.show_hidden ?? false
            let start = sync.backingURL(initialDirectory ?? URL.local(config.general?.start_directory ?? "~"))
            let directory = Self.isDirectory(start) || virtualDirectory(start) ? start : .dimhopHome
            navigation = BrowserNavigation(directory.standardizedFileURL)
            locationChanged()
        } else {
            if hiddenChanged { showHidden = config.general?.show_hidden ?? false }
            if mirrorRemoved || (remoteChanged && !Self.isDirectory(directory) && !virtualDirectory(directory)) {
                visit(.dimhopHome)
            } else if hiddenChanged || remoteChanged { reload() }
        }
    }

    func visit(_ url: URL, selecting item: URL? = nil) {
        jump?.cancel()
        leaveVisual()
        let destination = sync?.backingURL(url.standardizedFileURL) ?? url.standardizedFileURL
        guard Self.isDirectory(destination) || virtualDirectory(destination) else {
            error = tr("フォルダを開けません", "Could not open folder") + " · " + destination.path
            return
        }
        navigation?.visit(destination)
        if let item { selection = [item.path] }
        locationChanged()
    }

    func history(_ offset: Int) {
        guard let navigation, navigation.history.indices.contains(navigation.index + offset) else { return }
        jump?.cancel()
        leaveVisual()
        self.navigation?.moveHistory(offset)
        locationChanged()
    }

    func parent() {
        guard directory.path != "/" else { return }
        let child = directory
        let parent = directory.deletingLastPathComponent()
        if parent.lastPathComponent == String(geteuid()), parent.deletingLastPathComponent().lastPathComponent == ".Trashes",
           trashStore.roots().contains(where: { $0.path == parent.path }) { visit(trashStore.primary, selecting: child) }
        else { visit(parent, selecting: child) }
    }

    func moveSelection(_ offset: Int) {
        guard !items.isEmpty else { return }
        if var visual {
            var chosen = selection
            visual.move(offset, in: items.map(\.id), selected: &chosen)
            self.visual = visual
            selection = chosen
            return
        }
        let current = items.firstIndex { selection.contains($0.id) }
        let next = current.map { min(max(0, $0 + offset), items.count - 1) } ?? (offset < 0 ? items.count - 1 : 0)
        selection = [items[next].id]
    }

    func selectBoundary(last: Bool) {
        guard let item = last ? items.last : items.first else { return }
        if visual != nil { moveSelection(last ? items.count : -items.count) }
        else { selection = [item.id] }
    }

    func search(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != query else { return }
        leaveVisual()
        navigation?.search = value
        selection = []
        reload()
    }

    func changeSort(_ choice: BrowserSort) {
        guard choice != sort else { return }
        leaveVisual()
        sort = choice
        reload()
    }

    func toggleVisual() {
        if visual != nil {
            leaveVisual(collapse: true)
        } else if let cursor = selected.first?.id ?? items.first?.id {
            visual = VisualSelection(at: cursor)
            selection = [cursor]
        }
    }

    func leaveVisual(collapse: Bool = false) {
        guard let cursor = visual?.cursor else { return }
        visual = nil
        if collapse { selection = [cursor] }
    }

    func markVisualItem() {
        guard var visual else { return }
        var chosen = selection
        visual.mark(selected: &chosen)
        self.visual = visual
        selection = chosen
    }

    func toggleHidden() {
        showHidden.toggle()
        reload()
    }

    func uploadActivityChanged() {
        guard let sync, let profile = directoryProfile, let folder = directory.relativePath(in: profile.root) else { return }
        let prefix = folder.isEmpty ? "" : folder + "/"
        let known = sync.files(for: profile)
        let updated = items.map { original in
            var item = original
            let path = prefix + item.name
            item.uploading = sync.isUploading(path, in: profile, directory: item.directory)
            if item.syncStorage == .localOnly && !item.directory && known[path] != nil { item.syncStorage = .available }
            return item
        }
        if updated != items { items = updated }
    }

    func syncChanged() {
        if remoteProfile(for: directory) != nil { reload() }
    }

    func iCloudChanged() {
        guard items.contains(where: \.nativeCloud) else { return }
        items = items.map(applyTransferState)
        reload()
    }

    func refresh() {
        if items.contains(where: \.nativeCloud) { sync?.iCloud.invalidateFolders() }
        browseRemote(force: true)
        reload()
    }

    func browseRemote(force: Bool = false) {
        if let profile = remoteProfile(for: directory) { sync?.browse(directory, in: profile, force: force) }
    }

    var syncStatus: (label: String, detail: String?)? {
        guard let profile = remoteProfile(for: directory) else { return nil }
        return sync?.status(for: directory, profile: profile)
    }

    var listingStatus: (label: String, detail: String?)? {
        guard let profile = remoteProfile(for: directory) else { return nil }
        return sync?.listingStatus(for: directory, profile: profile)
    }

    func isRemote(_ item: BrowserItem) -> Bool { item.remoteOnly || sync?.remotePath(item.url) == true }

    var inventoryRevision: Int { remoteProfile(for: directory) == nil ? 0 : sync?.revision ?? 0 }

    func trashVolumesChanged() {
        guard isTrash else { return }
        observeDirectory()
        reload()
    }

    private func observeDirectory() {
        for source in watches { source.cancel() }
        watches.removeAll()
        let folder = directory
        for watched in isTrash ? trashStore.roots() : [folder] {
            let descriptor = Darwin.open(watched.path, isTrash ? O_EVTONLY | O_NOFOLLOW : O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in
                    guard let self, self.directory == folder else { return }
                    self.debounce?.cancel()
                    self.debounce = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(170)) } catch { return }
                        self?.reload()
                    }
                }
            }
            source.setCancelHandler { Darwin.close(descriptor) }
            watches.append(source)
            source.resume()
        }
    }

    private func locationChanged() {
        selectOnLoad = true
        browseRemote()
        reload(clear: true)
        observeDirectory()
        let folder = directory

        guard !isTrash, Self.isDirectory(folder) else { return }
        visited?.cancel()
        let configured = settings.general?.zoxide_path
        let environment = settings.zoxideEnvironment
        visited = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            if let binary = try? Executable.locate("zoxide", configured: configured) {
                _ = try? await Subprocess.run(binary, ["add", "--", folder.path], environment: environment)
            }
        }
    }

    func zoxide(_ terms: String) {
        jump?.cancel()
        let keywords = terms.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !keywords.isEmpty else { visit(.dimhopHome); return }
        jump = Task { [weak self] in
            guard let self else { return }
            do {
                let binary = try Executable.locate("zoxide", configured: settings.general?.zoxide_path)
                let result = try await Subprocess.run(binary, ["query", "--"] + keywords, environment: settings.zoxideEnvironment)
                let path = try result.checked("zoxide query").text
                if !path.isEmpty { visit(.local(path)) }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func open(_ item: BrowserItem) {
        if item.directory { visit(item.url); return }
        if !requiresRemoteRead(item) { openFile(item.url); return }
        Task { [weak self] in
            guard let self else { return }
            do { openFile(try await localURL(for: item)) }
            catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
        }
    }

    func retainLocalCopies(_ items: [BrowserItem]) -> (() -> Void)? { sync?.retainLocalCopies(items.map(\.url)) }

    func notifyEditorSaved(_ file: URL) {
        sync?.prioritizeUploads([file], force: false)
        if directory == file.deletingLastPathComponent() { reload() }
    }

    func localURL(for item: BrowserItem) async throws -> URL {
        try await withLocalURLs(for: [item]) { files, _ in files[0] }
    }

    func localURLsForPreview(_ items: [BrowserItem]) async throws -> [URL] {
        try await withLocalURLs(for: items, priority: .preview) { files, _ in files }
    }

    func share(_ items: [BrowserItem], present: ([URL]) async throws -> Void) async throws {
        guard !items.isEmpty else { return }
        // A service may still be reading the files after its picker closes.
        let release = retainLocalCopies(items)
        defer { release?() }
        let urls = try await withLocalURLs(for: items) { files, _ in files }
        try await present(urls)
    }

    func cachedPreview(for item: BrowserItem) -> CachedPreview<SyncCoordinator>? {
        guard let sync, !item.directory, !item.nativeCloud, MediaSelection.Kind(item.url) != nil else { return nil }
        return CachedPreview(item.url, access: sync)
    }

    func presentReadOnlyPreview(_ item: BrowserItem, display: (URL) async throws -> Void) async throws {
        if let cached = cachedPreview(for: item) {
            try await cached.present(display)
        } else {
            let url = try await localURLsForPreview([item])[0]
            try Task.checkCancellation()
            try await display(url)
        }
    }

    func previewImages(_ items: [BrowserItem], queue: ImagePreviewQueue,
                       deliver: @escaping @MainActor (Int, Result<PreviewImage, Error>) -> Void) async throws {
        let inspected = await Task.detached(priority: .userInitiated) {
            items.map { original in
                var item = original
                if item.nativeCloud { item.iCloudOnly = ICloudTransfers.requiresMaterialization(item.url) }
                return item
            }
        }.value
        var cached: [Int: CachedPreview<SyncCoordinator>] = [:]
        for index in inspected.indices { cached[index] = cachedPreview(for: inspected[index]) }
        let remoteIndices = Set(inspected.indices.filter { cached[$0] == nil && requiresRemoteRead(inspected[$0]) })
        var displayed = IndexSet()
        func show(_ url: URL, at index: Int) async throws {
            let image = try await Task.detached(priority: .userInitiated) { try PreviewImage.load(url) }.valueCancellable()
            try Task.checkCancellation()
            deliver(index, .success(image))
            displayed.insert(index)
        }
        func run(_ operation: DownloadOperation?) async throws {
            try await queue.run { [self] index in
                let item = inspected[index]
                let url: URL
                if remoteIndices.contains(index), let sync, let operation {
                    url = try await resolve(item, sync: sync, operation: operation, priority: .preview, countFile: false)
                } else { url = item.url }
                try await show(url, at: index)
                if remoteIndices.contains(index) { operation?.finishFile() }
            } failed: { index, error in
                if cached[index] == nil { deliver(index, .failure(error)) }
                if remoteIndices.contains(index) { operation?.finishFile() }
            }
        }
        if remoteIndices.isEmpty {
            try await run(nil)
        } else {
            guard let sync else { throw DimhopError(tr("同期先に接続できません", "Remote storage unavailable")) }
            let count = remoteIndices.count
            try await sync.withDownload(title: tr("画像 \(count) 件を読み込み", "Loading \(count) images"), count: count,
                                        priority: .preview) { operation in try await run(operation) }
        }
        // All available pages can be browsed before any cached page waits on the server.
        queue.revisit(IndexSet(cached.keys))
        try await queue.run { index in
            guard let copy = cached[index] else { return }
            if let updated = try await copy.updatedFile() { try await show(updated, at: index) }
            else if !displayed.contains(index) { try await show(copy.file, at: index) }
        } failed: { index, error in
            if !displayed.contains(index) { deliver(index, .failure(error)) }
        }
    }

    func requiresRemoteRead(_ item: BrowserItem) -> Bool {
        if !item.directory, !item.nativeCloud, !item.unavailable, let sync, sync.remotePath(item.url) {
            return sync.gate == .open
        }
        return item.needsDownload
    }

    private func withLocalURLs<T>(for items: [BrowserItem], title: String? = nil, copyCount: Int = 0,
                                  priority: DownloadPriority = .normal,
                                  use: @escaping @MainActor ([URL], DownloadOperation?) async throws -> T) async throws -> T {
        let release = retainLocalCopies(items)
        defer { release?() }
        let items = if items.contains(where: \.nativeCloud) {
            await Task.detached(priority: .userInitiated) {
                items.map { item in
                    var item = item
                    if item.nativeCloud && !item.directory && !item.iCloudOnly {
                        item.iCloudOnly = ICloudTransfers.requiresMaterialization(item.url)
                    }
                    return item
                }
            }.value
        } else { items }
        try Task.checkCancellation()
        let needed = items.filter(requiresRemoteRead)
        guard let first = needed.first else { return try await use(items.map(\.url), nil) }
        guard let sync else { throw DimhopError(tr("同期先に接続できません", "Remote storage unavailable")) }
        let label = title ?? (!needed.contains(where: \.needsDownload) ? tr("同期先の更新を確認", "Checking Remote Versions") :
            needed.count == 1 && first.iCloudOnly ? ICloudTransfers.Direction.download.title(for: first.url) :
            needed.count == 1 ? tr("ダウンロード \(first.name)", "Downloading \(first.name)") :
            tr("\(needed.count) 項目をダウンロード", "Downloading \(needed.count) items"))
        return try await sync.withDownload(title: label, count: needed.count + copyCount, priority: priority) { [self] operation in
            let urls = try await localURLs(for: items, sync: sync, operation: operation, priority: priority)
            try Task.checkCancellation()
            return try await use(urls, operation)
        }
    }

    private func resolve(_ item: BrowserItem, sync: SyncCoordinator, operation: DownloadOperation,
                         priority: DownloadPriority, countFile: Bool = true) async throws -> URL {
        try Task.checkCancellation()
        guard requiresRemoteRead(item) else { return item.url }
        if item.directory && item.nativeCloud { return try await sync.iCloud.downloadFolder(item.url, operation: operation) }
        if item.directory && !item.iCloudOnly {
            return try await sync.materializeFolder(item.url, operation: operation)
        }
        let url: URL
        if item.iCloudOnly { url = try await sync.iCloud.download(item.url, operation: operation) }
        else { url = try await sync.materialize(item.url, priority: priority) }
        if countFile { operation.finishFile() }
        return url
    }

    private func localURLs(for items: [BrowserItem], sync: SyncCoordinator, operation: DownloadOperation,
                           priority: DownloadPriority = .normal) async throws -> [URL] {
        try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            var remaining = items.enumerated().makeIterator()
            func add(_ entry: (offset: Int, element: BrowserItem)) {
                group.addTask { [self] in
                    (entry.offset, try await resolve(entry.element, sync: sync, operation: operation, priority: priority))
                }
            }
            for _ in 0..<4 { if let next = remaining.next() { add(next) } }
            var urls: [(Int, URL)] = []
            while let resolved = try await group.next() {
                urls.append(resolved)
                if let next = remaining.next() { add(next) }
            }
            return urls.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    func openFiles(_ files: [BrowserItem], with application: URL? = nil) {
        let keep = files.filter { !$0.directory }
        guard !keep.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await withLocalURLs(for: keep) { urls, _ in
                    if let application {
                        _ = try await NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: .init())
                    } else {
                        try await self.openInDefaultApps(urls)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func openInDefaultApps(_ urls: [URL]) async throws {
        let workspace = NSWorkspace.shared
        let targets = urls.map { (file: $0, app: workspace.urlForApplication(toOpen: $0)) }
        let groups = Dictionary(grouping: targets, by: \.app)
        var opened = Set<URL>()
        var firstError: Error?
        for target in targets {
            try Task.checkCancellation()
            guard let app = target.app else { openFile(target.file); continue }
            guard opened.insert(app).inserted, let files = groups[app] else { continue }
            do {
                _ = try await workspace.open(files.map(\.file), withApplicationAt: app, configuration: .init())
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    private func openFile(_ url: URL) {
        if !NSWorkspace.shared.open(url) {
            error = tr("ファイルを開けません", "Could not open file") + " · " + url.path
        }
    }

    func iCloudCopy(_ item: BrowserItem, download: Bool) {
        if download { self.download([item]); return }
        do {
            try FileManager.default.evictUbiquitousItem(at: item.url)
            reload()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func download(_ items: [BrowserItem]) {
        if let sync, sync.gate != .open, items.contains(where: { $0.needsDownload && sync.remotePath($0.url) }) {
            error = sync.gate.message
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do { try await withLocalURLs(for: items) { _, _ in } }
            catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
        }
    }

    func canUpload(_ item: BrowserItem) -> Bool {
        let relative = remoteProfile(for: item.url).flatMap { item.url.relativePath(in: $0.root) }
        return relative?.isEmpty == false && !item.unavailable
    }

    func uploadNow(_ items: [BrowserItem]) {
        sync?.prioritizeUploads(items.filter(canUpload).map(\.url), force: true)
    }

    func removeLocalCopies(_ items: [BrowserItem]) {
        guard let sync, !items.isEmpty, items.allSatisfy(\.canRemoveLocalCopy) else { return }
        Task { [weak self] in
            do {
                try await sync.removeLocalCopies(items.map(\.url), title: Action.removeLocalCopy.title)
            } catch is CancellationError {
                return
            } catch {
                self?.error = error.localizedDescription
            }
            self?.reload()
        }
    }

    func canPin(_ item: BrowserItem) -> Bool { !item.directory && sync?.remotePath(item.url) == true }
    func isPinned(_ item: BrowserItem) -> Bool { sync?.isPinned(item.url) == true }

    func togglePin(_ items: [BrowserItem]) {
        guard !items.isEmpty, items.allSatisfy(canPin), let sync else { return }
        let pin = !items.allSatisfy(isPinned)
        do {
            try sync.setPinned(pin, files: items.map(\.url))
            if pin, items.contains(where: \.needsDownload) { download(items.filter(\.needsDownload)) }
        } catch { self.error = error.localizedDescription }
    }

    func emptyTrash(_ snapshot: SystemTrash.Snapshot) {
        let trash = trashStore
        Task {
            let result = await Task.detached(priority: .userInitiated) { trash.empty(snapshot) }.value
            if let register = sync?.deletionRegister {
                let removed = Set(result.removed.map(\.path))
                for entry in register.entries where entry.trashURL.map({ removed.contains($0.standardizedFileURL.path) }) == true {
                    do { try register.forget(entry.id) } catch { self.error = error.localizedDescription }
                }
            }
            if !result.errors.isEmpty { error = result.errors.joined(separator: "\n") }
            reload()
        }
    }

    func rename(_ item: BrowserItem, to name: String) {
        guard let name = validatedName(name), name != item.name else { return }
        let target = item.url.deletingLastPathComponent().appending(path: name)
        if isRemote(item) {
            changeRemote([item.url], to: [target], title: tr("名前を変更中", "Renaming"))
            return
        }
        mutate {
            try FileManager.default.moveItem(at: item.url, to: target)
            return [target.path]
        }
    }

    func createFolder(_ name: String) {
        guard let name = validatedName(name) else { return }
        let parent = directory
        let folder = parent.appending(path: name)
        mutate {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return [folder.path]
        }
    }

    func createFile(_ name: String) {
        guard let name = validatedName(name) else { return }
        let parent = directory
        let file = parent.appending(path: name)
        mutate {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try BrowserFileOperations.createEmptyFile(file)
            return [file.path]
        }
    }

    func duplicate(_ files: [BrowserItem]) {
        let local = files.filter { !$0.remoteOnly }
        guard !local.isEmpty else { return }
        transfer(tr("複製中", "Duplicating"), count: local.count) { advance in
            var copies = Set<String>()
            for file in local {
                let copy = try BrowserFileOperations.duplicate(file.url)
                copies.insert(copy.path)
                advance()
            }
            return copies
        }
    }

    func copyPaths(_ files: [BrowserItem]) {
        let paths = files.isEmpty ? [visibleDirectory.path] : files.map { (sync?.visibleURL($0.url) ?? $0.url).path }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    func trash(_ files: [BrowserItem]) {
        let remote = files.filter { isRemote($0) }
        let local = files.filter { !isRemote($0) }
        if !remote.isEmpty {
            changeRemote(remote.map(\.url), to: Array(repeating: nil, count: remote.count),
                         title: tr("リモートから削除中", "Deleting Remotely"), then: { [weak self] in self?.trashLocal(local) })
            return
        }
        trashLocal(local)
    }

    private func trashLocal(_ files: [BrowserItem]) {
        guard !files.isEmpty else { return }
        mutate {
            for file in files where !file.remoteOnly {
                _ = try FileManager.default.trashItem(at: file.url, resultingItemURL: nil)
            }
            return []
        }
    }

    private func changeRemote(_ files: [URL], to destinations: [URL?], title: String,
                              localMoves: (files: [URL], folder: URL)? = nil, then: (() -> Void)? = nil) {
        guard let sync else { return }
        let start = directory
        Task { [weak self] in
            do {
                var selected = Set(destinations.compactMap { $0?.path })
                let remaining = localMoves.map { choice -> (files: [URL], move: @MainActor (URL) async throws -> Void) in
                    (files: choice.files, move: { file in
                        let moved = try await Task.detached(priority: .userInitiated) {
                            try Self.copyOrMove([file], to: choice.folder, move: true) {}
                        }.value
                        selected.formUnion(moved)
                        sync.prioritizeUploads(moved.map(URL.local), force: false)
                    })
                }
                try await sync.relocate(files, to: destinations, title: title, remaining: remaining)
                guard let self else { return }
                if directory == start { selection = selected }
                refresh()
                then?()
            } catch {
                self?.error = error.localizedDescription
                self?.refresh()
            }
        }
    }

    func copy(_ files: [BrowserItem], to board: NSPasteboard = .general) {
        guard !files.isEmpty else { return }
        if Self.cutSelections.removeValue(forKey: board.name) != nil {
            NotificationCenter.default.post(name: .dimhopCutChanged, object: nil)
        }
        board.clearContents()
        let objects: [NSPasteboardItem] = files.map { file in
            let item = NSPasteboardItem()
            let visible = sync?.remotePath(file.url) == true ? sync?.visibleURL(file.url) : nil
            if file.needsDownload {
                let deferred = ClipboardItem(url: file.url, directory: file.directory, remoteOnly: file.remoteOnly, iCloudOnly: file.iCloudOnly, nativeCloud: file.nativeCloud)
                if let data = try? JSONEncoder().encode(deferred) { item.setData(data, forType: Self.remoteClipboard) }
            } else if visible != nil {
                item.setString(file.url.absoluteString, forType: Self.mirrorClipboard)
            }
            if let url = visible ?? (file.needsDownload ? nil : file.url) { item.setString(url.absoluteString, forType: .fileURL) }
            return item
        }
        board.writeObjects(objects)
    }

    func deleteToRegister(_ files: [BrowserItem], to board: NSPasteboard = .general) {
        guard let sync, !files.isEmpty else { return }
        let register = sync.deletionRegister
        let files = files.filter { !register.pendingPaths.contains($0.id) }
        guard !files.isEmpty else { return }
        let pending = Set(files.map(\.id))
        register.pendingPaths.formUnion(pending)
        let batch = register.begin(on: board)
        let previous = fileOperation
        let task = Task {
            await previous?.value
            defer {
                sync.directoryCache.invalidate(Set(files.map { $0.url.deletingLastPathComponent() }))
                register.preparations[batch] = nil
                if !register.entries.contains(where: { $0.batch == batch }), board.string(forType: DeletionRegister.boardType) == batch.uuidString {
                    board.clearContents()
                }
                register.pendingPaths.subtract(pending)
                refresh()
            }
            do {
                try await sync.withDownload(title: Action.deleteToRegister.title, count: files.count) { operation in
                    try await sync.holdForPaste(files, batch: batch, operation: operation)
                }
            } catch { self.error = error.localizedDescription }
        }
        register.preparations[batch] = task
        fileOperation = task
    }

    private func pasteDeleted(_ batch: UUID, at folder: URL, from board: NSPasteboard, sync: SyncCoordinator) {
        let register = sync.deletionRegister
        guard register.restoring.insert(batch).inserted else { return }
        let previous = fileOperation
        let preparing = register.preparations[batch]
        fileOperation = Task {
            await previous?.value
            await preparing?.value
            defer { register.restoring.remove(batch); refresh() }
            do {
                let entries = register.entries.filter { $0.batch == batch }
                guard !entries.isEmpty else {
                    if board.string(forType: DeletionRegister.boardType) == batch.uuidString { board.clearContents() }
                    throw DimhopError(tr("保持している削除項目がありません。", "No deleted items remain in this register."))
                }
                try await sync.withDownload(title: Action.paste.title, count: entries.count) { operation in
                    for entry in entries {
                        try Task.checkCancellation()
                        try await sync.pasteHeld(entry, into: folder)
                        operation.finishFile()
                    }
                }
                if board.string(forType: DeletionRegister.boardType) == batch.uuidString { board.clearContents() }
            } catch { self.error = error.localizedDescription }
        }
    }

    var canPaste: Bool {
        let board = NSPasteboard.general
        return board.availableType(from: [DeletionRegister.boardType, Self.remoteClipboard]) != nil ||
            board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    func paste(move: Bool = false, from board: NSPasteboard = .general) {
        let folder = directory
        if let value = board.string(forType: DeletionRegister.boardType), let batch = UUID(uuidString: value), let sync {
            pasteDeleted(batch, at: folder, from: board, sync: sync)
            return
        }
        if let register = Self.cutSelections[board.name], register.matches(board) {
            moveCut(register, to: folder, from: board)
            return
        }
        let urls = (board.pasteboardItems ?? []).compactMap { entry -> URL? in
            guard entry.data(forType: Self.remoteClipboard) == nil, let raw = entry.string(forType: .fileURL),
                  let url = URL(string: raw), url.isFileURL else { return nil }
            if let rawMirror = entry.string(forType: Self.mirrorClipboard), let mirror = URL(string: rawMirror),
               mirror.isFileURL, remoteProfile(for: mirror) != nil, sync?.visibleURL(mirror)?.standardizedFileURL == url.standardizedFileURL {
                return mirror
            }
            // External File Provider URLs can be dataless. Read their visible URLs so macOS can materialize them.
            return url
        }
        let requested = (board.pasteboardItems ?? []).compactMap { item in
            item.data(forType: Self.remoteClipboard).flatMap { try? JSONDecoder().decode(ClipboardItem.self, from: $0) }
        }.filter { $0.url.isFileURL }
        if requested.isEmpty { receive(urls, at: folder, move: move); return }
        if move {
            let target = remoteProfile(for: folder)
            guard requested.allSatisfy({ target != nil && remoteProfile(for: $0.url)?.id == target?.id }) else {
                error = tr("未取得の項目は、同じ同期先内で移動できます。別の場所へはコピーを使ってください。",
                           "Undownloaded items can be moved within their remote. Use Paste to copy them elsewhere.")
                return
            }
            receive(urls + requested.map(\.url), at: folder, move: true)
            return
        }
        let items = requested.compactMap { item -> BrowserItem? in
            let ownCloud = item.url.canonicalDirectory.relativePath(in: settings.iCloud.canonicalDirectory) != nil &&
                item.url.canonicalDirectory.relativePath(in: URL.fileProviderStorage.canonicalDirectory) == nil
            guard remoteProfile(for: item.url) != nil || ownCloud else { return nil }
            return BrowserItem(url: item.url, directory: item.directory, remoteOnly: item.remoteOnly, iCloudOnly: ownCloud && item.iCloudOnly,
                        nativeCloud: ownCloud && item.nativeCloud, managed: true, syncStorage: .remoteOnly)
        }
        let previous = fileOperation
        fileOperation = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { reload() }
            do {
                try await withLocalURLs(for: items, title: tr("ダウンロードしてコピー", "Downloading and Copying"),
                                        copyCount: urls.count + items.count) { resolved, operation in
                    let files = urls + resolved
                    let selected = try await Task.detached(priority: .userInitiated) {
                        try Self.copyOrMove(files, to: folder, move: false) {
                            Task { @MainActor in operation?.finishFile() }
                        }
                    }.valueCancellable()
                    self.sync?.prioritizeUploads(selected.map(URL.local), force: false)
                    if self.directory == folder { self.selection = selected }
                }
            }
            catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
        }
    }

    private func moveCut(_ register: CutSelection, to folder: URL, from board: NSPasteboard) {
        guard !register.moving, let sync else { return }
        register.moving = true
        let previous = fileOperation
        fileOperation = Task {
            let release = retainLocalCopies(register.files)
            defer { release?() }
            await previous?.value
            defer {
                register.moving = false
                if register.files.isEmpty, register.matches(board) {
                    board.clearContents()
                    Self.cutSelections[board.name] = nil
                }
                NotificationCenter.default.post(name: .dimhopCutChanged, object: nil)
                reload()
            }
            do {
                try await sync.withDownload(title: tr("移動中", "Moving"), count: register.files.count) { operation in
                    var selected = Set<String>()
                    for item in register.files {
                        try Task.checkCancellation()
                        let target = folder.appending(path: item.name)
                        if target.standardizedFileURL.path != item.url.standardizedFileURL.path {
                            guard folder.canonicalDirectory.relativePath(in: item.url.canonicalDirectory) == nil else {
                                throw DimhopError(tr("フォルダを自分の中に移動できません。", "Cannot move a folder into itself."))
                            }
                            let onServer = sync.remotePath(item.url)
                            if onServer, self.remoteProfile(for: item.url)?.id == self.remoteProfile(for: folder)?.id {
                                try await sync.relocate([item.url], to: [target], title: Action.moveHere.title, showsProgress: false)
                            } else {
                                if item.needsDownload { operation.addFiles(1) }
                                let local = try await self.resolve(item, sync: sync, operation: operation, priority: .normal)
                                if register.copied[item.url] == target {
                                    let matches = await Task.detached {
                                        FileManager.default.contentsEqual(atPath: local.path, andPath: target.path)
                                    }.value
                                    guard matches else { throw CocoaError(.fileWriteFileExists) }
                                } else {
                                    if self.remoteProfile(for: target) != nil, sync.remotePath(target) { throw CocoaError(.fileWriteFileExists) }
                                    _ = try await Task.detached(priority: .userInitiated) {
                                        try Self.copyOrMove([local], to: folder, move: !onServer) {}
                                    }.valueCancellable()
                                    if onServer { register.copied[item.url] = target }
                                }
                                if onServer {
                                    try await sync.confirmDestination(target)
                                    try await sync.relocate([item.url], to: [nil], title: Action.moveHere.title,
                                                            showsProgress: false, copies: [item.url: target])
                                    register.copied[item.url] = nil
                                } else {
                                    sync.prioritizeUploads([target], force: false)
                                }
                            }
                            selected.insert(target.path)
                        }
                        register.files.removeAll { $0.id == item.id }
                        operation.finishFile()
                    }
                    if self.directory == folder { self.selection = selected }
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    func extract(_ files: [BrowserItem]) {
        guard !files.isEmpty, files.allSatisfy({ !$0.directory && Archive.supports($0.url) }) else { return }
        let folder = directory
        let previous = fileOperation
        fileOperation = Task {
            await previous?.value
            defer { reload() }
            do {
                try await withLocalURLs(for: files, title: Action.extract.title, copyCount: files.count) { urls, operation in
                    var extracted = Set<String>()
                    for file in urls {
                        let target = try await Archive.extract(file, in: folder)
                        self.sync?.prioritizeUploads([target], force: false)
                        extracted.insert(target.path)
                        operation?.finishFile()
                    }
                    if self.directory == folder { self.selection = extracted }
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    func receive(_ urls: [URL], at folder: URL, move: Bool = false) {
        guard folder.standardizedFileURL.path != trashStore.primary.path else { return }
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        let title = move ? tr("移動中", "Moving") : tr("コピー中", "Copying")
        if move, let target = remoteProfile(for: folder), let sync {
            let remote = files.filter { remoteProfile(for: $0)?.id == target.id && sync.remotePath($0) }
            if !remote.isEmpty {
                let relocations = remote.filter { $0.deletingLastPathComponent().path != folder.path }
                let remainder = files.filter { !remote.contains($0) }
                if !relocations.isEmpty {
                    changeRemote(relocations, to: relocations.map { folder.appending(path: $0.lastPathComponent) },
                                 title: title, localMoves: (remainder, folder))
                    return
                }
                if !remainder.isEmpty { receive(remainder, at: folder, move: true) }
                return
            }
        }
        transfer(title, count: files.count) { advance in
            try Self.copyOrMove(files, to: folder, move: move, advance: advance)
        }
    }

    private nonisolated static func copyOrMove(_ files: [URL], to folder: URL, move: Bool, advance: () -> Void) throws -> Set<String> {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var targets = Set<String>()
        for file in files {
            try Task.checkCancellation()
            defer { advance() }
            let target = folder.appending(path: file.lastPathComponent)
            if file.standardizedFileURL == target.standardizedFileURL { continue }
            guard folder.canonicalDirectory.relativePath(in: file.canonicalDirectory) == nil else {
                throw DimhopError(tr("フォルダを自分自身にコピーできません。", "A folder cannot be copied into itself."))
            }
            let sameVolume = try file.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier?.isEqual(
                folder.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) == true
            if move && sameVolume {
                try fm.moveItem(at: file, to: target)
            } else {
                try BrowserFileOperations.copyAtomically(file, to: target)
                if move { try fm.removeItem(at: file) }
            }
            targets.insert(target.path)
        }
        return targets
    }

    private func transfer(_ title: String, count: Int, action: @escaping @Sendable (() -> Void) throws -> Set<String>) {
        mutate(progress: FileTransferProgress(id: UUID(), title: title, total: count), action)
    }

    private func mutate(_ action: @escaping @Sendable () throws -> Set<String>) {
        mutate(progress: nil) { _ in try action() }
    }

    private func mutate(progress: FileTransferProgress?,
                        _ action: @escaping @Sendable (() -> Void) throws -> Set<String>) {
        let start = directory
        let previous = fileOperation
        fileOperation = Task { [weak self] in
            await previous?.value
            self?.transferProgress = progress
            let update: @Sendable (UUID, Int) -> Void = { [weak self] id, completed in
                Task { @MainActor in
                    if self?.transferProgress?.id == id { self?.transferProgress?.completed = completed }
                }
            }
            let result = await Task.detached(priority: .userInitiated) {
                var completed = 0
                var lastUpdate = ContinuousClock.now
                return Result {
                    try action {
                        completed += 1
                        guard let progress, ContinuousClock.now - lastUpdate >= .milliseconds(80) else { return }
                        lastUpdate = .now
                        update(progress.id, completed)
                    }
                }
            }.value
            guard let self else { return }
            if let progress {
                if case .success = result { transferProgress?.completed = progress.total }
                Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                    if self?.transferProgress?.id == progress.id { self?.transferProgress = nil }
                }
            }
            switch result {
            case .success(let selected):
                sync?.prioritizeUploads(selected.map(URL.local), force: false)
                if directory == start { selection = selected }
            case .failure(let error):
                self.error = error.localizedDescription
            }
            reload()
        }
    }

    private func validatedName(_ rawName: String) -> String? {
        guard !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ![".", ".."].contains(rawName), !rawName.contains("/"), !rawName.contains("\0"),
              !SyncEngine.ignored(rawName) else {
            error = tr("ファイル名が無効です。", "Invalid file name.")
            return nil
        }
        return rawName
    }

    private func virtualDirectory(_ url: URL) -> Bool {
        if url.standardizedFileURL.path == trashStore.primary.path { return true }
        guard let profile = remoteProfile(for: url),
              let path = url.relativePath(in: profile.root) else { return false }
        if path.isEmpty { return true }
        let inventory = sync?.files(for: profile) ?? [:]
        return inventory[path]?.isDirectory == true || inventory.keys.contains { $0.hasPrefix(path + "/") }
    }

    private func remoteProfile(for url: URL) -> Configuration.Remote? {
        settings.remotes.first { $0.active && url.relativePath(in: $0.root) != nil }
    }

    func reload(clear: Bool = false) {
        guard let active = navigation else { return }
        scan?.cancel()
        let profile = remoteProfile(for: active.directory)
        let inventory = profile.flatMap { sync?.files(for: $0) } ?? [:]
        let trees = profile.flatMap { sync?.treePaths(for: $0) } ?? []
        let inspector = profile.flatMap { sync?.cacheInspector(for: $0) }
        let hidden = showHidden
        let sort = self.sort
        let key = DirectoryListingCache.Key(directory: active.directory, query: active.search, hidden: hidden)
        var snapshot = sync?.directoryCache.items(for: key)
        if clear, snapshot == nil, let profile, sync?.hasListing(for: active.directory, in: profile) == true,
           let path = active.directory.relativePath(in: profile.root) {
            let prefix = path.isEmpty ? "" : path + "/"
            snapshot = inventory.compactMap { key, stamp -> BrowserItem? in
                guard key.hasPrefix(prefix) else { return nil }
                let name = String(key.dropFirst(prefix.count))
                guard !name.isEmpty, !name.contains("/"), (hidden || !name.hasPrefix(".")),
                      active.search.isEmpty || name.localizedStandardContains(active.search) else { return nil }
                let url = active.directory.appending(path: name)
                let resident = FileManager.default.fileExists(atPath: url.path)
                let folder = stamp.isDirectory == true
                return BrowserItem(url: url, directory: folder, size: folder ? nil : stamp.size,
                                   modified: folder ? nil : stamp.date, remoteOnly: !resident, managed: true,
                                   syncStorage: !resident ? .remoteOnly : .checking)
            }
        }
        let iCloud = settings.iCloud
        if clear {
            items = snapshot?.filter { sync?.deletionRegister.pendingPaths.contains($0.id) != true }.sorted(by: sort.precedes).map(applyTransferState) ?? []
            observeICloudItems()
        }
        if clear || !hasDisplayedListing { hasDisplayedListing = snapshot != nil }
        loading = true

        let trash = isTrash ? trashStore : nil
        scan = Task { [weak self] in
            let read = Task.detached(priority: .userInitiated) { () throws -> ([BrowserItem], DimhopError?) in
                if let trash {
                    let snapshot = trash.snapshot()
                    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .localizedTypeDescriptionKey, .addedToDirectoryDateKey]
                    let rows = snapshot.entries.compactMap { entry -> BrowserItem? in
                        let url = entry.url, name = url.lastPathComponent
                        let v = try? url.resourceValues(forKeys: keys)
                        guard (hidden || (!name.hasPrefix(".") && v?.isHidden != true)),
                              active.search.isEmpty || name.localizedStandardContains(active.search) else { return nil }
                        return BrowserItem(url: url, directory: v?.isDirectory == true && v?.isPackage != true,
                                           size: v?.fileSize.map(Int64.init), modified: v?.contentModificationDate, kind: v?.localizedTypeDescription,
                                           added: v?.addedToDirectoryDate, created: v?.creationDate)
                    }
                    return (rows.sorted(by: sort.precedes), snapshot.readError)
                }
                return (try Self.list(active.directory, search: active.search, hidden: hidden, order: sort.column, ascending: sort.ascending,
                              mirror: profile?.root, inventory: inventory, knownTrees: trees, iCloud: iCloud, cacheInspector: inspector), nil)
            }
            do {
                let (rows, issue) = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: { read.cancel() }
                try Task.checkCancellation()
                guard let self else { return }
                if let issue, clear || !self.hasDisplayedListing { self.issue = issue }
                let items = rows.filter { self.sync?.deletionRegister.pendingPaths.contains($0.id) != true }
                self.items = items.map(self.applyTransferState)
                self.prefetchThumbnails(items)
                self.observeICloudItems()
                self.loading = false
                let known = profile.map { self.sync?.hasListing(for: active.directory, in: $0) == true } ?? true
                if known || !items.isEmpty {
                    self.hasDisplayedListing = true
                    self.sync?.directoryCache.store(items, for: key)
                }
                let remaining = Set(items.map(\.id))
                self.selection = self.selection.intersection(remaining)
                if self.selectOnLoad, let first = items.first {
                    self.selectOnLoad = false
                    if self.selection.isEmpty { self.selection = [first.id] }
                }
                if let visual = self.visual {
                    let anchor: String
                    switch visual.mode {
                    case .range(let item): anchor = item
                    case .marks: anchor = visual.cursor
                    }
                    if !remaining.contains(visual.cursor) || !remaining.contains(anchor) { self.leaveVisual() }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.loading = false
                self?.error = error.localizedDescription
            }
        }
    }

    private func applyTransferState(_ item: BrowserItem) -> BrowserItem {
        var item = item
        if item.nativeCloud {
            if item.directory && !item.iCloudOnly {
                item.syncStorage = sync?.iCloud.folderStorage[item.url] ?? .checking
            }
            let direction = sync?.iCloud.directions[item.url]
            item.downloading = direction == .download
            item.uploading = direction == .upload
        } else if let profile = remoteProfile(for: item.url), let path = item.url.relativePath(in: profile.root) {
            item.downloading = sync?.isDownloading(path, in: profile) == true
            item.uploading = sync?.isUploading(path, in: profile, directory: item.directory) == true
        }
        return item
    }

    private func observeICloudItems() {
        let native = items.filter(\.nativeCloud)
        sync?.iCloud.observe(Set(native.map(\.url)), folders: Set(native.filter { $0.directory && !$0.iCloudOnly }.map(\.url)), in: cloudObserver)
    }

    func ancestorRead(_ directory: URL) -> Task<[BrowserItem], Error> {
        let profile = remoteProfile(for: directory)
        let inventory = profile.flatMap { sync?.files(for: $0) } ?? [:]
        let trees = profile.flatMap { sync?.treePaths(for: $0) } ?? []
        let inspector = profile.flatMap { sync?.cacheInspector(for: $0) }
        let hidden = showHidden
        let sort = self.sort
        let iCloud = settings.iCloud
        return Task.detached(priority: .userInitiated) {
            try Self.list(directory, search: "", hidden: hidden, order: sort.column, ascending: sort.ascending,
                          mirror: profile?.root, inventory: inventory, knownTrees: trees, iCloud: iCloud, cacheInspector: inspector)
        }
    }

    private nonisolated static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    nonisolated static func list(_ directory: URL, search: String, hidden: Bool, order: Column, ascending: Bool,
                                 mirror: URL?, inventory: [String: FileStamp], knownTrees: Set<String> = [], iCloud: URL? = nil,
                                 cacheInspector: SyncEngine? = nil) throws -> [BrowserItem] {
        let fm = FileManager.default
        var keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey,
                                         .contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey, .localizedTypeDescriptionKey]
        let cloudRoot = iCloud?.canonicalDirectory
        let path = directory.canonicalDirectory
        let readsICloud = mirror == nil && path.relativePath(in: URL.fileProviderStorage.canonicalDirectory) == nil &&
            cloudRoot.map { path.relativePath(in: $0) != nil } == true
        if readsICloud { keys.formUnion([.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey]) }
        let options: FileManager.DirectoryEnumerationOptions = hidden ? [] : [.skipsHiddenFiles]
        var found: [String: BrowserItem] = [:]
        func matches(_ name: String) -> Bool {
            search.isEmpty || name.localizedStandardContains(search)
        }
        if isDirectory(directory) {
            for url in try fm.contentsOfDirectory(at: path, includingPropertiesForKeys: Array(keys), options: options) {
                try Task.checkCancellation()
                let name = url.lastPathComponent
                guard !SyncEngine.ignored(name) || name == ".DS_Store",
                      (hidden || !name.hasPrefix(".")), matches(name) else { continue }
                let values = try? url.resourceValues(forKeys: keys)
                let folder = values?.isPackage != true && (values?.isSymbolicLink == true ? isDirectory(url) : values?.isDirectory == true)
                let inICloud = readsICloud && values?.isSymbolicLink != true
                let notDownloaded = inICloud && (values?.ubiquitousItemDownloadingStatus == .notDownloaded || ICloudTransfers.isDataless(url))
                let localOnly = mirror != nil || (inICloud && !notDownloaded && values?.ubiquitousItemIsUploaded == false)
                found[name] = BrowserItem(url: directory.appending(path: name), directory: folder, size: values?.fileSize.map(Int64.init),
                    modified: values?.contentModificationDate, kind: values?.localizedTypeDescription,
                    added: values?.addedToDirectoryDate, created: values?.creationDate,
                    iCloudOnly: notDownloaded, nativeCloud: inICloud, managed: mirror != nil || inICloud,
                    syncStorage: inICloud && folder && !notDownloaded ? .checking : (localOnly ? .localOnly : nil))
            }
        } else if mirror == nil {
            throw DimhopError(tr("フォルダが見つかりません", "Folder not found") + " · " + directory.path)
        }

        if let mirror, let relative = directory.relativePath(in: mirror) {
            let prefix = relative.isEmpty ? "" : relative + "/"
            let inspector = found.isEmpty ? nil : cacheInspector
            let changes = try inspector?.changedCopies(in: inventory, under: relative) ?? (outdated: [], edited: [])
            var remoteNames = Set<String>()
            var missingChildren = Set<String>()
            for (path, stamp) in inventory where path.hasPrefix(prefix) {
                try Task.checkCancellation()
                let rest = path.dropFirst(prefix.count).split(separator: "/", maxSplits: 1)
                guard let component = rest.first else { continue }
                let name = String(component)
                guard (hidden || !name.hasPrefix(".")), matches(name) else { continue }
                let url = directory.appending(path: name)
                remoteNames.insert(name)
                if rest.count > 1, found[name]?.remoteOnly == false, !missingChildren.contains(name) {
                    let child = mirror.appending(path: path)
                    var isDir: ObjCBool = false
                    if changes.outdated.contains(path) || !fm.fileExists(atPath: child.path, isDirectory: &isDir) || isDir.boolValue != (stamp.isDirectory == true) {
                        missingChildren.insert(name)
                    }
                }
                if found[name] == nil {
                    let folder = rest.count > 1 || stamp.isDirectory == true
                    found[name] = BrowserItem(url: url, directory: folder,
                        size: folder ? nil : stamp.size, modified: folder ? nil : stamp.date,
                        remoteOnly: true, managed: true, syncStorage: .remoteOnly)
                }
            }
            for name in remoteNames where found[name]?.remoteOnly == false {
                let candidate = prefix + name
                if changes.edited.contains(candidate) {
                    found[name]?.syncStorage = .edited
                    continue
                }
                if changes.outdated.contains(candidate), let remote = inventory[candidate] {
                    found[name]?.syncStorage = .outdated
                    found[name]?.size = remote.size
                    found[name]?.modified = remote.date
                    continue
                }
                let known = knownTrees.contains { $0.isEmpty || candidate == $0 || candidate.hasPrefix($0 + "/") }
                let missing = found[name]?.directory == true && (!known || missingChildren.contains(name))
                found[name]?.syncStorage = missing ? .remoteOnly : .available
            }
        }
        return found.values.sorted(by: BrowserSort(column: order, ascending: ascending).precedes)
    }
}

extension Notification.Name { static let dimhopCutChanged = Self("app.dimhop.cut.changed") }
