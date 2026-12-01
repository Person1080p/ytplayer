import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

/// Records requests and answers them with a scripted handler.
final class RecordingTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [HTTPRequest] = []
    private let handler: @Sendable (HTTPRequest, Int) async throws -> HTTPResponse

    init(_ handler: @escaping @Sendable (HTTPRequest, Int) async throws -> HTTPResponse) { self.handler = handler }

    var requests: [HTTPRequest] { lock.withLock { _requests } }
    var count: Int { lock.withLock { _requests.count } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let n = lock.withLock { () -> Int in _requests.append(request); return _requests.count }
        return try await handler(request, n)
    }
}

func json(_ v: JSONValue, status: Int = 200) -> HTTPResponse {
    HTTPResponse(status: status, headers: ["content-type": "application/json"], body: v.encoded())
}

func fixture(_ name: String) throws -> JSONValue { try JSONValue.parse(try Fixture.data(name)) }

func bodyJSON(_ r: HTTPRequest) -> JSONValue { (try? JSONValue.parse(r.body ?? Data())) ?? .null }

struct Env {
    let settings = MemoryKV()
    let secrets = InMemorySecretStore()
    let clock = ManualClock()
    let cache = MemoryCache()
    let changes = ChangeBroadcaster()

    func client(_ t: RecordingTransport) -> InnerTubeClient {
        InnerTubeClient(http: t, settings: settings, secrets: secrets, clock: clock, random: SeededRandom(seed: 7), changes: changes)
    }
}
