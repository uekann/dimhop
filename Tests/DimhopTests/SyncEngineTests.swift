import DimhopCore
import AppKit
import AVFoundation
import Foundation
import ProviderBridge
import Testing
import TOMLDecoder
@testable import Dimhop

private struct Fixture {
    let root: URL
    let local: URL
    let remote: URL
    let engine: SyncEngine

    init(keepDays: Int? = nil, keepMinutes: Int? = nil, retention: [Configuration.Remote.Retention]? = nil, network: Configuration.Remote.Kind? = nil) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dimhop-test-\(UUID())")
        self.root = root
        self.local = root.appending(path: "local")
        self.remote = root.appending(path: "cloud")
        let environment = ProcessInfo.processInfo.environment
        let id = network?.rawValue ?? "mirror"
        var profile = Configuration.Remote(id: id, type: network ?? .icloud,
            host: network == nil ? nil : "127.0.0.1",
            user: environment["DIMHOP_TEST_\(id.uppercased())_USER"] ?? (network == .smb ? "guest" : nil),
            port: environment["DIMHOP_TEST_\(id.uppercased())_PORT"].flatMap(Int.init),
            remote_path: environment["DIMHOP_TEST_\(id.uppercased())_PATH"] ?? (network == .smb ? "DIMHOP" : ""),
            backingRoot: local, keep_days: keepDays, keep_minutes: keepMinutes, retention: retention,
            key_file: network == .sftp ? environment["DIMHOP_TEST_SFTP_KEY"] : nil,
            known_hosts: network == .sftp ? environment["DIMHOP_TEST_SFTP_HOSTS"] : nil)
        profile.auth = environment["DIMHOP_TEST_\(id.uppercased())_AUTH"].flatMap(Configuration.Remote.Auth.init(rawValue:))
        if network == .ftps {
            profile.ca_cert = environment["DIMHOP_TEST_FTPS_CA"]
            profile.tls_mode = environment["DIMHOP_TEST_FTPS_MODE"].flatMap(Configuration.Remote.TLSMode.init(rawValue:))
        }
        if network == .nfs {
            profile.mount_port = profile.port
            profile.nfs_version = 3
        }
        engine = SyncEngine(profile: profile, iCloud: remote, executable: try Executable.locate("rclone"),
                            stateDirectory: root.appending(path: "state"), lookupPassword: { _ in environment["DIMHOP_TEST_\(id.uppercased())_PASSWORD"] })
        for url in [local, remote] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    func cleanUp() {
        RemoteInventory.finishPendingWrites()
        try? FileManager.default.removeItem(at: root)
    }
}

private struct TestRclone: RcloneServing {
    typealias Intercept = @Sendable (String, [String: Any], () async throws -> [String: Any]) async throws -> [String: Any]
    let base: any RcloneServing
    let intercept: Intercept

    func job(_ method: String, _ parameters: [String: Any], timeout: TimeInterval?) async throws -> [String: Any] {
        try await intercept(method, parameters) { try await base.job(method, parameters, timeout: timeout) }
    }
    func bytes(fs: String, path: String, offset: Int64, count: Int) async throws -> Data {
        try await base.bytes(fs: fs, path: path, offset: offset, count: count)
    }
}

private func fixtureSession(_ intercept: @escaping TestRclone.Intercept) -> RcloneSession {
    RcloneSession { TestRclone(base: $0, intercept: intercept) }
}

@MainActor
private func waitForSyncState(_ description: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(6)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(condition(), "\(description)")
}

@Test @MainActor func syncStartsThreeRemotesAndStoppingOneFreesItsSlot() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let hook: TestRclone.Intercept = { _, params, next in
        if (params["fs"] as? String)?.hasSuffix("/four") == true { throw DimhopError("fixture: listing failed") }
        try await Task.sleep(for: .seconds(20))
        return try await next()
    }
    let ids = ["one", "two", "three", "four"]
    let profiles = ids.map {
        Configuration.Remote(id: $0, type: .icloud, remote_path: $0, backingRoot: fixture.local.appending(path: $0))
    }
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    defer { for id in ids { sync.stopSync(id) } }
    sync.configure(Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: fixture.remote.path), remote: profiles))
    try await waitForSyncState("three concurrent syncs") {
        ids.prefix(3).allSatisfy { sync.phases[$0] == .syncing } && sync.phases["four"] == .queued
    }
    sync.syncNow("four")
    sync.stopSync("one")
    try await waitForSyncState("queued remote starts after the cancellation") {
        if case .failed = sync.phases["four"] { return true }
        return false
    }
    #expect(sync.phases["one"] == .paused)
    #expect(sync.phases["two"] == .syncing)
    #expect(sync.phases["three"] == .syncing)
    let log = try String(contentsOf: sync.logsDirectory.appending(path: "four.log"), encoding: .utf8)
    #expect(log.contains("fixture: listing failed"))
}

@Test @MainActor func previewCanOvertakeQueuedDownloadsAndBackgroundWaits() async throws {
    let queue = DownloadReadQueue()
    var normalRunning = 0
    var release = false
    var started: [DownloadPriority] = []
    let fillers = (0..<3).map { _ in
        Task {
            try await queue.run(.normal) {
                normalRunning += 1
                while !release { try await Task.sleep(for: .milliseconds(10)) }
            }
        }
    }
    defer { for filler in fillers { filler.cancel() } }
    try await waitForSyncState("regular slots are in use") { normalRunning == 3 }
    let background = Task {
        try await queue.run(.background) { started.append(.background) }
    }
    let normal = Task {
        try await queue.run(.normal) { started.append(.normal) }
    }
    let preview = Task {
        try await queue.run(.preview) { started.append(.preview) }
    }
    defer { background.cancel(); normal.cancel(); preview.cancel() }
    try await waitForSyncState("preview can run while three ordinary downloads are in flight") { !started.isEmpty }
    #expect(started == [.preview])
    release = true
    for filler in fillers { try await filler.value }
    try await normal.value
    try await background.value
    try await preview.value
    #expect(started == [.preview, .normal, .background])
}

@Test @MainActor func closingVideoPreviewFinishesMissingRangesWithoutReadingCachedBlocksAgain() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let size = 2 * 1024 * 1024
    let file = "video.mp4"
    let bytes = Data(repeating: 4, count: size) + Data(repeating: 11, count: size) + Data([19])
    try bytes.write(to: fixture.remote.appending(path: file))
    let localFile = fixture.local.appending(path: file)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    sync.configure(Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile]))
    try await waitForSyncState("video in remote listing") { sync.remotePath(localFile) }
    let source = try #require(try await sync.videoSource(for: localFile))
    #expect(try await source.bytes(at: Int64(size * 2), until: source.length) == Data([19]))
    #expect(!FileManager.default.fileExists(atPath: localFile.path))
    sync.releaseVideo(source)
    try await waitForSyncState("completed video") { FileManager.default.fileExists(atPath: localFile.path) }
    #expect(try Data(contentsOf: localFile) == bytes)
    let log = RemoteLog(stateDirectory: fixture.engine.stateDirectory, profileID: fixture.engine.profile.id)
    let reads = try String(contentsOf: log.file, encoding: .utf8).split(separator: "\n").filter { $0.contains("rcd Range") }
    #expect(reads.count == 2)
    #expect(reads.last?.contains("bytes 0-\(size * 2 - 1)") == true)
}

@Test @MainActor func manualUploadShowsProgressAndBypassesAStalledDirectoryListing() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let blocked = fixture.root.appending(path: "blocked")
    let selected = fixture.local.appending(path: "Selected.txt")
    let other = fixture.local.appending(path: "Other.txt")
    let fm = FileManager.default
    let hook: TestRclone.Intercept = { method, params, next in
        if method == "operations/list", params["remote"] as? String == "" {
            try Data().write(to: blocked)
            try await Task.sleep(for: .seconds(30))
        }
        return try await next()
    }
    try Data([1, 2, 3]).write(to: selected)
    try Data([4]).write(to: other)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    let config = Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
    sync.configure(config)
    func waitFor(_ state: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), "\(state) · \(sync.phases) · \(sync.transfers)")
    }
    try await waitFor("background root listing") { fm.fileExists(atPath: blocked.path) }
    sync.prioritizeUploads([selected], force: true)
    #expect(sync.transfers.keys.contains { $0.hasPrefix("upload-now/") })
    let received = fixture.remote.appending(path: selected.lastPathComponent)
    try await waitFor("manual upload") { fm.fileExists(atPath: received.path) }
    #expect(try Data(contentsOf: received) == Data([1, 2, 3]))
    #expect(!fm.fileExists(atPath: fixture.remote.appending(path: other.lastPathComponent).path))
}

@Test @MainActor func pasteIntoAnUnpublishedFolderSurvivesParentTimeout() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let profile = fixture.engine.profile
    let fm = FileManager.default
    let ready = fixture.root.appending(path: "accept-mkdir")
    let failed = fixture.root.appending(path: "rejected-parent")
    let premature = fixture.root.appending(path: "premature-child-request")
    let folder = fixture.local.appending(path: "Photos")
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory) {
        fixtureSession { method, params, next in
            if !FileManager.default.fileExists(atPath: ready.path) {
                if method == "operations/mkdir", params["remote"] as? String == "Photos" {
                    try Data().write(to: failed)
                    throw DimhopError("read tcp · i/o timeout")
                }
                let target = (params["remote"] ?? params["dstRemote"]) as? String ?? ""
                if target.hasPrefix("Photos/") { try Data().write(to: premature) }
            }
            return try await next()
        }
    }
    defer { sync.stopSync(profile.id) }
    let config = Configuration(general: .init(icloud_path: fixture.remote.path), remote: [profile])
    sync.configure(config)
    let model = BrowserModel()
    model.connect(config, sync: sync, at: fixture.local)
    try await waitForSyncState("initial inventory") { if case .ready = sync.phases[profile.id] { true } else { false } }
    model.createFolder("Photos")
    try await waitForSyncState("parent creation timed out") { fm.fileExists(atPath: failed.path) }
    model.visit(folder)

    let image = fixture.root.appending(path: "Photo.jpg")
    let data = Data([1, 2, 3])
    try data.write(to: image)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.writeObjects([image as NSURL])
    model.paste(from: board)
    try await waitForSyncState("ordinary paste completed locally") { fm.fileExists(atPath: folder.appending(path: "Photo.jpg").path) }

    let staged = fixture.root.appending(path: "staged")
    try data.write(to: staged)
    let receipt = DeletionRegister.Entry(id: UUID(), batch: UUID(), created: .now,
        original: fixture.root.appending(path: "Held.jpg"), directory: false, trashURL: staged)
    try sync.deletionRegister.update(receipt)
    try await sync.pasteHeld(receipt, into: folder)
    #expect(try Data(contentsOf: folder.appending(path: "Held.jpg")) == data)
    #expect(!fm.fileExists(atPath: premature.path))
    #expect(!fm.fileExists(atPath: fixture.remote.appending(path: "Photos").path))
    #expect(model.error == nil)

    try Data().write(to: ready)
    sync.syncNow(profile.id)
    try await waitForSyncState("both files uploaded after parent recovered") {
        ["Photo.jpg", "Held.jpg"].allSatisfy { (try? Data(contentsOf: fixture.remote.appending(path: "Photos/" + $0))) == data }
    }
}

@Test(arguments: [Configuration.Remote.Kind.icloud, .smb, .sftp])
func selectedUploadsFindEveryNestedFileAmongUnselectedSiblings(_ kind: Configuration.Remote.Kind) async throws {
    let backing = ProcessInfo.processInfo.environment["DIMHOP_TEST_\(kind.rawValue.uppercased())_ROOT"]
    guard kind == .icloud || backing != nil else { return }
    let fixture = try Fixture(network: kind == .icloud ? nil : kind)
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let destination = backing.map(URL.local) ?? fixture.remote
    let collection = "Photos-\(UUID())"
    defer { try? fm.removeItem(at: destination.appending(path: collection)) }
    var selected = Set<String>()
    for index in 0..<12 {
        let album = collection + "/\(index)-album"
        let file = album + "/Originals/写真 #1.png"
        try fm.createDirectory(at: fixture.local.appending(path: album + "/Originals"), withIntermediateDirectories: true)
        try Data([UInt8(index)]).write(to: fixture.local.appending(path: file))
        try Data().write(to: fixture.local.appending(path: collection + "/\(index)-notes.txt"))
        try Data().write(to: fixture.local.appending(path: album + "/.DS_Store"))
        selected.insert(file)
    }
    var requested = selected
    if try fixture.local.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false,
       let path = requested.sorted().first {
        requested.remove(path)
        requested.insert(path.uppercased())
        requested.insert(collection + "/0-album/.DS_STORE")
    }
    let result = try await fixture.engine.run(inventory: [:], uploadSelection: requested)
    #expect(result.errors.isEmpty)
    let uploaded = Set(result.remote.compactMap { $0.value.isDirectory == true ? nil : $0.key })
    #expect(uploaded == selected)
    for path in uploaded {
        #expect(try Data(contentsOf: destination.appending(path: path)) == Data(contentsOf: fixture.local.appending(path: path)))
        #expect(try fixture.engine.isUploaded(path))
    }
}

@Test func queuedUploadRechecksRenamesAndLinksWithoutCreatingStaleParents() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let old = "Old/Before.txt", new = "After.txt", link = "Outside"
    try fm.createDirectory(at: fixture.local.appending(path: "Old"), withIntermediateDirectories: false)
    let bytes = Data("queued bytes".utf8)
    try bytes.write(to: fixture.local.appending(path: old))
    try fm.moveItem(at: fixture.local.appending(path: old), to: fixture.local.appending(path: new))
    try fm.createSymbolicLink(at: fixture.local.appending(path: link), withDestinationURL: fixture.root)
    let stale: Set<String> = [old, link, link + "/cloud"]
    let mixed = try await fixture.engine.run(inventory: [:], uploadSelection: stale.union([new]))
    #expect(mixed.errors.isEmpty)
    #expect(try Data(contentsOf: fixture.remote.appending(path: new)) == bytes)
    #expect(Set(try fm.contentsOfDirectory(atPath: fixture.remote.path)) == [new])
    let logURL = RemoteLog(stateDirectory: fixture.engine.stateDirectory, profileID: fixture.engine.profile.id).file
    let before = try String(contentsOf: logURL, encoding: .utf8)
    let nothingLeft = try await fixture.engine.run(inventory: mixed.remote, uploadSelection: stale)
    #expect(nothingLeft.errors.isEmpty)
    #expect(nothingLeft.remote == mixed.remote)
    let skipped = try String(contentsOf: logURL, encoding: .utf8).dropFirst(before.count)
    #expect(skipped.contains("skipped · \(old) · source no longer exists"))
    #expect(skipped.contains("skipped · \(link) · symbolic link"))
    #expect(!skipped.contains("rcd["))
}

