import Foundation

package struct FileStamp: Codable, Equatable, Sendable {
    package let size: Int64
    package let date: Date
    package var isDirectory: Bool?
    package init(size: Int64, date: Date, isDirectory: Bool? = nil) {
        self.size = size
        self.date = date
        self.isDirectory = isDirectory
    }

    package static let folder = FileStamp(size: 0, date: .distantPast, isDirectory: true)

    package func matchesCopy(of other: Self) -> Bool {
        size == other.size && abs(date.timeIntervalSince(other.date)) <= 1
    }
}
