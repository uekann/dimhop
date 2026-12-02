import Foundation
import Security

@objc(DimhopProviderPeer) public protocol ProviderPeer {
    func attach(withReply reply: @escaping (Bool) -> Void)
}

@objc(DimhopProviderBackend) public protocol ProviderBackend {
    func perform(_ token: UUID, request: Data, input: FileHandle?, output: FileHandle?, withReply reply: @escaping (Data) -> Void)
    func cancel(_ token: UUID)
}

public enum ProviderBridge {
    public static let rootID = "root"
    public static let workingSetID = "working-set"
    public static let service = NSFileProviderServiceName("app.dimhop.browser.backend")

    /// The sandbox can read its own signature even when the containing app lives in a private directory.
    /// The service endpoint is restricted to its containing app by File Provider.
    public static func containingAppRequirement(extensionID: String) throws -> (id: String, requirement: String) {
        guard let suffix = extensionID.lastIndex(of: "."), suffix != extensionID.startIndex,
              extensionID.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 45 }) else {
            throw Failure.unavailable
        }
        let id = String(extensionID[..<suffix])
        var myself: SecCode?
        var signed: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &myself) == errSecSuccess, let myself,
              SecCodeCopyStaticCode(myself, [], &signed) == errSecSuccess, let signed,
              SecCodeCopySigningInformation(signed, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signing = info as? [String: Any] else { throw Failure.unavailable }
        var requirement = "identifier \"\(id)\""
        if let team = signing[kSecCodeInfoTeamIdentifier as String] as? String {
            guard team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { throw Failure.unavailable }
            requirement += " and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
        return (id, requirement)
    }

    public static func requirement(for bundle: URL) throws -> String {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var string: CFString?
        let flags = SecCSFlags()
        guard SecStaticCodeCreateWithPath(bundle as CFURL, flags, &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, flags, &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, flags, &string) == errSecSuccess, let string else { throw Failure.unavailable }
        return string as String
    }

    public enum Failure: String, Codable, Error, Sendable {
        case unavailable, missing, collision, changed, unsupported, expired
    }

    public enum Operation: String, Codable, Sendable { case list, item, fetch, create, modify, delete }

    public struct Request: Codable, Sendable {
        public var domain: String
        public var operation: Operation
        public var id: String
        public var parent: String?
        public var name: String?
        public var directory: Bool?
        public var version: Data?
        public var hasContents: Bool
        public var acknowledgedReset: UUID?

        public init(_ operation: Operation, domain: String, id: String, parent: String? = nil, name: String? = nil,
                    directory: Bool? = nil, version: Data? = nil, hasContents: Bool = false, acknowledgedReset: UUID? = nil) {
            self.operation = operation; self.domain = domain; self.id = id; self.parent = parent
            self.name = name; self.directory = directory; self.version = version; self.hasContents = hasContents
            self.acknowledgedReset = acknowledgedReset
        }
    }

    public struct Entry: Codable, Hashable, Sendable {
        public let id: String
        public var parent: String
        public var name: String
        public var directory: Bool
        public var size: Int64
        public var modified: Date
        public var contentVersion: Data { Data("\(size):\(modified.timeIntervalSinceReferenceDate.bitPattern)".utf8) }
        public var metadataVersion: Data { Data((parent + "/" + name).utf8) }
        public init(id: String, parent: String, name: String, directory: Bool, size: Int64, modified: Date) {
            self.id = id; self.parent = parent; self.name = name; self.directory = directory
            self.size = size; self.modified = modified
        }
    }

    public struct CatalogReset: Codable, Equatable, Sendable {
        public let id: UUID
        public let removed: [String]
        public init(removed: [String]) { id = UUID(); self.removed = removed }
    }

    // The digest identifies a saved snapshot. The optional token records a reset delivered by enumerateChanges.
    public struct EnumerationAnchor {
        public let digest: String
        public let reset: UUID?
        public init(digest: String, reset: UUID?) { self.digest = digest; self.reset = reset }
        public var data: Data { Data((digest + (reset.map { ":" + $0.uuidString } ?? "")).utf8) }

        public init(_ data: Data) throws {
            let parts = String(decoding: data, as: UTF8.self).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let hash = parts.first, hash.utf8.count == 64,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw Failure.expired }
            digest = String(hash)
            if parts.count == 2 {
                guard let id = UUID(uuidString: String(parts[1])) else { throw Failure.expired }
                reset = id
            } else { reset = nil }
        }
    }

    public struct Reply: Codable, Sendable {
        public var entries: [Entry]
        public var failure: Failure?
        public var reset: CatalogReset?
        public init(_ entries: [Entry] = [], failure: Failure? = nil, reset: CatalogReset? = nil) {
            self.entries = entries; self.failure = failure; self.reset = reset
        }

        public func changes(since previous: [Entry]) -> (updated: [Entry], removed: Set<String>) {
            let prior = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
            let removed = Set(prior.keys).union(reset?.removed ?? []).subtracting(entries.map(\.id))
            return (entries.filter { prior[$0.id] != $0 }, removed)
        }
    }
}