@Test func folderUploadsAndVerificationIncludeSubtreesBesideIgnoredFiles() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let folder = fixture.local.appending(path: "Folder")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    for index in 0..<8 {
        try Data().write(to: folder.appending(path: ".dimhop-partial-\(index)"))
        let child = folder.appending(path: "album-\(index)")
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        try Data([UInt8(index)]).write(to: child.appending(path: "Photo.jpg"))
    }
    let first = try await fixture.engine.run(inventory: [:], uploadSelection: ["Folder", "Folder/album-0", "Folder/album-0/Photo.jpg"])
    #expect(first.errors.isEmpty)
    for index in 0..<8 {
        let path = "Folder/album-\(index)/Photo.jpg"
        #expect(try Data(contentsOf: fixture.remote.appending(path: path)) == Data([UInt8(index)]))
    }
    #expect(!first.remote.keys.contains { $0.contains(".dimhop-partial-") })
    #expect(try fixture.engine.isUploaded("Folder"))
    let added = "Folder/album-5/Later.txt"
    try Data([9]).write(to: fixture.local.appending(path: added))
    #expect(try !fixture.engine.isUploaded("Folder"))
    let full = try await fixture.engine.run(inventory: first.remote)
    #expect(full.errors.isEmpty)
    #expect(try Data(contentsOf: fixture.remote.appending(path: added)) == Data([9]))
    #expect(try fixture.engine.isUploaded("Folder"))
}

@Test func retryOnlyUploadsTheFailedSelectionAndLeavesOtherSiblingsAlone() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let release = fixture.root.appending(path: "resume")
    var engine = fixture.engine
    engine.session = fixtureSession { method, params, next in
        if method == "operations/mkdir", params["remote"] as? String == "Album", !FileManager.default.fileExists(atPath: release.path) {
            throw DimhopError("fixture failure")
        }
        return try await next()
    }
    try fm.createDirectory(at: fixture.local.appending(path: "Album"), withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: fixture.local.appending(path: "Link"), withDestinationURL: fixture.root)
    for path in ["OK.txt", "Album/Retry.txt", "Album/Unselected.txt"] {
        try Data([7]).write(to: fixture.local.appending(path: path))
    }
    let first = try await engine.run(inventory: [:], uploadSelection: ["OK.txt", "Link", "Album/Retry.txt"])
    #expect(first.errors == ["Album · fixture failure"])
    #expect(first.retryUploads == ["Album/Retry.txt"])
    #expect(try Data(contentsOf: fixture.remote.appending(path: "OK.txt")) == Data([7]))
    try Data().write(to: release)
    let retry = try await engine.run(inventory: first.remote, uploadSelection: first.retryUploads)
    #expect(retry.errors.isEmpty && retry.retryUploads.isEmpty)
    #expect(try Data(contentsOf: fixture.remote.appending(path: "Album/Retry.txt")) == Data([7]))
    #expect(!fm.fileExists(atPath: fixture.remote.appending(path: "Album/Unselected.txt").path))
    #expect(!fm.fileExists(atPath: fixture.remote.appending(path: "Link").path))
}

@Test(arguments: ["connect: no route to host", "i/o timeout"])
func interruptedUploadResumesWithTheRemainingFiles(_ reason: String) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let reachable = fixture.root.appending(path: "reconnected")
    let files = ["A.txt", "B.txt", "C.txt"]
    var engine = fixture.engine
    engine.session = fixtureSession { method, params, next in
        if method == "operations/stat", let path = params["remote"] as? String, path != "A.txt",
           !FileManager.default.fileExists(atPath: reachable.path) {
            throw DimhopError(reason)
        }
        return try await next()
    }
    for name in files { try Data(name.utf8).write(to: fixture.local.appending(path: name)) }
    let first = try await engine.run(inventory: [:], uploadSelection: Set(files))
    #expect(first.errors == ["B.txt · " + reason])
    #expect(first.retryUploads == ["B.txt", "C.txt"])
    #expect(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.remote.path)) == ["A.txt"])

    try Data().write(to: reachable)
    let retry = try await engine.run(inventory: first.remote, uploadSelection: first.retryUploads)
    #expect(retry.errors.isEmpty && retry.retryUploads.isEmpty)
    for name in files { #expect(try Data(contentsOf: fixture.remote.appending(path: name)) == Data(name.utf8)) }
}

@Test @MainActor func skippedUploadDoesNotRepeatOnTheNextSync() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let profile = fixture.engine.profile
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    defer { sync.stopSync(profile.id) }
    sync.configure(Configuration(general: .init(icloud_path: fixture.remote.path), remote: [profile]))
    try await waitForSyncState("initial sync") { if case .ready = sync.phases[profile.id] { true } else { false } }
    let link = fixture.local.appending(path: "Link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.root)
    sync.prioritizeUploads([link], force: true)
    let log = sync.logsDirectory.appending(path: profile.id + ".log")
    let skipped = "skipped · Link · symbolic link"
    try await waitForSyncState("stale upload finished") {
        (try? String(contentsOf: log, encoding: .utf8))?.contains(skipped) == true && !sync.isUploading("Link", in: profile)
    }
    let previous = sync.phases[profile.id]
    sync.requestSync()
    try await waitForSyncState("next scheduled sync finished") {
        if case .ready = sync.phases[profile.id] { return previous != sync.phases[profile.id] }
        return false
    }
    let messages = try String(contentsOf: log, encoding: .utf8)
    #expect(messages.components(separatedBy: skipped).count == 2)
    #expect(!messages.contains("ERROR · upload"))
    #expect(!FileManager.default.fileExists(atPath: fixture.remote.appending(path: "Link").path))
}

@Test @MainActor func photoBatchKeepsThumbnailsAndDoesNotInvalidateTheListingPerFile() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let profile = fixture.engine.profile
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    defer { sync.stopSync(profile.id) }
    sync.configure(Configuration(general: .init(icloud_path: fixture.remote.path), remote: [profile]))
    try await waitForSyncState("initial listing") { if case .ready = sync.phases[profile.id] { true } else { false } }
    let baseline = sync.revision
    let directory = fixture.local.appending(path: "Photos")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let bitmap = try #require(CGContext(data: nil, width: 24, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try MediaThumbnail.png(#require(bitmap.makeImage()))
    for index in 0..<24 { try image.write(to: directory.appending(path: "photo-\(index).png")) }
    let rows = try BrowserModel.list(directory, search: "", hidden: false, order: .name, ascending: true,
                                     mirror: fixture.local, inventory: [:])
    var item = try #require(rows.first)
    let thumbnail = try #require(await sync.thumbnail(for: item))
    sync.prioritizeUploads([directory], force: true)
    item.uploading = true
    #expect(sync.cachedThumbnail(for: item) === thumbnail)
    try await waitForSyncState("photo batch uploaded") {
        sync.files(for: profile).count == 25 && !sync.isUploading("Photos", in: profile)
    }
    #expect(sync.revision - baseline < 6)
    item.uploading = false
    item.syncStorage = .available
    #expect(sync.cachedThumbnail(for: item) === thumbnail)
}

@Test func remoteAuthenticationSettingsAreScopedToTheirProtocols() throws {
    func profile(_ kind: String, _ options: String, path: String = "share") throws -> Configuration.Remote {
        let toml = "[[remote]]\nid='test'\ntype='\(kind)'\nhost='fixture'\nremote_path='\(path)'\n" + options
        return try #require(Configuration.decode(Data(toml.utf8)).remotes.first)
    }
    #expect(try !profile("sftp", "ssh_config='~/.ssh/config'").usesPassword)
    #expect(try profile("sftp", "auth='password'\nuser='test'").usesPassword)
    #expect(try !profile("smb", "auth='kerberos'\nkerberos_ccache='FILE:/tmp/ticket'").usesPassword)
    #expect(try !profile("smb", "auth='guest'").usesPassword)
    #expect(try profile("ftps", "user='test'\ntls_mode='implicit'").defaultPort == 990)
    #expect(try !profile("nfs", "nfs_version=3\nmount_port=43210", path: "/export").usesPassword)
    #expect(try profile("rsync", "", path: "archive/nested").defaultPort == 873)
    #expect(throws: Error.self) { try profile("smb", "auth='agent'") }
    #expect(throws: Error.self) { try profile("ftps", "ca_cert='/tmp/ca'") }
    #expect(throws: Error.self) { try profile("nfs", "", path: "relative") }
    #expect(throws: Error.self) { try profile("sftp", "auth='key'\nuser='test'") }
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
    try Data("another external edit".utf8).write(to: remote)
    #expect(try await fixture.engine.run().conflicts == 1)
    #expect(try Data(contentsOf: local) == Data("abcd".utf8))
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
    let hook: TestRclone.Intercept = { method, params, _ in
        let path = params["remote"] as? String ?? params["srcRemote"] as? String ?? ""
        let file: [String: Any] = ["Path": relative, "Size": data.count, "IsDir": false, "ModTime": date]
        switch method {
        case "operations/list":
            if (params["opt"] as? [String: Bool])?["recurse"] == true { throw DimhopError("fixture recursive listing unavailable") }
            return ["list": path.isEmpty ? [["Path": folder, "Size": -1, "IsDir": true, "ModTime": ""]] : [file]]
        case "operations/stat":
            if path.utf8.elementsEqual(relative.utf8) { return ["item": file] }
            return ["item": NSNull()]
        case "operations/copyfile" where path.utf8.elementsEqual(relative.utf8):
            let root = try #require(params["dstFs"] as? String)
            let name = try #require(params["dstRemote"] as? String)
            try data.write(to: URL(fileURLWithPath: root).appending(path: name))
            return [:]
        default: throw DimhopError("unexpected request · \(method) \(path)")
        }
    }
    let settings = Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: remote), remote: [fixture.engine.profile])
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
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
    let engine = SyncEngine(profile: profile, iCloud: fixture.remote, executable: fixture.engine.executable, stateDirectory: fixture.engine.stateDirectory, session: fixtureSession(hook))
    let retried = try await engine.fetch(path)
    #expect(try Data(contentsOf: retried.url) == data)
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

@Test func subprocessStreamsDiagnosticsBeforeItTimesOut() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "dimhop-log-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let log = RemoteLog(stateDirectory: root.appending(path: "Sync"), profileID: "test")
    let task = Task {
        try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                                 ["-c", "printf 'fixture stdout'; printf 'live stderr line\\npartial tail' >&2; exec /bin/sleep 5"],
                                 timeLimit: 1.4) { data in
            log.append(String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init))
        }
    }
    defer { task.cancel() }
    let deadline = ContinuousClock.now + .seconds(1)
    while !FileManager.default.fileExists(atPath: log.file.path), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(try String(contentsOf: log.file, encoding: .utf8) == "live stderr line\n")
    await #expect(throws: DimhopError.self) { try await task.value }
    #expect(try String(contentsOf: log.file, encoding: .utf8) == "live stderr line\npartial tail\n")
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

    let offline = SyncEngine(profile: fixture.engine.profile, iCloud: fixture.remote,
                             executable: URL(fileURLWithPath: "/usr/bin/false"), stateDirectory: fixture.engine.stateDirectory)
    let removed = try offline.removeLocalCopy(path)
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
    #expect(try Data(contentsOf: await fixture.engine.fetch(path).url) == contents)

    let different = Data("edit".utf8)
    try different.write(to: local)
    #expect(throws: DimhopError.self) { try offline.removeLocalCopy(path) }
    #expect(try Data(contentsOf: local) == different)
    #expect(try Data(contentsOf: remote) == contents)
    try fm.removeItem(at: remote)
    #expect(throws: DimhopError.self) { try offline.removeLocalCopy(path) }
    #expect(try Data(contentsOf: local) == different)
}

@Test @MainActor func externalRemoteEditsRefreshOnOpenAndCommandR() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fs = FileManager.default
    let profile = f.engine.profile
    let first = Data("aaaa".utf8), second = Data("bbbb".utf8), localEdit = Data("unsent".utf8)
    let originalDate = Date(timeIntervalSince1970: 1_700_000_100)
    let updatedDate = originalDate.addingTimeInterval(-60) // A restore from backup can move the modification date backwards.
    func writeRemote(_ name: String, _ contents: Data, _ date: Date) throws {
        let file = f.remote.appending(path: name)
        try contents.write(to: file)
        try fs.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }
    try fs.createDirectory(at: f.remote.appending(path: "sub"), withIntermediateDirectories: true)
    for name in ["open.txt", "refresh.txt", "edited.txt", "only.txt", "sub/nested.txt"] {
        try writeRemote(name, first, originalDate)
    }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    let settings = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: f.remote.path), remote: [profile])
    sync.configure(settings)
    try await waitForSyncState("initial inventory") { if case .ready = sync.phases[profile.id] { true } else { false } }
    sync.stopSync(profile.id) // Exercise explicit reads independently of the periodic worker.
    let model = BrowserModel()
    model.connect(settings, sync: sync, at: f.local)
    for name in ["open.txt", "edited.txt", "sub/nested.txt"] { _ = try await sync.materialize(f.local.appending(path: name)) }
    #expect(try await f.engine.run().errors.isEmpty) // These copies have journal entries.
    let refreshed = f.local.appending(path: "refresh.txt")
    _ = try await sync.materialize(refreshed) // This copy still has only its download receipt.
    model.syncChanged()
    try await waitForSyncState("cached row") { model.items.first { $0.name == "open.txt" }?.storage == .available }
    let open = try #require(model.items.first { $0.name == "open.txt" })
    for name in ["open.txt", "refresh.txt", "edited.txt", "sub/nested.txt"] { try writeRemote(name, second, updatedDate) }
    try localEdit.write(to: f.local.appending(path: "edited.txt"))

    #expect(try Data(contentsOf: await model.localURL(for: open)) == second)
    let edited = try #require(model.items.first { $0.name == "edited.txt" })
    #expect(try Data(contentsOf: await model.localURL(for: edited)) == localEdit)
    model.refresh()
    try await waitForSyncState("⌘R updates existing copy") { (try? Data(contentsOf: refreshed)) == second }
    #expect(try Data(contentsOf: f.local.appending(path: "edited.txt")) == localEdit)
    #expect(try Data(contentsOf: f.remote.appending(path: "edited.txt")) == second)
    #expect(!fs.fileExists(atPath: f.local.appending(path: "only.txt").path))
    #expect(try Data(contentsOf: f.local.appending(path: "sub/nested.txt")) == first)
    model.syncChanged()
    try await waitForSyncState("updated badge and metadata") {
        model.items.contains { $0.name == "refresh.txt" && $0.modified == updatedDate && $0.storage == .available }
    }
}

