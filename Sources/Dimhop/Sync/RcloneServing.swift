import Foundation

/// A session is shared by the browser, sync worker and media reader of one remote.
protocol RcloneServing: Sendable {
    func job(_ method: String, _ parameters: [String: Any], timeout: TimeInterval?) async throws -> [String: Any]
    func bytes(fs: String, path: String, offset: Int64, count: Int) async throws -> Data
}
