import AppKit
import Foundation
import Testing
import TOMLDecoder
@testable import Dimhop

private struct Fixture {
    let root: URL
    let local: URL
    let remote: URL
    let engine: SyncEngine

    init(keepDays: Int? = nil, network: Configuration.Remote.Kind? = nil) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dimhop-test-\(UUID())")
        self.root = root
        self.local = root.appending(path: "local")
        self.remote = root.appending(path: "cloud")
        let environment = ProcessInfo.processInfo.environment
        let id = network?.rawValue ?? "mirror"
        let profile = Configuration.Remote(id: id, type: network ?? .icloud,
            host: network == nil ? nil : "127.0.0.1",
            user: network == .smb ? "guest" : environment["DIMHOP_TEST_SFTP_USER"],
            port: environment["DIMHOP_TEST_\(id.uppercased())_PORT"].flatMap(Int.init),
            remote_path: network == .smb ? "DIMHOP" : "",
            local_path: local.path, keep_days: keepDays,
            key_file: environment["DIMHOP_TEST_SFTP_KEY"],
            known_hosts: environment["DIMHOP_TEST_SFTP_HOSTS"])
        engine = SyncEngine(profile: profile, iCloud: remote, executable: try Executable.locate("rclone"),
                            stateDirectory: root.appending(path: "state"))
        for url in [local, remote] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func reloadingCanImportOnlyNewLegacyRemotesAndCreateTheirMirrors() throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let current = fixture.root.appending(path: "current.toml")
    let legacy = fixture.root.appending(path: "legacy.toml")
    let added = fixture.root.appending(path: "new-mirror")
    let activeText = """
    # Keep comments and local overrides
    [general]
    icloud_path = "\(fixture.remote.path)"
    [[remote]]
    id = "existing"
    type = "icloud"
    remote_path = "first"
    local_path = "\(fixture.local.path)"
    """
    try activeText.write(to: current, atomically: true, encoding: .utf8)
    try activeText.write(to: legacy, atomically: true, encoding: .utf8)
    let store = ConfigurationStore(file: current, legacyFile: legacy)
    #expect(store.legacyRemoteNames.isEmpty)
    let updated = activeText + """

    [[remote]]
    id = "added"
    name = "A new location"
    type = "icloud"
    remote_path = "second"
    local_path = "\(added.path)"
    """
    try updated.write(to: legacy, atomically: true, encoding: .utf8)
    store.reload()
    #expect(store.legacyRemoteNames == ["A new location"])
    #expect(store.value.remotes.count == 1)
    store.importLegacyRemotes()
    #expect(store.issue == nil)
    #expect(store.value.remotes.map(\.id) == ["existing", "added"])
    #expect(store.legacyRemoteNames.isEmpty)
    #expect(try String(contentsOf: current, encoding: .utf8).hasPrefix(activeText))
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    sync.configure(store.value)
    #expect(FileManager.default.fileExists(atPath: added.path))
}