@Test @MainActor func browserShowsCachedMediaThenRefreshesTheDisplayedRevision() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let names = ["photo.svg", "document.pdf", "notes.txt"]
    let original = Data("original".utf8), updated = Data("updated on server".utf8)
    func photo(width: Int) -> Data {
        Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(width)\" height=\"12\"><rect width=\"8\" height=\"8\"/></svg>".utf8)
    }
    for name in names {
        try (name == "photo.svg" ? photo(width: 16) : original).write(to: f.remote.appending(path: name))
    }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: f.remote.path), remote: [f.engine.profile])
    sync.configure(config)
    try await waitForSyncState("initial listing") { if case .ready = sync.phases[f.engine.profile.id] { true } else { false } }
    sync.stopSync(f.engine.profile.id)
    for name in names { _ = try await sync.materialize(f.local.appending(path: name)) }
    let model = BrowserModel()
    model.connect(config, sync: sync, at: f.local)
    try await waitForSyncState("downloaded files in browser") { model.items.count == names.count }
    let pdf = try #require(model.items.first { $0.name == names[1] })
    try updated.write(to: f.remote.appending(path: pdf.name))
    var shown: [Data] = []
    try await model.presentReadOnlyPreview(pdf) { shown.append(try Data(contentsOf: $0)) }
    #expect(shown == [original, updated])
    shown.removeAll()
    try await model.presentReadOnlyPreview(pdf) { shown.append(try Data(contentsOf: $0)) }
    #expect(shown == [updated])

    let image = try #require(model.items.first { $0.name == names[0] })
    try photo(width: 128).write(to: f.remote.appending(path: image.name))
    var widths: [CGFloat] = []
    try await model.previewImages([image], queue: ImagePreviewQueue(count: 1)) { _, result in
        if case .success(let image) = result { widths.append(image.size.width) }
    }
    #expect(widths == [16, 128])

    let text = try #require(model.items.first { $0.name == names[2] })
    #expect(model.cachedPreview(for: text) == nil)
    try updated.write(to: f.remote.appending(path: text.name))
    #expect(try Data(contentsOf: await model.localURL(for: text)) == updated)
}

@Test func staleDownloadsCanBeEvictedOfflineButLocalEditsSurvive() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let name = "file.txt", remote = f.remote.appending(path: "file.txt"), local = f.local.appending(path: "file.txt")
    try Data("old".utf8).write(to: remote)
    _ = try await f.engine.fetch(name)
    try Data("external revision".utf8).write(to: remote)
    let inventory = try await f.engine.listDirectory("")
    let latest = try #require(inventory[name])
    let offline = SyncEngine(profile: f.engine.profile, iCloud: f.remote, executable: URL(fileURLWithPath: "/usr/bin/false"),
                             stateDirectory: f.engine.stateDirectory)
    let rows = try BrowserModel.list(f.local, search: "", hidden: false, order: .name, ascending: true,
                                     mirror: f.local, inventory: inventory, cacheInspector: offline)
    let row = try #require(rows.first)
    #expect(row.storage == .outdated && row.needsDownload && row.canRemoveLocalCopy)
    #expect(row.size == latest.size && row.modified == latest.date)
    #expect(try offline.removeLocalCopy(name, expectedRemote: latest).stamp == latest)
    #expect(!FileManager.default.fileExists(atPath: local.path))
    #expect(try Data(contentsOf: remote) == Data("external revision".utf8))
    #expect(try Data(contentsOf: await f.engine.fetch(name).url) == Data("external revision".utf8))
    try Data("unsent local change".utf8).write(to: local)
    #expect(throws: DimhopError.self) { try offline.removeLocalCopy(name, expectedRemote: latest) }
    #expect(try Data(contentsOf: local) == Data("unsent local change".utf8))
}

@Test @MainActor func finderFetchingANewVersionAlsoReplacesDimhopsOldCopy() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let profile = f.engine.profile
    let remote = f.remote.appending(path: "note.txt")
    try Data("original".utf8).write(to: remote)
    let local = try await f.engine.fetch("note.txt").url
    try Data("changed by another client".utf8).write(to: remote)
    let files = try await f.engine.listDirectory("")
    let index = RemoteInventory(identity: profile.identity(icloud: f.remote), files: files, directories: ["": Date()], trees: [:])
    index.save(f.engine.stateDirectory.appending(path: "Listings/\(profile.id).json"))
    RemoteInventory.finishPendingWrites()
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    sync.configure(.init(general: .init(icloud_path: f.remote.path), remote: [profile]))
    sync.stopSync(profile.id)
    try await waitForSyncState("network available") { sync.gate == .open }
    let listing = try await sync.providerRequest(.init(.list, domain: profile.id, id: "root"), transaction: f.root)
    let entry = try #require(listing.entries.first { $0.name == "note.txt" })
    _ = try await sync.providerRequest(.init(.fetch, domain: profile.id, id: entry.id, version: entry.contentVersion), transaction: f.root)
    #expect(try Data(contentsOf: f.root.appending(path: "output")) == Data(contentsOf: remote))
    #expect(try Data(contentsOf: local) == Data(contentsOf: remote))
}

@Test @MainActor func aFailedRefreshLeavesTheStaleCopyEvictableAndUpdatesItsSibling() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let profile = f.engine.profile
    let blocked = f.root.appending(path: "fail-first-read")
    let first = f.local.appending(path: "a"), other = f.local.appending(path: "b")
    for name in ["a", "b"] { try Data("old".utf8).write(to: f.remote.appending(path: name)) }
    let hook: TestRclone.Intercept = { method, parameters, next in
        if method == "operations/copyfile", parameters["srcRemote"] as? String == "a",
           FileManager.default.fileExists(atPath: blocked.path) { throw DimhopError("fixture: failed read") }
        return try await next()
    }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: f.remote.path), remote: [profile])
    sync.configure(config)
    try await waitForSyncState("initial sync") { if case .ready = sync.phases[profile.id] { true } else { false } }
    sync.stopSync(profile.id)
    let model = BrowserModel()
    model.connect(config, sync: sync, at: f.local)
    for file in [first, other] {
        _ = try await sync.materialize(file)
        try Data("externally revised".utf8).write(to: f.remote.appending(path: file.lastPathComponent))
    }
    try Data().write(to: blocked)
    model.refresh()
    try await waitForSyncState("failed download is reported after the listing succeeds") { model.listingStatus?.detail?.contains("failed read") == true }
    #expect(try Data(contentsOf: first) == Data("old".utf8))
    #expect(try Data(contentsOf: other) == Data("externally revised".utf8))
    model.syncChanged()
    try await waitForSyncState("retry and eviction are available") {
        model.items.contains { $0.name == "a" && $0.storage == .outdated && $0.canRemoveLocalCopy }
    }
    try await sync.removeLocalCopies([first], title: "Remove local copy")
    #expect(!FileManager.default.fileExists(atPath: first.path))
    try FileManager.default.removeItem(at: blocked)
    #expect(try Data(contentsOf: await sync.materialize(first)) == Data("externally revised".utf8))
}

@Test func failedUpdateKeepsTheOldCopyAndAnEditDuringRetryWins() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let name = "item", remote = f.remote.appending(path: "item"), local = f.local.appending(path: "item")
    try Data("old".utf8).write(to: remote)
    _ = try await f.engine.fetch(name)
    try Data("new version".utf8).write(to: remote)
    let current = try await f.engine.listDirectory("")
    var engine = f.engine
    engine.session = fixtureSession { method, _, next in
        if method == "operations/copyfile" { throw DimhopError("test: interrupted download") }
        return try await next()
    }
    await #expect(throws: DimhopError.self) { try await engine.fetch(name) }
    #expect(try Data(contentsOf: local) == Data("old".utf8))
    #expect(try engine.changedCopies(in: current).outdated == [name])
    engine.session = fixtureSession { method, _, next in
        let result = try await next()
        if method == "operations/copyfile" { try Data("edited during transfer".utf8).write(to: local) }
        return result
    }
    await #expect(throws: DimhopError.self) { try await engine.fetch(name) }
    #expect(try Data(contentsOf: local) == Data("edited during transfer".utf8))
    #expect(try Data(contentsOf: remote) == Data("new version".utf8))
    #expect(try engine.changedCopies(in: current).edited == [name])
    #expect(throws: DimhopError.self) { try engine.removeLocalCopy(name, expectedRemote: current[name]) }
}

@Test @MainActor func aCachedVideoStreamsItsNewRevisionAndInstallsOnlyVerifiedBytes() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let name = "movie.mp4", remote = f.remote.appending(path: "movie.mp4")
    let initial = Data("old video".utf8), updated = Data("new video revision".utf8)
    try initial.write(to: remote)
    let local = try await f.engine.fetch(name).url
    let reads = DownloadReadQueue()
    #expect(try await f.engine.videoPlayback(name, reads: reads).source == nil)
    try updated.write(to: remote)
    let playback = try await f.engine.videoPlayback(name, reads: reads)
    let stream = try #require(playback.source)
    #expect(try await stream.bytes(at: 0, until: 3) == updated.prefix(3))
    #expect(try Data(contentsOf: local) == initial)
    _ = try await stream.complete { _ in }
    #expect(try Data(contentsOf: local) == updated)
    #expect(try await f.engine.videoPlayback(name, reads: reads).source == nil)
    try Data("another server revision".utf8).write(to: remote)
    let next = try await f.engine.videoPlayback(name, reads: reads)
    let interrupted = try #require(next.source)
    try Data("unsent local recording".utf8).write(to: local)
    await #expect(throws: RemoteVideoSource.Stale.self) { try await interrupted.complete { _ in } }
    #expect(try Data(contentsOf: local) == Data("unsent local recording".utf8))
}

@Test func tomlUsesOnlyDeclaredActionBindingsAndReservesMirrorLocations() throws {
    let valid = """
    [keybindings]
    new_tab = "g"
    remove_local_copy = ["Cmd+Ctrl+D", "e"]
    """
    let config = try TOMLDecoder().decode(Configuration.self, from: Data(valid.utf8))
    #expect(config.bindings["Cmd+T"] == nil)
    #expect(config.bindings["g"] == .newTab)
    #expect(config.bindings["Cmd+Ctrl+D"] == .removeLocalCopy)
    #expect(config.bindings["h"] == nil && config.bindings["e"] == .removeLocalCopy)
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
    #expect(throws: DimhopError.self) { try Configuration.decode(Data(invalid.utf8)) }
    let automatic = try Configuration.decode(Data("""
    [[remote]]
    id = "one"
    type = "icloud"
    remote_path = "one"
    """.utf8))
    #expect(automatic.remotes[0].root.path == Configuration.Remote.mirrors.appending(path: "one").path)
    #expect(throws: DimhopError.self) { try Configuration.decode(Data("[general]\nicloud_path = '~/Library/CloudStorage'".utf8)) }
}

@Test(arguments: [Configuration.Remote.Kind.sftp, .smb, .ftps, .rsync, .nfs])
@MainActor func networkRoundTrip(_ kind: Configuration.Remote.Kind) async throws {
    guard let backingPath = ProcessInfo.processInfo.environment["DIMHOP_TEST_\(kind.rawValue.uppercased())_ROOT"] else { return }
    let fixture = try Fixture(network: kind)
    defer { fixture.cleanUp() }
    let remote = URL.local(backingPath)
    let unique = UUID().uuidString
    let artwork = unique + "-写真 #1.png"
    let rgba = try #require(CGContext(data: nil, width: 180, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    rgba.setFillColor(CGColor(red: 0.25, green: 0.7, blue: 0.4, alpha: 1))
    rgba.fill(CGRect(x: 0, y: 0, width: 180, height: 90))
    try MediaThumbnail.png(#require(rgba.makeImage())).write(to: remote.appending(path: artwork))
    let videoFixture = ProcessInfo.processInfo.environment["DIMHOP_TEST_THUMBNAIL_VIDEO"]
    let movie = unique + "-frame.mov"
    if let videoFixture { try FileManager.default.copyItem(at: URL(fileURLWithPath: videoFixture), to: remote.appending(path: movie)) }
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
    let artworkStamp = try #require(try await fixture.engine.listDirectory("")[artwork])
    let thumbnail = try await fixture.engine.thumbnail(artwork, stamp: artworkStamp, reads: DownloadReadQueue())
    let icon = try #require(NSBitmapImageRep(data: thumbnail))
    #expect(icon.pixelsWide == 96 && icon.pixelsHigh == 48)
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: artwork).path))
    if videoFixture != nil && kind != .rsync {
        let movieStamp = try #require(try await fixture.engine.listDirectory("")[movie])
        let frame = try await fixture.engine.thumbnail(movie, stamp: movieStamp, reads: DownloadReadQueue())
        #expect(NSBitmapImageRep(data: frame)?.pixelsWide == 96)
        #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: movie).path))
    }
    let direct = try await fixture.engine.listDirectory(nested)
    #expect(Set(direct.keys) == [path, nested + "/Empty"])
    #expect(direct[nested + "/Empty"]?.isDirectory == true)
    let outcome = try await fixture.engine.run()
    #expect(outcome.errors.isEmpty)
    #expect(outcome.remote[nested]?.isDirectory == true)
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
    _ = try fixture.engine.removeLocalCopy(outbound)
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: outbound).path))
    #expect(try Data(contentsOf: await fixture.engine.fetch(outbound).url) == Data("upload".utf8))
    let stamp = try #require(direct[path])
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
    let held = DeletionRegister.Entry.prefix + UUID().uuidString
    try await fixture.engine.relocate(.init(source: folderTarget, destination: held, expected: .folder, holdingPath: held))
    #expect(try await fixture.engine.listDirectory("")[held] == nil)
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: folderTarget).path))
    let exported = fixture.root.appending(path: "restored")
    try await fixture.engine.exportHeld(held, stamp: .folder, to: exported)
    #expect(try Data(contentsOf: exported.appending(path: "Renamed.txt")) == Data("download".utf8))
    #expect(FileManager.default.fileExists(atPath: exported.appending(path: "Empty").path))
    try await fixture.engine.relocate(.init(source: held, destination: folderTarget, expected: .folder, holdingPath: held))
    let removedStamp = try #require(outcome.remote[removed])
    try await fixture.engine.relocate(RemoteRelocation(source: removed, destination: nil, expected: removedStamp))
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: removed).path))
    #expect(try await fixture.engine.listDirectory("")[removed] == nil)
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: ".dimhop-trash").path))
    try await fixture.engine.relocate(RemoteRelocation(source: folderTarget, destination: nil, expected: .folder))
    #expect(!FileManager.default.fileExists(atPath: remote.appending(path: newFile).path))

    let changedName = unique + "-外部更新.txt"
    let external = remote.appending(path: changedName)
    try Data("before".utf8).write(to: external)
    let downloaded = try await fixture.engine.fetch(changedName).url
    try Data("second".utf8).write(to: external)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: external.path)
    #expect(try Data(contentsOf: await fixture.engine.fetch(changedName).url) == Data("second".utf8))
    try Data("third revision".utf8).write(to: external)
    let latest = try #require(try await fixture.engine.listDirectory("")[changedName])
    #expect(try fixture.engine.removeLocalCopy(changedName, expectedRemote: latest).stamp == latest)
    #expect(!FileManager.default.fileExists(atPath: downloaded.path))
    #expect(try Data(contentsOf: await fixture.engine.fetch(changedName).url) == Data("third revision".utf8))

    if kind == .rsync {
        let guarded = unique + "-file123.txt"
        try Data([22]).write(to: remote.appending(path: guarded))
        for suffix in ["file*.txt", ##"literal\#012]?"##, "line\nbreak"] {
            let literal = unique + "-" + suffix
            try Data([77]).write(to: remote.appending(path: literal))
            let stamp = try #require(try await fixture.engine.listDirectory("")[literal])
            #expect(try Data(contentsOf: await fixture.engine.fetch(literal).url) == Data([77]))
            try await fixture.engine.relocate(.init(source: literal, destination: nil, expected: stamp))
            #expect(!FileManager.default.fileExists(atPath: remote.appending(path: literal).path))
            #expect(try Data(contentsOf: remote.appending(path: guarded)) == Data([22]))
        }
        #expect(try Data(contentsOf: await fixture.engine.fetch(video).url) == bytes)
        let trace = RemoteLog(stateDirectory: fixture.engine.stateDirectory, profileID: fixture.engine.profile.id)
        #expect(try String(contentsOf: trace.file, encoding: .utf8).contains("rsync operations/list"))
        return
    }
    let playback = try await fixture.engine.videoPlayback(video.decomposedStringWithCanonicalMapping, reads: DownloadReadQueue())
    let source = try #require(playback.source)
    #expect(source.length == Int64(bytes.count))
    #expect(try await source.bytes(at: Int64(chunk * 2), until: source.length) == Data([1, 3, 5, 7]))
    #expect(try await source.bytes(at: Int64(chunk + 15), until: Int64(chunk + 19)) == Data(repeating: 0x89, count: 4))
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: video).path))
    let completed = try await source.complete { _ in }
    #expect(try Data(contentsOf: completed) == bytes)
    let log = RemoteLog(stateDirectory: fixture.engine.stateDirectory, profileID: fixture.engine.profile.id)
    let trace = try String(contentsOf: log.file, encoding: .utf8)
    #expect(trace.contains(" · INFO · rcd["))
    #expect(trace.contains("connected · \(kind.rawValue) 127.0.0.1"))
    #expect(trace.contains("operations/list · finished"))
    #expect(trace.contains("Copied ("))
}

