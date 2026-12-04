import AppKit
import SwiftUI

// Use the property wrapper with Command Line Tools that omit the State macro plug-in.
typealias ViewState<Value> = SwiftUI.State<Value>

enum KeyMonitor {
    private static let modifiers: [(NSEvent.ModifierFlags, String, String)] = [
        (.command, "Cmd", "⌘"), (.control, "Ctrl", "⌃"), (.option, "Option", "⌥"), (.shift, "Shift", "⇧")
    ]

    private static let special: [UInt16: String] = [
        36: "Return", 76: "Return", 48: "Tab", 49: "Space", 51: "Delete", 53: "Escape",
        117: "ForwardDelete", 120: "F2", 115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
        123: "Left", 124: "Right", 125: "Down", 126: "Up"
    ]

    static func name(_ event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let fixedKey = special[event.keyCode]
        if fixedKey == nil, flags == .control,
           event.characters == "\u{1b}" || event.charactersIgnoringModifiers == "[" {
            return "Ctrl+["
        }
        if fixedKey == nil && flags.subtracting(.shift).isEmpty {
            return event.characters?.count == 1 ? event.characters : nil
        }
        guard let key = fixedKey ?? event.characters(byApplyingModifiers: [])?.uppercased(),
              key.count == 1 || fixedKey != nil else { return nil }
        return (modifiers.filter { flags.contains($0.0) }.map(\.1) + [key]).joined(separator: "+")
    }

    static func sequence(_ first: String, _ second: String, in keys: Set<String>) -> String? {
        let spaced = first + " " + second
        if keys.contains(spaced) { return spaced }
        let compact = first + second
        return first.count == 1 && second.count == 1 && keys.contains(compact) ? compact : nil
    }

    static func isPrefix(_ key: String, in keys: Set<String>) -> Bool {
        keys.contains { $0.hasPrefix(key + " ") || (key.count == 1 && $0.count == 2 && $0.hasPrefix(key)) }
    }

    static func equivalent(for name: String) -> (String, NSEvent.ModifierFlags)? {
        guard !name.contains(" "), let separator = name.lastIndex(of: "+") else { return nil }
        let flags = name[..<separator].split(separator: "+")
        guard flags.contains("Cmd") || flags.contains("Ctrl") else { return nil }
        let key = String(name[name.index(after: separator)...])
        let equivalents = ["Return": "\r", "Tab": "\t", "Space": " ", "Delete": "\u{8}",
                           "ForwardDelete": "\u{f728}", "Up": "\u{f700}", "Down": "\u{f701}",
                           "Left": "\u{f702}", "Right": "\u{f703}", "F2": "\u{f705}"]
        guard let character = equivalents[key] ?? (key.count == 1 ? key.lowercased() : nil) else { return nil }
        let mask = modifiers.reduce(into: NSEvent.ModifierFlags()) { result, entry in
            if flags.contains(Substring(entry.1)) { result.insert(entry.0) }
        }
        return (character, mask)
    }

    static func display(_ key: String) -> String {
        var value = key
        for (_, name, symbol) in modifiers {
            value = value.replacingOccurrences(of: name + "+", with: symbol)
        }
        return value
    }

    static func isSingleStroke(_ name: String) -> Bool {
        var key = name[...]
        for (_, modifier, _) in modifiers where key.hasPrefix(modifier + "+") {
            key = key.dropFirst(modifier.count + 1)
        }
        return key.count == 1 || special.values.contains(String(key))
    }
}
