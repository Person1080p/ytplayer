import Foundation
import YTPCore

/// Spaces requests to one host (polite limits: iTunes ~20/min, MusicBrainz 1/s, Deezer well under its quota).
actor ArtworkRateLimiter {
    private let interval: TimeInterval
    private var next = Date.distantPast
    private let sleep: @Sendable (TimeInterval) async -> Void

    init(interval: TimeInterval, sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }) {
        self.interval = interval; self.sleep = sleep
    }

    func wait() async {
        guard interval > 0 else { return }
        let now = Date()
        let at = max(now, next)
        next = at.addingTimeInterval(interval)
        let delay = at.timeIntervalSince(now)
        if delay > 0 { await sleep(delay) }
    }
}

/// GET JSON through the transport after the host's limiter. Non-2xx -> nil for 404, throws otherwise.
struct ArtworkFetcher: Sendable {
    let http: any HTTPTransport
    let limiter: ArtworkRateLimiter
    var headers: [String: String] = [:]

    func json(_ base: String, _ query: [(String, String)]) async throws -> JSONValue? {
        guard let url = URLEncoding.url(base, query: query) else { return nil }
        return try await json(url)
    }

    func json(_ url: URL) async throws -> JSONValue? {
        await limiter.wait()
        try Task.checkCancellation()
        var h = headers
        h["Accept"] = "application/json"
        let res = try await http.send(HTTPRequest(url: url, headers: h, timeout: 5))
        if res.status == 404 { return nil }
        guard res.isSuccess else { throw YTPError.http(status: res.status, message: "artwork lookup HTTP \(res.status)") }
        return try JSONValue.parse(res.body)
    }

    func exists(_ url: URL) async -> Bool {
        await limiter.wait()
        guard !Task.isCancelled else { return false }
        guard let res = try? await http.send(HTTPRequest(method: .head, url: url, headers: headers, timeout: 4)) else { return false }
        return res.isSuccess
    }
}