@Test func additionalNetworkAuthentication() async throws {
    let env = ProcessInfo.processInfo.environment
    if let config = env["DIMHOP_TEST_SFTP_CONFIG"], let root = env["DIMHOP_TEST_SFTP_ROOT"] {
        let fixture = try Fixture(network: .sftp)
        defer { fixture.cleanUp() }
        let name = UUID().uuidString + ".txt"
        try Data([42]).write(to: URL.local(root).appending(path: name))
        for auth in [Configuration.Remote.Auth.password, .agent, .openssh] {
            var profile = fixture.engine.profile
            profile.auth = auth
            profile.key_file = nil
            if auth == .openssh {
                profile.host = "dimhop-fixture"
                let sshConfig = fixture.root.appending(path: "client.conf")
                let settings = "Host dimhop-fixture\n    RequestTTY force\n    RemoteCommand false\nHost *\n    Include \"" + config + "\"\n"
                try settings.write(to: sshConfig, atomically: true, encoding: .utf8)
                profile.ssh_config = sshConfig.path
                profile.user = nil
                profile.port = nil
                profile.known_hosts = nil
            }
            let engine = SyncEngine(profile: profile, iCloud: fixture.remote, executable: fixture.engine.executable,
                                    stateDirectory: fixture.engine.stateDirectory, lookupPassword: { _ in
                #expect(auth == .password)
                return env["DIMHOP_TEST_SFTP_PASSWORD"]
            })
            #expect(try await engine.listDirectory("")[name]?.size == 1)
            await engine.session.shutdown()
            if auth == .openssh {
                let emptyHosts = fixture.root.appending(path: "empty_known_hosts")
                try Data().write(to: emptyHosts)
                profile.known_hosts = emptyHosts.path
                let unknown = SyncEngine(profile: profile, iCloud: fixture.remote, executable: fixture.engine.executable,
                                         stateDirectory: fixture.engine.stateDirectory)
                await #expect(throws: (any Error).self) { try await unknown.listDirectory("") }
                await unknown.session.shutdown()
            }
        }
    }
    if let port = env["DIMHOP_TEST_SMB_NTLM_PORT"].flatMap(Int.init), let root = env["DIMHOP_TEST_SMB_ROOT"] {
        let fixture = try Fixture(network: .smb)
        defer { fixture.cleanUp() }
        let name = UUID().uuidString + ".txt"
        try Data([42]).write(to: URL.local(root).appending(path: name))
        var profile = fixture.engine.profile
        profile.auth = .password
        profile.user = "fixture"
        profile.domain = "WORKGROUP"
        profile.port = port
        let engine = SyncEngine(profile: profile, iCloud: fixture.remote, executable: fixture.engine.executable,
                                stateDirectory: fixture.engine.stateDirectory, lookupPassword: fixture.engine.lookupPassword)
        #expect(try await engine.listDirectory("")[name]?.size == 1)
        await engine.session.shutdown()
    }
    if let cache = env["DIMHOP_TEST_SMB_KERBEROS_CACHE"], let root = env["DIMHOP_TEST_SMB_ROOT"] {
        let fixture = try Fixture(network: .smb)
        defer { fixture.cleanUp() }
        let name = UUID().uuidString + ".txt"
        let contents = Data("Kerberos share".utf8)
        let marker = URL.local(root).appending(path: name)
        try contents.write(to: marker, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: marker) }
        var profile = fixture.engine.profile
        profile.auth = .kerberos
        profile.user = nil
        profile.kerberos_ccache = cache
        profile.spn = env["DIMHOP_TEST_SMB_SPN"]
        let engine = SyncEngine(profile: profile, iCloud: fixture.remote, executable: fixture.engine.executable,
                                stateDirectory: fixture.engine.stateDirectory, lookupPassword: { _ in
            Issue.record("Kerberos authentication requested a password")
            return nil
        })
        #expect(try await engine.listDirectory("")[name]?.size == Int64(contents.count))
        #expect(try Data(contentsOf: await engine.fetch(name).url) == contents)
        await engine.session.shutdown()
    }
    if let port = env["DIMHOP_TEST_FTPS_IMPLICIT_PORT"].flatMap(Int.init), let root = env["DIMHOP_TEST_FTPS_ROOT"] {
        let fixture = try Fixture(network: .ftps)
        defer { fixture.cleanUp() }
        let name = UUID().uuidString + ".txt"
        try Data([42]).write(to: URL.local(root).appending(path: name))
        var profile = fixture.engine.profile
        profile.tls_mode = .implicit
        profile.port = port
        let engine = SyncEngine(profile: profile, iCloud: fixture.remote, executable: fixture.engine.executable,
                                stateDirectory: fixture.engine.stateDirectory, lookupPassword: fixture.engine.lookupPassword)
        #expect(try await engine.listDirectory("")[name]?.size == 1)
        await engine.session.shutdown()
    }
}

@Test func routineSyncListsLocalDirectoriesWithoutWalkingRemoteOnlyArchives() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    for folder in [fixture.local.appending(path: "work"), fixture.remote.appending(path: "work"),
                   fixture.remote.appending(path: "archive/deep")] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let remoteFile = fixture.remote.appending(path: "work/report.txt")
    let localFile = fixture.local.appending(path: "work/report.txt")
    try Data("one".utf8).write(to: remoteFile)
    var engine = fixture.engine
    engine.session = fixtureSession { method, params, next in
        if method == "operations/list" {
            #expect((params["opt"] as? [String: Bool])?["recurse"] == false)
            #expect(["", "work"].contains(params["remote"] as? String ?? "?"))
        }
        return try await next()
    }
    _ = try await engine.fetch("work/report.txt")
    #expect(try await engine.run().errors.isEmpty)
    try Data("new remote revision".utf8).write(to: remoteFile)
    try Data([7]).write(to: fixture.local.appending(path: "work/upload.txt"))
    let result = try await engine.run()
    #expect(result.errors.isEmpty && result.remote["archive"] == .folder)
    #expect(result.remote["archive/deep"] == nil)
    #expect(try Data(contentsOf: localFile) == Data("new remote revision".utf8))
    #expect(try Data(contentsOf: fixture.remote.appending(path: "work/upload.txt")) == Data([7]))
    #expect(try await fixture.engine.listTree("archive")["archive/deep"] == .folder)
}

@Test @MainActor func unreachableRemoteWaitsBetweenTicksAndAcceptsAnImmediateManualRetry() async throws {
    actor Attempts {
        var count = 0
        func next() -> Int { count += 1; return count }
    }
    let attempts = Attempts()
    let f = try Fixture()
    defer { f.cleanUp() }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory) {
        fixtureSession { method, _, next in
            if method == "operations/list", await attempts.next() == 1 { throw URLError(.timedOut) }
            return try await next()
        }
    }
    let profile = f.engine.profile
    sync.configure(.init(general: .init(icloud_path: f.remote.path), remote: [profile]))
    defer { sync.stopSync(profile.id) }
    try await waitForSyncState("server timeout reported") { if case .failed = sync.phases[profile.id] { true } else { false } }
    for _ in 0..<3 { sync.requestSync() }
    #expect(await attempts.count == 1)
    #expect({ if case .failed = sync.phases[profile.id] { true } else { false } }())
    sync.syncNow(profile.id)
    try await waitForSyncState("explicit retry succeeds") { if case .ready = sync.phases[profile.id] { true } else { false } }
    #expect(await attempts.count == 2)
}

@Test @MainActor func foregroundDownloadBypassesBlockedBackgroundScan() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let filename = "Small.txt"
    let contents = Data(repeating: 0x61, count: 100)
    try contents.write(to: fixture.remote.appending(path: filename))
    for root in [fixture.local, fixture.remote] {
        let slow = root.appending(path: "Slow")
        try FileManager.default.createDirectory(at: slow, withIntermediateDirectories: true)
        try Data([1]).write(to: slow.appending(path: "cached.txt"))
    }
    let marker = fixture.root.appending(path: "background-started")
    let hook: TestRclone.Intercept = { method, params, next in
        if method == "operations/list", params["remote"] as? String == "Slow" {
            try Data().write(to: marker)
            try await Task.sleep(for: .seconds(8))
        }
        if method == "operations/copyfile" { try await Task.sleep(for: .milliseconds(150)) }
        return try await next()
    }
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    let config = Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile])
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
    let hook: TestRclone.Intercept = { _, _, next in
        if FileManager.default.fileExists(atPath: delay.path) { try await Task.sleep(for: .seconds(1)) }
        return try await next()
    }
    try Data().write(to: original)
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    let settings = Configuration(general: .init(zoxide_path: "/usr/bin/true", rclone_path: fixture.engine.executable.path,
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
    #expect(monitor.windowProgress.first?.completed == 27)
    stub.set(.init(available: true))
    try await waitFor { monitor.directions[file] == nil }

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

@Test @MainActor func sharingResolvesTheWholeSelectionBeforePresentingThePicker() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let folder = fixture.remote.appending(path: "旅行")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let plain = fixture.root.appending(path: "local.txt")
    let photo = "photo #1.txt"
    for file in [plain, folder.appending(path: photo), fixture.remote.appending(path: photo)] {
        try Data(file.lastPathComponent.utf8).write(to: file)
    }
    let profile = fixture.engine.profile
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: fixture.remote.path), remote: [profile])
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    sync.configure(config)
    defer { sync.stopSync(profile.id) }
    let model = BrowserModel()
    model.connect(config, sync: sync, at: fixture.local)
    let remoteFile = BrowserItem(url: fixture.local.appending(path: photo), directory: false, remoteOnly: true, managed: true)
    let remoteFolder = BrowserItem(url: fixture.local.appending(path: folder.lastPathComponent), directory: true, remoteOnly: true, managed: true)
    try await waitForSyncState("remote files listed") { sync.remotePath(remoteFile.url) && sync.remotePath(remoteFolder.url) }
    #expect(!fm.fileExists(atPath: remoteFile.url.path))
    #expect(!fm.fileExists(atPath: remoteFolder.url.path))
    var presentations = 0
    try await model.share([remoteFolder, .init(url: plain, directory: false), remoteFile]) { urls in
        presentations += 1
        #expect(urls.map(\.path) == [remoteFolder.url.path, plain.path, remoteFile.url.path])
        let nestedBytes = try Data(contentsOf: urls[0].appending(path: photo))
        let fileBytes = try Data(contentsOf: urls[2])
        #expect(nestedBytes == Data(photo.utf8))
        #expect(fileBytes == Data(photo.utf8))
        #expect(!sync.transfers.contains { $0.key.hasPrefix("download/") && $0.value.cancellable })
    }
    let missing = BrowserItem(url: fixture.local.appending(path: "absent"), directory: false, remoteOnly: true, managed: true)
    await #expect(throws: (any Error).self) {
        try await model.share([remoteFile, missing]) { _ in presentations += 1 }
    }
    try await model.share([]) { _ in presentations += 1 }
    #expect(presentations == 1)
}

@Test @MainActor func crossRemoteCutKeepsTheSourceUntilTheDestinationUploads() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let from = Configuration.Remote(id: "source", type: .icloud, remote_path: "source", backingRoot: fixture.local)
    let to = Configuration.Remote(id: "destination", type: .icloud, remote_path: "destination",
                                  backingRoot: fixture.root.appending(path: "destination-mirror"))
    let fm = FileManager.default
    let source = fixture.remote.appending(path: "source/notes.txt")
    let destination = fixture.remote.appending(path: "destination/notes.txt")
    try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
    let contents = Data("move after upload".utf8)
    try contents.write(to: source)
    let config = Configuration(general: .init(zoxide_data_dir: fixture.root.appending(path: "zoxide").path,
                                              icloud_path: fixture.remote.path), remote: [from, to])
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    sync.configure(config)
    defer { sync.stopSync(from.id); sync.stopSync(to.id) }
    let model = BrowserModel()
    model.connect(config, sync: sync, at: to.root)
    let mirrorFile = from.root.appending(path: "notes.txt")
    try await waitForSyncState("source listed") { sync.remotePath(mirrorFile) }
    sync.stopSync(to.id)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    model.cut([BrowserItem(url: mirrorFile, directory: false, remoteOnly: true, managed: true)], to: board)
    model.paste(from: board)
    try await waitForSyncState("destination unavailable") { model.error != nil }
    #expect(try Data(contentsOf: source) == contents)
    #expect(!fm.fileExists(atPath: destination.path))
    model.error = nil
    sync.syncNow(to.id)
    model.paste(from: board)
    try await waitForSyncState("move committed after retry") { !fm.fileExists(atPath: source.path) || model.error != nil }
    #expect(model.error == nil)
    #expect(!fm.fileExists(atPath: source.path))
    #expect(try Data(contentsOf: destination) == contents)
}

@Test func movingAFolderKeepsChildrenAddedAfterTheCopy() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let fm = FileManager.default
    let source = fixture.remote.appending(path: "Folder")
    let copy = fixture.root.appending(path: "Copy")
    try fm.createDirectory(at: source.appending(path: "Empty"), withIntermediateDirectories: true)
    try Data("first".utf8).write(to: source.appending(path: "first.txt"))
    try fm.copyItem(at: source, to: copy)
    try Data("late".utf8).write(to: source.appending(path: "late.txt"))
    let change = RemoteRelocation(source: "Folder", destination: nil, expected: .folder, copiedTo: copy)
    await #expect(throws: (any Error).self) { try await fixture.engine.relocate(change) }
    #expect(try Data(contentsOf: source.appending(path: "late.txt")) == Data("late".utf8))
    #expect(fm.fileExists(atPath: source.appending(path: "first.txt").path))
    try fm.copyItem(at: source.appending(path: "late.txt"), to: copy.appending(path: "late.txt"))
    try await fixture.engine.relocate(change)
    #expect(!fm.fileExists(atPath: source.path))
    #expect(try Data(contentsOf: copy.appending(path: "late.txt")) == Data("late".utf8))
}

