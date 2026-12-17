import Foundation

// Contracts PROVIDED by YTPData (agent C). Implementations live in YTPData and are created by `DataServices`.
// Everything the UI shows comes through these, never straight from YTPYouTube.

// MARK: - Low-level stores (also consumed by YTPYouTube and YTPPlayback)

/// The SQLite `settings` table: plain string key/values (spec-server 4.2). Synchronous (SQLite is fast; never
/// call from a tight loop). Keys in `SettingsKey`.
public protocol KeyValueStore: Sendable {
    func string(_ key: String) -> String?
    /// nil deletes.
    func set(_ key: String, _ value: String?)
    /// `DELETE FROM settings WHERE key LIKE '<prefix>%'`.
    func deleteAll(withPrefix prefix: String)
}

public extension KeyValueStore {
    func bool(_ key: String) -> Bool? {
        guard let v = string(key) else { return nil }
        return v == "1" || v.lowercased() == "true"
    }
    func int(_ key: String) -> Int? { string(key).flatMap { Int($0) } }
    func set(_ key: String, bool: Bool) { set(key, bool ? "1" : "0") }
    func set(_ key: String, int: Int) { set(key, String(int)) }
}

/// The `api_cache` table: InnerTube/Last.fm response cache (spec-server 2.3). Values are JSON text.
public protocol ResponseCacheStore: Sendable {
    func entry(_ key: String) -> (value: String, expiresAt: Int)?
    func put(_ key: String, value: String, expiresAt: Int)
    /// Deletes entries with `expires_at < before`.
    func purge(before: Int)
}

/// The `tracks` table (upsert with the COALESCE rules of spec-server 4.3).
public protocol TrackStore: Sendable {
    func upsert(_ tracks: [Track])
    func track(_ videoId: String) -> Track?
}

// MARK: - UI-facing services

/// The music facade the screens call: YouTube when it's on, libraries otherwise; caches and upserts tracks
/// (spec-server 1.1, 6.6, 6.7, 8.5).
public protocol MusicService: Sendable {
    func home(refresh: Bool) async throws -> HomeFeed
    func homeMore(token: String) async throws -> HomeFeed
    /// Personal mixes (`recommend::discover`); `.notConfigured` when YouTube is off.
    func discover() async throws -> [Shelf]
    func searchSongs(_ query: String, limit: Int) async throws -> [Track]
    func searchVideos(_ query: String, limit: Int) async throws -> [Track]
    /// With YouTube off: library songs only. On InnerTube failure: library + cached songs with `fallback` set.
    func searchAll(_ query: String, filter: SearchFilter?) async throws -> SearchResults
    func artist(id: String) async throws -> ArtistPage
    func artistLookup(name: String) async throws -> String?
    func browseGrid(id: String, params: String?) async throws -> GridPage
    func radio(videoId: String) async throws -> [Track]
    func playlist(id: String) async throws -> [Track]
    func playlistInfo(id: String) async throws -> HeaderInfo
    func podcast(id: String) async throws -> TrackPage
    func podcastMore(id: String, token: String) async throws -> TrackPage
    /// DB first, then Plex/Jellyfin/YouTube metadata (`track_or_fetch`).
    func track(videoId: String) async throws -> Track
    func recommendations(for track: Track, limit: Int, exclude: Set<String>) async throws -> [Track]
}

/// The local play queue of the active profile (spec-server 5). Every mutation persists, publishes
/// `.queue`, then maybe autofills in the background. All methods return the new queue.
public protocol QueueService: Sendable {
    func current() async -> Queue
    func add(_ tracks: [Track], at: InsertAt) async -> Queue
    func replace(_ tracks: [Track], index: Int) async -> Queue
    /// `[track] + recommendations(30, exclude last 20 plays)`, autoplay on.
    func startRadio(from track: Track) async throws -> Queue
    /// `.badRequest("index out of range")`.
    func setIndex(_ index: Int) async throws -> Queue
    func move(from: Int, to: Int) async -> Queue
    func remove(uid: String) async -> Queue
    /// `all == false` keeps the current and earlier items.
    func clear(all: Bool) async -> Queue
    func shuffleUpcoming() async -> Queue
    func setAutoplay(_ enabled: Bool) async -> Queue
    func setRepeat(_ mode: RepeatMode) async -> Queue
    /// Replaces thumbnails of items with this videoId (Spotify art on first play, folder art) and bumps the version.
    func updateTrackArt(videoId: String, thumbnail: String) async
}

public protocol LibraryService: Sendable {
    /// Every liked videoId (filled hearts).
    func likedIDs() async -> Set<String>
    func liked(_ filter: LikedFilter) async throws -> [LikedEntry]
    /// `liked = inLibrary || lastfmLoved`; Last.fm queried when connected (nil otherwise).
    func likedState(videoId: String) async -> LikedState
    /// Heart: local add/remove, plus Last.fm love/unlove when `loveOnLastfm` and main profile.
    func setLiked(_ track: Track, liked: Bool) async throws -> LikedState
    func removeEntry(id: Int) async throws
    /// Manual match: `status = manual`, remembered in `lookup_cache`.
    func matchEntry(id: Int, to track: Track) async throws
}

