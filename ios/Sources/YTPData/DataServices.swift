import Foundation
import YTPCore

/// Factory for every service YTPData provides. Built by the app's `AppEnvironment` after `DataStore` and
/// `YouTubeStack`. Concrete class names are part of the skeleton contract: agent C implemented the bodies,
/// not the names, so the composition root never changes.
public struct DataServices: Sendable {
    public let store: DataStore
    public let settings: SettingsManager
    public let profiles: ProfileManager
    public let music: MusicCatalog
    public let queue: QueueManager
    public let library: LibraryManager
    public let imports: ImportManager
    public let playlists: PlaylistManager
    public let history: HistoryRepository
    public let plex: PlexClient
    public let jellyfin: JellyfinClient
    public let folder: FolderLibrary
    public let lastfm: LastFmClient
    public let planner: SourcePlanner
    public let deferred: DeferredResolver
    public let youtubeMatches: YouTubeMatchManager
    public let missing: MissingAudioRepository
    public let reporter: PlaybackReporter
    public let scrobble: ScrobbleHub
    public let artwork: ArtworkResolver
    public let recommender: Recommender
    public let hub: LibraryHub
    public let lyrics: LyricsService
    public let pinnedDownloads: PinnedDownloadStore
    public let playlistOrg: PlaylistOrganizationStore
    public let searchHistory: SearchHistoryStore
    public let stats: ListeningStatsService
    public let contentFilters: ContentFilterStore
    public let followedArtists: FollowedArtistsStore

    /// The libraries in a stable order (plex, jellyfin, local); filter/order by `Prefs.sources` at use.
    public var librarySources: [any LibrarySource] { [plex, jellyfin, folder] }

    public init(store: DataStore, youtube: any YouTubeMusicAPI, youtubeAuth: any YouTubeAuthService,
                audioCache: any AudioCacheService, http: any HTTPTransport, artworkHTTP: (any HTTPTransport)? = nil,
                secrets: any SecretStore,
                clock: any Clock = SystemClock(), random: any RandomSource = SystemRandom(),
                changes: ChangeBroadcaster, notifier: any UserNotifying = SilentNotifier()) {
        self.store = store
        let kv = store.settings
        settings = SettingsManager(settings: kv, changes: changes)
        profiles = ProfileManager(db: store.db, settings: kv, clock: clock, changes: changes)
        missing = MissingAudioRepository(db: store.db, clock: clock, changes: changes)
        lastfm = LastFmClient(http: http, settings: kv, secrets: secrets, cache: store.responseCache, clock: clock, changes: changes)
        scrobble = ScrobbleHub(lastfm: lastfm, http: http, settings: kv, secrets: secrets, db: store.db, cache: store.responseCache, clock: clock, changes: changes)
        plex = PlexClient(db: store.db, http: http, settings: kv, secrets: secrets, clock: clock, changes: changes)
        jellyfin = JellyfinClient(db: store.db, http: http, settings: kv, secrets: secrets, clock: clock, changes: changes)
        folder = FolderLibrary(db: store.db, settings: kv)
        history = HistoryRepository(db: store.db, settings: kv)
        planner = SourcePlanner(settings: kv, plex: plex, jellyfin: jellyfin, folder: folder)
        hub = LibraryHub(planner: planner, plex: plex, jellyfin: jellyfin, folder: folder, tracks: store.tracks, db: store.db)
        pinnedDownloads = PinnedDownloadStore(db: store.db, clock: clock, changes: changes)
        playlistOrg = PlaylistOrganizationStore(db: store.db, clock: clock, changes: changes)
        searchHistory = SearchHistoryStore(db: store.db, clock: clock, changes: changes)
        stats = ListeningStatsService(db: store.db, settings: kv, clock: clock)
        contentFilters = ContentFilterStore(db: store.db, clock: clock, changes: changes)
        followedArtists = FollowedArtistsStore(db: store.db, clock: clock, changes: changes)
        deferred = DeferredResolver(db: store.db, youtube: youtube, tracks: store.tracks, settings: kv, clock: clock, libraries: hub)
        recommender = Recommender(youtube: youtube, lastfm: lastfm, scrobble: scrobble, deferred: deferred, tracks: store.tracks,
                                  settings: kv, random: random, libraries: hub, contentFilters: contentFilters)
        music = MusicCatalog(youtube: youtube, tracks: store.tracks, settings: kv, recommender: recommender, history: history,
                             hub: hub, audioCache: audioCache, db: store.db, lastfm: lastfm, scrobble: scrobble,
                             cache: store.responseCache, clock: clock)
        queue = QueueManager(settings: kv, tracks: store.tracks, recommender: recommender, history: history,
                             random: random, changes: changes, clock: clock)
        profiles.attach(queue)
        library = LibraryManager(db: store.db, tracks: store.tracks, lastfm: lastfm, scrobble: scrobble, settings: kv, deferred: deferred, clock: clock, changes: changes)
        imports = ImportManager(db: store.db, youtube: youtube, youtubeAuth: youtubeAuth, lastfm: lastfm, scrobble: scrobble, deferred: deferred,
                                tracks: store.tracks, settings: kv, http: http, clock: clock, changes: changes, notifier: notifier)
        playlists = PlaylistManager(db: store.db, tracks: store.tracks, http: http, clock: clock, changes: changes, queue: queue, scrobble: scrobble)
        youtubeMatches = YouTubeMatchManager(db: store.db, deferred: deferred, missing: missing, tracks: store.tracks, clock: clock)
        reporter = PlaybackReporter(db: store.db, tracks: store.tracks, scrobbler: scrobble, youtube: youtube,
                                    youtubeAuth: youtubeAuth, settings: kv, clock: clock, changes: changes)
        let pl = playlists
        reporter.artHook.set { await pl.artOnPlay(videoId: $0) }
        artwork = ArtworkResolver(settings: kv, secrets: secrets,
                                  service: ArtworkService.standard(settings: kv, db: store.db, http: http, artworkHTTP: artworkHTTP, clock: clock, plex: plex, lastfm: lastfm, changes: changes))
        lyrics = LyricsService(db: store.db, http: http, youtube: youtube, clock: clock)
    }
}