@Test func rejectsUnrecognizedSettings() {
    for source in ["[sidebar]\ndefault_places = ['home']", "[preview]\nimage_layot = 'paged'",
                   "[[remote]]\nlocal_host = '127.0.0.1'", "[sidbar]\nvisible = true"] {
        #expect(throws: DimhopError.self) { try Configuration.decode(Data(source.utf8)) }
    }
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
    for file in [incoming, fixture.local.appending(path: uploaded.lastPathComponent), fixture.local.appending(path: next.lastPathComponent)] {
        try Data("contents".utf8).write(to: file)
    }
    let hook: TestRclone.Intercept = { method, params, next in
        if method == "operations/copyfile" {
            switch params["srcRemote"] as? String {
            case uploaded.lastPathComponent:
                try Data().write(to: firstStarted)
                try await Task.sleep(for: .milliseconds(400))
            case "Upload-2.txt":
                if !FileManager.default.fileExists(atPath: downloadFinished.path) { try Data().write(to: violation) }
            case "Incoming.txt":
                try await Task.sleep(for: .milliseconds(800))
                let result = try await next()
                try Data().write(to: downloadFinished)
                return result
            default: break
            }
        }
        return try await next()
    }
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    sync.configure(Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: fixture.remote.path), remote: [fixture.engine.profile]))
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
    for name in [shared, held] { try Data(name.utf8).write(to: fixture.remote.appending(path: name)) }
    let hook: TestRclone.Intercept = { method, params, next in
        if method == "operations/copyfile" {
            switch params["srcRemote"] as? String {
            case shared:
                let old = (try? Data(contentsOf: sharedLog)) ?? Data()
                try (old + Data("started\n".utf8)).write(to: sharedLog)
                while !FileManager.default.fileExists(atPath: release.path) { try await Task.sleep(for: .milliseconds(50)) }
            case held:
                try Data().write(to: heldLog)
                try await Task.sleep(for: .seconds(15))
            default: break
            }
        }
        return try await next()
    }
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory, makeSession: { fixtureSession(hook) })
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", rclone_path: fixture.engine.executable.path,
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

@Test @MainActor func externalDropStartsVisibleUploadDuringBlockedScan() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let marker = fixture.root.appending(path: "scanning")
    let inserted = fixture.local.appending(path: "Dropped.txt")
    let oldName = fixture.local.appending(path: "Renamed-away.txt")
    let src = fixture.root.appending(path: "source.txt")
    try Data("event".utf8).write(to: oldName)
    let profile = fixture.engine.profile
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory) {
        fixtureSession { method, params, next in
            if method == "operations/list", params["remote"] as? String == "" {
                try Data().write(to: marker)
                try await Task.sleep(for: .seconds(30))
            }
            if method == "operations/copyfile" { try await Task.sleep(for: .milliseconds(250)) }
            return try await next()
        }
    }
    defer { sync.stopSync(profile.id) }
    sync.configure(Configuration(general: .init(icloud_path: fixture.remote.path), remote: [profile]))
    try await waitForSyncState("background inventory started") { FileManager.default.fileExists(atPath: marker.path) }
    _ = try await Subprocess.run(URL(fileURLWithPath: "/bin/mv"), [oldName.path, src.path]).checked("fixture rename")
    _ = try await Subprocess.run(URL(fileURLWithPath: "/bin/cp"), [src.path, inserted.path]).checked("fixture copy")
    try await waitForSyncState("file event schedules scoped upload with badge and progress") {
        sync.isUploading(inserted.lastPathComponent, in: profile) && sync.transfers.values.contains { !$0.finished }
    }
    try await waitForSyncState("server received external drop") {
        (try? Data(contentsOf: fixture.remote.appending(path: inserted.lastPathComponent))) == Data("event".utf8)
    }
    let log = try String(contentsOf: sync.logsDirectory.appending(path: profile.id + ".log"), encoding: .utf8)
    #expect(!log.contains("skipped · Renamed-away.txt"))
}

@Test @MainActor func remoteOnlySiblingSurvivesRelaunchExpiryAndFailedRefresh() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let p = fixture.engine.profile
    let a = "dir_a/child_a", b = "dir_a/child_b"
    for path in [a, b] {
        try FileManager.default.createDirectory(at: fixture.remote.appending(path: path), withIntermediateDirectories: true)
    }
    try Data([42]).write(to: fixture.remote.appending(path: a + "/file.txt"))
    let config = Configuration(general: .init(icloud_path: fixture.remote.path), remote: [p])
    let index = fixture.engine.stateDirectory.appending(path: "Listings/" + p.id + ".json")
    let id = p.identity(icloud: config.iCloud)
    let first = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    first.configure(config)
    try await waitForSyncState("root folder listed") { first.files(for: p)["dir_a"] != nil }
    first.browse(p.root.appending(path: "dir_a"), in: p)
    try await waitForSyncState("visited directory indexed") { first.files(for: p)[b] != nil }
    _ = try await first.materialize(p.root.appending(path: a + "/file.txt"))
    first.stopSync(p.id)
    let cached = try #require(RemoteInventory.read(index, identity: id))
    RemoteInventory(identity: id, files: cached.files, directories: ["dir_a": .distantPast], trees: ["": .distantPast]).save(index)
    let restarted = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory) {
        fixtureSession { method, _, next in
            if method == "operations/list" { throw DimhopError("fixture offline server") }
            return try await next()
        }
    }
    defer { restarted.stopSync(p.id) }
    restarted.configure(config)
    let dir = p.root.appending(path: "dir_a")
    #expect(restarted.hasListing(for: dir, in: p))
    let model = BrowserModel()
    model.connect(config, sync: restarted, at: dir)
    #expect(Set(model.items.map(\.name)) == ["child_a", "child_b"])
    try await waitForSyncState("network gate open") { restarted.gate == .open }
    model.refresh()
    try await waitForSyncState("forced refresh failed") { restarted.listingStatus(for: dir, profile: p)?.detail != nil }
    #expect(restarted.files(for: p)[b] == .folder)
    #expect(Set(model.items.map(\.name)) == ["child_a", "child_b"])
    #expect(!FileManager.default.fileExists(atPath: p.root.appending(path: b).path))
}

@Test func iCloudFolderBadgeRequiresResidentDescendants() throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let dir = fixture.local.appending(path: "A/B")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appending(path: ".hidden")
    try Data([1]).write(to: file)
    try Data().write(to: dir.appending(path: ".DS_Store"))
    #expect(try ICloudTransfers.storageOfFolder(fixture.local) { $0.lastPathComponent == ".DS_Store" ? .localOnly : .available } == .available)
    #expect(try ICloudTransfers.storageOfFolder(fixture.local) { _ in .available } == .available)
    #expect(try ICloudTransfers.storageOfFolder(fixture.local) { $0.lastPathComponent == ".hidden" ? .remoteOnly : .available } == .remoteOnly)
    #expect(try ICloudTransfers.storageOfFolder(fixture.local) { $0.lastPathComponent == ".hidden" ? .localOnly : .available } == .localOnly)
    #expect(throws: CocoaError.self) {
        try ICloudTransfers.storageOfFolder(fixture.local) {
            if $0.lastPathComponent == "B" { throw CocoaError(.fileReadNoPermission) }
            return .available
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DIMHOP_TEST_CACHED_ICLOUD_DIRECTORY"] != nil))
func residentICloudFixtureHasASynchronizedFolderBadge() throws {
    let path = try #require(ProcessInfo.processInfo.environment["DIMHOP_TEST_CACHED_ICLOUD_DIRECTORY"])
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    #expect(try directory.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem == true)
    #expect(try ICloudTransfers.storageOfFolder(directory) == .available)
}

@Test @MainActor func finderProviderListsFetchesAndWritesWithOneExistingRcloneSession() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let profile = fixture.engine.profile
    let original = fixture.remote.appending(path: "existing.txt")
    try Data("body".utf8).write(to: original)
    let tx = fixture.root.appending(path: "transaction")
    try FileManager.default.createDirectory(at: tx, withIntermediateDirectories: true)
    let config = Configuration(general: .init(rclone_path: fixture.engine.executable.path, icloud_path: fixture.remote.path), remote: [profile])
    sync.configure(config)
    defer { sync.stopSync(profile.id) }
    try await waitForSyncState("inventory ready") { sync.files(for: profile)["existing.txt"] != nil }
    let rows = try await sync.providerRequest(.init(.list, domain: profile.id, id: "root"), transaction: tx)
    let entry = try #require(rows.entries.first { $0.name == "existing.txt" })
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: "existing.txt").path))
    _ = try await sync.providerRequest(.init(.fetch, domain: profile.id, id: entry.id, version: entry.contentVersion), transaction: tx)
    #expect(try Data(contentsOf: tx.appending(path: "output")) == Data("body".utf8))
    #expect(try Data(contentsOf: fixture.local.appending(path: "existing.txt")) == Data("body".utf8))
    try Data("created".utf8).write(to: tx.appending(path: "input"))
    let created = try await sync.providerRequest(.init(.create, domain: profile.id, id: "", parent: "root",
                                                       name: "item.txt", directory: false, hasContents: true), transaction: tx)
    let item = try #require(created.entries.first)
    #expect(try Data(contentsOf: fixture.remote.appending(path: "item.txt")) == Data("created".utf8))
    _ = try await sync.providerRequest(.init(.create, domain: profile.id, id: "", parent: "root",
                                             name: "empty.txt", directory: false), transaction: tx)
    #expect(try Data(contentsOf: fixture.remote.appending(path: "empty.txt")).isEmpty)
    let renamed = try await sync.providerRequest(.init(.modify, domain: profile.id, id: item.id, parent: "root",
                                                       name: "new.txt", version: item.contentVersion), transaction: tx)
    #expect(renamed.entries.first?.id == item.id)
    #expect(!FileManager.default.fileExists(atPath: fixture.remote.appending(path: "item.txt").path))
    await #expect(throws: (any Error).self) {
        try await sync.providerRequest(.init(.delete, domain: profile.id, id: item.id, version: Data("wrong".utf8)), transaction: tx)
    }
    _ = try await sync.providerRequest(.init(.delete, domain: profile.id, id: item.id, version: item.contentVersion), transaction: tx)
    #expect(!FileManager.default.fileExists(atPath: fixture.remote.appending(path: "new.txt").path))
    sync.configure(Configuration())
    try await waitForSyncState("removed profile data") {
        !FileManager.default.fileExists(atPath: profile.root.path) &&
        !FileManager.default.fileExists(atPath: fixture.engine.stateDirectory.appending(path: "Provider/" + profile.id + ".json").path) &&
        !FileManager.default.fileExists(atPath: fixture.engine.journalFile.path)
    }
    #expect(FileManager.default.fileExists(atPath: original.path))
    #expect(FileManager.default.fileExists(atPath: sync.logsDirectory.appending(path: profile.id + ".log").path))
}

@Test(arguments: [Configuration.Remote.Kind.icloud, .sftp, .smb])
@MainActor func localDeletionRegisterPastesIntoAnUndownloadedRemoteFolder(_ kind: Configuration.Remote.Kind) async throws {
    let networkRoot = ProcessInfo.processInfo.environment["DIMHOP_TEST_\(kind.rawValue.uppercased())_ROOT"]
    guard kind == .icloud || networkRoot != nil else { return }
    let f = try Fixture(network: kind == .icloud ? nil : kind)
    defer { f.cleanUp() }
    let fm = FileManager.default, profile = f.engine.profile
    let server = networkRoot.map(URL.local) ?? f.remote
    let base = "paste-" + UUID().uuidString
    let nested = base + "/受け取り"
    let destination = f.local.appending(path: nested)
    let remote = server.appending(path: nested)
    try fm.createDirectory(at: remote, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: server.appending(path: base)) }
    let source = f.root.appending(path: "source")
    let photo = base + " #1.jpg", album = base + "-album"
    try fm.createDirectory(at: source.appending(path: album + "/空"), withIntermediateDirectories: true)
    let bytes = Data("photo".utf8)
    try bytes.write(to: source.appending(path: photo))
    try bytes.write(to: source.appending(path: album + "/中身.txt"))
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", rclone_path: f.engine.executable.path, icloud_path: f.remote.path), remote: [profile])
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    sync.configure(config)
    defer {
        sync.stopSync(profile.id)
        for entry in sync.deletionRegister.entries where entry.original.deletingLastPathComponent().path == source.path {
            if let trash = entry.trashURL { try? fm.moveItem(at: trash, to: entry.original) }
        }
    }
    let origin = BrowserModel(), receiver = BrowserModel()
    origin.connect(config, sync: sync, at: source)
    receiver.connect(config, sync: sync, at: f.local)
    try await waitForSyncState("source and remote root listed") { origin.items.count == 2 && sync.remotePath(f.local.appending(path: base)) }
    receiver.visit(f.local.appending(path: base))
    try await waitForSyncState("nested folder listed") { sync.remotePath(destination) }
    receiver.visit(destination)
    try await waitForSyncState("empty remote folder opened") { sync.hasListing(for: destination, in: profile) }
    #expect(!fm.fileExists(atPath: destination.path))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    origin.deleteToRegister(origin.items, to: board)
    receiver.paste(from: board)
    try await waitForSyncState("remote paste finished") {
        if receiver.error != nil || origin.error != nil { return true }
        return sync.deletionRegister.entries.isEmpty && board.string(forType: DeletionRegister.boardType) == nil &&
            fm.fileExists(atPath: remote.appending(path: album + "/空").path) &&
            (try? Data(contentsOf: remote.appending(path: album + "/中身.txt"))) == bytes &&
            (try? Data(contentsOf: remote.appending(path: photo))) == bytes
    }
    try #require(receiver.error == nil && origin.error == nil, "\(receiver.error ?? origin.error ?? "")")
    #expect(!fm.fileExists(atPath: source.appending(path: photo).path))
    #expect(!fm.fileExists(atPath: source.appending(path: album).path))
    #expect(sync.deletionRegister.entries.isEmpty)
}

