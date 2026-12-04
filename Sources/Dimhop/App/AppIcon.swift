import AppKit

struct AppIcon: Decodable, Equatable {
    enum Palette: String, CaseIterable {
        case amber, sage, blueGray = "blue-gray", rose

        var title: String {
            switch self {
            case .amber: return tr("琥珀", "Amber")
            case .sage: return tr("セージ", "Sage")
            case .blueGray: return tr("ブルーグレー", "Blue Gray")
            case .rose: return tr("くすみローズ", "Dusty Rose")
            }
        }
    }

    enum Background: String, CaseIterable {
        case black, white

        var title: String {
            switch self {
            case .black: return tr("黒", "Black")
            case .white: return tr("白", "White")
            }
        }
    }

    static let standard = Self(palette: .amber, background: .black)

    var palette: Palette
    var background: Background
    var rawValue: String { palette.rawValue + "-" + background.rawValue }

    var image: NSImage? {
        Bundle.dimhopResources.url(forResource: "app-icon-" + rawValue, withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
    }

    init(palette: Palette, background: Background) {
        self.palette = palette
        self.background = background
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let separator = value.lastIndex(of: "-"),
              let palette = Palette(rawValue: String(value[..<separator])),
              let background = Background(rawValue: String(value[value.index(after: separator)...])) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: tr(
                "app_icon は色（amber、sage、blue-gray、rose）と背景（black、white）を - でつなぎます。",
                "Use a color (amber, sage, blue-gray, rose) and a background (black, white) joined by a hyphen for app_icon."
            ))
        }
        self.init(palette: palette, background: background)
    }
}
