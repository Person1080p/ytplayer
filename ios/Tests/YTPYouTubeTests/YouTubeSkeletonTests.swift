import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

/// Fixtures live in Tests/YTPYouTubeTests/Fixtures (excluded from the target). Load them with `Fixture.data`.
enum Fixture {
    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }
    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
}

struct FakeTransport: HTTPTransport {
    var handler: @Sendable (HTTPRequest) async throws -> HTTPResponse
    func send(_ request: HTTPRequest) async throws -> HTTPResponse { try await handler(request) }
}

final class MemoryKV: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func string(_ key: String) -> String? { lock.withLock { values[key] } }
    func set(_ key: String, _ value: String?) { lock.withLock { values[key] = value } }
    func deleteAll(withPrefix prefix: String) { lock.withLock { values = values.filter { !$0.key.hasPrefix(prefix) } } }
}

final class MemoryCache: ResponseCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: (String, Int)] = [:]
    func entry(_ key: String) -> (value: String, expiresAt: Int)? { lock.withLock { values[key].map { ($0.0, $0.1) } } }
    func put(_ key: String, value: String, expiresAt: Int) { lock.withLock { values[key] = (value, expiresAt) } }
    func purge(before: Int) { lock.withLock { values = values.filter { $0.value.1 >= before } } }
}

@Suite struct YouTubeSkeletonTests {
    @Test func stackBuildsAgainstFakes() async throws {
        let stack = YouTubeStack(http: FakeTransport { _ in HTTPResponse(status: 500) }, settings: MemoryKV(),
                                 secrets: InMemorySecretStore(), cache: MemoryCache(), clock: ManualClock(),
                                 random: SeededRandom(seed: 1), changes: ChangeBroadcaster())
        #expect(await stack.auth.state() == .signedOut)
        #expect(try Fixture.data("placeholder.json").count > 0)
    }
}
