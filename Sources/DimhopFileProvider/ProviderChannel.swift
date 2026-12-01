import AppKit
import FileProvider
import ProviderBridge

final class ProviderChannel: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, ProviderPeer, @unchecked Sendable {
    let serviceName = ProviderBridge.service
    var isRestricted: Bool { true }
    private let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private let appURL: URL
    private let hostIdentity: (id: String, requirement: String)?

    private let domainID: String

    init(domainID: String) {
        self.domainID = domainID
        var bundle = Bundle.main.bundleURL
        while bundle.pathExtension != "app", bundle.path != "/" { bundle.deleteLastPathComponent() }
        appURL = bundle
        hostIdentity = try? ProviderBridge.containingAppRequirement(extensionID: Bundle.main.bundleIdentifier ?? "")
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection new: NSXPCConnection) -> Bool {
        guard let hostIdentity else { return false }
        new.setCodeSigningRequirement(hostIdentity.requirement)
        new.remoteObjectInterface = NSXPCInterface(with: ProviderBackend.self)
        new.exportedInterface = NSXPCInterface(with: ProviderPeer.self)
        new.exportedObject = self
        new.invalidationHandler = { [weak self, weak new] in
            guard let self else { return }
            self.lock.withLock { if self.connection === new { self.connection = nil } }
        }
        new.resume()
        return true
    }

    func attach(withReply reply: @escaping (Bool) -> Void) {
        guard let incoming = NSXPCConnection.current(),
              let payload = try? JSONEncoder().encode(ProviderBridge.Request(.item, domain: domainID, id: ProviderBridge.rootID)),
              let backend = incoming.remoteObjectProxyWithErrorHandler({ _ in reply(false) }) as? ProviderBackend else {
            reply(false)
            return
        }
        // A domain is ready only after the host has served a request in the reverse direction.
        backend.perform(UUID(), request: payload, input: nil, output: nil) { data in
            guard let answer = try? JSONDecoder().decode(ProviderBridge.Reply.self, from: data),
                  answer.failure == nil, answer.entries.first?.id == ProviderBridge.rootID else { reply(false); return }
            let old = self.lock.withLock { let old = self.connection; self.connection = incoming; return old }
            if old !== incoming { old?.invalidate() }
            reply(true)
        }
    }

    func backend() async throws -> NSXPCConnection {
        if let current = lock.withLock({ connection }) { return current }
        if let id = hostIdentity?.id, NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
            let options = NSWorkspace.OpenConfiguration()
            options.activates = false
            options.arguments = ["--file-provider-service"]
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: options)
        }
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(100))
            if let current = lock.withLock({ connection }) { return current }
        }
        throw ProviderBridge.Failure.unavailable
    }

    func close() {
        listener.invalidate()
        let active = lock.withLock { let active = connection; connection = nil; return active }
        active?.invalidate()
    }
}