@Test @MainActor func localDeletionPastePreservesDataOnCollisionAndUploadTimeout() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fm = FileManager.default, profile = f.engine.profile
    let name = "paste-" + UUID().uuidString + ".txt"
    let source = f.root.appending(path: name), contents = Data("from the Mac".utf8)
    let blocked = f.root.appending(path: "block-upload"), attempted = f.root.appending(path: "attempted")
    try contents.write(to: source)
    try Data().write(to: blocked)
    try Data("already on the server".utf8).write(to: f.remote.appending(path: name))
    try fm.createDirectory(at: f.remote.appending(path: "inbox"), withIntermediateDirectories: true)
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory) {
        fixtureSession { method, params, next in
            if method == "operations/copyfile", params["dstRemote"] as? String == "inbox/" + name,
               fm.fileExists(atPath: blocked.path) {
                try Data().write(to: attempted)
                throw URLError(.timedOut)
            }
            return try await next()
        }
    }
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: f.remote.path), remote: [profile])
    sync.configure(config)
    defer { sync.stopSync(profile.id) }
    try await waitForSyncState("remote name listed") { sync.remotePath(f.local.appending(path: name)) }
    try await sync.holdForPaste(.init(url: source, directory: false), batch: UUID())
    let entry = try #require(sync.deletionRegister.entries.first)
    let trash = try #require(entry.trashURL)
    defer { if fm.fileExists(atPath: trash.path) { try? fm.moveItem(at: trash, to: source) } }
    await #expect(throws: CocoaError.self) { try await sync.pasteHeld(entry, into: f.local) }
    #expect(sync.deletionRegister.entries.contains { $0.id == entry.id })
    #expect(try Data(contentsOf: trash) == contents)
    #expect(try Data(contentsOf: f.remote.appending(path: name)) == Data("already on the server".utf8))

    let inbox = f.local.appending(path: "inbox"), staged = inbox.appending(path: name)
    sync.stopSync(profile.id)
    try await sync.pasteHeld(entry, into: inbox)
    #expect(try Data(contentsOf: staged) == contents)
    #expect(!fm.fileExists(atPath: attempted.path))
    sync.syncNow(profile.id)
    try await waitForSyncState("upload timed out") {
        if case .failed = sync.phases[profile.id] { return fm.fileExists(atPath: attempted.path) }
        return false
    }
    #expect(try Data(contentsOf: staged) == contents)
    #expect(!fm.fileExists(atPath: f.remote.appending(path: "inbox/" + name).path))
    try fm.removeItem(at: blocked)
    sync.syncNow(profile.id)
    let uploaded = f.remote.appending(path: "inbox/" + name)
    try await waitForSyncState("staged paste retried") { sync.remotePath(staged) && fm.fileExists(atPath: uploaded.path) }
    #expect(try Data(contentsOf: uploaded) == contents)
}

@Test @MainActor func deletionRegisterMovesCloudOnlyFilesAndRestoresEntireDirectories() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    let directory = "元/画像 (1)"
    let out = f.root.appending(path: "outside")
    try fm.createDirectory(at: f.remote.appending(path: directory + "/empty"), withIntermediateDirectories: true)
    try fm.createDirectory(at: out, withIntermediateDirectories: true)
    try fm.createDirectory(at: f.remote.appending(path: "dest"), withIntermediateDirectories: true)
    try Data("small".utf8).write(to: f.remote.appending(path: "元/é #1.txt"))
    try Data("picture".utf8).write(to: f.remote.appending(path: directory + "/image"))
    let profile = f.engine.profile
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    defer { sync.stopSync(profile.id) }
    let config = Configuration(general: .init(rclone_path: f.engine.executable.path, icloud_path: f.remote.path), remote: [profile])
    sync.configure(config)
    try await waitForSyncState("remote root listed") { sync.hasListing(for: profile.root, in: profile) }
    sync.browse(profile.root.appending(path: "元"), in: profile)
    try await waitForSyncState("remote parent listed") { sync.files(for: profile)[directory] != nil }
    sync.browse(profile.root.appending(path: directory), in: profile)
    try await waitForSyncState("seed remote catalog") { sync.files(for: profile)[directory + "/image"] != nil }
    let item = BrowserItem(url: f.local.appending(path: "元/é #1.txt"), directory: false, remoteOnly: true)
    try await sync.holdForPaste(item, batch: UUID())
    let first = try #require(sync.deletionRegister.entries.first)
    #expect(first.holdingURL.deletingLastPathComponent().path == f.local.path)
    #expect(!fm.fileExists(atPath: item.url.path) && !fm.fileExists(atPath: f.remote.appending(path: "元/é #1.txt").path))
    let visible = try await f.engine.listDirectory("")
    #expect(!visible.keys.contains { $0.contains(DeletionRegister.Entry.prefix) })
    try await sync.pasteHeld(first, into: f.local.appending(path: "dest"))
    #expect(!fm.fileExists(atPath: f.local.appending(path: "dest/é #1.txt").path))
    #expect(try Data(contentsOf: f.remote.appending(path: "dest/é #1.txt")) == Data("small".utf8))
    try await sync.holdForPaste(BrowserItem(url: f.local.appending(path: directory), directory: true, remoteOnly: true), batch: UUID())
    let folder = try #require(sync.deletionRegister.entries.first)
    try await sync.pasteHeld(folder, into: out)
    #expect(try Data(contentsOf: out.appending(path: "画像 (1)/image")) == Data("picture".utf8))
    #expect(fm.fileExists(atPath: out.appending(path: "画像 (1)/empty").path))
    #expect(!fm.fileExists(atPath: f.remote.appending(path: folder.holdingURL.lastPathComponent).path))
    #expect(sync.deletionRegister.entries.isEmpty)
}

@Test func providerWorkingSetTracksBrowsedBranchesAndStableIdentities() throws {
    var catalog = ProviderCatalog(identity: "fixture")
    let files: [String: FileStamp] = ["alpha": .folder, "beta": .folder, "alpha/seen": .folder, "beta/deep": .folder, "beta/deep/hidden": .folder]
    #expect(Set(catalog.workingSet(files, complete: true).map(\.name)) == ["alpha", "beta"])
    _ = catalog.apply(["alpha": .folder, "beta": .folder], in: "", complete: true)
    let seen = try #require(catalog.apply(["alpha/seen": .folder], in: "alpha", complete: true).first)
    #expect(Set(catalog.workingSet(files, complete: true).map(\.name)) == ["alpha", "beta", "seen"])
    catalog.move("alpha", to: "renamed")
    let moved: [String: FileStamp] = ["renamed": .folder, "renamed/seen": .folder, "renamed/new": .folder, "beta": .folder, "beta/deep": .folder]
    let listed = catalog.workingSet(moved, complete: true)
    #expect(listed.first { $0.name == "seen" }?.id == seen.id)
    #expect(listed.contains { $0.name == "new" } && !listed.contains { $0.name == "deep" })
}

@Test @MainActor func finderRecoversAfterOnlyOneDomainsEndpointChanges() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    var nas = Configuration.Remote(id: "nas", type: .icloud, remote_path: "nas", backingRoot: f.local.appending(path: "nas"))
    var archive = Configuration.Remote(id: "archive", type: .icloud, remote_path: "archive", backingRoot: f.local.appending(path: "archive"))
    for path in ["nas/Photos", "nas/Untouched/Deep", "archive/Documents"] {
        try fm.createDirectory(at: f.remote.appending(path: path), withIntermediateDirectories: true)
    }
    try Data([42]).write(to: f.remote.appending(path: "nas/Photos/image.jpg"))
    try Data([7]).write(to: f.remote.appending(path: "archive/Documents/note.txt"))
    let environment = ProcessInfo.processInfo.environment
    if let port = environment["DIMHOP_TEST_PROVIDER_SMB_PORT"] {
        nas.type = .smb
        nas.host = "127.0.0.1"
        nas.user = "guest"
        nas.auth = .guest
        nas.port = try #require(Int(port))
        nas.remote_path = "DIMHOP"
        archive.type = .sftp
        archive.host = "127.0.0.1"
        archive.port = try #require(environment["DIMHOP_TEST_PROVIDER_SFTP_PORT"].flatMap(Int.init))
        archive.user = "fixture"
        archive.auth = .key
        archive.key_file = try #require(environment["DIMHOP_TEST_PROVIDER_SFTP_KEY"])
        archive.known_hosts = try #require(environment["DIMHOP_TEST_PROVIDER_SFTP_HOSTS"])
        archive.remote_path = ""
    }
    let settings = Configuration(general: .init(icloud_path: f.remote.path), remote: [nas, archive])
    let catalogs = f.engine.stateDirectory.appending(path: "Provider")
    var old = ProviderCatalog(identity: "previous NAS address")
    let oldRoot = old.apply(["Photos": .folder, "Removed": .folder], in: "", complete: true)
    try old.save(catalogs.appending(path: "nas.json"))
    var steady = ProviderCatalog(identity: archive.identity(icloud: settings.iCloud))
    let documents = try #require(steady.apply(["Documents": .folder], in: "", complete: true).first)
    try steady.save(catalogs.appending(path: "archive.json"))

    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    sync.configure(settings)
    defer { sync.stopSync(nas.id); sync.stopSync(archive.id) }
    try await waitForSyncState("both inventories are visible to dimhop") {
        sync.files(for: nas)["Photos"] != nil && sync.files(for: archive)["Documents"] != nil
    }
    let working = try await sync.providerRequest(.init(.list, domain: nas.id, id: "working-set"), transaction: f.root)
    #expect(Set(working.entries.map(\.name)) == ["Photos", "Untouched"])
    let reset = try #require(working.reset)
    let changes = working.changes(since: [])
    #expect(changes.removed == Set(oldRoot.map(\.id)))
    #expect(Set(changes.updated) == Set(working.entries))
    let photos = try #require(working.entries.first { $0.name == "Photos" })
    #expect(!oldRoot.contains { $0.id == photos.id })
    let nested = try await sync.providerRequest(.init(.list, domain: nas.id, id: photos.id), transaction: f.root)
    #expect(nested.entries.map(\.name) == ["image.jpg"])
    let image = try #require(nested.entries.first)
    _ = try await sync.providerRequest(.init(.fetch, domain: nas.id, id: image.id, version: image.contentVersion), transaction: f.root)
    #expect(try Data(contentsOf: f.root.appending(path: "output")) == Data([42]))
    let repeated = try await sync.providerRequest(.init(.list, domain: nas.id, id: "working-set"), transaction: f.root)
    #expect(repeated.reset == reset)
    let digest = String(repeating: "a", count: 64)
    let accepted = try ProviderBridge.EnumerationAnchor(ProviderBridge.EnumerationAnchor(digest: digest, reset: reset.id).data)
    let acknowledged = try await sync.providerRequest(.init(.list, domain: nas.id, id: "working-set", acknowledgedReset: accepted.reset), transaction: f.root)
    #expect(acknowledged.reset == nil && acknowledged.changes(since: repeated.entries).removed.isEmpty)
    await #expect(throws: ProviderBridge.Failure.missing) {
        try await sync.providerRequest(.init(.delete, domain: nas.id, id: oldRoot[0].id), transaction: f.root)
    }
    let root = try await sync.providerRequest(.init(.list, domain: nas.id, id: "root"), transaction: f.root)
    #expect(root.entries.first { $0.name == "Photos" }?.id == photos.id)
    let other = try await sync.providerRequest(.init(.list, domain: archive.id, id: "working-set"), transaction: f.root)
    #expect(other.entries == [documents] && other.reset == nil)
    #expect(try Data(contentsOf: nas.root.appending(path: "Photos/image.jpg")) == Data([42]))
    let archiveFile = archive.root.appending(path: "Documents/note.txt")
    _ = try await sync.materialize(archiveFile)
    let version = try #require(sync.files(for: archive)["Documents/note.txt"])
    let published = try sync.providerEntries(for: ["Documents/note.txt": version], in: archive)
    let note = try #require(published["Documents/note.txt"])
    let listing = try await sync.providerRequest(.init(.list, domain: archive.id, id: documents.id), transaction: f.root)
    #expect(listing.entries == [note])
    let next = f.root.appending(path: "archive-read")
    try fm.createDirectory(at: next, withIntermediateDirectories: true)
    _ = try await sync.providerRequest(.init(.fetch, domain: archive.id, id: note.id, version: note.contentVersion), transaction: next)
    #expect(try Data(contentsOf: next.appending(path: "output")) == Data([7]))
}

@Test @MainActor func finderAndDimhopShareOneTransferInEitherOrderAndConcurrently() async throws {
    actor Transfers {
        var count: [String: Int] = [:]
        func record(_ name: String) { count[name, default: 0] += 1 }
    }
    let transfers = Transfers()
    let f = try Fixture()
    defer { f.cleanUp() }
    let profile = f.engine.profile
    let names = ["Finder.txt", "dimhop.txt", "both.txt"]
    for name in names { try Data(name.utf8).write(to: f.remote.appending(path: name)) }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory) {
        fixtureSession { method, args, next in
            if method == "operations/copyfile", let source = args["srcRemote"] as? String {
                await transfers.record(source)
                try await Task.sleep(for: .milliseconds(80))
            }
            return try await next()
        }
    }
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: f.remote.path), remote: [profile])
    sync.configure(config)
    try await waitForSyncState("remote available") { if case .ready = sync.phases[profile.id] { true } else { false } }
    sync.stopSync(profile.id) // Hold pending edits for the conflict case below.
    var published = Set<String>()
    sync.providerResidencyChanged = { _, path, _, downloaded in
        if downloaded { published.insert(path) } else { published.remove(path) }
    }
    let browser = BrowserModel()
    browser.connect(config, sync: sync, at: profile.root)
    let rows = try await sync.providerRequest(.init(.list, domain: profile.id, id: "root"), transaction: f.root)
    @Sendable @MainActor func finderRead(_ name: String) async throws -> Data {
        let entry = try #require(rows.entries.first { $0.name == name })
        let tx = f.root.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: tx, withIntermediateDirectories: true)
        _ = try await sync.providerRequest(.init(.fetch, domain: profile.id, id: entry.id, version: entry.contentVersion), transaction: tx)
        return try Data(contentsOf: tx.appending(path: "output"))
    }
    @Sendable @MainActor func openInDimhop(_ name: String) async throws -> Data {
        let url = try await sync.materialize(profile.root.appending(path: name))
        return try Data(contentsOf: url)
    }
    let finder = names[0], dimhop = names[1], both = names[2]
    try await waitForSyncState("cloud-only badge") { browser.items.first { $0.name == finder }?.storage == .remoteOnly }
    #expect(try await finderRead(finder) == Data(finder.utf8))
    #expect(published.isEmpty)
    browser.syncChanged()
    try await waitForSyncState("Finder download updates the browser badge") { browser.items.first { $0.name == finder }?.storage == .available }
    #expect(try await openInDimhop(finder) == Data(finder.utf8))
    #expect(try await openInDimhop(dimhop) == Data(dimhop.utf8))
    #expect(published.contains(dimhop))
    #expect(try await finderRead(dimhop) == Data(dimhop.utf8))
    async let appBytes = openInDimhop(both)
    async let finderBytes = finderRead(both)
    let pair = try await (appBytes, finderBytes)
    #expect(pair.0 == Data(both.utf8) && pair.1 == pair.0)
    #expect(await transfers.count == [finder: 1, dimhop: 1, both: 1])
    let mirror = profile.root.appending(path: finder)
    try Data("unsent local edit".utf8).write(to: mirror)
    #expect(try await finderRead(finder) == Data(finder.utf8))
    #expect(try Data(contentsOf: mirror) == Data("unsent local edit".utf8))
    try await sync.removeLocalCopies([profile.root.appending(path: dimhop)], title: "Evict")
    #expect(!published.contains(dimhop))
    #expect(await transfers.count == [finder: 2, dimhop: 1, both: 1])
    let updated = Data("newer server revision".utf8)
    try updated.write(to: f.remote.appending(path: dimhop))
    #expect(try await openInDimhop(dimhop) == updated)
    let version = try #require(sync.files(for: profile)[dimhop])
    let entries = try sync.providerEntries(for: [dimhop: version], in: profile)
    let current = try #require(entries[dimhop])
    let tx = f.root.appending(path: "new-version")
    try FileManager.default.createDirectory(at: tx, withIntermediateDirectories: true)
    _ = try await sync.providerRequest(.init(.fetch, domain: profile.id, id: current.id, version: current.contentVersion), transaction: tx)
    #expect(try Data(contentsOf: tx.appending(path: "output")) == updated)
    #expect(await transfers.count[dimhop] == 2)
}

