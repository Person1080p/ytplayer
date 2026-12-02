import Foundation
import YTPCore

/// One play to report: the track plus when it STARTED (unix seconds).
public struct ScrobbleListen: Codable, Hashable, Sendable {
    public var track: Track
    public var listenedAt: Int
    public init(track: Track, listenedAt: Int) { self.track = track; self.listenedAt = listenedAt }
}

/// How a target failed. `retry`: keep the listen queued (optionally not before `after` seconds from now).
/// `rejected`: the server will never accept this payload (HTTP 400), so it is dropped instead of blocking the queue.
public enum ScrobbleError: Error, Equatable, Sendable {
    case retry(after: Int?, String)
    case rejected(String)
    public var message: String {
        switch self { case .retry(_, let m), .rejected(let m): return m }
    }
}

/// A scrobble destination (Last.fm, ListenBrainz, Libre.fm, a custom ListenBrainz-compatible server).
public protocol ScrobbleTarget: Sendable {
    /// Stable id used for the queue table and the enable toggle: `lastfm`, `listenbrainz`, `librefm`, `custom`.
    var id: String { get }
    var displayName: String { get }
    /// Largest batch `scrobble` accepts in one request.
    var maxBatch: Int { get }
    /// Credentials are present.
    var isConnected: Bool { get }
    /// The signed-in account name, when known.
    var username: String? { get }
    func nowPlaying(_ track: Track) async throws
    func scrobble(_ listens: [ScrobbleListen]) async throws
    /// Checks the credentials with the service and returns the account name.
    func validate() async throws -> String
}

public enum ScrobbleTargetID {
    public static let lastfm = "lastfm"
    public static let listenbrainz = "listenbrainz"
    public static let librefm = "librefm"
    public static let custom = "custom"
    public static let all = [lastfm, listenbrainz, librefm, custom]
}

extension ScrobbleTarget {
    /// The per-target toggle (default on, so an existing Last.fm connection keeps scrobbling after the upgrade).
    public func toggleOn(_ settings: any KeyValueStore) -> Bool { settings.bool(SettingsKey.scrobbleTargetEnabled(id)) ?? true }
}

/// Remembers a server's "come back later" (ListenBrainz `X-RateLimit-Remaining` / `X-RateLimit-Reset-In`, 429 `Retry-After`)
/// so queued sends don't hammer it.
final class RateLimitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var until = 0
    let clock: any Clock
    init(clock: any Clock) { self.clock = clock }

    /// Throws `.retry` while blocked.
    func check() throws {
        let now = clock.unixNow()
        let u = lock.withLock { until }
        if u > now { throw ScrobbleError.retry(after: u - now, "rate limited") }
    }

    func block(for seconds: Int) {
        let t = clock.unixNow() + max(1, seconds)
        lock.withLock { until = max(until, t) }
    }

    /// Reads the rate-limit headers of any response (names are lowercased in `HTTPResponse`).
    func observe(_ res: HTTPResponse) {
        let remaining = res.headers["x-ratelimit-remaining"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let reset = res.headers["x-ratelimit-reset-in"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if let remaining, remaining <= 0 { block(for: reset ?? 5) }
    }

    /// Seconds to wait after a 429.
    func retryAfter(_ res: HTTPResponse) -> Int {
        let reset = res.headers["x-ratelimit-reset-in"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let ra = res.headers["retry-after"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return max(1, reset ?? ra ?? 30)
    }
}
