import Foundation

struct BrowserSort: Equatable {
    enum Column: String, CaseIterable {
        case name, modified, size, kind, added, created

        var defaultAscending: Bool {
            switch self {
            case .modified, .added, .created: return false
            default: return true
            }
        }

        var title: String {
            switch self {
            case .name: return tr("名前", "Name")
            case .modified: return tr("変更日", "Date Modified")
            case .size: return tr("サイズ", "Size")
            case .kind: return tr("種類", "Kind")
            case .added: return tr("追加日", "Date Added")
            case .created: return tr("作成日", "Date Created")
            }
        }
    }

    var column: Column = .name
    var ascending = true

    static func parse(_ argument: String) -> Self? {
        var words = argument.lowercased().split(whereSeparator: \.isWhitespace)
        let order: Bool?
        switch words.last {
        case "asc": words.removeLast(); order = true
        case "desc": words.removeLast(); order = false
        default: order = nil
        }

        let column: Column
        switch words.map(String.init).joined(separator: " ") {
        case "name": column = .name
        case "size": column = .size
        case "type", "kind": column = .kind
        case "date", "date add", "date added", "added": column = .added
        case "date modify", "date modified", "modified", "mtime": column = .modified
        case "date create", "date created", "created": column = .created
        default: return nil
        }
        return Self(column: column, ascending: order ?? column.defaultAscending)
    }

    func precedes(_ lhs: BrowserItem, _ rhs: BrowserItem) -> Bool {
        if lhs.directory != rhs.directory { return lhs.directory }
        let result: ComparisonResult
        switch column {
        case .name: result = lhs.name.localizedStandardCompare(rhs.name)
        case .kind: result = lhs.typeLabel.localizedStandardCompare(rhs.typeLabel)
        case .size: return compare(lhs.size, rhs.size, names: (lhs, rhs))
        case .modified: return compare(lhs.modified, rhs.modified, names: (lhs, rhs))
        case .added: return compare(lhs.added, rhs.added, names: (lhs, rhs))
        case .created: return compare(lhs.created, rhs.created, names: (lhs, rhs))
        }
        if result == .orderedSame { return byName(lhs, rhs) }
        return ascending ? result == .orderedAscending : result == .orderedDescending
    }

    private func compare<T: Comparable>(_ lhs: T?, _ rhs: T?, names: (BrowserItem, BrowserItem)) -> Bool {
        switch (lhs, rhs) {
        case (let a?, let b?) where a != b: return ascending ? a < b : a > b
        case (_?, nil): return true
        case (nil, _?): return false
        default: return byName(names.0, names.1)
        }
    }

    private func byName(_ lhs: BrowserItem, _ rhs: BrowserItem) -> Bool {
        let result = lhs.name.localizedStandardCompare(rhs.name)
        return result == .orderedSame ? lhs.id < rhs.id : result == .orderedAscending
    }
}