public protocol ImportService: Sendable {
    /// Last 20 jobs, newest first.
    func jobs() async -> [ImportJob]
    /// Each returns the new job id; the job runs in the background (priority `.background`).
    func importYouTubeMusic() async throws -> Int
    func importLastfmLoves() async throws -> Int
    func syncLastfmLoves() async throws -> Int
    /// One-way loved tracks pull for any scrobble target (`lastfm`, `listenbrainz`, `librefm`, `custom`).
    func importScrobbleLoves(targetId: String) async throws -> Int
    /// Two-way loves sync for any scrobble target.
    func syncScrobbleLoves(targetId: String) async throws -> Int
    /// Imports top or recent tracks from any scrobble target into the library (`recent: true` for recent listens).
    func importScrobbleTracks(targetId: String, recent: Bool) async throws -> Int
    func importDeezer(userId: String, accessToken: String?) async throws -> Int
    func importText(_ content: String, provider: String, lazy: Bool) async throws -> Int
    func importFile(_ data: Data, name: String, provider: String, lazy: Bool) async throws -> Int
    /// "Retry unmatched".
    func rematch() async throws -> Int
    /// At launch: `running` → `failed` ("app was closed").
    func failInterruptedJobs() async
}

public protocol PlaylistService: Sendable {
    func list() async throws -> [PlaylistSummary]
    func playlist(id: Int) async throws -> Playlist
    func create(name: String, tracks: [Track]) async throws -> Playlist
    func rename(id: Int, to name: String) async throws -> Playlist
    func setTracks(id: Int, _ tracks: [Track]) async throws -> Playlist
    func append(id: Int, _ tracks: [Track]) async throws -> Playlist
    func delete(id: Int) async throws

    func linked() async throws -> [LinkedPlaylist]
    func isLinked(id: String) async -> Bool
    func link(_ playlist: LinkedPlaylist) async throws -> LinkedPlaylist
    func unlink(id: String) async throws

    func spotifyPlaylists() async throws -> [SpotifySummary]
    func importSpotify(url: String) async throws -> SpotifyPlaylist
    /// Resyncs when older than 1 h or `refresh`.
    func spotifyPlaylist(id: String, refresh: Bool) async throws -> SpotifyPlaylist
    func removeSpotify(id: String) async throws
    /// Exportify/Chosic CSV picked with the document picker.
    func applySpotifyExport(id: String, csv: String) async throws -> SpotifyPlaylist

    /// Imported playlists from scrobbling services (ListenBrainz, Libre.fm, Last.fm, custom servers).
    func scrobblePlaylists() async throws -> [ScrobblePlaylistSummary]
    func browseScrobblePlaylists(serviceId: String) async throws -> [ScrobbleRemotePlaylist]
    func importScrobblePlaylist(serviceId: String, remoteId: String) async throws -> ScrobblePlaylist
    func importListenBrainzPlaylistURL(_ urlOrId: String, serviceId: String) async throws -> ScrobblePlaylist
    func scrobblePlaylist(id: String, refresh: Bool) async throws -> ScrobblePlaylist
    func removeScrobblePlaylist(id: String) async throws
    func saveScrobblePlaylistLocally(id: String) async throws -> Playlist
}

public protocol HistoryService: Sendable {
    /// Active profile, newest first, max 200.
    func history() async throws -> [HistoryEntry]
    func recentVideoIDs(limit: Int) async -> [String]
}

public protocol ProfileService: Sendable {
    func info() async -> ProfileInfo
    /// Saves the current queue, swaps profile, loads the other queue; publishes `.profile` and `.queue`.
    func setActive(_ profile: ListenerProfile) async throws -> ProfileInfo
    func resetFresh() async throws -> ProfileInfo
    /// Synchronous read for code that builds requests (YTPYouTube reads `SettingsKey.profileActive` directly instead).
    func activeProfile() -> ListenerProfile
}

public protocol SettingsService: Sendable {
    func prefs() -> Prefs
    /// Validates (400 copy of spec-server 6.2), stores, publishes `.prefs`.
    func update(_ prefs: Prefs) throws -> Prefs
    func devicePrefs() -> DevicePrefs
    func update(_ prefs: DevicePrefs) -> DevicePrefs
    func deezerUserId() -> String?
}

// MARK: - Sources

