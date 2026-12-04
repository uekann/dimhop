import Foundation

package struct BrowserNavigation {
    package private(set) var history: [URL]
    package private(set) var index = 0
    package var selection = Set<String>()
    package var search = ""

    package init(_ url: URL) { history = [url] }
    package var directory: URL { history[index] }

    package mutating func visit(_ directory: URL) {
        if self.directory != directory {
            history = Array(history.prefix(index + 1)) + [directory]
            index += 1
        }
        search = ""
        selection = []
    }

    package mutating func moveHistory(_ offset: Int) {
        guard history.indices.contains(index + offset) else { return }
        index += offset
        search = ""
        selection = []
    }
}