@Test @MainActor func manualUploadShowsProgressAndBypassesAStalledRecursiveScan() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let blocked = fixture.root.appending(path: "blocked")
    let trace = fixture.root.appending(path: "commands")
    let wrapper = fixture.root.appending(path: "block-tree")
    let selected = fixture.local.appending(path: "Selected.txt")
    let other = fixture.local.appending(path: "Other.txt")
    let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    try """
    #!/bin/sh
    printf '%s\\n' "$*" >> \(quote(trace.path))
    case " $* " in
        *" --recursive "*) touch \(quote(blocked.path)); exec /bin/sleep 30 ;;
    esac
    exec \(quote(fixture.engine.executable.path)) "$@"
    """.write(to: wrapper, atomically: true, encoding: .utf8)
    let fm = FileManager.default
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    try Data([1, 2, 3]).write(to: selected)
    try Data([4]).write(to: other)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let config = Configuration(general: .init(rclone_path: wrapper.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
    sync.configure(config)
    func waitFor(_ state: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let commands = (try? String(contentsOf: trace, encoding: .utf8)) ?? ""
        try #require(condition(), "\(state) · \(sync.phases) · \(sync.transfers) · \(commands)")
    }
    try await waitFor("recursive scan") { fm.fileExists(atPath: blocked.path) }
    sync.prioritizeUploads([selected], force: true)
    #expect(sync.transfers.keys.contains { $0.hasPrefix("upload-now/") })
    let received = fixture.remote.appending(path: selected.lastPathComponent)
    try await waitFor("manual upload") { fm.fileExists(atPath: received.path) }
    #expect(try Data(contentsOf: received) == Data([1, 2, 3]))
    #expect(!fm.fileExists(atPath: fixture.remote.appending(path: other.lastPathComponent).path))
}

@Test func downloadsExpireAndCanBeRestored() async throws {
    let fixture = try Fixture(keepDays: 1)
    defer { fixture.cleanUp() }
    let local = fixture.local.appending(path: "cached.txt")
    let remote = fixture.remote.appending(path: "cached.txt")
    let outgoing = fixture.local.appending(path: "outgoing.txt")
    let empty = fixture.remote.appending(path: "Remote Empty")
    let start = Date()
    try Data("remote file".utf8).write(to: remote)
    try Data("local file".utf8).write(to: outgoing)
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: fixture.local.appending(path: "Local Empty"), withIntermediateDirectories: false)

    let first = try await fixture.engine.run(now: start)
    #expect(first.errors.isEmpty)
    #expect(first.remote["cached.txt"] != nil)
    #expect(first.remote["Remote Empty"]?.isDirectory == true)
    #expect(first.remote["Local Empty"]?.isDirectory == true)
    #expect(!FileManager.default.fileExists(atPath: local.path))
    #expect(try Data(contentsOf: fixture.remote.appending(path: "outgoing.txt")) == Data("local file".utf8))
    _ = try await fixture.engine.fetch("cached.txt", now: start)
    #expect(try Data(contentsOf: local) == Data("remote file".utf8))

    let later = start.addingTimeInterval(86_401)
    let eviction = try await fixture.engine.run(now: later)
    #expect(eviction.errors.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: local.path))
    #expect(FileManager.default.fileExists(atPath: outgoing.path))
    #expect(eviction.remote["cached.txt"] != nil)

    _ = try await fixture.engine.run(now: later)
    #expect(!FileManager.default.fileExists(atPath: local.path))
    _ = try await fixture.engine.fetch("cached.txt", now: later)
    #expect(try Data(contentsOf: local) == Data("remote file".utf8))
}

