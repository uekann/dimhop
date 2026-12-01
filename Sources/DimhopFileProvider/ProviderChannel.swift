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

    override init() {
        var bundle = Bundle.main.bundleURL
        while bundle.pathExtension != "app", bundle.path != "/" { bundle.deleteLastPathComponent() }
        appURL = bundle
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection new: NSXPCConnection) -> Bool {
        guard let requirement = try? ProviderBridge.requirement(for: appURL) else { return false }
        new.setCodeSigningRequirement(requirement)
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

    func attach(withReply reply: @escaping () -> Void) {
        guard let incoming = NSXPCConnection.current() else { return }
        let old = lock.withLock { let old = connection; connection = incoming; return old }
        if old !== incoming { old?.invalidate() }
        reply()
    }

    func backend() async throws -> NSXPCConnection {
        if let current = lock.withLock({ connection }) { return current }
        if let id = Bundle(url: appURL)?.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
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
