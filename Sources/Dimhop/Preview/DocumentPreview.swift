import AppKit
import ImageIO
import PDFKit

enum PreviewImage {
    case bitmap(CGImage)
    case svg(NSImage)

    static func load(_ url: URL) throws -> Self {
        if url.pathExtension.lowercased() == "svg" {
            guard let image = NSImage(data: try Data(contentsOf: url)), image.isValid,
                  image.size.width > 0, image.size.height > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .svg(image)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3072
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        return .bitmap(image)
    }

    var size: CGSize {
        switch self {
        case .bitmap(let value): return CGSize(width: value.width, height: value.height)
        case .svg(let image): return image.size
        }
    }

    @MainActor func makeView(name: String) -> NSView {
        let image: NSImage
        switch self {
        case .bitmap(let bitmap): image = NSImage(cgImage: bitmap, size: .zero)
        case .svg(let svg): image = svg
        }
        let picture = NSImageView(image: image)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityLabel(name)
        return picture
    }
}

enum PreviewNavigation {
    static func step(for action: PreviewAction, layout: Configuration.PreviewLayout) -> Int? {
        switch (layout, action) {
        case (_, .up), (.paged, .left): return -1
        case (_, .down), (.paged, .right): return 1
        default: return nil
        }
    }

    static func fit(_ size: CGSize, in viewport: CGSize) -> CGFloat {
        min(max(1, viewport.width - 24) / max(1, size.width),
            max(1, viewport.height - 24) / max(1, size.height))
    }

    static func zoom(_ factor: CGFloat, action: PreviewAction) -> CGFloat? {
        switch action {
        case .fit: return 1
        case .zoomIn: return min(8, factor * 1.25)
        case .zoomOut: return max(0.25, factor / 1.25)
        default: return nil
        }
    }
}

@MainActor
final class ImageDocumentPreview: NSScrollView {
    private final class Canvas: NSView {
        override var isFlipped: Bool { true }
    }

    private let canvas = Canvas()
    private let items: [URL]
    private var images: [Int: PreviewImage] = [:]
    private var errors: [Int: String] = [:]
    private let presentation: Configuration.PreviewLayout
    private var pictures: [Int: NSView] = [:]
    private var page = 0
    private var magnificationFromFit: CGFloat = 1
    private var viewport: CGSize = .zero
    private var reflowing = false
    var onPosition: ((Int, Int, CGFloat) -> Void)?

    convenience init(_ items: [(URL, PreviewImage)], layout: Configuration.PreviewLayout) {
        self.init(urls: items.map(\.0), layout: layout)
        images = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.offset, $0.element.1) })
    }

    init(urls: [URL], layout: Configuration.PreviewLayout) {
        self.items = urls
        presentation = layout
        super.init(frame: .zero)
        documentView = canvas
        drawsBackground = false
        scrollerStyle = .overlay
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(reportPosition),
                                              name: NSView.boundsDidChangeNotification, object: contentView)
        setAccessibilityLabel(tr("画像プレビュー", "Image Preview"))
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if viewport != contentView.bounds.size { reflow() }
    }

    func handle(_ action: PreviewAction) -> Bool {
        if let factor = PreviewNavigation.zoom(magnificationFromFit, action: action) {
            magnificationFromFit = factor
            reflow(keepPosition: true)
        } else if let step = PreviewNavigation.step(for: action, layout: presentation) {
            let next = min(max(0, currentIndex + step), items.count - 1)
            if presentation == .paged {
                if next != page { page = next; reflow() }
            } else if let target = pictures[next] {
                var bounds = contentView.bounds
                bounds.origin.y = target.frame.midY - bounds.height / 2
                contentView.scroll(to: contentView.constrainBoundsRect(bounds).origin)
                reflectScrolledClipView(contentView)
            }
        } else { return false }
        return true
    }

    func setImage(_ result: Result<PreviewImage, Error>, at index: Int) {
        switch result {
        case .success(let image): images[index] = image
        case .failure(let error): errors[index] = error.localizedDescription
        }
        let anchor = currentIndex
        pictures.removeValue(forKey: index)?.removeFromSuperview()
        reflow(keepPosition: true, anchoredAt: anchor)
    }

    func showCanceled() {
        for index in items.indices where images[index] == nil && errors[index] == nil {
            errors[index] = tr("ダウンロードを取り消しました", "Download canceled")
            pictures.removeValue(forKey: index)?.removeFromSuperview()
        }
        reflow(keepPosition: true)
    }

    private func picture(at index: Int) -> NSView {
        if let image = images[index] { return image.makeView(name: items[index].lastPathComponent) }
        let box = NSView()
        let label = NSTextField(wrappingLabelWithString: items[index].lastPathComponent + "\n" +
            (errors[index] ?? tr("読み込み待ち…", "Waiting to load…")))
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor), label.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor)])
        return box
    }

    private var currentIndex: Int {
        if presentation == .paged { return page }
        let center = contentView.bounds.midY
        return pictures.min { abs($0.value.frame.midY - center) < abs($1.value.frame.midY - center) }?.key ?? 0
    }

    @objc func reportPosition() { if !reflowing { onPosition?(currentIndex + 1, items.count, magnificationFromFit) } }

    private func reflow(keepPosition: Bool = false, anchoredAt selected: Int? = nil) {
        viewport = contentView.bounds.size
        guard viewport.width > 1, viewport.height > 1, !items.isEmpty else { return }
        let anchor = selected ?? currentIndex
        reflowing = true
        let old = contentView.bounds
        let oldCanvas = canvas.bounds
        let visible = presentation == .paged ? [page] : Array(items.indices)
        let sizes = visible.map { index in
            let natural = images[index]?.size ?? viewport
            let scale = PreviewNavigation.fit(natural, in: viewport) * magnificationFromFit
            return CGSize(width: natural.width * scale, height: natural.height * scale)
        }
        let width = max(viewport.width, (sizes.map(\.width).max() ?? 0) + 24)
        // Both end images must be able to reach the viewport center, including short panoramas.
        let firstInset = max(12, (viewport.height - sizes[0].height) / 2)
        let lastInset = max(12, (viewport.height - sizes[sizes.count - 1].height) / 2)
        let height = sizes.reduce(firstInset + lastInset) { $0 + $1.height } + CGFloat(sizes.count - 1) * 12
        canvas.frame.size = CGSize(width: width, height: height)
        for (index, picture) in pictures where !visible.contains(index) {
            picture.removeFromSuperview()
            pictures[index] = nil
        }
        var top = firstInset
        for (position, index) in visible.enumerated() {
            let picture = pictures[index] ?? picture(at: index)
            if pictures[index] == nil { pictures[index] = picture; canvas.addSubview(picture) }
            let size = sizes[position]
            picture.frame = CGRect(x: (width - size.width) / 2, y: top, width: size.width, height: size.height)
            top += size.height + 12
        }
        var target = old
        if keepPosition, oldCanvas.width > 0, oldCanvas.height > 0 {
            target.origin = CGPoint(x: old.midX / oldCanvas.width * width - old.width / 2,
                                    y: old.midY / oldCanvas.height * height - old.height / 2)
        } else if presentation == .paged {
            target.origin = CGPoint(x: (width - viewport.width) / 2, y: (height - viewport.height) / 2)
        }
        if presentation == .continuous, keepPosition, let anchored = pictures[anchor] {
            target.origin.y = anchored.frame.midY - target.height / 2
        }
        contentView.scroll(to: contentView.constrainBoundsRect(target).origin)
        reflectScrolledClipView(contentView)
        reflowing = false
        reportPosition()
    }
}

