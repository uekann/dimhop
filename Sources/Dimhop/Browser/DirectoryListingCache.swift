import Foundation

@MainActor
final class DirectoryListingCache {
    struct Key: Hashable {
        let directory: URL
        let query: String
        let hidden: Bool
    }

    private var listings: [Key: (items: [BrowserItem], sequence: UInt64)] = [:]
    private var sequence: UInt64 = 0

    func items(for key: Key) -> [BrowserItem]? { listings[key]?.items }

    func store(_ rows: [BrowserItem], for key: Key) {
        sequence += 1
        listings[key] = (rows, sequence)
        if listings.count > 96, let oldest = listings.min(by: { $0.value.sequence < $1.value.sequence })?.key {
            listings[oldest] = nil
        }
    }

    func invalidate(_ folders: Set<URL>) { listings = listings.filter { !folders.contains($0.key.directory) } }
    func clear() { listings.removeAll() }
}
