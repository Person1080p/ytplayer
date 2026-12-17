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

/// Result of fetching one remote playlist from a scrobbling service.
public struct ScrobbleFetchedPlaylist: Sendable {
    public var title: String
    public var creator: String?
    public var thumbnail: String?
    public var tracks: [LastFmTrackRef]
    public init(title: String, creator: String? = nil, thumbnail: String? = nil, tracks: [LastFmTrackRef]) {
        self.title = title; self.creator = creator; self.thumbnail = thumbnail; self.tracks = tracks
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
    /// Whether this service has native user/generated playlists (ListenBrainz JSPF) in addition to smart lists.
    var supportsCustomPlaylists: Bool { get }
    func nowPlaying(_ track: Track) async throws
    func scrobble(_ listens: [ScrobbleListen]) async throws
    /// Checks the credentials with the service and returns the account name.
    func validate() async throws -> String

    // MARK: Full first-class features (loves, library imports, playlists, recommendations)

    func lovedTracks() async throws -> [LastFmTrackRef]
    func setLoved(artist: String, title: String, loved: Bool, recordingMBID: String?, recordingMSID: String?) async throws
    func isLoved(_ track: Track) async -> Bool?
    func topTracks(period: String, limit: Int) async throws -> [LastFmTrackRef]
    func recentTracks(limit: Int) async throws -> [LastFmTrackRef]
    func similarTracks(artist: String, title: String, limit: Int) async throws -> [LastFmTrackRef]
    func recommendedTracks(limit: Int) async throws -> [LastFmTrackRef]
    func listPlaylists() async throws -> [ScrobbleRemotePlaylist]
    func fetchPlaylist(remoteId: String) async throws -> ScrobbleFetchedPlaylist
}

public enum ScrobbleTargetID {
    public static let lastfm = "lastfm"
    public static let listenbrainz = "listenbrainz"
    public static let librefm = "librefm"
    public static let custom = "custom"
    public static let all = [lastfm, listenbrainz, librefm, custom]

    public static func displayName(_ id: String) -> String {
        switch id {
        case lastfm: return "Last.fm"
        case listenbrainz: return "ListenBrainz"
        case librefm: return "Libre.fm"
        case custom: return "Custom server"
        default: return id
        }
    }
}

extension ScrobbleTarget {
    public var supportsCustomPlaylists: Bool { false }
    /// The per-target toggle (default on, so an existing connection keeps scrobbling after the upgrade).
    public func toggleOn(_ settings: any KeyValueStore) -> Bool { settings.bool(SettingsKey.scrobbleTargetEnabled(id)) ?? true }
    public func loveToggleOn(_ settings: any KeyValueStore) -> Bool { settings.bool(SettingsKey.scrobbleLoveEnabled(id)) ?? true }
    public func syncMode(_ settings: any KeyValueStore) -> Prefs.LastfmSync {
        Prefs.LastfmSync(rawValue: settings.string(SettingsKey.scrobbleSyncMode(id)) ?? "") ?? .off
    }
    public func playlistsToggleOn(_ settings: any KeyValueStore) -> Bool { settings.bool(SettingsKey.scrobblePlaylistsEnabled(id)) ?? true }
    public func recommendationsToggleOn(_ settings: any KeyValueStore) -> Bool { settings.bool(SettingsKey.scrobbleRecommendationsEnabled(id)) ?? true }

    public func setLoved(_ track: Track, loved: Bool) async throws {
        try await setLoved(artist: Format.firstArtist(track.artist), title: track.title, loved: loved, recordingMBID: nil, recordingMSID: nil)
    }

    public func lovedTracks() async throws -> [LastFmTrackRef] { throw YTPError.unavailable("\(displayName) doesn't support loved tracks") }
    public func setLoved(artist: String, title: String, loved: Bool, recordingMBID: String?, recordingMSID: String?) async throws {
        throw YTPError.unavailable("\(displayName) doesn't support loving tracks")
    }
    public func isLoved(_ track: Track) async -> Bool? { nil }
    public func topTracks(period: String, limit: Int) async throws -> [LastFmTrackRef] { [] }
    public func recentTracks(limit: Int) async throws -> [LastFmTrackRef] { [] }
    public func similarTracks(artist: String, title: String, limit: Int) async throws -> [LastFmTrackRef] { [] }
    public func recommendedTracks(limit: Int) async throws -> [LastFmTrackRef] { [] }
    public func listPlaylists() async throws -> [ScrobbleRemotePlaylist] { [] }
    public func fetchPlaylist(remoteId: String) async throws -> ScrobbleFetchedPlaylist {
        throw YTPError.unavailable("\(displayName) doesn't support playlists")
    }

    /// Standard smart playlists available for any connected scrobble service.
    func smartPlaylists() -> [ScrobbleRemotePlaylist] {
        [
            ScrobbleRemotePlaylist(id: "virtual:loved", serviceId: id, title: "\(displayName) Loved Tracks", creator: username, subtitle: "Your loved tracks"),
            ScrobbleRemotePlaylist(id: "virtual:top:1month", serviceId: id, title: "\(displayName) Top Tracks (This Month)", creator: username, subtitle: "Most played this month"),
            ScrobbleRemotePlaylist(id: "virtual:top:overall", serviceId: id, title: "\(displayName) Top Tracks (All Time)", creator: username, subtitle: "All-time favorites"),
            ScrobbleRemotePlaylist(id: "virtual:recent", serviceId: id, title: "\(displayName) Recent Listens", creator: username, subtitle: "Recently scrobbled tracks"),
        ]
    }

    /// Resolves `virtual:*` smart playlists using this target's API methods.
    func fetchSmartPlaylist(_ remoteId: String) async throws -> ScrobbleFetchedPlaylist? {
        switch remoteId {
        case "virtual:loved":
            let refs = try await lovedTracks()
            return ScrobbleFetchedPlaylist(title: "\(displayName) Loved Tracks", creator: username, tracks: refs)
        case "virtual:top:1month":
            let refs = try await topTracks(period: "1month", limit: 100)
            return ScrobbleFetchedPlaylist(title: "\(displayName) Top Tracks (This Month)", creator: username, tracks: refs)
        case "virtual:top:overall":
            let refs = try await topTracks(period: "overall", limit: 100)
            return ScrobbleFetchedPlaylist(title: "\(displayName) Top Tracks (All Time)", creator: username, tracks: refs)
        case "virtual:recent":
            let refs = try await recentTracks(limit: 100)
            return ScrobbleFetchedPlaylist(title: "\(displayName) Recent Listens", creator: username, tracks: refs)
        default:
            return nil
        }
    }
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
