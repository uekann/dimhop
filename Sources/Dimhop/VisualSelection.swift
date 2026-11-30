struct VisualSelection: Equatable {
    enum Mode: Equatable {
        case range(anchor: String)
        case marks
    }

    var cursor: String
    var mode: Mode

    init(at item: String) {
        cursor = item
        mode = .range(anchor: item)
    }

    var marking: Bool { mode == .marks }

    mutating func move(_ offset: Int, in items: [String], selected: inout Set<String>) {
        guard let current = items.firstIndex(of: cursor) else { return }
        let next = min(max(current + offset, 0), items.count - 1)
        cursor = items[next]
        if case .range(let anchor) = mode, let start = items.firstIndex(of: anchor) {
            selected = Set(items[min(start, next)...max(start, next)])
        }
    }

    mutating func mark(selected: inout Set<String>) {
        switch mode {
        case .range: mode = .marks
        case .marks:
            if !selected.insert(cursor).inserted { selected.remove(cursor) }
        }
    }
}
