import AppKit

@MainActor
final class FileSharingPicker: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let picker: NSSharingServicePicker
    private var completion: CheckedContinuation<Void, Error>?
    private var choosing = false

    init(urls: [URL]) {
        picker = NSSharingServicePicker(items: urls)
        super.init()
        picker.delegate = self
    }

    func show(atSelectionIn table: NSTableView) async throws {
        let visible = table.visibleRect
        let row = table.selectedRow
        let selection = row >= 0 ? table.rect(ofRow: row).intersection(visible) : .zero
        let anchor = selection.isEmpty ? NSRect(x: visible.midX, y: visible.midY, width: 1, height: 1) : selection
        // Both AppKit delegates are weak. Keep the session alive until sharing ends.
        defer { withExtendedLifetime(self) {} }
        try await withCheckedThrowingContinuation { result in
            completion = result
            choosing = true
            picker.show(relativeTo: anchor, of: table, preferredEdge: .maxY)
        }
    }

    func dismiss() {
        guard choosing else { return }
        choosing = false
        picker.close()
        // AppKit can close a picker programmatically without sending didChoose(nil).
        finish(.success(()))
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, delegateFor sharingService: NSSharingService) -> NSSharingServiceDelegate? {
        self
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        choosing = false
        if service == nil { finish(.success(())) }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        finish(.success(()))
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<Void, Error>) {
        completion?.resume(with: result)
        completion = nil
    }
}
