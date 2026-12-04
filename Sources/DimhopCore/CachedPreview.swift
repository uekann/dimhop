import Foundation

@MainActor
package protocol PreviewFileAccess: AnyObject {
    associatedtype Revision: Equatable
    func cachedRevision(at file: URL) -> Revision?
    func refreshPreview(at file: URL) async throws -> URL
}

/// Only read-only views may keep presenting the old revision while the backing file is checked.
@MainActor
package struct CachedPreview<Access: PreviewFileAccess> {
    package let file: URL
    private let revision: Access.Revision
    private let access: Access

    package init?(_ file: URL, access: Access) {
        guard let revision = access.cachedRevision(at: file) else { return nil }
        self.file = file
        self.revision = revision
        self.access = access
    }

    package func updatedFile() async throws -> URL? {
        try Task.checkCancellation()
        let current = try await access.refreshPreview(at: file)
        try Task.checkCancellation()
        guard let now = access.cachedRevision(at: current), now != revision else { return nil }
        return current
    }

    package func present(_ display: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        var displayed = false
        do {
            try await display(file)
            displayed = true
        } catch {
            try Task.checkCancellation()
        }
        do {
            if let updated = try await updatedFile() {
                try await display(updated)
            } else if !displayed {
                try await display(file)
            }
        } catch {
            try Task.checkCancellation()
            if !displayed { throw error }
        }
    }
}
