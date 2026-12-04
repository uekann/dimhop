import Foundation

/// TOML is organized by action. Resolve conflicts once when loading, before handling keyboard events.
struct KeyBindings<Command: RawRepresentable & Hashable>: Decodable, Equatable where Command.RawValue == String {
    let byKey: [String: Command]
    let byAction: [Command: [String]]

    init(from decoder: Decoder) throws {
        let table = try decoder.container(keyedBy: Name.self)
        var keys: [String: Command] = [:]
        var actions: [Command: [String]] = [:]
        for name in table.allKeys.sorted(by: { $0.stringValue < $1.stringValue }) {
            guard let command = Command(rawValue: name.stringValue) else {
                throw DecodingError.dataCorruptedError(forKey: name, in: table, debugDescription: "Unknown action · " + name.stringValue)
            }
            let values: [String]
            if let key = try? table.decode(String.self, forKey: name) { values = [key] }
            else { values = try table.decode([String].self, forKey: name) }
            for key in values {
                guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, keys[key] == nil else {
                    throw DecodingError.dataCorruptedError(forKey: name, in: table, debugDescription: "Empty or duplicate key · " + key)
                }
                keys[key] = command
            }
            actions[command] = values
        }
        byKey = keys
        byAction = actions
    }

    private struct Name: CodingKey {
        let stringValue: String
        init(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }
}

enum PreviewAction: String {
    case up, down, left, right, fit, fullscreen, close
    case zoomIn = "zoom_in", zoomOut = "zoom_out", playPause = "play_pause"

    var title: String {
        switch self {
        case .up: return tr("前のページ・上へ", "Previous page or up")
        case .down: return tr("次のページ・下へ", "Next page or down")
        case .left: return tr("前のページ・10秒戻る", "Previous page or back 10 seconds")
        case .right: return tr("次のページ・10秒進む", "Next page or forward 10 seconds")
        case .fit: return tr("表示領域に合わせる", "Fit to view")
        case .fullscreen: return tr("全画面を切り替える", "Toggle full screen")
        case .close: return tr("プレビュー・全画面を閉じる", "Close preview or leave full screen")
        case .zoomIn: return tr("拡大", "Zoom in")
        case .zoomOut: return tr("縮小", "Zoom out")
        case .playPause: return tr("再生・一時停止", "Play or pause")
        }
    }
}

enum PickerAction: String {
    case up, down, accept, cancel, chooseNumber = "choose_number"

    var title: String {
        switch self {
        case .up: return tr("前の候補", "Previous choice")
        case .down: return tr("次の候補", "Next choice")
        case .accept: return tr("確定", "Choose")
        case .cancel: return tr("取り消し", "Cancel")
        case .chooseNumber: return tr("番号で選ぶ", "Choose by number")
        }
    }
}