@MainActor
final class PDFDocumentPreview: PDFView {
    private let presentation: Configuration.PreviewLayout
    private var magnificationFromFit: CGFloat = 1
    private var viewport: CGSize = .zero
    private var reflowing = false
    var onPosition: ((Int, Int, CGFloat) -> Void)?

    init(_ document: PDFDocument, layout: Configuration.PreviewLayout) {
        presentation = layout
        super.init(frame: .zero)
        displayMode = layout == .paged ? .singlePage : .singlePageContinuous
        displayDirection = .vertical
        displaysPageBreaks = false
        autoScales = false
        minScaleFactor = 0.0001
        maxScaleFactor = 64
        self.document = document
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: self)
        setAccessibilityLabel(tr("PDF プレビュー", "PDF Preview"))
    }

    required init?(coder: NSCoder) { nil }

    func replaceDocument(_ updated: PDFDocument) {
        let index = document.flatMap { old in currentPage.map { old.index(for: $0) } } ?? 0
        document = updated
        if updated.pageCount > 0, let page = updated.page(at: min(index, updated.pageCount - 1)) { go(to: page) }
        updateFit()
    }

    override func layout() {
        super.layout()
        if viewport != bounds.size {
            viewport = bounds.size
            updateFit()
        }
    }

    func handle(_ action: PreviewAction) -> Bool {
        guard let document, document.pageCount > 0 else { return false }
        if let factor = PreviewNavigation.zoom(magnificationFromFit, action: action) {
            magnificationFromFit = factor
            updateFit()
        } else if let step = PreviewNavigation.step(for: action, layout: presentation) {
            let current = currentPage.map { document.index(for: $0) } ?? 0
            if let page = document.page(at: min(max(current + step, 0), document.pageCount - 1)) {
                go(to: page)
            }
        } else { return false }
        return true
    }

    @objc private func pageChanged() {
        if presentation == .paged { updateFit() }
        reportPosition()
    }

    func reportPosition() {
        guard let document, let currentPage else { return }
        onPosition?(document.index(for: currentPage) + 1, document.pageCount, magnificationFromFit)
    }

    private func updateFit() {
        guard let document, viewport.width > 1, viewport.height > 1 else { return }
        let pages = presentation == .paged ? [currentPage ?? document.page(at: 0)].compactMap { $0 }
            : (0..<document.pageCount).compactMap { document.page(at: $0) }
        let size = pages.reduce(CGSize.zero) { size, page in
            let box = page.bounds(for: displayBox).size
            return CGSize(width: max(size.width, box.width), height: max(size.height, box.height))
        }
        if size != .zero { scaleFactor = PreviewNavigation.fit(size, in: viewport) * magnificationFromFit }
        reportPosition()
    }
}
