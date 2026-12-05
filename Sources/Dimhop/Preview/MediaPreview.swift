import AppKit
import AVKit
import PDFKit
import UniformTypeIdentifiers

enum MediaSelection {
    case images([BrowserItem])
    case pdf(BrowserItem)
    case video(BrowserItem)

    enum Kind: Hashable {
        case image, pdf, video

        init?(_ url: URL) {
            let ext = url.pathExtension.lowercased()
            let type = UTType(filenameExtension: ext)
            if ext == "svg" || type?.conforms(to: .image) == true { self = .image }
            else if type?.conforms(to: .pdf) == true { self = .pdf }
            else if type?.conforms(to: .movie) == true { self = .video }
            else { return nil }
        }
    }

    var title: String {
        switch self {
        case .images(let files):
            if files.count == 1 { return files[0].name }
            return tr("\(files.count) 枚の画像", "\(files.count) Images")
        case .pdf(let file), .video(let file): return file.name
        }
    }

    static func presentations(for items: [BrowserItem], placement: Configuration.PreviewPlacement = .tab) -> [(selection: Self, newTab: Bool)] {
        let groups = Dictionary(grouping: items) { Kind($0.url) }
        var documents: [Self] = []
        if let images = groups[.image] { documents.append(.images(images)) }
        documents += (groups[.pdf] ?? []).map(Self.pdf)
        documents += (groups[.video] ?? []).map(Self.video)
        return documents.map { selection in
            if case .video = selection { return (selection, true) }
            return (selection, placement == .tab || documents.count > 1)
        }
    }
}

@MainActor
final class MediaPreviewController: NSViewController {
    private(set) var titleText: String
    private let titleLabel = NSTextField(labelWithString: "")
    weak var gallerySource: FilePane?
    private var galleryItem: BrowserItem?
    private var galleryInitialized = false
    private var galleryDelay: Task<Void, Never>?
    var onClose: (() -> Void)?
    private let body = NSView()
    private var header: NSView?
    private var separator: NSView?
    private let positionLabel = NSTextField(labelWithString: "")
    private var hideControls: Task<Void, Never>?
    private var headerTop: NSLayoutConstraint?
    private var headerBottom: NSLayoutConstraint?
    private var bodyBelowHeader: NSLayoutConstraint?
    private var bodyAtTop: NSLayoutConstraint?
    private var content: NSView?
    private var imagePreview: ImageDocumentPreview?
    private var pdf: PDFDocumentPreview?
    private var editor: EditorSession?
    private(set) var plainEditor: PlainTextEditor?
    let isEditor: Bool
    private var isFullScreen = false
    private var playerView: AVPlayerView?
    private var loader: RemoteVideoLoader?
    private var releaseCopies: (() -> Void)?
    private var releaseVideo: (() -> Void)?
    private var playerStatus: NSKeyValueObservation?
    private var load: Task<Void, Never>?
    private var seekTarget: Double?

