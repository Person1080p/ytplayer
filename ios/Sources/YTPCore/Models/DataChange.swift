import Foundation

/// Replaces the server's SSE `/events`: services publish what changed through `ChangeBroadcaster`,
/// UI stores subscribe and refetch / apply.
public enum DataChange: Hashable, Sendable {
    case queue(Queue)
    case liked
    case playlists
    case linkedPlaylists
    case spotifyPlaylists
    case scrobblePlaylists
    case history
    case scrobbled(videoId: String)
    case missing(Set<String>)
    case importJobs
    case profile(ProfileInfo)
    case prefs(Prefs)
    case devicePrefs(DevicePrefs)
    case youtubeAuth(YouTubeAuthState)
    case plex
    case jellyfin
    case lastfm
    case folder(FolderState)
    case audioCache
    case downloads
    case artwork(videoId: String)
    case playlistMeta
    case contentFilters
    case followedArtists
    case searchHistory
    case sync(SyncStatus)
}

/// A tiny request-log record for the optional diagnostics panel (spec-ui 4.8.13).
public struct YtLogEntry: Codable, Hashable, Sendable {
    public var ts: Int
    public var kind: String
    public var endpoint: String
    public var detail: String
    public var origin: String
    public var outcome: String
    public var status: Int?
    public var ms: Int
    public var attempt: Int
    public var error: String?
    public init(ts: Int, kind: String, endpoint: String, detail: String = "", origin: String = "ui", outcome: String = "ok",
                status: Int? = nil, ms: Int = 0, attempt: Int = 0, error: String? = nil) {
        self.ts = ts; self.kind = kind; self.endpoint = endpoint; self.detail = detail; self.origin = origin
        self.outcome = outcome; self.status = status; self.ms = ms; self.attempt = attempt; self.error = error
    }
}