@Test @MainActor func reconnectReusesOnlyVerifiedContentsInTheRegisteredDomain() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let profile = f.engine.profile
    let root = f.root.appending(path: "registered-domain")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in ["app", "finder", "placeholder", "old-version", "dirty"] {
        try Data(name.utf8).write(to: f.remote.appending(path: name))
    }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    sync.configure(Configuration(general: .init(icloud_path: f.remote.path), remote: [profile]))
    try await waitForSyncState("inventory") { if case .ready = sync.phases[profile.id] { true } else { false } }
    sync.stopSync(profile.id)
    let rows = try await sync.providerRequest(.init(.list, domain: profile.id, id: "root"), transaction: f.root)
    _ = try await sync.materialize(profile.root.appending(path: "app"))
    var native: [String: Data] = [:]
    for entry in rows.entries where entry.name != "app" && entry.name != "placeholder" {
        let visible = root.appending(path: entry.name)
        try Data(entry.name.utf8).write(to: visible)
        try FileManager.default.setAttributes([.modificationDate: entry.modified], ofItemAtPath: visible.path)
        native[entry.id] = entry.name == "old-version" ? Data() : entry.contentVersion
    }
    try Data("unpublished".utf8).write(to: profile.root.appending(path: "dirty"))
    let publish = try await sync.reconcileProviderCopies(profile, root: root, resident: native, previous: nil)
    #expect(Set(publish.downloads.keys) == ["app"])
    #expect(publish.evictions.isEmpty)
    #expect(try Data(contentsOf: profile.root.appending(path: "finder")) == Data("finder".utf8))
    #expect(try Data(contentsOf: profile.root.appending(path: "dirty")) == Data("unpublished".utf8))
    for name in ["placeholder", "old-version"] { #expect(!FileManager.default.fileExists(atPath: profile.root.appending(path: name).path)) }
    let local = profile.root.appending(path: "finder")
    let entry = try #require(rows.entries.first { $0.name == "finder" })
    let receipt = try f.engine.copyProviderCache("finder", version: .init(size: entry.size, date: entry.modified), to: f.root.appending(path: "copy"))
    #expect(receipt == .copied && FileManager.default.fileExists(atPath: local.path))
    // Finder may still have this version open when its first eviction request fails.
    _ = try f.engine.removeLocalCopy("finder")
    let retry = try await sync.reconcileProviderCopies(profile, root: root, resident: native, previous: nil)
    #expect(Set(retry.evictions.keys) == ["finder"])
    #expect(!FileManager.default.fileExists(atPath: local.path))
    _ = try await sync.materialize(local)
    let reopened = try await sync.reconcileProviderCopies(profile, root: root, resident: native, previous: nil)
    #expect(reopened.evictions.isEmpty)
}

@Test func partialFinderInventoryKeepsChildrenUntilTheirFolderIsListed() throws {
    var catalog = ProviderCatalog(identity: "one remote")
    _ = catalog.apply(["Photos": .folder, "Other": .folder], in: "", complete: true)
    let child = try #require(catalog.apply(["Photos/a": .folder], in: "Photos", complete: true).first)
    let photoID = child.parent
    let roots: [String: FileStamp] = ["Photos": .folder, "Other": .folder]
    let prior = catalog
    #expect(catalog.workingSet(roots, complete: false) { $0.isEmpty }.contains(child))
    #expect(catalog.changedFolderIDs(since: prior).isEmpty)
    let confirmed = catalog.workingSet(roots, complete: false) { $0.isEmpty || $0 == "Photos" }
    #expect(!confirmed.contains(child))
    #expect(catalog.changedFolderIDs(since: prior) == [photoID])
}

@Test @MainActor func finderDoesNotAcknowledgeAnEmptyWorkingSetBeforeTheRootCanBeListed() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let available = f.root.appending(path: "reachable")
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory) {
        fixtureSession { method, _, next in
            if method == "operations/list", !FileManager.default.fileExists(atPath: available.path) { throw URLError(.cannotConnectToHost) }
            return try await next()
        }
    }
    let profile = f.engine.profile
    let request = ProviderBridge.Request(.list, domain: profile.id, id: ProviderBridge.workingSetID)
    sync.configure(.init(general: .init(icloud_path: f.remote.path), remote: [profile]))
    defer { sync.stopSync(profile.id) }
    try await waitForSyncState("unreachable root") { if case .failed = sync.phases[profile.id] { true } else { false } }
    await #expect(throws: ProviderBridge.Failure.unavailable) { try await sync.providerRequest(request, transaction: f.root) }
    try Data().write(to: available)
    let empty = try await sync.providerRequest(request, transaction: f.root)
    #expect(empty.entries.isEmpty)
    try Data([1]).write(to: f.remote.appending(path: "first.txt"))
    sync.browse(profile.root, in: profile, force: true)
    try await waitForSyncState("first item after an empty listing") { sync.files(for: profile)["first.txt"] != nil }
    let populated = try await sync.providerRequest(request, transaction: f.root)
    #expect(populated.entries.map(\.name) == ["first.txt"])
}

@Test @MainActor func expiryOnlyPurgesTheRegisteredRemoteNameAfterOneDay() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    let source = f.remote.appending(path: "draft")
    try Data("first".utf8).write(to: source)
    let p = f.engine.profile
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    defer { sync.stopSync(p.id) }
    sync.configure(.init(general: .init(rclone_path: f.engine.executable.path, icloud_path: f.remote.path), remote: [p]))
    try await waitForSyncState("initial listing") { sync.files(for: p)["draft"] != nil }
    try await sync.holdForPaste(.init(url: f.local.appending(path: "draft"), directory: false, remoteOnly: true), batch: UUID())
    let entry = try #require(sync.deletionRegister.entries.first)
    try Data("replacement at original name".utf8).write(to: source)
    let held = f.remote.appending(path: entry.holdingURL.lastPathComponent)
    sync.expireDeletions(now: entry.created.addingTimeInterval(DeletionRegister.lifetime - 1))
    #expect(fm.fileExists(atPath: held.path))
    sync.stopSync(p.id)
    let later = entry.created.addingTimeInterval(DeletionRegister.lifetime + 1)
    sync.expireDeletions(now: later)
    #expect(sync.deletionRegister.entries.count == 1)
    sync.syncNow(p.id)
    sync.expireDeletions(now: later)
    try await waitForSyncState("expired holding name removed") { sync.deletionRegister.entries.isEmpty }
    #expect(!fm.fileExists(atPath: held.path))
    #expect(try Data(contentsOf: source) == Data("replacement at original name".utf8))
}

