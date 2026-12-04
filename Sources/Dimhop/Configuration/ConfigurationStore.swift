import TOMLDecoder
import AppKit

@MainActor
final class ConfigurationStore: ObservableObject {
    @Published private(set) var value = Configuration()
    @Published private(set) var issue: String?
    private var previous: Data?
    private let file: URL

    init(file: URL = .dimhopConfig) {
        self.file = file
        reload()
    }

    private static func template() throws -> Data {
        guard let template = Bundle.dimhopResources.url(forResource: "config", withExtension: "toml") else {
            throw DimhopError("config.toml template is missing.")
        }
        return try Data(contentsOf: template)
    }

    func ensureFile() throws {
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.template().write(to: file, options: .withoutOverwriting)
    }

    func openReference() {
        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "dimhop Configuration")
            let file = folder.appending(path: "dimhop defaults.toml")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Self.template().write(to: file, options: .atomic)
            NSWorkspace.shared.open(file)
        } catch {
            issue = error.localizedDescription
        }
    }

    func reload() {
        do {
            try ensureFile()
            let data = try Data(contentsOf: file)
            guard data != previous else { return }
            let decoded = try Configuration.decode(data)
            previous = data
            if decoded != value { value = decoded }
            issue = nil
        } catch {
            previous = nil
            if issue != error.localizedDescription { issue = error.localizedDescription }
        }
    }

    func setAppIcon(_ icon: AppIcon) throws {
        try ensureFile()
        let original = try Data(contentsOf: file)
        let installed = try Configuration.decode(original)
        guard installed.appIcon != icon else { reload(); return }

        let source = String(decoding: original, as: UTF8.self)
        let literal = "\"" + icon.rawValue + "\""
        var expected = installed
        expected.app_icon = icon
        let updated = try Self.settingAppIcon(literal, in: source, expecting: expected,
                                             replacing: installed.app_icon != nil)
        _ = try Configuration.decode(updated)
        guard try Data(contentsOf: file) == original else {
            throw DimhopError(tr("設定が別のアプリから変更されました。再読み込みしてください。",
                                 "The configuration changed in another app. Reload and try again."))
        }
        try updated.write(to: file, options: .atomic)
        reload()
    }

    private static func settingAppIcon(_ literal: String, in source: String,
                                       expecting expected: Configuration, replacing: Bool) throws -> Data {
        if !replacing {
            let newline = source.contains("\r\n") ? "\r\n" : "\n"
            return Data(("app_icon = " + literal + newline + source).utf8)
        }

        // Match string assignments, then let the TOML decoder distinguish the top-level
        // setting from occurrences inside comments, multiline strings, or other tables.
        let pattern = #"""
        (?m)^[\t\x20]*
        ([A-Za-z0-9_-]+|"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*')
        [\t\x20]*=[\t\x20]*
        ("{3}(?s:.*?)"{3}|'{3}(?s:.*?)'{3}|"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*')
        (?=[\t\x20]*(?:\x23|$))
        """#
        let assignments = try NSRegularExpression(pattern: pattern, options: .allowCommentsAndWhitespace)
        let decoder = TOMLDecoder()
        for match in assignments.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let key = Range(match.range(at: 1), in: source),
                  let value = Range(match.range(at: 2), in: source),
                  (try? decoder.decode(Configuration.self, from: "\(source[key]) = \(literal)"))?.app_icon
                    == expected.app_icon else { continue }
            let updated = Data(source.replacingCharacters(in: value, with: literal).utf8)
            if (try? decoder.decode(Configuration.self, from: updated)) == expected { return updated }
        }
        throw DimhopError(tr("app_icon を更新できませんでした。TOML ファイルから変更してください。",
                             "Could not update app_icon. Edit it in the TOML file."))
    }

    func open() {
        do {
            try ensureFile()
            NSWorkspace.shared.open(file)
        } catch {
            issue = error.localizedDescription
        }
    }
}
