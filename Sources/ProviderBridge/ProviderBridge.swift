import Foundation
import Security

@objc(DimhopProviderPeer) public protocol ProviderPeer {
    func attach(withReply reply: @escaping () -> Void)
}

@objc(DimhopProviderBackend) public protocol ProviderBackend {
    func perform(_ token: UUID, request: Data, input: FileHandle?, output: FileHandle?, withReply reply: @escaping (Data) -> Void)
    func cancel(_ token: UUID)
}

public enum ProviderBridge {
    public static let rootID = "root"
    public static let workingSetID = "working-set"
    public static let service = NSFileProviderServiceName("app.dimhop.browser.backend")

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

        public init(_ operation: Operation, domain: String, id: String, parent: String? = nil, name: String? = nil,
                    directory: Bool? = nil, version: Data? = nil, hasContents: Bool = false) {
            self.operation = operation; self.domain = domain; self.id = id; self.parent = parent
            self.name = name; self.directory = directory; self.version = version; self.hasContents = hasContents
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

    public struct Reply: Codable, Sendable {
        public var entries: [Entry]
        public var failure: Failure?
        public init(_ entries: [Entry] = [], failure: Failure? = nil) {
            self.entries = entries; self.failure = failure
        }
    }
}
