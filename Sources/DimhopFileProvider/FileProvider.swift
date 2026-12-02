import FileProvider
import ProviderBridge
import UniformTypeIdentifiers

final class ProviderItem: NSObject, NSFileProviderItem {
    let entry: ProviderBridge.Entry
    init(_ entry: ProviderBridge.Entry) { self.entry = entry }

    var itemIdentifier: NSFileProviderItemIdentifier { .init(wire: entry.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .init(wire: entry.parent) }
    var filename: String { entry.name }
    var contentType: UTType { entry.directory ? .folder : (UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data) }
    var documentSize: NSNumber? { entry.directory ? nil : NSNumber(value: entry.size) }
    var contentModificationDate: Date? { entry.directory ? nil : entry.modified }
    var itemVersion: NSFileProviderItemVersion {
        .init(contentVersion: entry.contentVersion, metadataVersion: entry.metadataVersion)
    }
    var capabilities: NSFileProviderItemCapabilities {
        if itemIdentifier == .rootContainer { return [.allowsContentEnumerating, .allowsAddingSubItems] }
        var caps: NSFileProviderItemCapabilities = [.allowsRenaming, .allowsReparenting, .allowsDeleting]
        caps.formUnion(entry.directory ? [.allowsContentEnumerating, .allowsAddingSubItems] : [.allowsReading, .allowsWriting])
        return caps
    }
}

@objc(DimhopFileProviderExtension)
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderServicing {
    private let client: ProviderClient
    required init(domain: NSFileProviderDomain) { client = ProviderClient(domain: domain, channel: ProviderChannel(domainID: domain.identifier.rawValue)); super.init() }
    func invalidate() { client.invalidate(); client.channel.close() }

    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        completionHandler(itemIdentifier == .rootContainer ? [client.channel] : [], nil)
        return Progress(totalUnitCount: 0)
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        ProviderEnumerator(client: ProviderClient(domain: client.domain, channel: client.channel), container: containerItemIdentifier)
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        if identifier == .rootContainer {
            let root = ProviderBridge.Entry(id: ProviderBridge.rootID, parent: ProviderBridge.rootID, name: client.domain.displayName,
                                            directory: true, size: 0, modified: .distantPast)
            completionHandler(ProviderItem(root), nil)
            return Progress(totalUnitCount: 0)
        }
        return client.run({
            try await self.item(.init(.item, domain: self.client.id, id: identifier.wire))
        }) { result in
            switch result { case .success(let item): completionHandler(item, nil); case .failure(let e): completionHandler(nil, e) }
        }
    }

    private func item(_ request: ProviderBridge.Request, input: URL? = nil, output: URL? = nil) async throws -> ProviderItem {
        guard let entry = try await client.send(request, input: input, output: output).entries.first else { throw ProviderBridge.Failure.missing }
        return ProviderItem(entry)
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        client.run({
            guard let manager = NSFileProviderManager(for: self.client.domain) else { throw ProviderBridge.Failure.unavailable }
            let output = try manager.temporaryDirectoryURL().appending(path: UUID().uuidString)
            do {
                let item = try await self.item(.init(.fetch, domain: self.client.id, id: itemIdentifier.wire,
                                                     version: requestedVersion?.contentVersion), output: output)
                return (output, item)
            } catch { try? FileManager.default.removeItem(at: output); throw error }
        }) { result in
            switch result { case .success(let value): completionHandler(value.0, value.1, nil); case .failure(let e): completionHandler(nil, nil, e) }
        }
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let message = ProviderBridge.Request(.create, domain: client.id, id: "", parent: itemTemplate.parentItemIdentifier.wire,
                                             name: itemTemplate.filename, directory: itemTemplate.contentType == .folder, hasContents: url != nil)
        return client.run({ try await self.item(message, input: url) }) { result in
            switch result { case .success(let item): completionHandler(item, [], false, nil); case .failure(let e): completionHandler(nil, [], false, e) }
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let message = ProviderBridge.Request(.modify, domain: client.id, id: item.itemIdentifier.wire,
            parent: changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier.wire : nil,
            name: changedFields.contains(.filename) ? item.filename : nil, directory: item.contentType == .folder,
            version: version.contentVersion, hasContents: newContents != nil)
        return client.run({ try await self.item(message, input: newContents) }) { result in
            switch result { case .success(let item): completionHandler(item, [], false, nil); case .failure(let e): completionHandler(nil, [], false, e) }
        }
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions,
                    request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        let message = ProviderBridge.Request(.delete, domain: client.id, id: identifier.wire, version: version.contentVersion)
        return client.run({ _ = try await self.client.send(message) }) { result in
            switch result { case .success: completionHandler(nil); case .failure(let error): completionHandler(error) }
        }
    }
}
