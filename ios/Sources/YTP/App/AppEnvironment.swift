#if os(iOS)
import Foundation
import YTPCore
import YTPYouTube
import YTPData
import YTPPlayback

/// Composition root: builds the whole object graph once, in dependency order
/// DataStore → YouTubeStack → AudioCacheStore → DataServices → FolderAccessManager → PlayerEngine.
/// Agents fill in the concrete classes; the wiring here only changes through the architect.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let paths: AppPaths
    let changes = ChangeBroadcaster()
    let secrets: any SecretStore
    let http: any HTTPTransport
    let store: DataStore
    let youtube: YouTubeStack
    let audioCache: AudioCacheStore
    let data: DataServices
    let folder: FolderAccessManager
    let player: PlayerEngine
    let downloads: OfflineDownloadManager
    let model: AppModel
    /// Server sync (docs/SYNC.md): reachability, two-way sync, credentials, cache sync.
    let sync: SyncService
    let syncNetwork = SyncNetwork()

    private var started = false

    private init() {
        let paths = AppPaths.standard()
        self.paths = paths
        let secrets = KeychainSecretStore()
        self.secrets = secrets
        let http = URLSessionTransport()
        self.http = http
        let artworkHTTP = URLSessionTransport()
        let clock = SystemClock()
        let random = SystemRandom()
        let model = AppModel()
        self.model = model
        let notifier = ToastRelay(model: model)

        let store: DataStore
        do {
            store = try DataStore(url: paths.database, clock: clock)
        } catch {
            Log.warn("database open failed, using an in-memory store: \(error)")
            store = try! DataStore(url: nil, clock: clock)   // in-memory open cannot fail short of OOM
        }
        self.store = store

        youtube = YouTubeStack(http: http, settings: store.settings, secrets: secrets, cache: store.responseCache,
                               clock: clock, random: random, changes: changes, notifier: notifier)
        audioCache = AudioCacheStore(directory: paths.audioCache, legacyDirectory: paths.legacyAudioCache, settings: store.settings, clock: clock)
        data = DataServices(store: store, youtube: youtube.api, youtubeAuth: youtube.auth, audioCache: audioCache,
                            http: http, artworkHTTP: artworkHTTP, secrets: secrets, clock: clock, random: random, changes: changes, notifier: notifier)
        data.artwork.setFolderArtDirectory(paths.folderArt)
        data.artwork.setCustomArtDirectory(paths.customArt)
        folder = FolderAccessManager(index: data.folder, settings: store.settings, artDirectory: paths.folderArt, changes: changes,
                                   documents: paths.documents)
        let resolver = PlaybackSourceResolver(planner: data.planner, libraries: data.librarySources, folder: folder,
                                              cache: audioCache,
                                              // Every stream resolve, whichever resolver answers it, goes through the
                                              // YouTube governor and its resolve cache (docs/YOUTUBE-BUDGET.md).
                                              youtube: youtube.governed(YtDlpComposition.streams(youtube, settings: store.settings)),
                                              deferred: data.deferred,
                                              missing: data.missing)
        player = PlayerEngine(queue: data.queue, resolver: resolver, reporter: data.reporter, settings: data.settings,
                              library: data.library, cache: audioCache, notifier: notifier, changes: changes)
        downloads = OfflineDownloadManager(cache: audioCache, pinned: data.pinnedDownloads, resolver: resolver,
                                           settings: data.settings, tracks: store.tracks, notifier: notifier, changes: changes)
        let inbox = paths.syncInbox
        BackgroundCacheTransfer.shared.configure(inbox: inbox)
        sync = SyncService(store: store, settings: store.settings, secrets: secrets, http: http, clock: clock, random: random,
                           changes: changes, cache: audioCache, transfer: BackgroundCacheTransfer.shared, network: syncNetwork,
                           inboxDirectory: inbox, baseDirectory: paths.base)
    }

    /// Launch sequence (spec-ui 1.8): restore queue paused, profile, liked ids, status; catch-up jobs.
    func start() {
        guard !started else { return }
        started = true
        // Test hook for scripts/mac-sim-run.sh (`--crossfade N`): `simctl launch ... -ytpCrossfade 4` sets the
        // crossfade before the player starts. Inert unless the launch argument is passed.
        if let n = UserDefaults.standard.string(forKey: "ytpCrossfade").flatMap(Int.init) {
            var d = data.settings.devicePrefs()
            d.crossfadeSeconds = n
            _ = data.settings.update(d)
        }
        player.start()
        downloads.start()
        model.attach(environment: self)
        RemoteConnectService.shared.start()
        WatchBridge.shared.activate(player: player, model: model)
        let sync = self.sync
        syncNetwork.start { Task { await sync.trigger(.network) } }
        Task { await sync.start() }
        // Defer non-urgent launch housekeeping so cold-start playback never queues behind cache purge or DB writes.
        let imports = data.imports
        let cache = audioCache
        let reporter = data.reporter
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(5))
            await imports.failInterruptedJobs()
            await cache.purge()
            await reporter.retryPending()
        }
    }
}

/// Bridges non-UI toasts to the main-actor `AppModel`.
struct ToastRelay: UserNotifying {
    let model: AppModel
    func toast(_ message: String) {
        Task { @MainActor in model.showToast(message) }
    }
}
#endif
