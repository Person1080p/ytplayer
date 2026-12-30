#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
import YTPData
import YTPPlayback
import YTPWidgetShared

/// The app's player: AVQueuePlayer (gapless, preloads the next item) or two AVPlayers when crossfade is on,
/// the caching resource loader, the audio session, Now Playing and remote commands, all driven by
/// `PlayerStateMachine` (spec-playback 1). Queue mutations go through `QueueService`; the engine follows `.queue`.
@MainActor
@Observable
final class PlayerEngine: PlayerControlling {
    private(set) var snapshot = PlayerSnapshot()
    private(set) var queue = Queue()
    /// Heart state of the current track (lock screen / CarPlay like button).
    private(set) var currentLiked = false

    @ObservationIgnored let queueService: any QueueService
    @ObservationIgnored let resolver: PlaybackSourceResolver
    @ObservationIgnored let reporter: any PlaybackReporting
    @ObservationIgnored let settings: any SettingsService
    @ObservationIgnored let library: any LibraryService
    @ObservationIgnored let cache: AudioCacheStore
    @ObservationIgnored let notifier: any UserNotifying
    @ObservationIgnored let changes: ChangeBroadcaster

    @ObservationIgnored private var machine = PlayerStateMachine()
    @ObservationIgnored private var quality = QualityController()
    @ObservationIgnored private var kv: (any KeyValueStore)?
    @ObservationIgnored private let factory: ItemFactory
    @ObservationIgnored private var queueBackend = QueuePlayerBackend()
    @ObservationIgnored private var crossfadeBackend: CrossfadeBackend?
    /// Google Cast (the output picker starts a session; the player then plays on the receiver, see `castFlow`).
    @ObservationIgnored let cast = CastController()
    /// Live real-time EQ, loudness normalization, mono & stereo balance DSP settings.
    @ObservationIgnored let dspBox = LiveAudioDSPBox()
    /// Sleep timer (countdown or end of current track) with smooth fade-out.
    let sleepTimer = SleepTimerController()
    /// Audio / Video toggle controller for YouTube tracks.
    let videoSwitch = VideoSwitchController()
    @ObservationIgnored private var currentInterface: NetworkInterface = .unknown
    /// The backend while casting (`CastBackend`), created at the first hand-off.
    @ObservationIgnored private var castBackend: CastBackend?
    @ObservationIgnored private var backend: any PlaybackBackend
    @ObservationIgnored private let session = AudioSessionController()
    @ObservationIgnored private let nowPlaying = NowPlayingCenter()
    @ObservationIgnored private let remote = RemoteCommands()
    @ObservationIgnored private let network = NetworkMonitor()
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
    @ObservationIgnored private var radioTask: Task<Void, Never>?
    @ObservationIgnored private var fallbackTask: Task<Void, Never>?
    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var purgeTimer: Timer?
    @ObservationIgnored private var lifecycle: [NSObjectProtocol] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var crossfadeSetting = 0
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var online = true
    /// Keeps the app running in the background while playback is wanted but no audio flows (see `publish`).
    @ObservationIgnored private let transitionTask = PlaybackBackgroundTask()
    /// Queue index changes on their way through `QueueService` (the song that ended is silent meanwhile).
    @ObservationIgnored private var indexHops = 0
    @ObservationIgnored private var currentItem: PreparedItem?
    @ObservationIgnored private var preloadedVideoId: String?
    @ObservationIgnored private var likedFor: String?
    /// Generation of the load whose source is still resolving (its item isn't in the backend yet).
    @ObservationIgnored private var resolvingGeneration: Int?
    /// A seek made while the item was still resolving: the load starts there.
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var restoredPosition = false
    @ObservationIgnored private var lastPositionSave = Date.distantPast
    /// The saved queue has been restored (a remote play that arrives before, on a cold background launch, waits).
    @ObservationIgnored private var queueRestored = false
    @ObservationIgnored private var playWhenRestored = false
    @ObservationIgnored private var loggedIntent = false

    init(queue: any QueueService, resolver: PlaybackSourceResolver, reporter: any PlaybackReporting,
         settings: any SettingsService, library: any LibraryService, cache: AudioCacheStore,
         notifier: any UserNotifying, changes: ChangeBroadcaster) {
        self.queueService = queue
        self.resolver = resolver
        self.reporter = reporter
        self.settings = settings
        self.library = library
        self.cache = cache
        self.notifier = notifier
        self.changes = changes
        self.factory = ItemFactory(cache: cache, resolver: resolver)
        self.backend = queueBackend
    }

