import Foundation

// Contracts PROVIDED by YTPYouTube (agent A), consumed by YTPData (C), YTPPlayback/app engine (B) and the UI (D).
// Implementations: YouTubeMusicClient, YouTubeAuthManager, InnerTubeStreamResolver (all in YTPYouTube).
// Every method may throw `YTPError` (`.notConfigured`, `.rateLimited`, `.network`, …).
// Request priority/origin come from `RequestContext` task-locals, not parameters.

/// YouTube Music InnerTube (`WEB_REMIX`) metadata calls, cached in `api_cache` (spec-server 2).
/// Pure YouTube: no YouTube-off fallbacks here (those are in `MusicService`, agent C).
public protocol YouTubeMusicAPI: Sendable {
    /// `browse FEmusic_home`, first page only (page 2 via `homeMore` when the user scrolls). Cache 30 min + stale-while-revalidate; `refresh` bypasses it.
    func home(refresh: Bool) async throws -> HomeFeed
    /// Continuation; `token` is the opaque `"<visitor>|<token>"` from `HomeFeed.continuation`.
    func homeMore(token: String) async throws -> HomeFeed
    /// Songs filter search.
    func searchSongs(_ query: String, limit: Int) async throws -> [Track]
    /// Videos filter search.
    func searchVideos(_ query: String, limit: Int) async throws -> [Track]
    /// Unfiltered (nil), artists or albums search parsed by `parseSearch`; `.songs` wraps `searchSongs(q, 30)`.
    func searchAll(_ query: String, filter: SearchFilter?) async throws -> SearchResults
    func artist(id: String) async throws -> ArtistPage
    /// `artist_id_for(name)`: exact normalized name match among artist results, else the first. nil when none.
    func artistID(forName name: String) async throws -> String?
    func browseGrid(id: String, params: String?) async throws -> GridPage
    /// `next` endpoint radio / watch playlist. At least one of the ids is required.
    func watchPlaylist(videoId: String?, playlistId: String?, limit: Int) async throws -> [Track]
    /// Playlist (`PL…`, `RD…` via watchPlaylist), album (`MPRE…`), `VL…`, `FE…`, liked `LM`; follows continuations.
    func playlistTracks(id: String, limit: Int) async throws -> [Track]
    func playlistInfo(id: String) async throws -> HeaderInfo
    /// Podcast first page (`MPSP…`).
    func podcast(id: String) async throws -> TrackPage
    func podcastMore(token: String) async throws -> TrackPage
    /// Metadata of one video (`player`, fallback `next`). Cache 30 days.
    func songInfo(videoId: String) async throws -> Track
    /// The signed-in user's liked songs (`VLLM`). `.notConfigured` when not signed in.
    func likedSongs(limit: Int) async throws -> [Track]
    /// YouTube watch-history ping for a recorded play (spec-server 2.9). Requires the signed-in main profile.
    func addToHistory(videoId: String) async throws
    /// Plain-text lyrics from the `next` response's lyrics tab (`MPLY…` browseId) and a `browse`. nil when the song has none.
    /// Goes through the governor at the caller's priority (foreground by default). Default: nil.
    func lyrics(videoId: String) async throws -> YouTubeLyrics?
}

public extension YouTubeMusicAPI {
    func lyrics(videoId: String) async throws -> YouTubeLyrics? { nil }
}

/// Plain lyrics from YouTube Music; `source` is the footer line ("Source: LyricFind").
public struct YouTubeLyrics: Codable, Hashable, Sendable {
    public var text: String
    public var source: String?
    public init(text: String, source: String? = nil) { self.text = text; self.source = source }
}

/// Google sign-in for YouTube Music (spec-server 3; the WKWebView itself is UI, agent D).
public protocol YouTubeAuthService: Sendable {
    func state() async -> YouTubeAuthState
    /// The `Cookie` header built from a WebKit cookie jar: `music.youtube.com` beats `youtube.com`,
    /// other domains ignored; nil without `__Secure-3PAPISID`/`SAPISID`. Pure.
    func cookieHeader(from cookies: [BrowserCookie]) -> String?
    /// Builds the header, verifies it with `account/account_menu`, saves it (Keychain) and returns the account label.
    /// Errors carry the server's copy ("YouTube didn't accept this sign-in: …").
    func signIn(cookies: [BrowserCookie]) async throws -> String
    /// Advanced: a pasted `Cookie:` header.
    func signIn(cookieHeader: String) async throws -> String
    /// Silent refresh from the web view jar: replaces the saved cookie only if it differs AND verifies.
    /// Returns true when replaced. Records `ytmusic.cookie_synced_at` / `_sync_error`.
    func refresh(cookies: [BrowserCookie]) async throws -> Bool
    /// Deletes the cookie and all `ytmusic.cookie*` settings and resets the session state.
    /// (The app also clears the WKWebsiteDataStore.)
    func signOut() async
    /// Fetches the account name / handle / photo with one `account/account_menu` call when missing or older than a day
    /// (or `force`), and caches it in settings.
    func refreshAccountInfo(force: Bool) async
    /// The saved cookie header (to seed a web view's cookie store), nil when signed out.
    func storedCookieHeader() async -> String?
    /// Verifies the saved sign-in with one `account/account_menu` call and records the outcome.
    func checkSession() async -> SessionCheck
}

public enum SessionCheck: String, Sendable { case valid, expired, unknown }

public extension YouTubeAuthService {
    func refreshAccountInfo(force: Bool) async {}
    func storedCookieHeader() async -> String? { nil }
    func checkSession() async -> SessionCheck { .unknown }
}

/// On-device YouTube audio stream resolution (spec-playback 3.2): InnerTube `/player` with the mobile client ladder,
/// itag selection per `AudioLevel`, resolve cache with single-flight, rate gate.
public protocol YouTubeStreamResolver: Sendable {
    /// `videoId` must be a real YouTube id (deferred ids are resolved first by `DeferredResolving`).
    /// Throws `.videoGone`, `.rateLimited`, `.loginRequired`, `.network`, `.unavailable`.
    func resolve(videoId: String, level: AudioLevel, options: ResolveOptions) async throws -> ResolvedAudio
    /// Drops cached resolutions for the id (expired URL, 403, source change).
    func invalidate(videoId: String) async
}
