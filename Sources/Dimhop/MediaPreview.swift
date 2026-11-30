import AppKit
import AVKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum MediaSelection {
    case images([BrowserItem])
    case pdf(BrowserItem)
    case video(BrowserItem)

    init?(_ items: [BrowserItem]) {
        let files = items.filter { !$0.directory }
        guard let first = files.first else { return nil }
        let types = files.map { UTType(filenameExtension: $0.url.pathExtension) }
        if types.allSatisfy({ $0?.conforms(to: .image) == true }) { self = .images(files) }
        else if types.allSatisfy({ $0?.conforms(to: .pdf) == true }) { self = .pdf(first) }
        else if files.count == 1, types[0]?.conforms(to: .movie) == true { self = .video(first) }
        else { return nil }
    }

    var title: String {
        switch self {
        case .images(let files):
            if files.count == 1 { return files[0].name }
            return tr("\(files.count) 枚の画像", "\(files.count) Images")
        case .pdf(let file), .video(let file): return file.name
        }
    }

    var isVideo: Bool {
        if case .video = self { return true }
        return false
    }
}

@MainActor
final class MediaPreviewController: NSViewController {
    let titleText: String
    var onClose: (() -> Void)?
    private let body = NSView()
    private var content: NSView?
    private var imageScroll: NSScrollView?
    private var imageViews: [NSImageView] = []
    private var imagePosition: (index: Int, offset: CGFloat)?
    private var pdf: PDFView?
    private var playerView: AVPlayerView?
    private var loader: RemoteVideoLoader?
    private var playerStatus: NSKeyValueObservation?
    private var load: Task<Void, Never>?
    private var seekTarget: Double?

