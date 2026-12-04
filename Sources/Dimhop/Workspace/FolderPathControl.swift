import AppKit
import UniformTypeIdentifiers

@MainActor
final class FolderPathControl: NSPathControl {
    private var remoteDestinations: [NSPathControlItem: URL] = [:]

    func show(_ directory: URL, in profile: Configuration.Remote?, icons: Bool) {
        remoteDestinations.removeAll()
        // A path opened directly in CloudStorage may arrive before the provider domain is registered.
        let root = profile?.root ?? URL.fileProviderStorage
        let prefix = root.pathComponents
        let components = directory.pathComponents
        guard components.starts(with: prefix) else {
            url = directory
            if !icons {
                let items = pathItems
                for item in items { item.image = nil }
                pathItems = items
            }
            return
        }

        // setURL asks File Provider for metadata synchronously. Its reply needs dimhop's main thread.
        // Build remote items from names and keep their in-app navigation targets separately.
        url = nil
        var folder = root
        func item(_ title: String, image: NSImage?, destination: URL) -> NSPathControlItem {
            let item = NSPathControlItem()
            item.title = title
            item.image = image
            remoteDestinations[item] = destination
            return item
        }

        let rootIcon = icons ? NSImage(systemSymbolName: profile?.symbol ?? "folder", accessibilityDescription: nil) : nil
        let folderIcon = icons ? NSWorkspace.shared.icon(for: .folder) : nil
        var items = [item(profile?.title ?? root.lastPathComponent, image: rootIcon, destination: folder)]
        for name in components.dropFirst(prefix.count) {
            folder.append(component: name, directoryHint: .isDirectory)
            items.append(item(name, image: folderIcon, destination: folder))
        }
        pathItems = items
    }

    func destination(for item: NSPathControlItem) -> URL? {
        remoteDestinations[item] ?? item.url
    }
}