/// One library (Plex, Jellyfin, music folder) behind a common surface (web `LibraryApi`, spec-server 8).
public protocol LibrarySource: Sendable {
    var id: LibrarySourceId { get }
    /// Connected / folder ready.
    func isReady() async -> Bool
    /// Tracks with `plex_` / `jf_` / `local_` ids.
    func search(_ query: String, limit: Int) async throws -> [Track]
    /// Mode, current item and candidates (score >= 0.5, first 30) for the audio source sheet.
    func choice(for track: Track) async throws -> LibraryChoice
    /// Manual pick; returns the library track.
    func setMatch(videoId: String, itemId: String) async throws -> Track
    /// `.off` = never use this library for the song; `.auto` = forget the pick.
    func clearMatch(videoId: String, mode: LibraryChoice.Mode) async throws
    /// What would play from this library (own id, manual pick, cached or fresh automatic match >= 0.82). nil = not there.
    func findItem(for track: Track) async throws -> LibraryItem?
    /// Direct or transcoded URL for the budget (iOS direct-play codec list, spec-playback 2.2).
    func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream
}

public protocol PlexService: Sendable {
    func info() async -> PlexInfo
    func startPin() async throws -> PlexPin
    /// true once authorized (account token saved).
    func checkPin(id: Int) async throws -> Bool
    func servers() async throws -> [PlexServer]
    func setServer(url: String, token: String) async throws
    func disconnect() async
}

public protocol JellyfinService: Sendable {
    func info() async -> JellyfinInfo
    func connect(url: String, username: String, password: String) async throws -> JellyfinInfo
    func disconnect() async
}

/// Resolves `Track.thumbnail` pseudo URLs (`ytp-plex://`, `ytp-jf://`, `ytp-folder://`) to fetchable URLs; plain https
/// passes through (with `upscaleThumb` already applied by the parsers).
public protocol ArtworkResolving: Sendable {
    func url(for thumbnail: String?) async -> URL?
}

public protocol LastFmService: Sendable {
    func info() async -> LastFmInfo
    func setKeys(apiKey: String, apiSecret: String) async throws
    /// `https://www.last.fm/api/auth/?api_key=&cb=` for `ASWebAuthenticationSession`.
    func authURL(callback: String) async throws -> URL
    /// `auth.getSession`; returns the username.
    func completeAuth(token: String) async throws -> String
    func disconnect() async
    func isLoved(_ track: Track) async -> Bool?
    func setLoved(_ track: Track, loved: Bool) async throws
    func similar(to track: Track, limit: Int) async throws -> [LastFmTrackRef]
    func topTracks(limit: Int) async throws -> [LastFmTrackRef]
    func lovedTracks() async throws -> [LastFmTrackRef]
    func updateNowPlaying(_ track: Track) async throws
    func scrobble(_ track: Track, startedAt: Int) async throws
}

// MARK: - Playback support (consumed by agent B)

/// Ordered list of sources to try for a song (spec-server 8.3, with `local` included on device).
public protocol SourcePlanning: Sendable {
    func plan(for videoId: String) async -> [SourceId]
    /// "Not found in Plex, Jellyfin or YouTube" / "No audio source is on. …".
    func notFoundMessage(tried: [SourceId]) -> String
}

/// Deferred ids and per-song YouTube overrides (spec-server 6.8, spec-playback 3.2.7).
public protocol DeferredResolving: Sendable {
    /// The YouTube video that plays for a song: override → itself for YouTube ids → resolver match for
    /// `spotify_`/`song_`/`local_` → nil. Library-only ids → nil.
    func youtubeVideoID(for videoId: String) async throws -> String?
    /// artist/title → YouTube track (`Resolver.resolve`, thresholds 0.62 / 0.8, lookup_cache, 7-day negatives).
    func resolve(artist: String, title: String, duration: Int?, force: Bool) async throws -> Track?
}

/// The audio source sheet's YouTube tab (spec-server 1.1 `/tracks/{id}/youtube`).
public protocol YouTubeMatchService: Sendable {
    func youtubeMatch(videoId: String) async -> YoutubeMatch
    func setYouTubeMatch(videoId: String, track: Track) async throws -> YoutubeMatch
    func retryYouTubeMatch(videoId: String) async throws -> YoutubeMatch
}

/// Songs nothing can play (red badge). Publishes `.missing`.
public protocol MissingAudioStore: Sendable {
    func all() -> Set<String>
    func mark(_ videoId: String, reason: String)
    func clear(_ videoId: String)
}

/// Listening sessions → history, Last.fm, YouTube history (spec-server 5.5, 9.5, 10).
public protocol PlaybackReporting: Sendable {
    func handle(_ event: PlaybackEvent) async
    /// Retry pending scrobbles (13 days) and YouTube history pings (24 h).
    func retryPending() async
}

/// The music-folder index (written by the app's scanner, agent B; read by the folder `LibrarySource`, agent C).
public protocol FolderIndexStore: Sendable {
    func rows() -> [FolderFileRow]
    func row(id: String) -> FolderFileRow?
    /// Upserts by path.
    func upsert(_ rows: [FolderFileRow])
    func remove(paths: [String])
    func removeAll()
    func pick(for videoId: String) -> FolderPick?
    func setPick(_ pick: FolderPick?, for videoId: String)
    func randomRows(_ count: Int) -> [FolderFileRow]
}