    init(title: String) {
        titleText = title
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = FocusSurface()
        let label = NSTextField(labelWithString: titleText)
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.setAccessibilityLabel(tr("プレビュー \(titleText)", "Preview \(titleText)"))
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) ?? NSImage(),
                             target: self, action: #selector(closePreview))
        close.bezelStyle = .accessoryBarAction
        close.setAccessibilityLabel(tr("プレビューを閉じる", "Close Preview"))
        close.toolTip = tr("プレビューを閉じる", "Close Preview")
        let fullScreenTitle = tr("フルスクリーンを切り替える", "Toggle Full Screen")
        let fullScreen = NSButton(image: NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                                  accessibilityDescription: fullScreenTitle) ?? NSImage(),
                                  target: self, action: #selector(toggleFullScreen))
        fullScreen.bezelStyle = .accessoryBarAction
        fullScreen.toolTip = fullScreenTitle
        fullScreen.setAccessibilityLabel(fullScreenTitle)
        let header = NSStackView(views: [label, fullScreen, close])
        header.orientation = .horizontal
        header.distribution = .fill
        header.alignment = .centerY
        header.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 8)
        close.setContentHuggingPriority(.required, for: .horizontal)
        close.setContentCompressionResistancePriority(.required, for: .horizontal)
        fullScreen.setContentHuggingPriority(.required, for: .horizontal)
        fullScreen.setContentCompressionResistancePriority(.required, for: .horizontal)
        let separator = NSBox()
        separator.boxType = .separator
        for child in [header, separator, body] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
            child.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            child.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            body.topAnchor.constraint(equalTo: separator.bottomAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        view = root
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

    func load(_ selection: MediaSelection, using model: BrowserModel, sync: SyncCoordinator) {
        message(tr("プレビューを準備中…", "Preparing Preview…"))
        load = Task { [weak self] in
            do {
                switch selection {
                case .images(let items):
                    let urls = try await model.localURLsForPreview(items)
                    let images = try await Task.detached(priority: .userInitiated) {
                        try urls.map { url in
                            try Task.checkCancellation()
                            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: 1800
                                  ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
                            return image
                        }
                    }.valueCancellable()
                    try Task.checkCancellation()
                    self?.showImages(Array(zip(urls, images)))
                case .pdf(let item):
                    let url = try await model.localURL(for: item)
                    try Task.checkCancellation()
                    guard let document = PDFDocument(url: url) else { throw CocoaError(.fileReadCorruptFile) }
                    self?.showPDF(document)
                case .video(let item):
                    if item.remoteOnly {
                        let source = try await sync.videoSource(for: item.url)
                        try Task.checkCancellation()
                        let loader = RemoteVideoLoader(source: source, file: item.url)
                        self?.showVideo(loader.asset(for: item.url), loader: loader)
                    } else {
                        let url = try await model.localURL(for: item)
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

    private func showImages(_ images: [(URL, CGImage)]) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.setAccessibilityLabel(tr("画像プレビュー", "Image Preview"))
        let document = FlippedView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 16
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16)
        ])
        for (url, image) in images {
            let picture = NSImageView(image: NSImage(cgImage: image, size: .zero))
            picture.imageScaling = .scaleProportionallyUpOrDown
            picture.setAccessibilityLabel(url.lastPathComponent)
            imageViews.append(picture)
            stack.addArrangedSubview(picture)
            picture.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            picture.heightAnchor.constraint(equalTo: picture.widthAnchor,
                                            multiplier: CGFloat(image.height) / CGFloat(image.width)).isActive = true
        }
        imageScroll = scroll
        show(scroll)
    }

    private func showPDF(_ document: PDFDocument) {
        let pdf = PDFView()
        pdf.displayMode = .singlePageContinuous
        pdf.displayDirection = .vertical
        pdf.autoScales = true
        pdf.document = document
        pdf.setAccessibilityLabel(tr("PDF プレビュー", "PDF Preview"))
        self.pdf = pdf
        show(pdf)
    }

    private func showVideo(_ asset: AVAsset, loader: RemoteVideoLoader?) {
        self.loader = loader
        let playerView = AVPlayerView()
        playerView.controlsStyle = .inline
        playerView.allowsPictureInPicturePlayback = true
        playerView.showsFullScreenToggleButton = false
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        playerView.player = player
        self.playerView = playerView
        show(playerView)
        playerStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let text = item.error?.localizedDescription ?? tr("動画を再生できません。", "Could not play this video.")
            Task { @MainActor in self?.message(text) }
        }
        player.play()
    }

    var hasFocus: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    func focus() { view.window?.makeFirstResponder(view) }
    func pause() { playerView?.player?.pause() }

    func stop() {
        load?.cancel()
        playerStatus?.invalidate()
        pause()
        playerView?.player?.replaceCurrentItem(with: nil)
        loader?.stop()
        loader = nil
    }

    func handle(_ key: String) -> Bool {
        switch key {
        case "j", "k":
            let offset = key == "j" ? 1 : -1
            if let pdf, let document = pdf.document {
                let current = pdf.currentPage.map { document.index(for: $0) } ?? 0
                if let page = document.page(at: min(max(current + offset, 0), document.pageCount - 1)) { pdf.go(to: page) }
            } else if let scroll = imageScroll {
                stepImages(in: scroll, by: offset)
            } else {
                return false
            }
        case "Space":
            guard let player = playerView?.player else { return false }
            if player.timeControlStatus == .paused { player.play() } else { player.pause() }
        case "h", "l", "Left", "Right":
            guard let player = playerView?.player else { return false }
            let current = seekTarget ?? player.currentTime().seconds
            guard current.isFinite else { return true }
            let duration = player.currentItem?.duration.seconds ?? .infinity
            let forward = key == "l" || key == "Right"
            let target = min(max(0, current + (forward ? 10 : -10)), duration.isFinite ? duration : .infinity)
            seekTarget = target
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

    private func stepImages(in scroll: NSScrollView, by step: Int) {
        guard let document = scroll.documentView, !imageViews.isEmpty else { return }
        document.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let y = clip.bounds.minY
        let tops = imageViews.map { document.convert($0.bounds, from: $0).minY - 16 }
        let current = imagePosition.flatMap { abs($0.offset - y) < 1 ? $0.index : nil }
            ?? tops.lastIndex(where: { $0 <= y + 1 }) ?? 0
        let next = min(max(current + step, 0), tops.count - 1)
        guard next != current else { return }
        let proposed = NSRect(origin: NSPoint(x: clip.bounds.minX, y: tops[next]), size: clip.bounds.size)
        let point = clip.constrainBoundsRect(proposed).origin
        clip.scroll(to: point)
        scroll.reflectScrolledClipView(clip)
        imagePosition = (next, clip.bounds.minY)
    }

    @objc private func closePreview() { onClose?() }
    @objc private func toggleFullScreen() { view.window?.toggleFullScreen(nil) }

    private final class FocusSurface: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}
