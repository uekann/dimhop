import AppKit

struct EditorDocument {
    let url: URL
    let text: String
    private let encoding: String.Encoding
    private let prefix: Data
    private var original: Data

    init(file: URL) throws {
        url = file
        let bytes = try Data(contentsOf: file)
        original = bytes
        let formats: [(Data, String.Encoding)] = [(Data([0xef, 0xbb, 0xbf]), .utf8),
            (Data([0xff, 0xfe]), .utf16LittleEndian), (Data([0xfe, 0xff]), .utf16BigEndian)]
        (prefix, encoding) = formats.first { bytes.starts(with: $0.0) } ?? (Data(), .utf8)
        guard let decoded = String(data: original.dropFirst(prefix.count), encoding: encoding), !decoded.contains("\0") else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        text = decoded
    }

    mutating func save(_ string: String) throws {
        guard let data = string.data(using: encoding) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        let updated = prefix + data
        let baseline = original
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            do {
                guard try Data(contentsOf: target) == baseline else {
                    throw DimhopError(tr("開いた後にファイルが変更されました。編集内容をコピーしてから開き直してください。",
                                         "This file changed since it was opened. Copy your edits before reopening it."))
                }
                try updated.write(to: target, options: .atomic)
            } catch { writeError = error }
        }
        if let error = writeError ?? coordinationError { throw error }
        original = updated
    }
}

@MainActor
final class PlainTextEditor: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
    private final class Viewport: NSScrollView {
        override func tile() {
            super.tile()
            guard let text = documentView as? NSTextView else { return }
            let size = contentView.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let minimum = NSSize(width: 0, height: size.height)
            if text.minSize != minimum { text.minSize = minimum }
            if text.frame.width != size.width || text.frame.height < size.height {
                text.setFrameSize(NSSize(width: size.width, height: max(text.frame.height, size.height)))
            }
        }
    }

    let scroll: NSScrollView
    let textView: NSTextView
    private var document: EditorDocument
    private var savedText: String
    private var patterns: [(NSRegularExpression, NSColor)]
    var onEdited: ((Bool) -> Void)?
    var onSave: (() -> Void)?
    var dirty: Bool { !savedText.utf8.elementsEqual(textView.string.utf8) }

    init(document: EditorDocument, settings: Configuration.Editor?, viewportSize: NSSize = .zero) {
        let frame = NSRect(origin: .zero, size: viewportSize)
        scroll = Viewport(frame: frame)
        textView = NSTextView(frame: frame)
        self.document = document
        savedText = document.text
        patterns = Self.colors(for: document.url.pathExtension.lowercased())
        super.init()
        // The workspace already lays out the toolbar, tab strip and editor header.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = .init()
        let size = CGFloat(settings?.font_size ?? 13)
        textView.isRichText = false
        textView.font = settings?.font_name.flatMap { NSFont(name: $0, size: size) } ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = .init(width: 12, height: 10)
        textView.usesFindPanel = true
        textView.delegate = self
        textView.setAccessibilityLabel(document.url.lastPathComponent)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = textView
        textView.string = document.text
        textView.textStorage?.delegate = self
        highlight(NSRange(location: 0, length: (document.text as NSString).length))
    }

    func textDidChange(_ notification: Notification) { onEdited?(dirty) }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        if editedMask.contains(.editedCharacters) { highlight((textStorage.string as NSString).paragraphRange(for: editedRange)) }
    }

    private func highlight(_ range: NSRange) {
        guard let manager = textView.layoutManager, !patterns.isEmpty else { return }
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        for (pattern, color) in patterns {
            pattern.enumerateMatches(in: textView.string, range: range) { match, _, _ in
                if let match { manager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: match.range) }
            }
        }
    }

    private static func colors(for ext: String) -> [(NSRegularExpression, NSColor)] {
        let rules: [(String, NSColor)]
        switch ext {
        case "md", "markdown":
            rules = [(#"^\s*#{1,6}\s.*$"#, .systemBlue), (#"\x60[^\x60\n]+\x60"#, .systemGreen),
                     (#"\[[^\]\n]+\]\([^\)\n]+\)"#, .systemPurple)]
        case "json", "jsonc", "toml", "yaml", "yml", "swift", "rs", "py", "js", "jsx", "ts", "tsx", "go", "c", "h", "cpp", "java", "rb", "sh":
            rules = [(#"\b(true|false|null|nil|None|True|False|let|var|const|fn|func|def|class|struct|return|if|else|for|while|import|use|async|await|pub|enum|match|interface|function|package|type)\b"#, .systemPurple),
                     (#"\b\d+(?:\.\d+)?\b"#, .systemOrange),
                     (#"^\s*(?:\[[^\]\n]+\]|[\w.-]+(?=\s*=))"#, .systemBlue),
                     (#""(?:\\.|[^"\\\n])*"|'[^'\n]*'"#, .systemGreen),
                     (#""(?:\\.|[^"\\\n])*"(?=\s*:)"#, .systemBlue),
                     (#"^\s*(?://|#).*$"#, .secondaryLabelColor)]
        default: rules = []
        }
        return rules.compactMap { pattern, color in
            (try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines)).map { ($0, color) }
        }
    }

    func save() throws {
        guard dirty else { return }
        try document.save(textView.string)
        savedText = textView.string
        onEdited?(false)
        onSave?()
    }

    @discardableResult func savePresentingError() -> Bool {
        do { try save(); return true }
        catch { NSAlert(error: error).runModal(); return false }
    }

    func canClose() -> Bool {
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = tr("「\(document.url.lastPathComponent)」の変更を保存しますか？", "Save changes to \(document.url.lastPathComponent)?")
        alert.addButton(withTitle: tr("保存", "Save"))
        alert.addButton(withTitle: tr("キャンセル", "Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: tr("保存せずに閉じる", "Discard Changes"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return savePresentingError()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }
}
