import AppKit
import UniformTypeIdentifiers

enum FileOpening: Hashable {
    case preview, editor, extract, system
    case application(URL)

    static func internalHandler(for url: URL) -> Self? {
        let ext = url.pathExtension.lowercased()
        if Archive.supports(url) { return .extract }
        if MediaSelection.Kind(url) != nil { return .preview }
        let textExtensions: Set<String> = ["toml", "json", "jsonc", "yaml", "yml", "ini", "conf", "env", "log", "md", "sh", "rs", "go", "py", "ts", "tsx", "jsx", "rb"]
        let textNames: Set<String> = [".editorconfig", ".gitignore", ".gitattributes", ".vimrc", ".zshrc",
                                      ".bashrc", ".profile", ".env", "makefile", "dockerfile"]
        let type = UTType(filenameExtension: ext)
        if textExtensions.contains(ext) || textNames.contains(url.lastPathComponent.lowercased()) ||
            type?.conforms(to: .text) == true || type?.conforms(to: .sourceCode) == true {
            return .editor
        }
        return nil
    }

    var title: String {
        switch self {
        case .preview: return tr("dimhop のプレビュー", "dimhop Preview")
        case .editor: return tr("dimhop の内蔵エディタ", "dimhop Editor")
        case .extract: return Action.extract.title
        case .system: return tr("macOS の既定アプリ", "macOS Default")
        case .application(let app):
            let name = FileManager.default.displayName(atPath: app.path)
            return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        }
    }
}

@MainActor
struct FileOpeningPreferences {
    private struct Choice: Codable {
        var kind: String
        var appPath: String? = nil
        var bundleID: String? = nil
    }

    private let defaults: UserDefaults
    private let key = "FileOpeningPreferences"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func typeKey(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty { return "." + ext }
        return url.lastPathComponent.lowercased()
    }

    private var choices: [String: Choice] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? [:]
    }

    func handler(for url: URL) -> FileOpening {
        if let choice = choices[Self.typeKey(url)] {
            if choice.kind == "system" { return .system }
            if choice.kind == "application", let path = choice.appPath {
                let app = choice.bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                    ?? URL(fileURLWithPath: path)
                return .application(app)
            }
        }
        return FileOpening.internalHandler(for: url) ?? .system
    }

    func set(_ handler: FileOpening, for url: URL) {
        var next = choices
        let type = Self.typeKey(url)
        switch handler {
        case .editor, .preview, .extract: next[type] = nil
        case .system: next[type] = Choice(kind: "system")
        case .application(let app):
            next[type] = Choice(kind: "application", appPath: app.path, bundleID: Bundle(url: app)?.bundleIdentifier)
        }
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: key) }
    }
}

@MainActor
final class FileOpeningPicker: NSPopUpButton {
    private let file: URL
    private let preferences: FileOpeningPreferences
    private var options: [FileOpening] = []

    init(file: URL, preferences: FileOpeningPreferences) {
        self.file = file
        self.preferences = preferences
        super.init(frame: .zero, pullsDown: false)
        target = self
        action = #selector(selectApplication)
        setAccessibilityLabel(tr("この形式を開くアプリ", "Application for This File Type"))
        reload()
    }

    required init?(coder: NSCoder) { nil }

    private func reload() {
        let current = preferences.handler(for: file)
        options = [FileOpening.internalHandler(for: file), .system].compactMap { $0 }
        let workspace = NSWorkspace.shared
        var apps = Set(workspace.urlsForApplications(toOpen: file).map(\.standardizedFileURL))
        if let app = workspace.urlForApplication(toOpen: file) { apps.insert(app.standardizedFileURL) }
        if case .application(let app) = current { apps.insert(app.standardizedFileURL) }
        options += apps.map(FileOpening.application).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        removeAllItems()
        addItems(withTitles: options.map(\.title) + [tr("その他のアプリケーション…", "Other Application…")])
        if let index = options.firstIndex(of: current.standardized) { selectItem(at: index) }
    }

    @objc private func selectApplication() {
        if options.indices.contains(indexOfSelectedItem) {
            preferences.set(options[indexOfSelectedItem], for: file)
        } else if let window {
            OpenWithController.chooseApplication(attachedTo: window, prompt: tr("選択", "Choose")) { [weak self] app in
                guard let self else { return }
                if let app { preferences.set(.application(app), for: file) }
                reload()
            }
        }
    }
}

private extension FileOpening {
    var standardized: Self {
        if case .application(let url) = self { return .application(url.standardizedFileURL) }
        return self
    }
}
