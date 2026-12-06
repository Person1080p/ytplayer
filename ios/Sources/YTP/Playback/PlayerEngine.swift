#if os(iOS)
import Foundation
import Observation
import UIKit
import YTPCore
import YTPData
import YTPPlayback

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
    @ObservationIgnored private var backend: any PlaybackBackend
    @ObservationIgnored private let session = AudioSessionController()
    @ObservationIgnored private let nowPlaying = NowPlayingCenter()
    @ObservationIgnored private let remote = RemoteCommands()
    @ObservationIgnored private let network = NetworkMonitor()
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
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
        let artwork = env.data.artwork
        nowPlaying.artworkURL = { thumb in await artwork.url(for: thumb) }
        artwork.setFolderArtDirectory(env.paths.folderArt)
        let folder = env.folder
        Task.detached(priority: .utility) { folder.restoreAtLaunch() }

        let device = settings.devicePrefs()
        crossfadeSetting = device.crossfadeSeconds
        quality = QualityController.restore(pref: device.quality, saved: kv?.string(SettingsKey.deviceSpeedEstimate),
                                            now: Date(), interface: .unknown)
        perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
        machine.setCrossfade(Double(crossfadeSetting))

        factory.onSpeed = { [weak self] kbps in
            Task { @MainActor in self?.reportSpeed(kbps) }
        }
        wire(queueBackend)
        let changes = self.changes
        Task { await cache.setOnChange { changes.publish(.audioCache) } }

        session.configure()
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
        session.onOldDeviceUnavailable = { [weak self] in self?.pause() }
        session.onMediaServicesReset = { [weak self] in self?.mediaServicesReset() }

        remote.install(.init(
            play: { [weak self] in self?.play() },
            pause: { [weak self] in self?.pause() },
            toggle: { [weak self] in self?.toggle() },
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
                self?.setForeground(false)
                self?.savePosition(force: true)
            }
        })
        lifecycle.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setForeground(true) }
        })

        listener?.cancel()
        let stream = changes.changes()
        listener = Task { [weak self] in
            if let q = await self?.queueService.current() {
                self?.apply(q)
                self?.restoreSavedPosition()
            }
            for await change in stream {
                guard let self else { return }
                switch change {
                case .queue(let q): self.apply(q)
                case .devicePrefs(let p): self.devicePrefsChanged(p)
                case .prefs: Task { await self.cache.purge() }
                case .liked: self.refreshLiked(force: true)
                default: break
                }
            }
        }
    }

    // MARK: PlayerControlling

    func play() {
        session.activate()
        perform(machine.userPlay(now: Date()))
    }

    func pause() {
        perform(machine.userPause())
        savePosition(force: true)
    }

    func toggle() { snapshot.playing ? pause() : play() }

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
        guard !tracks.isEmpty else { return }
        session.activate()
        let q = await queueService.replace(tracks, index: max(0, min(index, tracks.count - 1)))
        apply(q, play: true)
    }

    func playRadio(from track: Track) async {
        session.activate()
        do {
            let q = try await queueService.startRadio(from: track)
            apply(q, play: true)
        } catch {
            let e = YTPError.wrap(error)
            if e != .cancelled { notifier.toast(e.message) }
        }
    }

    func enqueue(_ tracks: [Track], at: InsertAt) async {
        guard !tracks.isEmpty else { return }
        let wasEmpty = queue.items.isEmpty
        if at == .now || wasEmpty { session.activate() }
        let q = await queueService.add(tracks, at: at)
        apply(q, play: at == .now)
        // Same copy as the web player's `enqueue`.
        if at == .next { notifier.toast(tracks.count > 1 ? "\(tracks.count) tracks will play next" : "Playing next") }
        if at == .end && !wasEmpty { notifier.toast(tracks.count > 1 ? "Added \(tracks.count) tracks to queue" : "Added to queue") }
    }

    func jump(toIndex index: Int) async {
        session.activate()
        do {
            let q = try await queueService.setIndex(index)
            apply(q, play: true)
        } catch {
            notifier.toast(YTPError.wrap(error).message)
        }
    }

    func reloadSource(videoId: String) async {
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
            case .load(let req): load(req)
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
                        apply(await queueService.current())
                        perform(machine.indexChangeFailed(now: Date()))
                    }
                }
            case .toast(let m): notifier.toast(m)
            case .report(let e):
                let reporter = self.reporter
                Task { await reporter.handle(e) }
            case .preload(let track, let uid, _): preload(track, uid: uid)
            case .cancelPreload:
                preloadTask?.cancel()
                backend.cancelPreload()
                preloadedVideoId = nil
                updateProtected()
            case .adoptPreloaded(let uid, let generation):
                if let item = backend.adoptPreloaded(uid: uid, generation: generation) {
                    currentItem = item
                    preloadedVideoId = nil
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
            }
        }
        publish()
    }

    private func publish() {
        if snapshot != machine.snapshot { snapshot = machine.snapshot }
        // Playback wanted but no audio flowing (loading, buffering, a halt, the queue hop after a song ended): hold a
        // background task so iOS doesn't suspend the app before the next audio starts.
        let silentWithIntent = snapshot.playing && (snapshot.phase != .playing || snapshot.buffering)
        transitionTask.update(needed: silentWithIntent || indexHops > 0)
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
        loadTask?.cancel()
        resolvingGeneration = nil
        pendingSeek = nil
        let useCrossfade = req.fadeSeconds > 0 && crossfadeSetting > 0 && foreground
        let reusable = req.recovery == 0 && !req.skipLocal && !req.skipCache
        // A backend switch (crossfade is foreground-only) brings the prepared next item along, so a track boundary
        // in the background never waits for a fresh resolve.
        let carried = selectBackend(crossfade: crossfadeSetting > 0 && foreground, carrying: reusable ? req.uid : nil)
        if req.autoplay { session.activate() }
        // The prepared next item (same uid) starts at once.
        if let pre = carried ?? (reusable ? backend.takePreloaded(uid: req.uid) : nil) {
            preloadTask?.cancel()
            sendSource(pre.source, generation: req.generation)
            currentItem = pre
            preloadedVideoId = nil
            backend.load(pre, generation: req.generation, autoplay: machine.snapshot.playing, startAt: req.startAt,
                         fadeSeconds: useCrossfade ? req.fadeSeconds : 0)
            updateProtected()
            return
        }
        // Without a crossfade the old song stops now, not when the next one is ready (the web swaps `src` at once).
        if !useCrossfade { backend.pause() }
        resolvingGeneration = req.generation
        let budget = self.budget
        // A recovery doesn't skip the cache: a stream that broke mid-song continues from its now complete cache copy
        // at the same spot (only a cache copy that failed itself is skipped, `skipCache`).
        var walk = SourceWalkOptions(skipLocal: req.skipLocal, skipCache: req.skipCache)
        let lastClient = currentItem?.uid == req.uid ? currentItem?.client : nil
        switch req.recovery {
        case 1: walk.resolve = ResolveOptions(bypassCache: true)
        case 2: walk.resolve = ResolveOptions(startAfter: lastClient, bypassCache: true)
        default: break
        }
        let resolver = self.resolver
        let factory = self.factory
        let walkOptions = walk
        loadTask = Task { [weak self] in
            do {
                if req.recovery > 0, let vid = MediaID.isYouTubeId(req.track.videoId) ? req.track.videoId : nil {
                    await resolver.invalidate(videoId: vid)
                }
                let source = try await Self.playbackRequest { try await resolver.resolve(req.track, budgetKbps: budget, walk: walkOptions) }
                try Task.checkCancellation()
                guard let self, self.machine.generation == req.generation else { return }
                self.sendSource(source, generation: req.generation)
                let item = try await factory.make(source, track: req.track, uid: req.uid, budget: budget, downloadFirst: req.recovery >= 2)
                guard !Task.isCancelled, self.machine.generation == req.generation else {
                    item.release()
                    return
                }
                self.currentItem = item
                let seek = self.pendingSeek
                self.pendingSeek = nil
                self.resolvingGeneration = nil
                self.backend.load(item, generation: req.generation, autoplay: self.machine.snapshot.playing,
                                  startAt: seek ?? req.startAt, fadeSeconds: useCrossfade ? req.fadeSeconds : 0)
                self.updateProtected()
                // A start this close to 0 isn't sought by the backend: the pinned seek target is reached already.
                if let s = seek, s <= 0.5 {
                    self.backendEvent(.seekCompleted(generation: req.generation, target: s), from: self.backend)
                }
            } catch {
                guard let self else { return }
                let e = YTPError.wrap(error)
                if e == .cancelled { return }
                if self.resolvingGeneration == req.generation { self.resolvingGeneration = nil }
                self.backendEvent(.loadFailed(generation: req.generation, error: e), from: self.backend)
            }
        }
    }

    private func preload(_ track: Track, uid: String) {
        preloadTask?.cancel()
        let budget = self.budget
        let resolver = self.resolver
        let factory = self.factory
        preloadTask = Task { [weak self] in
            do {
                let source = try await Self.playbackRequest { try await resolver.resolve(track, budgetKbps: budget) }
                try Task.checkCancellation()
                self?.preloadedVideoId = ItemFactory.protectedVideoId(source)
                self?.updateProtected()
                let item = try await factory.make(source, track: track, uid: uid, budget: budget, downloadFirst: false)
                guard let self, !Task.isCancelled, self.machine.preloaded?.uid == uid else {
                    item.release()
                    return
                }
                self.backend.preload(item)
            } catch {
                let e = YTPError.wrap(error)
                guard e != .cancelled, let self else { return }
                Log.info("preload of \(track.videoId) failed: \(e.message)")
                // Tried again shortly (the boundary must not have to start from nothing in the background); a
                // prepared item for another song is dropped so the queue player can't advance into it.
                self.machine.preloadFailed(uid: uid, now: Date())
                if let held = self.backend.preloadedUID, held != uid { self.backend.cancelPreload() }
            }
        }
    }

    private func sendSource(_ source: PlayableSource, generation: Int) {
        backendEvent(.sourceResolved(generation: generation, source: source.audioSource, kbps: source.kbps,
                                     isLive: source.isLive, isLocal: source.isLocal), from: backend)
    }

    private func backendEvent(_ e: BackendEvent, from origin: (any PlaybackBackend)?) {
        guard let origin, origin === backend else { return }
        perform(machine.handle(e, now: Date()))
        if case .seekCompleted = e { syncNowPlaying(force: true) }
        if case .readyToPlay = e { syncNowPlaying(force: true) }
    }

    private func tick() {
        perform(machine.tick(now: Date(), position: backend.currentTime))
        if snapshot.playing { savePosition(force: false) }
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
        if crossfade {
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
        if status.interface != quality.interface { quality.interfaceChanged(to: status.interface) }
        if quality.estimateKbps == nil, let initial = QualityController.initialEstimate(constrained: status.constrained, slowCellular: status.slowCellular) {
            quality = QualityController(pref: quality.pref, estimateKbps: initial, interface: status.interface)
        }
        perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
        if status.online != online {
            online = status.online
            // Back online: streams waiting out the outage retry at once, then the machine resumes what waited.
            if status.online { StreamSession.networkRestored() }
            perform(machine.setOnline(status.online, now: Date()))
        }
    }

    private func devicePrefsChanged(_ p: DevicePrefs) {
        if p.quality != quality.pref {
            quality.pref = p.quality
            perform(machine.setQuality(budget: quality.budget(now: Date()), netKbps: quality.netKbps, now: Date()))
        }
        crossfadeSetting = p.crossfadeSeconds
        machine.setCrossfade(foreground ? Double(p.crossfadeSeconds) : 0)
    }

    private func setForeground(_ fg: Bool) {
        foreground = fg
        machine.setCrossfade(fg ? Double(crossfadeSetting) : 0)
        if fg {
            let cache = self.cache
            Task { await cache.purge() }
        }
    }

    /// After a media-services reset every AVPlayer is dead (Apple: recreate them), so both backends are rebuilt.
    private func mediaServicesReset() {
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
        perform(machine.mediaServicesReset(now: Date()))
    }
}
#endif