@Test func retentionOverridesExpireOnlyVerifiedFilesInTheClosestDirectory() async throws {
    let fixture = try Fixture(keepDays: 90, retention: [.init(path: "work", keep_minutes: 5), .init(path: "work/keep")])
    defer { fixture.cleanUp() }
    let files = ["work/team/report.txt", "work/keep/photo.jpg", "workshop/file.txt"]
    let start = Date()
    for name in files {
        let file = fixture.remote.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: file)
    }
    _ = try await fixture.engine.run(now: start)
    for name in files { _ = try await fixture.engine.fetch(name, now: start) }
    let result = try await fixture.engine.run(now: start.addingTimeInterval(301))
    #expect(result.errors.isEmpty)
    #expect(Set(files).isSubset(of: Set(result.remote.keys)))
    #expect(!FileManager.default.fileExists(atPath: fixture.local.appending(path: files[0]).path))
    for name in files.dropFirst() { #expect(FileManager.default.fileExists(atPath: fixture.local.appending(path: name).path)) }
    #expect(FileManager.default.fileExists(atPath: fixture.local.appending(path: "work/team").path))
    for name in files { #expect(try Data(contentsOf: fixture.remote.appending(path: name)) == Data(name.utf8)) }
}

@Test func expiredReceiptsAreCheckedAgainstTheCurrentServerBeforeListing() async throws {
    let f = try Fixture(keepMinutes: 1)
    defer { f.cleanUp() }
    let fm = FileManager.default, installed = Date()
    let replacement = f.root.appending(path: "new-server")
    try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
    let names = ["same", "different", "gone", "edited"]
    for name in names {
        let source = f.remote.appending(path: name)
        try Data("original".utf8).write(to: source)
        if name != "gone" {
            let target = replacement.appending(path: name)
            try fm.copyItem(at: source, to: target)
            if name == "different" {
                let date = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                try Data("new data".utf8).write(to: target)
                try fm.setAttributes([.modificationDate: try #require(date)], ofItemAtPath: target.path)
            }
        }
        _ = try await f.engine.fetch(name, now: installed)
    }
    try Data("unsent local edits".utf8).write(to: f.local.appending(path: "edited"))
    let engine = SyncEngine(profile: f.engine.profile, iCloud: replacement, executable: f.engine.executable,
                            stateDirectory: f.engine.stateDirectory)
    _ = try await engine.run(now: installed.addingTimeInterval(59), retentionOnly: true)
    #expect(fm.fileExists(atPath: f.local.appending(path: "same").path))
    await #expect(throws: URLError.self) {
        _ = try await engine.run(now: installed.addingTimeInterval(60), directoryListing: { _ in throw URLError(.timedOut) })
    }
    #expect(!fm.fileExists(atPath: f.local.appending(path: "same").path))
    #expect(try Data(contentsOf: replacement.appending(path: "same")) == Data("original".utf8))
    for name in ["different", "gone"] { #expect(try Data(contentsOf: f.local.appending(path: name)) == Data("original".utf8)) }
    #expect(try Data(contentsOf: f.local.appending(path: "edited")) == Data("unsent local edits".utf8))
    let journal = try SyncJournal.read(at: engine.journalFile, identity: engine.profile.identity(icloud: replacement))
    #expect(journal.entries["same"]?.remote != nil && journal.entries["same"]?.local == nil)
}

@Test @MainActor func retentionContinuesAfterListingTimeoutAndReleasesClosedCopies() async throws {
    let f = try Fixture(keepMinutes: 1)
    defer { f.cleanUp() }
    let path = "folder/cached.pdf", folder = f.remote.appending(path: "folder")
    let file = f.local.appending(path: path)
    let rejectListing = f.root.appending(path: "reject-listing")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("data".utf8).write(to: f.remote.appending(path: path))
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory) {
        fixtureSession { method, _, next in
            if method == "operations/list", FileManager.default.fileExists(atPath: rejectListing.path) { throw URLError(.timedOut) }
            return try await next()
        }
    }
    let profile = f.engine.profile
    defer { sync.stopSync(profile.id) }
    sync.configure(.init(general: .init(icloud_path: f.remote.path), remote: [profile]))
    try await waitForSyncState("initial listing") { if case .ready = sync.phases[profile.id] { true } else { false } }
    let releaseFolder = try #require(sync.retainLocalCopies([file.deletingLastPathComponent()]))
    _ = try await f.engine.fetch(path, now: Date().addingTimeInterval(-61))
    _ = try await sync.materialize(file)
    var evicted: [String] = []
    sync.providerResidencyChanged = { _, name, _, resident in if !resident { evicted.append(name) } }
    try Data().write(to: rejectListing)
    sync.syncNow(profile.id)
    try await waitForSyncState("unrelated listing timed out") { if case .failed = sync.phases[profile.id] { true } else { false } }
    #expect(FileManager.default.fileExists(atPath: file.path))
    releaseFolder()
    sync.requestRetention()
    try await waitForSyncState("expiry reached Finder despite sync backoff") { evicted == [path] }
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    #expect(sync.files(for: profile)[path] != nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DIMHOP_TEST_TIMED_RETENTION"] == "1"))
@MainActor func sftpDownloadExpiresOnTheTimerAndCanBeReopened() async throws {
    let backing = try #require(ProcessInfo.processInfo.environment["DIMHOP_TEST_SFTP_ROOT"])
    let fixture = try Fixture(keepMinutes: 1, network: .sftp)
    defer { fixture.cleanUp() }
    let name = UUID().uuidString + ".txt"
    let remote = URL.local(backing).appending(path: name)
    let local = fixture.local.appending(path: name)
    let bytes = Data("keep for one minute".utf8)
    try bytes.write(to: remote)
    defer { try? FileManager.default.removeItem(at: remote) }
    let sync = SyncCoordinator(stateDirectory: fixture.engine.stateDirectory)
    let profile = fixture.engine.profile
    defer { sync.stopSync(profile.id) }
    var evicted = false
    sync.providerResidencyChanged = { _, path, _, downloaded in if path == name { evicted = !downloaded } }
    sync.configure(.init(general: .init(rclone_path: fixture.engine.executable.path), sync: .init(interval_seconds: 3600), remote: [profile]))
    try await waitForSyncState("SFTP fixture listed") { sync.files(for: profile)[name] != nil }
    _ = try await sync.materialize(local)
    let start = ContinuousClock.now
    try await Task.sleep(for: .seconds(55))
    #expect(try Data(contentsOf: local) == bytes)
    while !evicted, ContinuousClock.now - start < .seconds(85) { try await Task.sleep(for: .milliseconds(200)) }
    try #require(evicted)
    #expect(!FileManager.default.fileExists(atPath: local.path))
    #expect(try Data(contentsOf: remote) == bytes)
    #expect(sync.files(for: profile)[name] != nil)
    #expect(try Data(contentsOf: await sync.materialize(local)) == bytes)
}

@Test @MainActor func remoteImagePreviewShowsTheFirstImageThenDownloadsTheSelectedPage() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let names = ["0.svg", "1.svg", "2.svg", "3.svg"]
    let blocked = f.root.appending(path: "third-requested")
    let released = f.root.appending(path: "fourth-ready")
    for name in names {
        try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16"/></svg>"#.utf8)
            .write(to: f.remote.appending(path: name))
    }
    let intercept: TestRclone.Intercept = { method, params, next in
        if method == "operations/copyfile", params["srcRemote"] as? String == names[2] {
            try Data().write(to: blocked)
            let timeout = ContinuousClock.now + .seconds(6)
            while !FileManager.default.fileExists(atPath: released.path) && ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        return try await next()
    }
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory, makeSession: { fixtureSession(intercept) })
    let config = Configuration(general: .init(zoxide_path: "/usr/bin/true", icloud_path: f.remote.path), remote: [f.engine.profile])
    sync.configure(config)
    try await waitForSyncState("remote listing") { sync.files(for: f.engine.profile).count == names.count }
    sync.stopSync(f.engine.profile.id)
    let model = BrowserModel()
    model.connect(config, sync: sync, at: f.local)
    let queue = ImagePreviewQueue(count: names.count)
    var displayed: [Int] = []
    let items = names.map { BrowserItem(url: f.local.appending(path: $0), directory: false, remoteOnly: true, managed: true) }
    let session = Task {
        try await model.previewImages(items, queue: queue) { index, result in
            switch result {
            case .success: displayed.append(index)
            case .failure(let error): Issue.record(error)
            }
            if index == 3 { _ = FileManager.default.createFile(atPath: released.path, contents: Data()) }
        }
    }
    defer { session.cancel() }
    try await waitForSyncState("first pages displayed") { FileManager.default.fileExists(atPath: blocked.path) }
    #expect(displayed == [0, 1])
    let bars = sync.transfers.filter { $0.key.hasPrefix("download/") }
    #expect(bars.count == 1 && bars.values.first?.total == 4)
    queue.select(3)
    try await session.value
    #expect(displayed == [0, 1, 3, 2])
}

@Test @MainActor func cacheGraceSurvivesOverlappingDownloadsAndPinningSurvivesRelaunch() throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let dir = f.engine.stateDirectory, policy = CachePolicy(directory: dir)
    let start = Date(timeIntervalSince1970: 1_600_000_000)
    func time(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
    func protected(_ key: String, _ seconds: Double) -> Bool {
        policy.isRecent(key, identity: "server", installed: .distantPast, now: time(seconds))
    }
    policy.used("A.mov", identity: "server", now: start)
    policy.beginForeground(now: time(600))
    policy.beginForeground(now: time(1800))
    policy.used("B.mov", identity: "server", now: time(4000))
    policy.endForeground(now: time(5000))
    #expect(protected("A.mov", 7700))
    policy.endForeground(now: time(7800))
    #expect(protected("A.mov", 10799))
    #expect(!protected("A.mov", 10800))
    #expect(protected("B.mov", 11399))
    #expect(!protected("B.mov", 11400))
    try policy.setPinned(true, paths: ["work/A.pdf"], identity: "server")
    policy.relocate("work", to: "old", identity: "server")
    try policy.save()
    let reopened = CachePolicy(directory: dir)
    #expect(reopened.isPinned("old/A.pdf", identity: "server"))
    #expect(!reopened.isPinned("work/A.pdf", identity: "server"))
    #expect(!reopened.isPinned("old/A.pdf", identity: "other"))
    #expect(reopened.isRecent("A.mov", identity: "server", installed: .distantPast, now: time(10799)))
    reopened.relocate("old", to: nil, identity: "server")
    #expect(!reopened.isPinned("old/A.pdf", identity: "server"))
}

@Test @MainActor func cacheTargetEvictsOldestAcrossProfilesAndProtectsPinsOpenFilesAndFreshDownloads() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    let profiles = ["one", "two"].map {
        Configuration.Remote(id: $0, type: .icloud, remote_path: $0, backingRoot: f.local.appending(path: $0))
    }
    // Give every file the same allocated size. The single oldest eligible file is on the second profile.
    let contents = Data((0..<32768).map { UInt8(truncatingIfNeeded: $0 &* 113) })
    let files = [("one", "pinned", 10), ("one", "reader", 9), ("one", "younger", 3),
                 ("two", "oldest", 7), ("two", "recent", 0)]
    var allocation: Int64 = 0, oldestBytes: Int64 = 0
    for profile in profiles {
        let dir = f.remote.appending(path: profile.id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let engine = SyncEngine(profile: profile, iCloud: f.remote, executable: f.engine.executable, stateDirectory: f.engine.stateDirectory)
        for (_, name, age) in files.filter({ $0.0 == profile.id }) {
            try contents.write(to: dir.appending(path: name))
            _ = try await engine.fetch(name, now: Date().addingTimeInterval(-3600 * Double(age)))
        }
        let candidates = try engine.cachedFiles()
        allocation += candidates.reduce(0) { $0 + $1.bytes }
        oldestBytes += candidates.first { $0.path == "oldest" }?.bytes ?? 0
        await engine.session.shutdown()
    }
    try #require(oldestBytes > 0)
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    defer { for p in profiles { sync.stopSync(p.id) } }
    let reader = Process(), input = Pipe(), ready = Pipe()
    reader.executableURL = URL(fileURLWithPath: "/bin/sh")
    reader.arguments = ["-c", #"exec 3<"$1" || exit 1; printf R; read -r line"#, "reader", profiles[0].root.appending(path: "reader").path]
    reader.standardInput = input
    reader.standardOutput = ready
    try reader.run()
    defer { try? input.fileHandleForWriting.close(); reader.waitUntilExit() }
    try #require(try ready.fileHandleForReading.read(upToCount: 1) == Data([82]))
    let config = Configuration(general: .init(icloud_path: f.remote.path),
        sync: .init(cache_target_gb: Double(allocation - oldestBytes + 1) / 1_000_000_000), remote: profiles)
    sync.configure(config)
    try await waitForSyncState("both profiles finished the initial sync") {
        profiles.allSatisfy { if case .ready = sync.phases[$0.id] { true } else { false } }
    }
    try sync.setPinned(true, files: [profiles[0].root.appending(path: "pinned")])
    var evicted: [String] = []
    sync.providerResidencyChanged = { _, path, _, downloaded in if !downloaded { evicted.append(path) } }
    sync.requestRetention()
    try await waitForSyncState("the colder file on the second profile was freed") { evicted.contains("oldest") }
    #expect(evicted == ["oldest"])
    for (profile, name, _) in files {
        #expect(fm.fileExists(atPath: f.local.appending(path: profile + "/" + name).path) == (name != "oldest"))
        #expect(try Data(contentsOf: f.remote.appending(path: profile + "/" + name)) == contents)
    }
    #expect(sync.files(for: profiles[1])["oldest"] != nil)
}

@Test @MainActor func cacheDiskShortageReleasesSyncWorkerToEvictAndResume() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let fm = FileManager.default, old = f.local.appending(path: "cold"), newer = f.local.appending(path: "working")
    let start = Date().addingTimeInterval(-6 * 3600)
    for name in ["cold", "working"] {
        try Data(repeating: 97, count: 8192).write(to: f.remote.appending(path: name))
        _ = try await f.engine.fetch(name, now: start)
    }
    _ = try await f.engine.run()
    let changed = Data(repeating: 98, count: 12288)
    try changed.write(to: f.remote.appending(path: "working"))
    let sync = SyncCoordinator(inspectSpace: { url in
        let device = try DownloadSpace.volume(at: url).device
        return .init(device: device, available: FileManager.default.fileExists(atPath: old.path) ? 4096 : 12288)
    }, stateDirectory: f.engine.stateDirectory)
    let profile = f.engine.profile
    defer { sync.stopSync(profile.id) }
    var deficits: [Int64] = []
    let obs = sync.$spaceNeeded.compactMap { $0 }.sink { deficits.append($0) }
    defer { obs.cancel() }
    sync.configure(.init(general: .init(icloud_path: f.remote.path), sync: .init(cache_target_gb: 20), remote: [profile]))
    try await waitForSyncState("cold cache can be reclaimed while the same remote is waiting for space") {
        !fm.fileExists(atPath: old.path) && (try? Data(contentsOf: newer)) == changed
    }
    #expect(deficits.contains(8192))
    #expect(sync.spaceNeeded == nil)
    #expect(fm.fileExists(atPath: f.remote.appending(path: "cold").path))
}

@Test(arguments: [Configuration.Remote.Kind.icloud, .sftp])
@MainActor func cacheAllowsSeparateOversizedDownloadsAndProtectsBothCopies(_ kind: Configuration.Remote.Kind) async throws {
    let server = ProcessInfo.processInfo.environment["DIMHOP_TEST_SFTP_ROOT"]
    if kind == .sftp && server == nil { return }
    let f = try Fixture(network: kind == .sftp ? kind : nil)
    defer { f.cleanUp() }
    let fm = FileManager.default, profile = f.engine.profile
    let remote = kind == .sftp ? URL.local(try #require(server)) : f.remote
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    defer { sync.stopSync(profile.id) }
    let size = 64 * 1024
    let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
    let prefix = UUID().uuidString
    let names = [prefix + "-first", prefix + "-second"], cold = prefix + "-cold"
    defer { for name in names + [cold] { try? fm.removeItem(at: remote.appending(path: name)) } }
    for name in names + [cold] { try data.write(to: remote.appending(path: name)) }
    sync.configure(.init(general: .init(icloud_path: f.remote.path),
                         sync: .init(cache_target_gb: 0.000001), remote: [profile]))
    try await waitForSyncState("directory listed") { names.allSatisfy { sync.files(for: profile)[$0] != nil } }
    for name in names {
        let file = f.local.appending(path: name)
        let ready = try await sync.withDownload(title: name, count: 1) { _ in try await sync.materialize(file) }
        #expect(try Data(contentsOf: ready) == data)
    }
    _ = try await f.engine.fetch(cold, now: Date().addingTimeInterval(-4 * 3600))
    try await waitForSyncState("foreground worker released") { if case .ready = sync.phases[profile.id] { true } else { false } }
    sync.requestRetention()
    try await waitForSyncState("capacity pass completed a verified eviction") { !fm.fileExists(atPath: f.local.appending(path: cold).path) }
    #expect(try Data(contentsOf: remote.appending(path: cold)) == data)
    for name in names { #expect(try Data(contentsOf: f.local.appending(path: name)) == data) }
}

@Test @MainActor func cacheSpaceReservationsPreventOvercommitAndWaitingCanBeCancelled() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    var observed: [UUID: DownloadSpace.Wait] = [:]
    let space = DownloadSpace(retry: .milliseconds(10), inspect: { _ in .init(device: 1, available: 100) }) { id, wait in
        await MainActor.run { observed[id] = wait }
    }
    var running = false
    let first = Task {
        try await space.withSpace(for: f.root.appending(path: "one"), bytes: 80) {
            await MainActor.run { running = true }
            try await Task.sleep(for: .seconds(5))
        }
    }
    defer { first.cancel() }
    try await waitForSyncState("first transfer reserved its space") { running }
    let second = Task {
        try await DownloadSpace.$transfer.withValue("second") {
            try await space.withSpace(for: f.root.appending(path: "two"), bytes: 80) { 42 }
        }
    }
    defer { second.cancel() }
    try await waitForSyncState("only the unreserved space can be used") {
        observed.values.contains { $0.missing == 60 && $0.transfer == "second" }
    }
    first.cancel()
    #expect(try await second.value == 42)
    #expect(observed.isEmpty)
    let tooBig = Task { try await space.withSpace(for: f.root.appending(path: "three"), bytes: 101) { 3 } }
    defer { tooBig.cancel() }
    try await waitForSyncState("missing physical space is reported") { observed.values.first?.missing == 1 }
    let id = try #require(observed.keys.first)
    await space.cancelWait(id)
    await #expect(throws: CancellationError.self) { try await tooBig.value }
    #expect(observed.isEmpty)
}

@Test @MainActor func cachePinProtectsTimedExpiryAfterRelaunchAndUncheckedPinAllowsReclamation() async throws {
    let f = try Fixture(keepMinutes: 1)
    defer { f.cleanUp() }
    let profile = f.engine.profile, local = f.local.appending(path: "pinned")
    try Data([5]).write(to: f.remote.appending(path: "pinned"))
    try Data([7]).write(to: f.remote.appending(path: "pending"))
    _ = try await f.engine.fetch("pinned", now: Date().addingTimeInterval(-120))
    let policy = CachePolicy(directory: f.engine.stateDirectory)
    try policy.setPinned(true, paths: ["pinned", "pending"], identity: profile.identity(icloud: f.remote))
    let sync = SyncCoordinator(stateDirectory: f.engine.stateDirectory)
    defer { sync.stopSync(profile.id) }
    sync.configure(.init(general: .init(icloud_path: f.remote.path), remote: [profile]))
    try await waitForSyncState("timed expiry checked the saved pin") { if case .ready = sync.phases[profile.id] { true } else { false } }
    #expect(sync.isPinned(local))
    #expect(try Data(contentsOf: local) == Data([5]))
    let pending = f.local.appending(path: "pending")
    try await waitForSyncState("the pin not yet downloaded is restored") { (try? Data(contentsOf: pending)) == Data([7]) }
    try await waitForSyncState("restoration finished") { if case .ready = sync.phases[profile.id] { true } else { false } }
    try sync.setPinned(false, files: [local])
    sync.requestRetention()
    try await waitForSyncState("TTL released the unpinned copy") { !FileManager.default.fileExists(atPath: local.path) }
    #expect(sync.remotePath(local))
    #expect(try Data(contentsOf: pending) == Data([7]))
}

@Test @MainActor func cacheDiskFillingMidDownloadWaitsWithoutPublishingPartialData() async throws {
    let f = try Fixture()
    defer { f.cleanUp() }
    let profile = f.engine.profile, name = "report.pdf", contents = Data(repeating: 1, count: 16384)
    let failure = f.root.appending(path: "out-of-space"), freed = f.root.appending(path: "freed")
    let fm = FileManager.default, file = f.local.appending(path: name)
    try contents.write(to: f.remote.appending(path: name))
    let sync = SyncCoordinator(inspectSpace: { url in
        let blocked = FileManager.default.fileExists(atPath: failure.path) && !FileManager.default.fileExists(atPath: freed.path)
        return .init(device: try DownloadSpace.volume(at: url).device, available: blocked ? 0 : 1_000_000)
    }, stateDirectory: f.engine.stateDirectory, makeSession: {
        fixtureSession { method, params, next in
            if method == "operations/copyfile", !FileManager.default.fileExists(atPath: failure.path),
               let dir = params["dstFs"] as? String, let output = params["dstRemote"] as? String, output.hasPrefix(".dimhop-partial-") {
                try Data([7]).write(to: URL(fileURLWithPath: dir).appending(path: output))
                try Data().write(to: failure)
                throw POSIXError(.ENOSPC)
            }
            return try await next()
        }
    })
    defer { sync.stopSync(profile.id) }
    sync.configure(.init(general: .init(icloud_path: f.remote.path), remote: [profile]))
    try await waitForSyncState("remote file is available") { sync.remotePath(file) }
    let download = Task { try await sync.withDownload(title: name, count: 1) { _ in try await sync.materialize(file) } }
    defer { download.cancel() }
    try await waitForSyncState("the original progress bar shows its deficit") {
        sync.displayedTransfers.contains { $0.title == name && $0.missingBytes == Int64(contents.count) }
    }
    #expect(sync.displayedTransfers.filter { $0.missingBytes != nil }.count == 1)
    #expect(!fm.fileExists(atPath: file.path))
    #expect(!(try fm.contentsOfDirectory(atPath: f.local.path)).contains { $0.hasPrefix(".dimhop-partial-") })
    try Data().write(to: freed)
    #expect(try Data(contentsOf: await download.value) == contents)
    #expect(sync.spaceNeeded == nil)
}