@Test func identicalMetadataDoesNotHideInitialConflict() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let local = fixture.local.appending(path: "conflict.txt")
    let remote = fixture.remote.appending(path: "conflict.txt")
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    for (url, data) in [(local, "abcd"), (remote, "wxyz")] {
        try Data(data.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
    let outcome = try await fixture.engine.run()
    #expect(outcome.errors.isEmpty)
    #expect(outcome.conflicts == 1)
    #expect(try Data(contentsOf: local) == Data("abcd".utf8))
    #expect(try Data(contentsOf: remote) == Data("wxyz".utf8))
    let folder = fixture.root.appending(path: "Conflicts/mirror")
    let backup = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
    #expect(try Data(contentsOf: backup.appending(path: "conflict.txt")) == Data("wxyz".utf8))
}

@Test @MainActor func remoteOperationsPreserveTheListedUnicodeSpelling() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let folder = "Café"
    let name = "が # %2F [1].jpg"
    let relative = folder + "/" + name
    let data = Data("remote data".utf8)
    let remote = fixture.remote.canonicalDirectory.path
    let date = "2025-01-01T00:00:00Z"
    let directoryJSON = #"[{"Path":"Café","Size":-1,"IsDir":true,"ModTime":""}]"#
    let fileJSON = #"[{"Path":"が # %2F [1].jpg","Size":11,"IsDir":false,"ModTime":"2025-01-01T00:00:00Z"}]"#
    let wrapper = fixture.root.appending(path: "strict-rclone")
    let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    try """
    #!/bin/sh
    shift 10
    command="$1"
    stat=
    until [ "$1" = "--" ] || [ "$#" -eq 0 ]; do
        if [ "$1" = "--stat" ]; then stat=1; fi
        if [ "$1" = "--recursive" ]; then exit 1; fi
        shift
    done
    shift
    case "$command:$stat:$1" in
        \(quote("lsjson::" + remote))) printf '%s\\n' \(quote(directoryJSON)) ;;
        \(quote("lsjson::" + remote + "/" + folder))) printf '%s\\n' \(quote(fileJSON)) ;;
        \(quote("lsjson:1:" + remote + "/" + relative))) printf '%s\\n' '{"Path":"file","Size":11,"IsDir":false,"ModTime":"\(date)"}' ;;
        \(quote("copyto::" + remote + "/" + relative))) printf '%s' 'remote data' > "$2" ;;
        *) exit 4 ;;
    esac
    """.write(to: wrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    let settings = Configuration(general: .init(rclone_path: wrapper.path, icloud_path: remote), remote: [fixture.engine.profile])
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let profile = fixture.engine.profile
    sync.configure(settings)
    func waitFor(_ description: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), "\(description): \(sync.phases) \(sync.listingStatus(for: profile.root, profile: profile) ?? ("", nil))")
    }
    try await waitFor("network gate") { sync.gate == .open }
    sync.browse(profile.root, in: profile)
    let directory = profile.root.appending(path: folder)
    try await waitFor("root listing") { sync.remotePath(directory) }
    sync.browse(directory, in: profile, force: true)
    let url = directory.appending(path: name)
    let path = try #require(url.relativePath(in: profile.root))
    #expect(!path.utf8.elementsEqual(relative.utf8))
    try await waitFor("child listing") { sync.remotePath(url) }
    let file = try await sync.materialize(url)
    #expect(try Data(contentsOf: file) == data)

    try FileManager.default.removeItem(at: file)
    let engine = SyncEngine(profile: profile, iCloud: fixture.remote, executable: wrapper, stateDirectory: fixture.engine.stateDirectory)
    let retried = try await engine.fetch(path)
    #expect(try Data(contentsOf: retried) == data)
}

@Test func subprocessPreservesPipedInputAndCanTimeOut() async throws {
    let data = Data("Café が\n".utf8)
    let echoed = try await Subprocess.run(URL(fileURLWithPath: "/bin/cat"), [], input: data)
    #expect(echoed.status == 0)
    #expect(echoed.output == data)
    await #expect(throws: DimhopError.self) {
        try await Subprocess.run(URL(fileURLWithPath: "/bin/sleep"), ["10"], timeLimit: 0.2)
    }
}

@Test func removalKeepsTheRemoteCopyAndProtectsUnsyncedContents() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let path = "Folder/Cached.txt"
    let local = fixture.local.appending(path: path)
    let remote = fixture.remote.appending(path: path)
    let contents = Data("same".utf8)
    let fm = FileManager.default
    try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: local)
    #expect(try await fixture.engine.run().errors.isEmpty)
    #expect(try Data(contentsOf: remote) == contents)

    let removed = try await fixture.engine.removeLocalCopy(path)
    #expect(!fm.fileExists(atPath: local.path))
    #expect(fm.fileExists(atPath: local.deletingLastPathComponent().path))
    #expect(try Data(contentsOf: remote) == contents)
    let journal = try SyncJournal.read(at: fixture.engine.journalFile,
                                       identity: fixture.engine.profile.identity(icloud: fixture.remote))
    #expect(journal.entries[path]?.remote == removed.stamp)
    let inventory = try await fixture.engine.run().remote
    #expect(inventory[path] == removed.stamp)
    let rows = try BrowserModel.list(local.deletingLastPathComponent(), search: "", hidden: false, order: .name, ascending: true,
                                     mirror: fixture.local, inventory: inventory)
    #expect(rows.first?.url.path == local.path)
    #expect(rows.first?.storage == .remoteOnly)
    #expect(try Data(contentsOf: await fixture.engine.fetch(path)) == contents)

    let different = Data("edit".utf8)
    try different.write(to: local)
    await #expect(throws: DimhopError.self) { try await fixture.engine.removeLocalCopy(path) }
    #expect(try Data(contentsOf: local) == different)
    #expect(try Data(contentsOf: remote) == contents)
    try fm.removeItem(at: remote)
    await #expect(throws: DimhopError.self) { try await fixture.engine.removeLocalCopy(path) }
    #expect(try Data(contentsOf: local) == different)
}