    /// Restores the saved queue (paused, never autoplays) and starts following queue changes.
    func start() {
        guard !started else { return }
        started = true
        // AppEnvironment is fully built by now (start() runs after its init).
        let env = AppEnvironment.shared
        kv = env.store.settings
        let diag = PlaybackDiagnostics.shared
        diag.attach(file: env.paths.base.appendingPathComponent("playback-diagnostics.log"))
        for key in SecretKey.all { diag.addSecret(env.secrets.secret(key)) }
        diag.setAppState(PlaybackTrace.appState == "fg" ? "fg" : "bg")
        diag.record("app", "player started · app state \(PlaybackTrace.appState)")
        MetricKitReporter.shared.start()
        let artwork = env.data.artwork
        nowPlaying.artworkURL = { thumb in await artwork.url(for: thumb) }
        cast.artworkURL = { thumb in await artwork.url(for: thumb) }
        cast.playIntent = { [weak self] in self?.machine.snapshot.playing ?? false }
        cast.onFlow = { [weak self] action in self?.castFlow(action) }
        nowPlaying.cachedArtworkURL = { track in
            guard let cover = artwork.cachedCover(for: track) else { return nil }
            return await artwork.url(for: cover)
        }
        nowPlaying.betterArtworkURL = { track in
            guard let cover = await artwork.betterCover(for: track, priority: .high) else { return nil }
            return await artwork.url(for: cover)
        }
        nowPlaying.prefetchArtwork = { track in artwork.prefetchCover(track) }
        artwork.setFolderArtDirectory(env.paths.folderArt)
        artwork.setCustomArtDirectory(env.paths.customArt)
        let folder = env.folder
        Task.detached(priority: .userInitiated) { folder.restoreAtLaunch() }
        // Warm embedded Python + yt-dlp after launch settles so the first YouTube song doesn't pay a 3–4 s import stall.
        if YtDlpEngine.isBundled {
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(3))
                _ = try? await YtDlpEngine.shared.ensureReady()
            }
        }

        let device = settings.devicePrefs()
        crossfadeSetting = device.crossfadeSeconds
        machine.fallbackToCacheOnFailure = device.fallbackToCacheOnFailure
        dspBox.update(device: device)
        let effPref = QualityController.effectivePref(for: device, interface: currentInterface)
        quality = QualityController.restore(pref: effPref, saved: kv?.string(SettingsKey.deviceSpeedEstimate),
                                            now: Date(), interface: currentInterface)
        perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
        machine.setCrossfade(Double(crossfadeSetting))
        backend.setPlaybackRate(device.playbackSpeed)
        sleepTimer.onFadeVolume = { [weak self] vol in self?.backend.setVolume(vol) }
        sleepTimer.onExpire = { [weak self] in
            guard let self else { return }
            self.pause(from: "sleep-timer")
            self.backend.setVolume(1.0)
            self.notifier.toast("Sleep timer paused playback")
        }

        factory.onSpeed = { [weak self] kbps in
            Task { @MainActor in self?.reportSpeed(kbps) }
        }
        wire(queueBackend)
        let changes = self.changes
        Task { await cache.setOnChange { changes.publish(.audioCache) } }

        session.configure()
        session.onActivationError = { [weak self] message in self?.trace("session", "activate failed: \(message)", outcome: "error") }
        // The machine remembers the play intent at the start of an interruption (the system's own pause of the
        // player may reach us first; it is a halt, not a pause, so the intent is still there).
        session.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            self.perform(self.machine.interruptionBegan())
            self.savePosition(force: true)
        }
        session.onInterruptionEnded = { [weak self] shouldResume in
            guard let self else { return }
            self.perform(self.machine.interruptionEnded(shouldResume: shouldResume, now: Date()))
        }
        // Headphones out pause the phone's audio; a Cast receiver plays on.
        session.onOldDeviceUnavailable = { [weak self] in
            guard let self, !self.cast.isCasting else { return }
            self.pause()
        }
        session.onMediaServicesReset = { [weak self] in self?.mediaServicesReset() }

        // Remote commands are registered here, synchronously from `application(_:didFinishLaunchingWithOptions:)`
        // (AppDelegate → AppEnvironment.start → start), before any UI, and stay for the app's lifetime: a cold launch
        // that iOS makes for a headphone / car play press finds its handler.
        remote.install(.init(
            play: { [weak self] in self?.play(from: "remote") },
            pause: { [weak self] in self?.pause(from: "remote") },
            toggle: { [weak self] in self?.toggle(from: "remote") },
            next: { [weak self] in self?.remoteNext() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] t in self?.seek(to: t) },
            like: { [weak self] liked in self?.setLiked(liked) },
            repeatMode: { [weak self] mode in self?.setRepeat(mode) },
            shuffle: { [weak self] in self?.shuffleUpcoming() }
        ))
        network.start { [weak self] status in self?.networkChanged(status) }

        let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(tick, forMode: .common)
        tickTimer = tick
        let purge = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let cache = self.cache
                Task { await cache.purge() }
            }
        }
        RunLoop.main.add(purge, forMode: .common)
        purgeTimer = purge

        let nc = NotificationCenter.default
        lifecycle.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                PlaybackDiagnostics.shared.setAppState("bg")
                self?.trace("app", "entered background · \(self?.stateLine ?? "")")
                self?.setForeground(false)
                self?.savePosition(force: true)
                PlaybackDiagnostics.shared.flush()
            }
        })
        lifecycle.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                PlaybackDiagnostics.shared.setAppState("fg")
                self?.trace("app", "entering foreground · \(self?.stateLine ?? "")")
                self?.setForeground(true)
            }
        })
        lifecycle.append(nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                PlaybackDiagnostics.shared.record("app", "\(PlaybackDiagnostics.cleanStopPrefix): app will terminate", important: true)
            }
        })
        lifecycle.append(nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PlaybackTrace.record("app", "device locking (protected data becomes unavailable)") }
        })
        lifecycle.append(nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PlaybackTrace.record("app", "device unlocked (protected data available)") }
        })

        listener?.cancel()
        let stream = changes.changes()
        listener = Task { [weak self] in
            if let q = await self?.queueService.current() {
                self?.apply(q)
                self?.restoreSavedPosition()
            }
            // The restored song is published to Now Playing (paused) right away by `apply`; a play command that
            // came before the queue was back (cold launch from the lock screen / headphones) starts it now.
            self?.queueRestored = true
            if self?.playWhenRestored == true {
                self?.playWhenRestored = false
                self?.play(from: "remote (queued at launch)")
            }
            for await change in stream {
                guard let self else { return }
                switch change {
                case .queue(let q): self.apply(q)
                case .devicePrefs(let p): self.devicePrefsChanged(p)
                case .prefs: Task { await self.cache.purge() }
                case .liked: self.refreshLiked(force: true)
                case .artwork(let videoId):
                    if self.queue.current?.track.videoId == videoId {
                        self.nowPlaying.invalidateArtwork()
                        self.syncNowPlaying(force: true)
                    }
                default: break
                }
            }
        }
    }

    // MARK: PlayerControlling

    func play() { play(from: "app") }

    func pause() { pause(from: "app") }

    func toggle() { toggle(from: "app") }

    /// A user play from anywhere. From every state it ends in a play or a load: a wedged, failed or empty player is
    /// rebuilt for the current item at the last known spot (`PlayerStateMachine.userPlay`).
    func play(from origin: String) {
        guard queueRestored else {
            playWhenRestored = true
            trace("play", "\(origin): queue not restored yet; plays once it is")
            return
        }
        session.activate()
        trace("play", "\(origin) · \(stateLine)")
        perform(machine.userPlay(now: Date(), backendUsable: backendUsable))
    }

    /// What the "Play YTP Music" Shortcuts action did (`PlayYTPIntent`).
    enum IntentPlayOutcome: Sendable { case resumed, shuffledLibrary, nothingToPlay }

    func waitForQueueRestored() async {
        for _ in 0..<50 where !queueRestored { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// The "Play YTP Music" action (a car / Bluetooth Shortcuts automation, Siri). It may run on a cold background
    /// launch: it waits for the saved queue, then resumes it (already playing: nothing to do); with an empty queue it
    /// shuffles the library's playable songs.
    func playFromIntent() async -> IntentPlayOutcome {
        await waitForQueueRestored()
        trace("intent", "Play YTP Music · queue \(queue.items.count) · \(stateLine)")
        if queue.current != nil {
            if !machine.snapshot.playing { play(from: "shortcut") }
            return .resumed
        }
        let entries = (try? await library.liked(LikedFilter())) ?? []
        let tracks = entries.compactMap { e -> Track? in
            e.status == .unmatched || e.status == .error ? nil : e.track
        }
        guard !tracks.isEmpty else {
            trace("intent", "nothing to play: empty queue and library", outcome: "error")
            return .nothingToPlay
        }
        await play(tracks: tracks.shuffled(), startingAt: 0)
        return .shuffledLibrary
    }

    /// Widget / Control Center toggle: resumes or pauses the current queue, or shuffles the library if empty.
    func toggleFromWidget() async -> Bool {
        await waitForQueueRestored()
        if queue.current == nil {
            let outcome = await playFromIntent()
            return outcome != .nothingToPlay
        }
        toggle(from: "widget")
        return machine.snapshot.playing
    }

    /// Control Center explicit playing-state setter (`SetPlayingYTPIntent`).
    func setPlayingFromWidget(_ wantPlaying: Bool) async -> Bool {
        await waitForQueueRestored()
        if wantPlaying {
            if queue.current == nil {
                let outcome = await playFromIntent()
                return outcome != .nothingToPlay
            }
            if !machine.snapshot.playing { play(from: "control") }
            return true
        } else {
            if machine.snapshot.playing { pause(from: "control") }
            return false
        }
    }

    /// Widget / Control Center next button.
    func nextFromWidget() async {
        await waitForQueueRestored()
        guard !queue.items.isEmpty else { return }
        session.activate()
        remoteNext()
    }

    /// Widget / Control Center previous button.
    func previousFromWidget() async {
        await waitForQueueRestored()
        guard !queue.items.isEmpty else { return }
        previous()
    }

    /// Unified track search for Siri / AppIntents voice queries (e.g. "Oblivion by Grimes").
    /// Searches local library, music folder / Plex / Jellyfin, play history, and YouTube Music, then ranks
    /// candidates with `VoiceSearchParser`.
    func voiceSearchTracks(query rawQuery: String, explicitArtist: String? = nil, limit: Int = 8) async -> (parsed: VoiceSearchQuery, tracks: [Track]) {
        await waitForQueueRestored()
        let parsed = VoiceSearchParser.parse(rawQuery, explicitArtist: explicitArtist)
        guard !parsed.searchQuery.isEmpty else { return (parsed, []) }

        let env = AppEnvironment.shared
        var byID: [String: Track] = [:]
        var libraryIDs = Set<String>()
        var orderedIDs: [String] = []

        func add(_ track: Track, inLibrary: Bool) {
            if inLibrary { libraryIDs.insert(track.videoId) }
            if byID[track.videoId] == nil {
                byID[track.videoId] = track
                orderedIDs.append(track.videoId)
            }
        }

        // 1. Local liked library (instant SQLite). Query both the full cleaned phrase and title/artist hints so
        //    "Oblivion by Grimes" matches even if the SQL filter expects substring matches on title or artist.
        let localQueries = Array(Set([parsed.searchQuery, parsed.titleHint, parsed.artistHint].compactMap { q -> String? in
            guard let q, !q.isEmpty else { return nil }
            return q
        }))
        for q in localQueries {
            if let liked = try? await library.liked(LikedFilter(query: q)) {
                for entry in liked where entry.status != .unmatched && entry.status != .error {
                    if let track = entry.track { add(track, inLibrary: true) }
                }
            }
        }

        // 2. Local folder / Plex / Jellyfin libraries (fast local/LAN index).
        let hubMatches = await env.data.hub.searchLibrary(parsed.searchQuery, limit: max(limit, 12))
        for track in hubMatches { add(track, inLibrary: true) }

        // 3. Recent listening history (fast SQLite).
        if let history = try? await env.data.history.history() {
            for item in history.prefix(80) {
                let cand = VoiceSearchCandidate(id: item.track.videoId, title: item.track.title, artist: item.track.artist, inLibrary: true)
                if VoiceSearchParser.score(candidate: cand, for: parsed) >= 0.45 {
                    add(item.track, inLibrary: true)
                }
            }
        }

        // 4. YouTube Music catalog search when enabled (returns canonical official songs even for tracks not in library).
        if let ytTracks = try? await env.data.music.searchSongs(parsed.searchQuery, limit: max(limit, 12)) {
            for track in ytTracks { add(track, inLibrary: false) }
        }

        let candidates = orderedIDs.compactMap { id -> VoiceSearchCandidate? in
            guard let t = byID[id] else { return nil }
            return VoiceSearchCandidate(id: id, title: t.title, artist: t.artist, inLibrary: libraryIDs.contains(id))
        }
        let ranked = VoiceSearchParser.rankCandidates(candidates, for: parsed)
            .prefix(max(1, limit))
            .compactMap { byID[$0.id] }
        return (parsed, Array(ranked))
    }

    /// Suggested songs surfaced to Siri and Shortcuts before the user speaks or types a search query.
    func suggestedVoiceTracks(limit: Int = 12) async -> [Track] {
        await waitForQueueRestored()
        let env = AppEnvironment.shared
        var seen = Set<String>()
        var out: [Track] = []
        func append(_ track: Track) {
            guard out.count < limit, seen.insert(track.videoId).inserted else { return }
            out.append(track)
        }
        if let current = queue.current?.track { append(current) }
        if let history = try? await env.data.history.history() {
            for entry in history.prefix(limit) { append(entry.track) }
        }
        if out.count < limit, let liked = try? await library.liked(LikedFilter()) {
            for entry in liked where entry.status != .unmatched && entry.status != .error {
                if let track = entry.track { append(track) }
                if out.count >= limit { break }
            }
        }
        return out
    }

    /// Plays the best match for a voice search query (e.g. "Oblivion by Grimes") immediately in the background.
    func playFromVoiceSearch(query rawQuery: String, artist: String? = nil) async -> (played: Track, artistMix: Bool)? {
        let (parsed, tracks) = await voiceSearchTracks(query: rawQuery, explicitArtist: artist, limit: 15)
        trace("intent", "voice search \"\(parsed.searchQuery)\" -> \(tracks.count) match(es)")
        guard let best = tracks.first else {
            trace("intent", "voice search found no matches for \"\(rawQuery)\"", outcome: "error")
            return nil
        }
        if parsed.artistOnly, tracks.count > 1 {
            await play(tracks: tracks, startingAt: 0)
            return (best, true)
        }
        await playRadio(from: best)
        return (best, false)
    }

    /// Plays a specific `YTPSongEntity` resolved by Siri / Shortcuts.
    func playFromVoiceEntity(videoId: String, fallbackTitle: String, fallbackArtist: String) async -> Track {
        await waitForQueueRestored()
        let env = AppEnvironment.shared
        let track: Track
        if let cached = env.store.tracks.track(videoId) {
            track = cached
        } else if let fetched = try? await env.data.music.track(videoId: videoId) {
            track = fetched
        } else {
            track = Track(videoId: videoId, title: fallbackTitle, artist: fallbackArtist)
        }
        trace("intent", "Play Song \"\(track.title)\" · \(track.artist) (\(track.videoId))")
        await playRadio(from: track)
        return track
    }

    func pause(from origin: String) {
        fallbackTask?.cancel()
        fallbackTask = nil
        playWhenRestored = false
        trace("pause", "\(origin) · \(stateLine)")
        perform(machine.userPause())
        savePosition(force: true)
    }

    /// Play/pause (wired headphones send togglePlayPause). A player that shows playing but is wedged plays (rebuilds).
    func toggle(from origin: String) {
        guard queueRestored else {
            playWhenRestored.toggle()
            trace("toggle", "\(origin): queue not restored yet")
            return
        }
        let wasPlaying = machine.snapshot.playing
        let actions = machine.userToggle(now: Date(), backendUsable: backendUsable)
        if machine.snapshot.playing || !wasPlaying { session.activate() }
        trace("toggle", "\(origin) · was \(wasPlaying ? "playing" : "paused") · \(stateLine)")
        perform(actions)
        if !machine.snapshot.playing { savePosition(force: true) }
    }

    /// The backend holds the current item in a state that can play (or the item is still being resolved).
    private var backendUsable: Bool {
        resolvingGeneration == machine.generation || backend.isUsable(generation: machine.generation)
    }

    private var stateLine: String {
        let s = machine.snapshot
        return "\(s.phase.rawValue)\(s.playing ? "+intent" : "") \(s.currentUID ?? "-") @\(Int(s.position)) s src \(s.source?.rawValue ?? "-") gen \(machine.generation)"
    }

    /// One line in the in-app request/debug log (Settings → request log, kind "player"), so a stop can be reported.
    private func trace(_ what: String, _ detail: String, outcome: String = "ok") {
        let entry = YtLogEntry(ts: Int(Date().timeIntervalSince1970), kind: "player", endpoint: what, detail: detail,
                               origin: "player", outcome: outcome)
        AppEnvironment.shared.youtube.requestLog.record(entry)
        PlaybackDiagnostics.shared.record(outcome == "ok" ? what : "\(what) [\(outcome)]", detail)
        Log.info("player/\(what) \(detail)")
    }

    func next() { perform(machine.userNext(toastAtEnd: true, now: Date())) }

    /// Lock screen / CarPlay next: no "End of queue" toast.
    func remoteNext() { perform(machine.userNext(toastAtEnd: false, now: Date())) }

    func previous() {
        session.activate()
        perform(machine.userPrevious(now: Date()))
    }

    func seek(to seconds: Double) {
        perform(machine.userSeek(to: seconds, now: Date()))
        syncNowPlaying(force: true)
    }

    func play(tracks: [Track], startingAt index: Int) async {
        await replaceQueueAndPlay(tracks, startingAt: index, isFallback: false)
    }

    private func replaceQueueAndPlay(_ tracks: [Track], startingAt index: Int, isFallback: Bool) async {
        guard !tracks.isEmpty else { return }
        if !isFallback {
            fallbackTask?.cancel()
            fallbackTask = nil
        }
        radioTask?.cancel()
        radioTask = nil
        session.activate()
        let q = await queueService.replace(tracks, index: max(0, min(index, tracks.count - 1)))
        apply(q, play: true)
        machine.markLocalFallbackActive(isFallback)
    }

    /// Collects all locally available tracks from the unified on-device cache and local folder,
    /// shuffles them, and starts playback immediately. Returns the number of playable tracks found.
    @discardableResult
    func playLocalCacheShuffle(reasonToast: String? = nil, isFallback: Bool = false) async -> Int {
        let env = AppEnvironment.shared
        let fm = FileManager.default
        var tracks: [Track] = []
        var seenVideoIDs = Set<String>()

        // 1. Unified on-device cache (root + Synced/ + explicit downloads).
        let cachedEntries = await cache.allCachedEntries()
        for (videoId, url) in cachedEntries {
            guard fm.fileExists(atPath: url.path) else { continue }
            guard seenVideoIDs.insert(videoId).inserted else { continue }
            let track = env.store.tracks.track(videoId)
                ?? CacheNaming.parseTrack(fileName: url.lastPathComponent, videoId: videoId)
            tracks.append(track)
        }

        // 2. Local music folder rows, deduplicated against already-included cache YouTube IDs.
        let folderRows = env.data.folder.rows().filter(\.playable)
        let root = await env.folder.rootURL()
        for row in folderRows {
            let fileName = (row.path as NSString).lastPathComponent
            if let ytId = CacheNaming.youtubeVideoId(fileName: fileName), seenVideoIDs.contains(ytId) {
                continue
            }
            if let root, !fm.fileExists(atPath: root.appendingPathComponent(row.path).path) {
                continue
            }
            guard seenVideoIDs.insert(row.id).inserted else { continue }
            tracks.append(Track(
                videoId: row.id,
                title: row.title,
                artist: row.artist,
                album: row.album,
                duration: row.duration,
                thumbnail: row.cover == nil ? nil : "ytp-folder://" + row.id
            ))
        }

        if isFallback && Task.isCancelled { return 0 }

        guard !tracks.isEmpty else {
            if !isFallback {
                notifier.toast("No local or cached songs on this device yet")
            }
            return 0
        }

        let shuffled = tracks.shuffled()
        session.activate()
        machine.markLocalFallbackActive(isFallback)
        await replaceQueueAndPlay(shuffled, startingAt: 0, isFallback: isFallback)
        notifier.toast(reasonToast ?? "Shuffling \(shuffled.count) local song\(shuffled.count == 1 ? "" : "s")")
        return shuffled.count
    }

    /// Song radio. On the song that is playing (Now Playing / CarPlay radio button, or a menu on the current row) the
    /// song keeps playing untouched (same queue item: no reload, seek, pause or Now Playing reset) and only up next is
    /// replaced; on another song that song starts playing at once (never waiting for the YouTube radio API before
    /// audio begins), and the radio up-next list fills in asynchronously once it arrives.
    func playRadio(from track: Track) async {
        fallbackTask?.cancel()
        fallbackTask = nil
        radioTask?.cancel()
        radioTask = nil
        let onCurrent = queue.current?.track.videoId == track.videoId
        trace("radio", "\(track.videoId)\(onCurrent ? " (current song, keeps playing)" : " (playing immediately, radio in background)")")
        if onCurrent {
            machine.markLocalFallbackActive(false)
            do {
                let q = try await queueService.startRadio(from: track)
                apply(q)
            } catch {
                let e = YTPError.wrap(error)
                guard e != .cancelled else { return }
                trace("radio", "\(track.videoId) failed: \(e.message)", outcome: "error")
                notifier.toast(e.isOffline ? "Couldn't start the radio while offline" : "Couldn't start the radio right now")
            }
            return
        }
        // Play the tapped song immediately (instant for local folder / cache), then fetch radio up-next in parallel.
        await play(tracks: [track], startingAt: 0)
        let queueService = self.queueService
        radioTask = Task { [weak self] in
            do {
                let q = try await queueService.startRadio(from: track)
                guard let self, !Task.isCancelled, self.queue.current?.track.videoId == track.videoId else { return }
                self.apply(q)
            } catch {
                guard let self, !Task.isCancelled else { return }
                let e = YTPError.wrap(error)
                guard e != .cancelled else { return }
                self.trace("radio", "\(track.videoId) up-next failed: \(e.message)", outcome: "error")
            }
        }
    }

    func enqueue(_ tracks: [Track], at: InsertAt) async {
        guard !tracks.isEmpty else { return }
        let wasEmpty = queue.items.isEmpty
        if at == .now {
            fallbackTask?.cancel()
            fallbackTask = nil
            machine.markLocalFallbackActive(false)
        }
        if at == .now || wasEmpty { session.activate() }
        let q = await queueService.add(tracks, at: at)
        apply(q, play: at == .now)
        // Same copy as the web player's `enqueue`.
        if at == .next { notifier.toast(tracks.count > 1 ? "\(tracks.count) tracks will play next" : "Playing next") }
        if at == .end && !wasEmpty { notifier.toast(tracks.count > 1 ? "Added \(tracks.count) tracks to queue" : "Added to queue") }
    }

    func jump(toIndex index: Int) async {
        fallbackTask?.cancel()
        fallbackTask = nil
        radioTask?.cancel()
        radioTask = nil
        machine.markLocalFallbackActive(false)
        session.activate()
        do {
            let q = try await queueService.setIndex(index)
            apply(q, play: true)
        } catch {
            notifier.toast(YTPError.wrap(error).message)
        }
    }

    func reloadSource(videoId: String) async {
        resolver.clearUnreachable()
        await resolver.invalidate(videoId: videoId)
        perform(machine.reloadSource(videoId: videoId, now: Date()))
    }

    // MARK: extra controls (remote commands, CarPlay)

    func setRepeat(_ mode: RepeatMode) {
        Task { apply(await queueService.setRepeat(mode)) }
    }

    func cycleRepeat() {
        let next: RepeatMode = queue.repeatMode == .off ? .all : queue.repeatMode == .all ? .one : .off
        setRepeat(next)
    }

    func shuffleUpcoming() {
        Task { apply(await queueService.shuffleUpcoming()) }
    }

    func setLiked(_ liked: Bool) {
        guard let track = queue.current?.track else { return }
        currentLiked = liked
        refreshRemote()
        Task {
            do {
                let state = try await library.setLiked(track, liked: liked)
                currentLiked = state.liked
                notifier.toast(state.inLibrary ? "Added to your library" : "Removed from your library")
            } catch {
                currentLiked = !liked
                notifier.toast(YTPError.wrap(error).message)
            }
            refreshRemote()
        }
    }

    // MARK: queue

    private func apply(_ q: Queue, play: Bool = false) {
        let newer = q.version > queue.version || q.profile != queue.profile || (queue.items.isEmpty && !q.items.isEmpty)
        guard newer || play else { return }
        if newer { queue = q }
        perform(machine.queueChanged(newer ? q : queue, play: play, now: Date()))
    }

    // MARK: actions

    private func perform(_ actions: [PlayerAction]) {
        for a in actions {
            switch a {
            case .load(let req):
                let kind = req.rebuild ? "rebuild" : req.recovery > 0 ? "recovery \(req.recovery)" : "load"
                trace(kind, "\(req.track.videoId) uid \(req.uid) gen \(req.generation) at \(Int(req.startAt)) s"
                      + (req.autoplay ? " playing" : " paused") + (req.skipLocal ? " skip-folder" : "") + (req.skipCache ? " skip-cache" : "")
                      + (req.skipSources.isEmpty ? "" : " skip-" + req.skipSources.map(\.rawValue).sorted().joined(separator: ",")))
                load(req)
            case .log(let line): trace("recover", line, outcome: "recover")
            case .play:
                session.activate()
                backend.play()
            case .pause: backend.pause()
            case .seek(let t):
                // The item is still being resolved: the load starts at the new spot instead.
                if resolvingGeneration == machine.generation { pendingSeek = t } else { backend.seek(to: t) }
            case .restartCurrent: backend.restartCurrent()
            case .stopAudio:
                loadTask?.cancel()
                preloadTask?.cancel()
                backend.stop()
                currentItem = nil
                preloadedVideoId = nil
                updateProtected()
            case .setIndex(let i):
                indexHops += 1
                Task {
                    defer {
                        indexHops -= 1
                        publish()
                    }
                    do {
                        apply(try await queueService.setIndex(i))
                    } catch {
                        // The queue changed under us: follow the real one, and an advance is worked out again on it.
                        trace("advance", "index \(i) failed: \(YTPError.wrap(error).message)", outcome: "error")
                        apply(await queueService.current())
                        perform(machine.indexChangeFailed(now: Date()))
                    }
                }
            case .toast(let m): notifier.toast(m)
            case .report(let e):
                let reporter = self.reporter
                Task { await reporter.handle(e) }
            case .preload(let track, let uid, let key):
                trace("preload", "\(track.videoId) uid \(uid) key \(key) · current @\(Int(machine.snapshot.position))/\(Int(machine.snapshot.duration)) s")
                preload(track, uid: uid)
            case .cancelPreload:
                preloadTask?.cancel()
                backend.cancelPreload()
                preloadedVideoId = nil
                updateProtected()
            case .adoptPreloaded(let uid, let generation):
                if let item = backend.adoptPreloaded(uid: uid, generation: generation) {
                    trace("gapless", "now \(uid) gen \(generation): \(PlaybackTrace.describe(item.source)) status \(PlaybackTrace.status(item.item))")
                    currentItem = item
                    preloadedVideoId = nil
                    dspBox.setLoudnessDb(item.loudnessDb)
                    backend.setPlaybackRate(item.source.isLive ? 1.0 : settings.devicePrefs().playbackSpeed)
                    sendSource(item.source, generation: generation)
                    updateProtected()
                }
            case .warm(let track):
                let resolver = self.resolver
                let budget = quality.budget(now: Date())
                Task { _ = try? await Self.playbackRequest { try await resolver.resolve(track, budgetKbps: budget) } }
            case .stalled(let kbps):
                let lower = quality.reportStall(streamKbps: kbps, now: Date())
                qualityChanged()
                if lower { Log.info("stall: new songs get \(quality.budget(now: Date()).map(String.init) ?? "no limit") kbps") }
            case .fallbackToLocalCache:
                trace("fallback", "3 YouTube failures; shuffling local cache")
                fallbackTask?.cancel()
                fallbackTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    let count = await self.playLocalCacheShuffle(reasonToast: "YouTube failed · shuffling local cache", isFallback: true)
                    guard !Task.isCancelled else { return }
                    if count == 0 {
                        self.perform(self.machine.localCacheFallbackEmpty())
                    }
                }
            }
        }
        publish()
    }

    private func publish() {
        if snapshot != machine.snapshot { snapshot = machine.snapshot }
        if snapshot.playing != loggedIntent {
            // The play intent, for the next launch's "previous session ended unexpectedly" check (PlaybackDiagnostics).
            loggedIntent = snapshot.playing
            PlaybackDiagnostics.shared.record(PlaybackDiagnostics.intentKind, "\(snapshot.playing ? "on" : "off") · \(stateLine)")
        }
        // Playback wanted but no audio flowing (loading, buffering, a halt, the queue hop after a song ended): hold a
        // background task so iOS doesn't suspend the app before the next audio starts.
        // Also from `boundaryLead` seconds before the end until the next song really plays: begun while audio still
        // flows, so whatever the boundary needs (a fallback, a cold load, the queue hop) runs before iOS could suspend.
        transitionTask.update(needed: machine.needsBackgroundTime || indexHops > 0)
        syncNowPlaying()
        refreshLiked()
        refreshRemote()
    }

    /// Runs a resolve of the song that is (about to be) playing in the governor's playback lane, whatever task it
    /// was started from: it is never queued behind imports or paced like background work.
    nonisolated static func playbackRequest<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await RequestContext.$priority.withValue(.interactive) {
            try await RequestContext.$origin.withValue("player") { try await body() }
        }
    }

    private func syncNowPlaying(force: Bool = false) {
        nowPlaying.update(track: queue.current?.track, snapshot: snapshot, queue: queue, force: force)
        Task { await WatchBridge.shared.pushNowPlayingIfNeeded(force: force) }
    }

    private func refreshRemote() {
        remote.refresh(queue: queue, snapshot: snapshot, liked: currentLiked)
    }

    private func refreshLiked(force: Bool = false) {
        guard let id = queue.current?.track.videoId else { return }
        guard force || likedFor != id else { return }
        likedFor = id
        let library = self.library
        Task {
            let state = await library.likedState(videoId: id)
            guard queue.current?.track.videoId == id else { return }
            currentLiked = state.liked
            refreshRemote()
        }
    }

    private var budget: Int? { quality.budget(now: Date()) }

    private func load(_ req: LoadRequest) {
        let lastClient = currentItem?.uid == req.uid ? currentItem?.client : nil
        loadTask?.cancel()
        resolvingGeneration = nil
        pendingSeek = nil
        if req.rebuild || backend.isBroken {
            // From scratch: new players, nothing prepared reused (a wedged, halted or dead pipeline).
            rebuildPipeline(reason: req.rebuild ? "requested" : "the player failed")
        }
        let useCrossfade = req.fadeSeconds > 0 && crossfadeSetting > 0 && foreground && !cast.isCasting
        let reusable = req.recovery == 0 && !req.skipLocal && !req.skipCache && !req.rebuild && req.skipSources.isEmpty
        // A backend switch (crossfade is foreground-only) brings the prepared next item along, so a track boundary
        // in the background never waits for a fresh resolve.
        let carried = selectBackend(crossfade: crossfadeSetting > 0 && foreground && !cast.isCasting, carrying: reusable ? req.uid : nil)
        if req.autoplay { session.activate() }
        // The prepared next item (same uid) starts at once.
        if let pre = carried ?? (reusable ? backend.takePreloaded(uid: req.uid) : nil) {
            preloadTask?.cancel()
            sendSource(pre.source, generation: req.generation)
            dspBox.setLoudnessDb(pre.loudnessDb)
            currentItem = pre
            preloadedVideoId = nil
            backend.load(pre, generation: req.generation, autoplay: machine.snapshot.playing, startAt: req.startAt,
                         fadeSeconds: useCrossfade ? req.fadeSeconds : 0)
            backend.setPlaybackRate(pre.source.isLive ? 1.0 : settings.devicePrefs().playbackSpeed)
            updateProtected()
            return
        }
        // Without a crossfade the old song stops now, not when the next one is ready (the web swaps `src` at once).
        if !useCrossfade { backend.pause() }
        resolvingGeneration = req.generation
        let budget = self.budget
        // A recovery doesn't skip the cache: a stream that broke mid-song continues from its now complete cache copy
        // at the same spot (only a cache copy that failed itself is skipped, `skipCache`).
        var skipSources = req.skipSources
        if settings.devicePrefs().offlineMode {
            skipSources.formUnion([.youtube, .plex, .jellyfin])
        }
        var walk = SourceWalkOptions(skipLocal: req.skipLocal, skipCache: req.skipCache, skipSources: skipSources)
        switch req.recovery {
        case 1: walk.resolve = ResolveOptions(startAfter: lastClient, bypassCache: true)
        case 2: walk.resolve = ResolveOptions(startAfter: lastClient, bypassCache: true)
        default: break
        }
        // If the state machine fell back from a silent/failed Plex or Jellyfin item, put that remote library in
        // unreachable cooldown so consecutive songs don't each wait out another timeout.
        for src in req.skipSources where src == .plex || src == .jellyfin {
            resolver.markUnreachable(src)
        }
        let resolver = self.resolver
        let factory = self.factory
        let walkOptions = walk
        // In the background a picked-folder file is copied into the app's storage first (data protection, providers).
        let stage = !foreground
        let loadStarted = Date()
        loadTask = Task { [weak self] in
            var resolved: PlayableSource?
            do {
                if req.recovery > 0, let vid = MediaID.isYouTubeId(req.track.videoId) ? req.track.videoId : nil {
                    await resolver.invalidate(videoId: vid)
                }
                let source = try await Self.playbackRequest { try await resolver.resolve(req.track, budgetKbps: budget, walk: walkOptions) }
                try Task.checkCancellation()
                guard let self, self.machine.generation == req.generation else { return }
                let resolveMs = Int(Date().timeIntervalSince(loadStarted) * 1000)
                self.trace("source", "\(req.track.videoId) gen \(req.generation): \(PlaybackTrace.describe(source)) (\(resolveMs) ms)")
                resolved = source
                self.sendSource(source, generation: req.generation)
                let makeStarted = Date()
                let item = try await factory.make(source, track: req.track, uid: req.uid, budget: budget, downloadFirst: req.recovery >= 2,
                                                  stage: stage)
                guard !Task.isCancelled, self.machine.generation == req.generation else {
                    item.release()
                    return
                }
                let makeMs = Int(Date().timeIntervalSince(makeStarted) * 1000)
                if makeMs >= 50 { self.trace("item", "built \(req.track.videoId) gen \(req.generation) in \(makeMs) ms") }
                let loudnessDb: Double? = {
                    if case .youtube(let resolvedYT) = source { return resolvedYT.loudnessDb }
                    return nil
                }()
                self.dspBox.setLoudnessDb(loudnessDb)
                if !source.isLive, let mix = await AudioMixProcessor.makeAudioMix(for: item.item.asset, settings: self.dspBox) {
                    item.item.audioMix = mix
                }
                self.currentItem = item
                let seek = self.pendingSeek
                self.pendingSeek = nil
                self.resolvingGeneration = nil
                self.backend.load(item, generation: req.generation, autoplay: self.machine.snapshot.playing,
                                  startAt: source.isLive ? 0 : (seek ?? req.startAt), fadeSeconds: useCrossfade ? req.fadeSeconds : 0)
                self.backend.setPlaybackRate(source.isLive ? 1.0 : self.settings.devicePrefs().playbackSpeed)
                self.updateProtected()
                // A start this close to 0 isn't sought by the backend: the pinned seek target is reached already.
                if let s = seek, s <= 0.5 {
                    self.backendEvent(.seekCompleted(generation: req.generation, target: s), from: self.backend)
                }
            } catch {
                guard let self else { return }
                var e = YTPError.wrap(error)
                // Only a load replaced by a newer one is quiet. A `.cancelled` from a transport or a stream while this
                // load is still the wanted one is a failure: dropping it left the machine loading forever.
                if Task.isCancelled || self.machine.generation != req.generation { return }
                if e == .cancelled { e = .unavailable("The song stopped loading") }
                if self.resolvingGeneration == req.generation { self.resolvingGeneration = nil }
                // The item couldn't be built from the source the walk picked (a folder file unreadable while locked):
                // the retry walks on to the next source.
                if let r = resolved { self.machine.sourceFailed(videoId: req.track.videoId, source: r.audioSource) }
                self.trace("load failed", "\(req.track.videoId) gen \(req.generation): \(e.message)", outcome: "error")
                self.backendEvent(.loadFailed(generation: req.generation, error: e), from: self.backend)
            }
        }
    }

    /// Prepares the next song fully ahead of the boundary: the source walk (Plex/Jellyfin lookup and stream URL, the
    /// folder file opened and staged, the YouTube resolve), the `AVPlayerItem`, inserted after the current item so
    /// the queue player advances into it natively, without app code at the boundary. Sources whose copy failed are
    /// skipped; a failure is reported so the song is prepared again from the next source.
    private func preload(_ track: Track, uid: String) {
        preloadTask?.cancel()
        let budget = self.budget
        let resolver = self.resolver
        let factory = self.factory
        var preloadSkip = machine.skippedSources(for: track.videoId)
        if settings.devicePrefs().offlineMode {
            preloadSkip.formUnion([.youtube, .plex, .jellyfin])
        }
        let walk = SourceWalkOptions(skipLocal: machine.skipLocal.contains(track.videoId),
                                     skipSources: preloadSkip)
        preloadTask = Task { [weak self] in
            var resolved: PlayableSource?
            do {
                let source = try await Self.playbackRequest { try await resolver.resolve(track, budgetKbps: budget, walk: walk) }
                try Task.checkCancellation()
                resolved = source
                self?.trace("preload", "\(track.videoId) uid \(uid) resolved: \(PlaybackTrace.describe(source))")
                self?.preloadedVideoId = ItemFactory.protectedVideoId(source)
                self?.updateProtected()
                if case .library(let stream, _) = source, stream.isTranscode {
                    // A transcode session that idles for minutes may be gone by the boundary: its item is made in the
                    // last `transcodeLead` seconds (the lookup above is done already).
                    try await self?.waitForBoundary(within: Self.transcodeLead)
                }
                let item = try await factory.make(source, track: track, uid: uid, budget: budget, downloadFirst: false, stage: true)
                guard let self, !Task.isCancelled, self.machine.preloaded?.uid == uid else {
                    item.release()
                    return
                }
                if !source.isLive {
                    if let mix = await AudioMixProcessor.makeAudioMix(for: item.item.asset, settings: self.dspBox) {
                        item.item.audioMix = mix
                    }
                    item.item.audioTimePitchAlgorithm = .spectral
                }
                guard !Task.isCancelled, self.machine.preloaded?.uid == uid else {
                    item.release()
                    return
                }
                self.backend.preload(item)
            } catch {
                let e = YTPError.wrap(error)
                guard !Task.isCancelled, let self else { return }
                self.trace("preload failed", "\(track.videoId): \(e.message)", outcome: "error")
                if let held = self.backend.preloadedUID, held != uid { self.backend.cancelPreload() }
                if let r = resolved {
                    // The item couldn't be made from that source (an unreadable folder file): prepared again at once
                    // from the next source.
                    self.backendEvent(.preloadFailed(uid: uid, source: r.audioSource, message: e.message), from: self.backend)
                } else {
                    // Tried again shortly (the boundary must not have to start from nothing in the background); a
                    // prepared item for another song is dropped so the queue player can't advance into it.
                    self.machine.preloadFailed(uid: uid, now: Date())
                }
            }
        }
    }

    /// A transcoded next item is created at most this long before the boundary.
    static let transcodeLead: Double = 40

    /// Returns once the current song has at most `seconds` left (or nothing is playing any more).
    private func waitForBoundary(within seconds: Double) async throws {
        while true {
            try Task.checkCancellation()
            let s = machine.snapshot
            if !s.playing || s.duration <= 0 || s.duration - s.position <= seconds { return }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func sendSource(_ source: PlayableSource, generation: Int) {
        backendEvent(.sourceResolved(generation: generation, source: source.audioSource, kbps: source.kbps,
                                     isLive: source.isLive, isLocal: source.isLocal), from: backend)
    }

    private func backendEvent(_ e: BackendEvent, from origin: (any PlaybackBackend)?) {
        guard let origin, origin === backend else { return }
        switch e {
        case .failed(let g, let message):
            trace("item failed", "gen \(g) (current \(machine.generation)): \(message) · \(stateLine)", outcome: "error")
        case .halted(let g) where g == machine.generation:
            trace("halted", "rate 0 without a pause · \(stateLine)")
        case .ended(let g, let advancedTo) where g == machine.generation:
            let left = UIApplication.shared.backgroundTimeRemaining
            trace("ended", "\(machine.snapshot.currentUID ?? "-") → \(advancedTo.map { "gapless \($0)" } ?? "next load") · backend \(backend === queueBackend ? "queue" : "crossfade")"
                  + (foreground ? "" : left < 1e6 ? " · bg time left \(Int(left)) s" : " · bg time unlimited (audio)"))
            if sleepTimer.handleTrackEnded() {
                pause(from: "sleep-timer-eot")
                backend.setVolume(1.0)
                notifier.toast("Sleep timer stopped at end of track")
                return
            }
        case .preloadFailed(let uid, let source, let message):
            trace("preload failed", "\(uid) from \(source?.rawValue ?? "?"): \(message); preparing it from the next source", outcome: "error")
            preloadedVideoId = nil
        case .readyToPlay(let g, let d) where g == machine.generation:
            PlaybackTrace.record("ready", "gen \(g) duration \(d.map { String(Int($0)) } ?? "?") s")
        default: break
        }
        perform(machine.handle(e, now: Date()))
        if case .seekCompleted = e { syncNowPlaying(force: true) }
        if case .readyToPlay = e { syncNowPlaying(force: true) }
    }

    private func tick() {
        perform(machine.tick(now: Date(), position: backend.currentTime))
        if snapshot.playing { savePosition(force: false) }
        if videoSwitch.isVideoMode {
            videoSwitch.sync(videoId: queue.current?.track.videoId, position: snapshot.position,
                             isPlaying: snapshot.playing, playbackRate: settings.devicePrefs().playbackSpeed)
        }
    }

    // MARK: resume position (queue and position persist across launches)

    private var positionKey: String { "player.resume." + queue.profile.rawValue }

    /// Every ~5 s while playing, and on pause / backgrounding.
    private func savePosition(force: Bool) {
        guard let kv, let uid = snapshot.currentUID, !snapshot.isLive else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastPositionSave) >= 5 else { return }
        lastPositionSave = now
        kv.set(positionKey, "\(uid)|\(Int(snapshot.position.rounded(.down)))")
    }

    /// Launch: the restored queue's current item resumes where it was (the first play starts there).
    private func restoreSavedPosition() {
        guard !restoredPosition else { return }
        restoredPosition = true
        guard let saved = kv?.string(positionKey), let bar = saved.lastIndex(of: "|"),
              let seconds = Double(saved[saved.index(after: bar)...]) else { return }
        machine.restorePosition(seconds, uid: String(saved[..<bar]))
        publish()
    }

    private func wire(_ b: QueuePlayerBackend) {
        b.onEvent = { [weak self, weak b] e in self?.backendEvent(e, from: b) }
    }

    /// Crossfade only in the foreground; switching backends happens at a load, never mid-song. Returns the old
    /// backend's prepared item for `carrying` (detached, not released) when the backend changes.
    private func selectBackend(crossfade: Bool, carrying uid: String?) -> PreparedItem? {
        let want: any PlaybackBackend
        if cast.isCasting {
            if castBackend == nil {
                let b = CastBackend(cast: cast)
                b.onEvent = { [weak self, weak b] e in self?.backendEvent(e, from: b) }
                castBackend = b
            }
            want = castBackend ?? queueBackend
        } else if crossfade {
            if crossfadeBackend == nil {
                let b = CrossfadeBackend()
                b.onEvent = { [weak self, weak b] e in self?.backendEvent(e, from: b) }
                crossfadeBackend = b
            }
            want = crossfadeBackend ?? queueBackend
        } else {
            want = queueBackend
        }
        guard want !== backend else { return nil }
        let carried = uid.flatMap { backend.detachPreloaded(uid: $0) }
        backend.stop()
        if carried == nil { preloadedVideoId = nil }
        backend = want
        return carried
    }

    private func updateProtected() {
        var ids = Set<String>()
        if let id = currentItem?.protectedVideoId { ids.insert(id) }
        if let id = preloadedVideoId { ids.insert(id) }
        let cache = self.cache
        Task { await cache.setProtected(ids) }
    }

    // MARK: quality / settings / lifecycle

    private func reportSpeed(_ kbps: Double) {
        quality.reportSpeed(kbps, now: Date())
        qualityChanged()
    }

    private func qualityChanged() {
        if let json = quality.encodedEstimate() { kv?.set(SettingsKey.deviceSpeedEstimate, json) }
        perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
    }

    private func networkChanged(_ status: NetworkMonitor.Status) {
        currentInterface = status.interface
        let effPref = QualityController.effectivePref(for: settings.devicePrefs(), interface: status.interface)
        if effPref != quality.pref {
            quality.pref = effPref
        }
        if status.interface != quality.interface {
            quality.interfaceChanged(to: status.interface)
            resolver.clearUnreachable()
        }
        if quality.estimateKbps == nil, let initial = QualityController.initialEstimate(constrained: status.constrained, slowCellular: status.slowCellular) {
            quality = QualityController(pref: quality.pref, estimateKbps: initial, interface: status.interface)
        }
        perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
        if status.online != online {
            online = status.online
            // Back online: streams waiting out the outage retry at once, then the machine resumes what waited.
            if status.online {
                resolver.clearUnreachable()
                StreamSession.networkRestored()
            }
            perform(machine.setOnline(status.online, now: Date()))
        }
    }

    private func devicePrefsChanged(_ p: DevicePrefs) {
        machine.fallbackToCacheOnFailure = p.fallbackToCacheOnFailure
        dspBox.update(device: p)
        backend.setPlaybackRate(snapshot.isLive ? 1.0 : p.playbackSpeed)
        let effPref = QualityController.effectivePref(for: p, interface: currentInterface)
        if effPref != quality.pref {
            quality.pref = effPref
            perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
        }
        crossfadeSetting = p.crossfadeSeconds
        machine.setCrossfade(foreground ? Double(p.crossfadeSeconds) : 0)
    }

    private func setForeground(_ fg: Bool) {
        foreground = fg
        videoSwitch.setForeground(fg)
        machine.setCrossfade(fg ? Double(crossfadeSetting) : 0)
        if fg {
            let cache = self.cache
            Task.detached(priority: .background) {
                try? await Task.sleep(for: .seconds(4))
                await cache.purge()
            }
        }
    }

    /// A Cast session started, moved or ended (`CastSessionFlow`). The current song is loaded again at the same spot
    /// on the new output (the load switches backends: the phone's player stops when the receiver takes over, and the
    /// cast backend stops when the phone takes back), keeping play/pause; a lost session comes back paused.
    private func castFlow(_ action: CastFlowAction) {
        switch action {
        case .switchToCast(let device):
            trace("cast", "playing on \(device) · \(stateLine)")
        case .switchToLocal(let pause):
            trace("cast", "back on the phone\(pause ? " (session lost: paused)" : "") · \(stateLine)")
            if pause { perform(machine.userPause()) }
        }
        preloadTask?.cancel()
        backend.cancelPreload()
        preloadedVideoId = nil
        // Same load as after a media-services reset: the current item again at its position, intent kept.
        perform(machine.mediaServicesReset(now: Date()))
        if machine.snapshot.playing { session.activate() }
        savePosition(force: true)
    }

    /// After a media-services reset every AVPlayer is dead (Apple: recreate them), so both backends are rebuilt.
    private func mediaServicesReset() {
        rebuildPipeline(reason: "media services were reset")
        perform(machine.mediaServicesReset(now: Date()))
    }

    /// Throws the whole audio pipeline away (both backends, their players, items and prepared next items, the load
    /// in flight) and starts with a fresh gapless backend. The caller loads the current item into it.
    private func rebuildPipeline(reason: String) {
        trace("pipeline", "rebuilt: \(reason)", outcome: "recover")
        loadTask?.cancel()
        preloadTask?.cancel()
        resolvingGeneration = nil
        pendingSeek = nil
        queueBackend.shutdown()
        crossfadeBackend?.shutdown()
        crossfadeBackend = nil
        let fresh = QueuePlayerBackend()
        wire(fresh)
        queueBackend = fresh
        backend = fresh
        currentItem = nil
        preloadedVideoId = nil
        updateProtected()
    }
}
#endif
