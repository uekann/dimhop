import AppKit
import CoreText
import SwiftTerm

@MainActor
final class EditorSession: NSObject, @preconcurrency LocalProcessTerminalViewDelegate {
    let terminal: LocalProcessTerminalView
    var onExit: (() -> Void)?
    private let executable: URL
    private let arguments: [String]
    private static let symbolFontName: String = {
        let name = "PowerlineExtraSymbols"
        if let file = Bundle.dimhopResources.url(forResource: name, withExtension: "otf") {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
        return name
    }()

    init(settings: Configuration.Editor?) throws {
        let name = settings?.command ?? "vim"
        executable = try Executable.locate(name, configured: name.contains("/") ? name : nil)
        arguments = settings?.args ?? []
        let size = CGFloat(settings?.font_size ?? 13)
        let choices = [settings?.font_name, "UDEV Gothic NF", "PlemolJP Console NF", "JetBrainsMono Nerd Font Mono",
                       "MesloLGS NF", "Hack Nerd Font Mono"].compactMap { $0 }
        let font = choices.lazy.compactMap { NSFont(name: $0, size: size) }.first
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        let fallbacks = ["SymbolsNerdFontMono-Regular", Self.symbolFontName, "HiraginoSans-W3"]
            .compactMap { NSFont(name: $0, size: size) }
        let descriptor = font.fontDescriptor.addingAttributes([
            NSFontDescriptor.AttributeName(rawValue: kCTFontCascadeListAttribute as String):
                fallbacks.map { CTFontDescriptorCreateWithNameAndSize($0.fontName as CFString, size) }
        ])
        terminal = LocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400),
                                            font: NSFont(descriptor: descriptor, size: size) ?? font,
                                            options: .default)
        super.init()
        terminal.processDelegate = self
        terminal.setAccessibilityLabel(tr("内蔵エディタ", "Built-in Editor"))
    }

    func start(_ file: URL) {
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        terminal.startProcess(executable: executable.path, args: arguments + [file.path],
                              environment: environment.map { "\($0.key)=\($0.value)" },
                              currentDirectory: file.deletingLastPathComponent().path)
    }

    func stop() {
        terminal.processDelegate = nil
        terminal.terminate()
    }

    func processTerminated(source: SwiftTerm.TerminalView, exitCode: Int32?) {
        // Close on the next turn, after SwiftTerm has finished delivering the event.
        Task { @MainActor [weak self] in self?.onExit?() }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
}