@Test func tomlSupportsOverridesAndRejectsOverlappingRoots() throws {
    let valid = """
    [keybindings]
    "Cmd+T" = "none"
    "g" = "new_tab"
    "Cmd+Ctrl+D" = "remove_local_copy"
    """
    let config = try TOMLDecoder().decode(Configuration.self, from: Data(valid.utf8))
    #expect(config.bindings["Cmd+T"] == Action.none)
    #expect(config.bindings["g"] == .newTab)
    #expect(config.bindings["Cmd+Ctrl+D"] == .removeLocalCopy)
    #expect(config.bindings["h"] == .parent)
    let invalid = """
    [[remote]]
    id = "one"
    type = "icloud"
    remote_path = "one"
    local_path = "~/Dimhop/One"

    [[remote]]
    id = "two"
    type = "icloud"
    remote_path = "two"
    local_path = "~/Dimhop/One/Two"
    """
    let overlapping = try TOMLDecoder().decode(Configuration.self, from: Data(invalid.utf8))
    #expect(throws: DimhopError.self) { try overlapping.validate() }
}

@Test(arguments: [Configuration.Remote.Kind.sftp, .smb])
func networkRoundTrip(_ kind: Configuration.Remote.Kind) async throws {
    guard let backingPath = ProcessInfo.processInfo.environment["DIMHOP_TEST_\(kind.rawValue.uppercased())_ROOT"] else { return }
    let fixture = try Fixture(network: kind)
    defer { fixture.cleanUp() }
    let remote = URL.local(backingPath)
    let unique = UUID().uuidString
    let inbound = unique + "-が # %2F [1].txt"
    let outbound = unique + "-出力.txt"
    let removed = unique + "-trash.txt"
    let nested = unique + "-café"
    let video = unique + "-が # range.mp4"
    let chunk = 2 * 1024 * 1024
    let bytes = Data(repeating: 0x12, count: chunk) + Data(repeating: 0x89, count: chunk) + Data([1, 3, 5, 7])
    try bytes.write(to: remote.appending(path: video))
    let folder = remote.appending(path: nested)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try Data("download".utf8).write(to: folder.appending(path: inbound))
    try FileManager.default.createDirectory(at: folder.appending(path: "Empty"), withIntermediateDirectories: false)
    try Data("recoverable".utf8).write(to: remote.appending(path: removed))
    try Data("upload".utf8).write(to: fixture.local.appending(path: outbound))
    let path = nested + "/" + inbound
    let direct = try await fixture.engine.listDirectory(nested)
    #expect(Set(direct.keys) == [path, nested + "/Empty"])
    #expect(direct[nested + "/Empty"]?.isDirectory == true)
    let outcome = try await fixture.engine.run()
    #expect(outcome.errors.isEmpty)
    #expect(outcome.remote[path] != nil)
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: path).path))
    #expect(try Data(contentsOf: remote.appending(path: outbound)) == Data("upload".utf8))
    let urgent = unique + "-priority.txt"
    let unrelated = unique + "-unrelated.txt"
    try Data([5, 6]).write(to: fixture.local.appending(path: urgent))
    try Data([7]).write(to: fixture.local.appending(path: unrelated))
    let manual = try await fixture.engine.run(inventory: outcome.remote, uploadSelection: [urgent])
    #expect(manual.errors.isEmpty)
    #expect(try Data(contentsOf: remote.appending(path: urgent)) == Data([5, 6]))
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: unrelated).path))
    _ = try await fixture.engine.removeLocalCopy(outbound)
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: outbound).path))
    #expect(try Data(contentsOf: await fixture.engine.fetch(outbound)) == Data("upload".utf8))
    let stamp = try #require(outcome.remote[path])
    let renamed = nested + "/Renamed.txt"
    try await fixture.engine.relocate(RemoteRelocation(source: path, destination: renamed, expected: stamp))
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: path).path))
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: renamed).path))
    _ = try await fixture.engine.fetch(renamed)
    #expect(try Data(contentsOf: fixture.local.appending(path: renamed)) == Data("download".utf8))

    let folderTarget = unique + "-moved"
    try await fixture.engine.relocate(RemoteRelocation(source: nested, destination: folderTarget, expected: .folder))
    let newFile = folderTarget + "/Renamed.txt"
    #expect(try Data(contentsOf: fixture.local.appending(path: newFile)) == Data("download".utf8))
    #expect(try Data(contentsOf: remote.appending(path: newFile)) == Data("download".utf8))
    let removedStamp = try #require(outcome.remote[removed])
    try await fixture.engine.relocate(RemoteRelocation(source: removed, destination: nil, expected: removedStamp))
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: removed).path))
    #expect(try await fixture.engine.listDirectory("")[removed] == nil)
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: ".dimhop-trash").path))
    try await fixture.engine.relocate(RemoteRelocation(source: folderTarget, destination: nil, expected: .folder))
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: newFile).path))

    let source = try await fixture.engine.videoSource(video.decomposedStringWithCanonicalMapping)
    #expect(source.length == Int64(bytes.count))
    #expect(try await source.bytes(at: Int64(chunk * 2), until: source.length) == Data([1, 3, 5, 7]))
    #expect(try await source.bytes(at: Int64(chunk + 15), until: Int64(chunk + 19)) == Data(repeating: 0x89, count: 4))
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: video).path))
}