    init(title: String, isEditor: Bool = false) {
        titleText = title
        self.isEditor = isEditor
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = FocusSurface()
        let label = titleLabel
        label.stringValue = titleText
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.setAccessibilityLabel(isEditor ? tr("エディタ \(titleText)", "Editor \(titleText)") : tr("プレビュー \(titleText)", "Preview \(titleText)"))
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) ?? NSImage(),
                             target: self, action: #selector(closePreview))
        close.bezelStyle = .accessoryBarAction
        let closeTitle = isEditor ? tr("エディタを閉じる", "Close Editor") : tr("プレビューを閉じる", "Close Preview")
        close.setAccessibilityLabel(closeTitle)
        close.toolTip = closeTitle
        let fullScreenTitle = tr("フルスクリーンを切り替える", "Toggle Full Screen")
        let fullScreen = NSButton(image: NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                                  accessibilityDescription: fullScreenTitle) ?? NSImage(),
                                  target: self, action: #selector(toggleFullScreen))
        fullScreen.bezelStyle = .accessoryBarAction
        fullScreen.toolTip = fullScreenTitle
        fullScreen.setAccessibilityLabel(fullScreenTitle)
        positionLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        positionLabel.textColor = .secondaryLabelColor
        positionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        positionLabel.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, positionLabel, fullScreen, close])
        let header = NSVisualEffectView()
        header.blendingMode = .withinWindow
        header.material = .headerView
        header.pin(row)
        row.orientation = .horizontal
        row.distribution = .fill
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 8)
        close.setContentHuggingPriority(.required, for: .horizontal)
        close.setContentCompressionResistancePriority(.required, for: .horizontal)
        fullScreen.setContentHuggingPriority(.required, for: .horizontal)
        fullScreen.setContentCompressionResistancePriority(.required, for: .horizontal)
        let separator = NSBox()
        separator.boxType = .separator
        for child in [body, separator, header] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
            child.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            child.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        bodyBelowHeader = body.topAnchor.constraint(equalTo: separator.bottomAnchor)
        bodyAtTop = body.topAnchor.constraint(equalTo: root.topAnchor)
        self.header = header
        self.separator = separator
        headerTop = header.topAnchor.constraint(equalTo: root.topAnchor)
        headerBottom = header.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        root.onMotion = { [weak self] in
            guard let self, isFullScreen else { return }
            if playerView?.controlsStyle == AVPlayerViewControlsStyle.none { playerView?.controlsStyle = .floating }
            scheduleHidingControls()
        }
        root.edgeHover = { [weak self] inside in
            guard let self, isFullScreen else { return }
            self.header?.isHidden = !inside
            if inside { scheduleHidingControls() }
        }
        NSLayoutConstraint.activate([
            headerTop!,
            header.heightAnchor.constraint(equalToConstant: 34),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            // Without a height, NSBox can lay this separator out vertically in a narrow window.
            separator.heightAnchor.constraint(equalToConstant: 1),
            bodyBelowHeader!,
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        view = root
    }

    func setFullScreenAppearance(_ enabled: Bool) {
        _ = view
        hideControls?.cancel()
        isFullScreen = enabled
        (enabled ? headerTop : headerBottom)?.isActive = false
        (enabled ? headerBottom : headerTop)?.isActive = true
        header?.isHidden = enabled
        separator?.isHidden = enabled
        (enabled ? bodyBelowHeader : bodyAtTop)?.isActive = false
        (enabled ? bodyAtTop : bodyBelowHeader)?.isActive = true
        playerView?.controlsStyle = enabled ? .floating : .inline
        if enabled { scheduleHidingControls() }
    }

    private func showPosition(_ page: Int, _ total: Int, _ zoom: CGFloat) {
        positionLabel.stringValue = "\(page) / \(total)  ·  \(Int((zoom * 100).rounded()))%"
        positionLabel.toolTip = tr("現在位置と表示領域に対する拡大率", "Current position and zoom relative to fit")
    }

    private func scheduleHidingControls() {
        hideControls?.cancel()
        guard isFullScreen else { return }
        let deadline = ContinuousClock.now + .seconds(2)
        hideControls = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.header?.isHidden = true
            self?.playerView?.controlsStyle = AVPlayerViewControlsStyle.none
        }
    }

    private func show(_ child: NSView) {
        _ = view
        content?.removeFromSuperview()
        content = child
        body.pin(child)
    }

    private func message(_ text: String) {
        let panel = NSView()
        let label = NSTextField(wrappingLabelWithString: text)
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: panel.widthAnchor, multiplier: 0.84)
        ])
        show(panel)
    }

    func load(_ selection: MediaSelection, using model: BrowserModel, sync: SyncCoordinator,
              settings: Configuration.Preview?, retainingContent: Bool = false) {
        releaseCopies?()
        switch selection {
        case .images(let items): releaseCopies = model.retainLocalCopies(items)
        case .pdf(let item), .video(let item): releaseCopies = model.retainLocalCopies([item])
        }
        if !retainingContent { message(tr("プレビューを準備中…", "Preparing Preview…")) }
        load = Task { [weak self, sync] in
            do {
                switch selection {
                case .images(let items):
                    let queue = ImagePreviewQueue(count: items.count)
                    let existing = retainingContent ? self?.imagePreview : nil
                    let preview = existing ?? ImageDocumentPreview(urls: items.map(\.url), layout: settings?.image_layout ?? .paged)
                    self?.imagePreview = preview
                    preview.onPosition = { [weak self] page, total, zoom in
                        self?.showPosition(page, total, zoom)
                        queue.select(page - 1)
                    }
                    if existing == nil { self?.show(preview) }
                    preview.reportPosition()
                    do {
                        try await model.previewImages(items, queue: queue) { [weak preview] index, result in
                            preview?.setImage(result, at: index)
                        }
                    } catch is CancellationError {
                        if !Task.isCancelled { preview.showCanceled() }
                    }
                case .pdf(let item):
                    try await model.presentReadOnlyPreview(item) { [weak self] url in
                        guard let self else { throw CancellationError() }
                        guard let document = PDFDocument(url: url), document.pageCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
                        if let pdf { pdf.replaceDocument(document); return }
                        let preview = PDFDocumentPreview(document, layout: settings?.pdf_layout ?? .paged)
                        pdf = preview
                        preview.onPosition = { [weak self] page, total, zoom in self?.showPosition(page, total, zoom) }
                        show(preview)
                        preview.reportPosition()
                    }
                case .video(let item):
                    if let cached = model.cachedPreview(for: item) {
                        try await cached.present { [weak self] url in
                            guard let self else { throw CancellationError() }
                            let previous = playerView?.player
                            let position = previous?.currentTime()
                            let play = previous?.timeControlStatus != .paused
                            showVideo(AVURLAsset(url: url), loader: nil, position: position, play: play)
                        }
                        return
                    }
                    if model.isRemote(item) && sync.supportsRangeReads(for: item.url) {
                        guard let source = try await sync.videoSource(for: item.url) else {
                            try Task.checkCancellation()
                            self?.showVideo(AVURLAsset(url: item.url), loader: nil)
                            return
                        }
                        guard let self, !Task.isCancelled else { sync.releaseVideo(source); return }
                        self.releaseVideo = { [weak sync] in sync?.releaseVideo(source) }
                        let loader = RemoteVideoLoader(source: source, file: item.url)
                        self.showVideo(loader.asset(for: item.url), loader: loader)
                    } else {
                        let url = try await model.localURLsForPreview([item])[0]
                        try Task.checkCancellation()
                        self?.showVideo(AVURLAsset(url: url), loader: nil)
                    }
                }
            } catch is CancellationError {
                if !Task.isCancelled { self?.message(tr("プレビューを取り消しました。", "Preview canceled.")) }
            } catch {
                if !Task.isCancelled { self?.message(error.localizedDescription) }
            }
        }
    }

    func updateGallery(using model: BrowserModel, sync: SyncCoordinator, settings: Configuration.Preview?) {
        let item = model.visual.flatMap { visual in model.items.first { $0.id == visual.cursor } } ?? model.selected.first
        guard !galleryInitialized || item?.id != galleryItem?.id || item?.modified != galleryItem?.modified || item?.size != galleryItem?.size else { return }
        let sameItem = item != nil && item?.id == galleryItem?.id
        galleryInitialized = true
        galleryItem = item
        if sameItem, let item, model.cachedPreview(for: item) != nil, loader == nil,
           imagePreview != nil || pdf != nil || playerView != nil,
           let selection = MediaSelection.presentations(for: [item]).first?.selection {
            load?.cancel()
            load(selection, using: model, sync: sync, settings: settings, retainingContent: true)
            return
        }
        stop()
        imagePreview = nil
        pdf = nil
        playerView = nil
        seekTarget = nil
        positionLabel.stringValue = ""
        titleText = item?.name ?? Action.preview.title
        titleLabel.stringValue = titleText
        titleLabel.setAccessibilityLabel(titleText)
        guard let item, !item.directory, let selection = MediaSelection.presentations(for: [item]).first?.selection else {
            message(item?.typeLabel ?? tr("項目を選択してください", "Select an item"))
            return
        }
        if model.cachedPreview(for: item) != nil {
            load(selection, using: model, sync: sync, settings: settings)
            return
        }
        message(tr("プレビューを準備中…", "Preparing Preview…"))
        galleryDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            self?.load(selection, using: model, sync: sync, settings: settings)
        }
    }

    func loadEditor(_ item: BrowserItem, using model: BrowserModel, settings: Configuration.Editor?) {
        releaseCopies?()
        releaseCopies = model.retainLocalCopies([item])
        message(tr("エディタを準備中…", "Preparing Editor…"))
        load = Task { [weak self, model] in
            do {
                let file = try await model.localURL(for: item)
                try Task.checkCancellation()
                guard let self else { return }
                let restoreFocus = hasFocus
                if (settings?.command ?? "builtin") == "builtin" {
                    let document = try await Task.detached(priority: .userInitiated) { try EditorDocument(file: file) }.valueCancellable()
                    try Task.checkCancellation()
                    view.layoutSubtreeIfNeeded()
                    let plain = PlainTextEditor(document: document, settings: settings, viewportSize: body.bounds.size)
                    plain.onEdited = { [weak self] dirty in self?.positionLabel.stringValue = dirty ? tr("編集済み", "Edited") : "" }
                    plain.onSave = { [weak model] in model?.notifyEditorSaved(file) }
                    plainEditor = plain
                    show(plain.scroll)
                    if hasFocus { focus() }
                    plain.textView.scroll(.zero)
                    return
                }
                let session = try EditorSession(settings: settings)
                editor = session
                session.onExit = { [weak self] in self?.onClose?() }
                show(session.terminal)
                view.layoutSubtreeIfNeeded()
                if restoreFocus { focus() }
                session.start(file)
            } catch is CancellationError {
                if !Task.isCancelled { self?.message(tr("エディタを開く操作を取り消しました。", "Opening the editor was canceled.")) }
            } catch {
                if !Task.isCancelled { self?.message(error.localizedDescription) }
            }
        }
    }

    private func showVideo(_ asset: AVAsset, loader: RemoteVideoLoader?, position: CMTime? = nil, play: Bool = true) {
        self.loader = loader
        playerStatus?.invalidate()
        let playerView = self.playerView ?? AVPlayerView()
        playerView.player?.pause()
        playerView.videoGravity = .resizeAspect
        playerView.controlsStyle = isFullScreen ? .floating : .inline
        playerView.allowsPictureInPicturePlayback = true
        playerView.showsFullScreenToggleButton = false
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        playerView.player = player
        self.playerView = playerView
        if isFullScreen { scheduleHidingControls() }
        if content !== playerView { show(playerView) }
        playerStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let text = item.error?.localizedDescription ?? tr("動画を再生できません。", "Could not play this video.")
            Task { @MainActor in
                guard self?.playerView?.player?.currentItem === item else { return }
                self?.message(text)
            }
        }
        if let position, position.isNumeric { player.seek(to: position) }
        if play { player.play() }
    }

    var hasFocus: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    var editorHasInput: Bool { (plainEditor != nil || editor != nil) && hasFocus }

    func focus() { view.window?.makeFirstResponder(plainEditor?.textView ?? editor?.terminal as NSView? ?? view) }
    func copyEditorSelection() { editor?.terminal.copy(self) }
    func pasteIntoEditor() { editor?.terminal.paste(self) }
    func pause() { playerView?.player?.pause() }

    func stop() {
        galleryDelay?.cancel()
        hideControls?.cancel()
        load?.cancel()
        releaseCopies?()
        releaseCopies = nil
        editor?.stop()
        editor = nil
        playerStatus?.invalidate()
        pause()
        playerView?.player?.replaceCurrentItem(with: nil)
        loader?.stop()
        loader = nil
        releaseVideo?()
        releaseVideo = nil
    }

    func handle(_ action: PreviewAction) -> Bool {
        if action == .fullscreen, !isEditor { toggleFullScreen(); return true }
        if let imagePreview { return imagePreview.handle(action) }
        if let pdf { return pdf.handle(action) }
        switch action {
        case .playPause:
            guard let player = playerView?.player else { return false }
            if player.timeControlStatus == .paused { player.play() } else { player.pause() }
            revealPlaybackControls()
        case .left, .right:
            guard let player = playerView?.player else { return false }
            let current = seekTarget ?? player.currentTime().seconds
            guard current.isFinite else { return true }
            let duration = player.currentItem?.duration.seconds ?? .infinity
            let forward = action == .right
            let target = min(max(0, current + (forward ? 10 : -10)), duration.isFinite ? duration : .infinity)
            seekTarget = target
            revealPlaybackControls()
            let precision = CMTime(seconds: 0.1, preferredTimescale: 600)
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: precision, toleranceAfter: precision) { [weak self] _ in
                Task { @MainActor in
                    if self?.seekTarget == target { self?.seekTarget = nil }
                }
            }
        default: return false
        }
        return true
    }

    private func revealPlaybackControls() {
        guard let playerView else { return }
        // Re-present AVKit's own transport, with its current playback position and menus.
        playerView.controlsStyle = .none
        playerView.controlsStyle = isFullScreen ? .floating : .inline
        scheduleHidingControls()
        if let window = playerView.window,
           let movement = NSEvent.mouseEvent(with: .mouseMoved,
               location: playerView.convert(NSPoint(x: playerView.bounds.midX, y: playerView.bounds.midY), to: nil),
               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
               context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
            playerView.mouseMoved(with: movement)
        }
    }

    @objc private func closePreview() { onClose?() }
    @objc private func toggleFullScreen() { view.window?.toggleFullScreen(nil) }

    private final class FocusSurface: NSView {
        var edgeHover: ((Bool) -> Void)?
        var onMotion: (() -> Void)?
        private var motion: NSTrackingArea?
        private var edge: NSTrackingArea?
        override var acceptsFirstResponder: Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let motion { removeTrackingArea(motion) }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .inVisibleRect, .activeInKeyWindow], owner: self, userInfo: nil)
            addTrackingArea(tracking)
            motion = tracking
            if let edge { removeTrackingArea(edge) }
            let rect = NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: min(42, bounds.height))
            let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil)
            addTrackingArea(area)
            edge = area
        }
        override func mouseEntered(with event: NSEvent) { edgeHover?(true) }
        override func mouseMoved(with event: NSEvent) {
            if convert(event.locationInWindow, from: nil).y <= bounds.minY + 42 { edgeHover?(true) }
            onMotion?()
        }
        override func mouseExited(with event: NSEvent) { edgeHover?(false) }
    }

}