@Test @MainActor func foregroundDownloadBypassesBlockedBackgroundScan() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let filename = "Small.txt"
    let contents = Data(repeating: 0x61, count: 100)
    try contents.write(to: fixture.remote.appending(path: filename))
    let marker = fixture.root.appending(path: "background-started")
    let wrapper = fixture.root.appending(path: "slow-rclone")
    let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    try """
    #!/bin/sh
    for arg do
        if [ "$arg" = --recursive ]; then
            touch \(quote(marker.path))
            sleep 8
        fi
    done
    exec \(quote(fixture.engine.executable.path)) "$@"
    """.write(to: wrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let config = Configuration(general: .init(rclone_path: wrapper.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
    sync.configure(config)
    defer { sync.configure(Configuration()) }
    func waitFor(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(condition())
    }
    try await waitFor { sync.gate == .open && FileManager.default.fileExists(atPath: marker.path) }
    sync.browse(fixture.local, in: fixture.engine.profile)
    try await waitFor { sync.files(for: fixture.engine.profile)[filename] != nil }
    let late = fixture.remote.appending(path: "Added Later.txt")
    try contents.write(to: late)
    sync.browse(fixture.local, in: fixture.engine.profile)
    #expect(sync.listingStatus(for: fixture.local, profile: fixture.engine.profile) == nil)
    #expect(sync.files(for: fixture.engine.profile)[late.lastPathComponent] == nil)
    sync.browse(fixture.local, in: fixture.engine.profile, force: true)
    try await waitFor { sync.files(for: fixture.engine.profile)[late.lastPathComponent] != nil }
    let download = Task {
        try await sync.withDownload(title: filename, count: 1) { _ in
            try await sync.materialize(fixture.local.appending(path: filename))
        }
    }
    #expect(sync.listingStatus(for: fixture.local, profile: fixture.engine.profile) == nil)
    try await waitFor { sync.transfers.values.contains { $0.total == 1 && $0.completed == 0 && $0.cancellable } }
    let file = try await download.value
    #expect(try Data(contentsOf: file) == contents)
    #expect(!sync.isDownloading(filename, in: fixture.engine.profile))
}

@Test @MainActor func revisitingAndRefreshingShowsThePreviousListingUntilNewResultsArrive() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let original = fixture.remote.appending(path: "Old.txt")
    let new = fixture.remote.appending(path: "New.txt")
    let delay = fixture.root.appending(path: "delay-listing")
    let wrapper = fixture.root.appending(path: "listing-rclone")
    let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    try """
    #!/bin/sh
    if [ -e \(quote(delay.path)) ]; then sleep 1; fi
    exec \(quote(fixture.engine.executable.path)) "$@"
    """.write(to: wrapper, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    try Data().write(to: original)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let settings = Configuration(general: .init(zoxide_path: "/usr/bin/true", rclone_path: wrapper.path,
                                                icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
    sync.configure(settings)
    let first = BrowserModel()
    first.connect(settings, sync: sync, at: fixture.local)
    func waitFor(_ test: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !test(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(test())
    }
    try await waitFor { sync.hasListing(for: fixture.local, in: fixture.engine.profile) }
    first.syncChanged()
    try await waitFor { first.items.map(\.name) == ["Old.txt"] }
    try Data().write(to: delay)
    try fm.moveItem(at: original, to: new)
    first.visit(fixture.root)
    first.visit(fixture.local)
    #expect(first.items.map(\.name) == ["Old.txt"])
    let second = BrowserModel()
    second.connect(settings, sync: sync, at: fixture.local)
    #expect(second.items.map(\.name) == ["Old.txt"])
    first.refresh()
    #expect(first.items.map(\.name) == ["Old.txt"])
    #expect(first.hasDisplayedListing)
    #expect(first.listingStatus == nil)
    try await waitFor { sync.remotePath(fixture.local.appending(path: "New.txt")) }
    first.syncChanged()
    try await waitFor { first.items.map(\.name) == ["New.txt"] }
}

@Test @MainActor func iCloudShowsRequestedDownloadBeforeMetadataAndTracksProgress() async throws {
    final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var status = ICloudTransfers.Status(available: false)
        private var starts = 0
        func read() -> ICloudTransfers.Status { lock.withLock { status } }
        func set(_ next: ICloudTransfers.Status) { lock.withLock { status = next } }
        func start() { lock.withLock { starts += 1 } }
        var startCount: Int { lock.withLock { starts } }
    }
    let stub = Stub()
    let monitor = ICloudTransfers(read: { _ in stub.read() }, start: { _ in stub.start() })
    let file = FileManager.default.temporaryDirectory.appending(path: "iCloud-\(UUID()).txt")
    let first = Task { try await monitor.download(file) }
    let second = Task { try await monitor.download(file) }
    func waitFor(_ test: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !test(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(test())
    }
    try await waitFor { stub.startCount > 0 && monitor.directions[file] == .download }
    #expect(monitor.progress[file]?.percentage == false)
    stub.set(.init(available: false, direction: .download, percent: 41))
    try await waitFor { monitor.progress[file]?.completed == 41 }
    #expect(monitor.progress[file]?.total == 100)
    stub.set(.init(available: true))
    #expect(try await first.value == file)
    #expect(try await second.value == file)
    #expect(stub.startCount == 1)
    #expect(monitor.directions[file] == nil)
    #expect(monitor.progress[file]?.completed == 100)
    let pane = UUID()
    stub.set(.init(available: true, direction: .upload, percent: 27))
    monitor.observe([file], in: pane)
    try await waitFor { monitor.directions[file] == .upload && monitor.progress[file]?.completed == 27 }
    monitor.observe([], in: pane)
    #expect(monitor.directions[file] == nil)

    let grouped = file.deletingLastPathComponent().appending(path: "iCloud-group-\(UUID()).txt")
    var fraction: Int?
    let operation = DownloadOperation(title: "Download", count: 1) { fraction = $0.fraction }
    stub.set(.init(available: false, direction: .download, percent: 34))
    let groupedRequest = Task { try await monitor.download(grouped, operation: operation) }
    try await waitFor { fraction == 34 }
    #expect(monitor.progress[grouped]?.completed == 34)
    #expect(monitor.windowProgress.isEmpty)
    groupedRequest.cancel()
    await #expect(throws: CancellationError.self) { try await groupedRequest.value }
    try await waitFor { monitor.directions[grouped] == nil }
}

@Test @MainActor func pasteDownloadsRemoteFoldersAndPreservesEmptyDirectories() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let source = fixture.remote.appending(path: "Folder")
    let folder = fixture.local.appending(path: "Folder")
    let destination = fixture.root.appending(path: "Destination")
    let fm = FileManager.default
    try fm.createDirectory(at: source.appending(path: "Empty"), withIntermediateDirectories: true)
    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    let contents = Data("copied on demand".utf8)
    try contents.write(to: source.appending(path: "Test.txt"))
    let unmounted = fixture.local.appending(path: "Local.txt")
    try contents.write(to: unmounted)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let configuration = Configuration(general: .init(zoxide_data_dir: fixture.root.appending(path: "zoxide").path,
                                                      icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
    sync.configure(configuration)
    let model = BrowserModel()
    model.connect(configuration, sync: sync, at: destination)
    func waitFor(_ test: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !test(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(test())
    }
    try await waitFor { sync.gate == .open }
    sync.browse(fixture.local, in: fixture.engine.profile)
    try await waitFor { sync.remotePath(folder) }
    #expect(!fm.fileExists(atPath: folder.path))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    model.copy([BrowserItem(url: folder, directory: true, remoteOnly: true, managed: true)], to: board)
    model.paste(from: board)
    let copy = destination.appending(path: "Folder")
    try await waitFor { fm.fileExists(atPath: copy.appending(path: "Test.txt").path) || model.error != nil }
    #expect(model.error == nil)
    #expect(try Data(contentsOf: copy.appending(path: "Test.txt")) == contents)
    #expect(fm.fileExists(atPath: copy.appending(path: "Empty").path))
    #expect(fm.fileExists(atPath: folder.appending(path: "Empty").path))
    let items = try BrowserModel.list(fixture.local, search: "", hidden: false, order: .name, ascending: true,
                                      mirror: fixture.local, inventory: sync.files(for: fixture.engine.profile), knownTrees: [""])
    #expect(items.first { $0.name == "Folder" }?.storage == .available)

    try await waitFor { sync.knowsTree("", in: fixture.engine.profile) }
    let late = fixture.remote.appending(path: "Later")
    try fm.createDirectory(at: late, withIntermediateDirectories: true)
    try contents.write(to: late.appending(path: "Child.txt"))
    sync.browse(fixture.local, in: fixture.engine.profile, force: true)
    let later = fixture.local.appending(path: "Later")
    try await waitFor { sync.remotePath(later) }
    sync.browse(later, in: fixture.engine.profile)
    try await waitFor { sync.remotePath(later.appending(path: "Child.txt")) }
}

@Test func nasAddressSwitchesInsideConfiguredSubnet() throws {
    let profile = Configuration.Remote(id: "nas", type: .smb, host: "100.70.1.8", user: "nas", port: 445,
                                       remote_path: "Share", local_path: "~/Dimhop/NAS", local_network: "192.168.50.0/24",
                                       local_host: "192.168.50.10", local_port: 1445)
    let home = try #require(IPv4Subnet.address("192.168.50.88"))
    let elsewhere = try #require(IPv4Subnet.address("192.168.51.88"))
    #expect(profile.endpoint(on: [home]).host == "192.168.50.10")
    #expect(profile.endpoint(on: [home]).port == 1445)
    #expect(profile.endpoint(on: [elsewhere]).host == "100.70.1.8")
    #expect(profile.endpoint(on: []).port == 445)
}

@Test @MainActor func queuedUploadWaitsForForegroundDownload() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let uploaded = fixture.remote.appending(path: "Upload-1.txt")
    let next = fixture.remote.appending(path: "Upload-2.txt")
    let incoming = fixture.remote.appending(path: "Incoming.txt")
    let firstStarted = fixture.root.appending(path: "first-started")
    let downloadFinished = fixture.root.appending(path: "download-finished")
    let violation = fixture.root.appending(path: "priority-violation")
    let wrapper = fixture.root.appending(path: "slow-rclone")
    for file in [incoming, fixture.local.appending(path: uploaded.lastPathComponent), fixture.local.appending(path: next.lastPathComponent)] {
        try Data("contents".utf8).write(to: file)
    }
    let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let binary = quote(fixture.engine.executable.path)
    try """
    #!/bin/sh
    case " $* " in
        *" copyto "*"Upload-1.txt ") touch \(quote(firstStarted.path)); sleep 0.4 ;;
        *" copyto "*"Upload-2.txt ") [ -e \(quote(downloadFinished.path)) ] || touch \(quote(violation.path)) ;;
        *" copyto "*"Incoming.txt "*)
            sleep 0.8
            \(binary) "$@" || exit $?
            touch \(quote(downloadFinished.path))
            exit 0 ;;
    esac
    exec \(binary) "$@"
    """.write(to: wrapper, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    sync.configure(Configuration(general: .init(rclone_path: wrapper.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile]))
    func waitFor(_ test: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !test(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(test())
    }
    try await waitFor { fm.fileExists(atPath: firstStarted.path) }
    let download = Task { try await sync.materialize(fixture.local.appending(path: incoming.lastPathComponent)) }
    try await waitFor { fm.fileExists(atPath: next.path) }
    #expect(try await download.value.lastPathComponent == incoming.lastPathComponent)
    #expect(!fm.fileExists(atPath: violation.path))
}

@Test @MainActor func groupedDownloadCancelsOnlyItsOwnRequests() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let shared = "Shared.txt"
    let held = "Held.txt"
    let sharedLog = fixture.root.appending(path: "shared-started")
    let heldLog = fixture.root.appending(path: "held-started")
    let release = fixture.root.appending(path: "release")
    let wrapper = fixture.root.appending(path: "group-download-rclone")
    let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    for name in [shared, held] { try Data(name.utf8).write(to: fixture.remote.appending(path: name)) }
    try """
    #!/bin/sh
    case " $* " in
        *" copyto "*"Shared.txt "*)
            printf 'started\\n' >> \(quote(sharedLog.path))
            for i in $(seq 1 120); do [ ! -e \(quote(release.path)) ] || break; sleep 0.05; done ;;
        *" copyto "*"Held.txt "*)
            touch \(quote(heldLog.path))
            exec /bin/sleep 15 ;;
    esac
    exec \(quote(fixture.engine.executable.path)) "$@"
    """.write(to: wrapper, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", rclone_path: wrapper.path,
                                              icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
    sync.configure(config)
    let model = BrowserModel()
    model.connect(config, sync: sync, at: fixture.local)
    func waitFor(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }
    try await waitFor { sync.files(for: fixture.engine.profile).count == 2 }
    model.syncChanged()
    try await waitFor { model.items.count == 2 }
    model.download(model.items)
    try await waitFor { fm.fileExists(atPath: sharedLog.path) && fm.fileExists(atPath: heldLog.path) }
    let active = sync.transfers.values.filter(\.cancellable)
    let first = try #require(active.first)
    #expect(active.count == 1)
    #expect(first.total == 2)

    model.download(model.items.filter { $0.name == shared })
    try await waitFor { sync.transfers.values.filter(\.cancellable).count == 2 }
    // Let the second operation join the already running request before canceling the first.
    try await Task.sleep(for: .milliseconds(100))
    sync.cancelTransfer(first.id)
    try await waitFor { !sync.transfers.values.contains { $0.id == first.id } }
    #expect(!sync.isDownloading(held, in: fixture.engine.profile))
    #expect(sync.isDownloading(shared, in: fixture.engine.profile))
    #expect(model.error == nil)
    try Data().write(to: release)
    try await waitFor { fm.fileExists(atPath: fixture.local.appending(path: shared).path) }
    #expect(!fm.fileExists(atPath: fixture.local.appending(path: held).path))
    #expect(try String(contentsOf: sharedLog, encoding: .utf8) == "started\n")
}

@Test func syncGateRequiresConnectionAndNormalPower() {
    #expect(SyncCoordinator.Gate.evaluate(online: nil, lowPower: false) == .checking)
    #expect(SyncCoordinator.Gate.evaluate(online: false, lowPower: false) == .offline)
    #expect(SyncCoordinator.Gate.evaluate(online: true, lowPower: true) == .lowPower)
    #expect(SyncCoordinator.Gate.evaluate(online: true, lowPower: false) == .open)
}
