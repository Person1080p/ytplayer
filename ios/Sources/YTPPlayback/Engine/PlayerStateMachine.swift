import Foundation
import YTPCore

/// Events the platform audio backend (AVQueuePlayer / two AVPlayers in the app) reports, tagged with the
/// load generation so stale callbacks are ignored (spec-playback 1.11 #10).
public enum BackendEvent: Hashable, Sendable {
    /// The source walk found what plays (badge, kbps, livestream).
    case sourceResolved(generation: Int, source: AudioSource, kbps: Int?, isLive: Bool, isLocal: Bool)
    /// Resolving or opening the source failed before any audio (not found, rate limited, network …).
    case loadFailed(generation: Int, error: YTPError)
    case readyToPlay(generation: Int, duration: Double?)
    case playing(generation: Int)
    /// The player paused because it was asked to (user, remote command, interruption, headphones out).
    case paused(generation: Int)
    /// Buffering: the rate is still 1, the player waits for data.
    case waiting(generation: Int)
    /// The player's rate fell to 0 although playback is wanted and nobody paused it, with no error (an item swap,
    /// a route change settling, a stall the system gave up on). Not a pause: the play intent stays, the machine
    /// nudges the player again and reloads it if that doesn't help.
    case halted(generation: Int)
    case time(generation: Int, position: Double, buffered: [ClosedRange<Double>])
    /// A seek finished (the chased target, so an older seek's completion doesn't unpin a newer one).
    case seekCompleted(generation: Int, target: Double)
    /// The item played to its end. `advancedTo`: uid of the pre-inserted next item the backend already moved to (gapless).
    case ended(generation: Int, advancedTo: String?)
    /// The player item failed mid-way (expired URL, dropped connection, unplayable file).
    case failed(generation: Int, message: String)
    /// The pre-inserted next item finished downloading (no need to redo it when the budget changes).
    case preloadDownloaded(uid: String)
    /// The prepared next item failed while it waited (status failed, a folder file that can't be opened, a library
    /// URL that errored) before its turn came: it is prepared again from the next source, ahead of the boundary.
    case preloadFailed(uid: String, source: AudioSource?, message: String)
}

/// One load the engine carries out: resolve the source walk, build the item, hand it to the backend.
public struct LoadRequest: Hashable, Sendable {
    public var track: Track
    public var uid: String
    public var generation: Int
    public var autoplay: Bool
    /// Seconds to start at (recoveries and reloads resume at the same spot).
    public var startAt: Double
    /// > 0: crossfade into this track over that many seconds.
    public var fadeSeconds: Double
    /// 0 = a fresh load; 1 = recovery step 0 (re-resolve, same position); 2 = step 1 (next client / download first).
    public var recovery: Int
    public var skipLocal: Bool
    public var skipCache: Bool
    /// Tear the audio pipeline down first (new players, nothing prepared reused): a user play or the watchdog found
    /// the player wedged, halted, failed or without a usable item. The item is rebuilt through the source walk.
    public var rebuild: Bool = false
    /// Sources whose copy of this song failed this session: the source walk skips them (Plex → folder → YouTube).
    public var skipSources: Set<SourceId> = []
}

/// Decisions the state machine asks the engine to carry out.
public enum PlayerAction: Hashable, Sendable {
    case load(LoadRequest)
    case play
    /// Pause every player (the spare too).
    case pause
    case seek(Double)
    /// Repeat one: play the current item again from 0.
    case restartCurrent
    /// Drop all items (queue empty).
    case stopAudio
    /// Change the queue index through `QueueService`; the new queue comes back through `queueChanged`.
    case setIndex(Int)
    case toast(String)
    case report(PlaybackEvent)
    /// Prepare (resolve + pre-insert) the next item. `key` embeds the quality budget.
    case preload(Track, uid: String, key: String)
    case cancelPreload
    /// The backend moved on to the pre-inserted item: tag it with the new generation.
    case adoptPreloaded(uid: String, generation: Int)
    /// Resolve the next track's stream early (8 s after the current one started), without loading it.
    case warm(Track)
    /// A stall mid-song: feed the quality controller.
    case stalled(streamKbps: Int?)
    /// A transition worth a line in the in-app debug log (watchdog, rebuilds), so a recurring problem can be reported.
    case log(String)
    /// Consecutive YouTube failures hit the threshold: shuffle locally cached / folder songs instead of stopping.
    case fallbackToLocalCache
}

/// The pure player logic of spec-playback 1 (states, loadToken, recoveries 0..2, failedInARow cap 3, quiet 4 s,
/// stall watchdog 2 s/5 s, seekTarget pinning, 4 s previous rule, end of queue, repeat, preload/warm triggers,
/// crossfade start, report cadence), testable on Linux with scripted `BackendEvent`s.
public struct PlayerStateMachine: Sendable {
    public static let quietWindow: TimeInterval = 4
    public static let stallMidSong: TimeInterval = 2
    public static let stallAtStart: TimeInterval = 5
    public static let previousRestartAfter: Double = 4
    public static let maxFailedInARow = 3
    public static let maxRecoveries = 2
    /// The next item is resolved and pre-inserted this long before the end of the current one (at the latest; a
    /// fully buffered or local current song, or an up next that changed while playing, prepares it at once). Wide
    /// enough that a slow library lookup, a failed preparation and a fallback all fit before the boundary.
    public static let preloadWindow: Double = 60
    /// From this long before the end until the next song is audibly playing the engine holds a background task, so a
    /// boundary that needs app code (a fallback, a cold load, the queue hop) never finds the app suspended.
    public static let boundaryLead: Double = 15
    /// A Plex/Jellyfin item that hasn't produced audio this long after it became due (its source resolved, or the
    /// gapless advance into it) falls back to the next source for that song, within the background time iOS gives.
    public static let libraryStartTimeout: TimeInterval = 6
    public static let warmDelay: TimeInterval = 8
    public static let failuresResetAfter: Double = 30
    /// A halted player (rate 0 without a pause) is told to play again after this long, at most `maxHaltKicks` times,
    /// then the item is reloaded at the same spot (recovery ladder).
    public static let haltKickAfter: TimeInterval = 1.5
    public static let maxHaltKicks = 2
    /// A stall that lasts this long (no progress at all) reloads the item at the same spot through the recovery
    /// ladder (a fresh URL, or the now complete cache copy). Short enough to fit the ~30 s background-task window
    /// iOS grants an app whose audio went quiet.
    public static let stallReloadAfter: TimeInterval = 20
    /// A load with play intent that has produced no audio after this long goes down the recovery ladder.
    public static let loadTimeout: TimeInterval = 30
    /// A load that failed because the device is offline waits this long for the network before the ladder.
    public static let networkWait: TimeInterval = 15
    /// A failed preload is tried again after this long (the boundary must not wait for a resolve).
    public static let preloadRetryAfter: TimeInterval = 10
    /// The prepared next item is not rebuilt for a new quality budget this close to the end of the current song.
    public static let preloadKeepNearEnd: Double = 20
    /// A time observation this close to the pinned seek target means the player is at the new spot.
    public static let seekLandWindow: Double = 1
    /// Seek pin safety: after this long, an observation that is moving (the player plays somewhere) is believed.
    public static let seekPinTimeout: TimeInterval = 3
    /// After this long any observation is believed (a seek whose completion never came, paused or not).
    public static let seekPinHardTimeout: TimeInterval = 10
    /// A seek still not playing at the new spot after this long shows the loading state.
    public static let seekBufferingAfter: TimeInterval = 0.3
    /// Watchdog: playback is wanted, the position hasn't moved for this long and nothing is genuinely in progress
    /// (a load within its timeout, a network wait, a remote stall within its reload time, halt nudges): the pipeline
    /// is rebuilt for the current item at the last known spot. No state may need a relaunch.
    public static let watchdogAfter: TimeInterval = 15
    /// After a user play was handed to a loaded player, it must be moving within this long (else rebuild).
    public static let playCheckAfter: TimeInterval = 6
    /// Watchdog rebuilds of one item without progress before it is skipped (recovery ladder's give-up).
    public static let maxWatchdogRebuilds = 2
    /// A user play/toggle while the play intent has produced no progress for this long is a wedged player: it
    /// rebuilds instead of pausing (toggle) or nudging a dead player (play).
    public static let stuckAfter: TimeInterval = 8
    /// A load whose item hasn't produced audio after this long counts as stuck for a user play.
    public static let stuckLoadAfter: TimeInterval = 10
    public static let endOfQueueToast = "End of queue"
    public static let stoppedToast = "Several songs in a row couldn't play, so playback stopped. YouTube may be limiting requests from this device for a while."
    public static let emptyLocalFallbackToast = "YouTube failed 3 times · no local cached songs available"
    public static func skippingToast(_ title: String) -> String { "Couldn't play “\(title)”, skipping" }

    public private(set) var snapshot = PlayerSnapshot()
    public private(set) var generation = 0
    public private(set) var queue = Queue()

    /// Queue item uid whose audio is in the player (nil: nothing loaded; the next play loads).
    public private(set) var loadedUID: String?
    public private(set) var recoveries = 0
    public private(set) var failedInARow = 0
    /// When enabled, 3 consecutive YouTube failures fall back to shuffling local cached/folder songs.
    public var fallbackToCacheOnFailure: Bool = false
    /// Consecutive non-local/non-cache songs that gave up.
    public private(set) var youtubeFailuresInARow = 0
    /// Consecutive failed YouTube load/item attempts in the current failure chain (reset after 10 s playback / end / user play).
    public private(set) var youtubeQueryFailures = 0
    /// Loop guard: true while playing a queue started by `.fallbackToLocalCache`.
    public private(set) var inLocalCacheFallback = false
    /// The displayed position is pinned here from the seek until the player is at the new spot (spec-playback 1.11).
    public private(set) var seekTarget: Double?
    /// Bumped by every seek (user seeks, the start spot of a load, restarts): a newer seek replaces an older pin.
    public private(set) var seekGeneration = 0
    public private(set) var session: ListeningSession?
    public private(set) var crossfadeSeconds: Double = 0
    /// uid + key of the prepared next item.
    public private(set) var preloaded: (uid: String, key: String)?
    public private(set) var skipLocal: Set<String> = []

    var budget: Int?
    var track: Track?
    var quietUntil = Date.distantPast
    var realPosition: Double = 0
    var watchTime: Double = -1
    var watchSince = Date.distantPast
    var audioSince: Date?
    var loadStartedAt: Date?
    var warmed = false
    var sourceIsLocal = false
    var preloadDownloaded = false
    var crossfadeStartedFor: Int?
    var pendingStart: Double = 0
    var skipCacheFor: String?
    /// A queue index change the machine asked for: follow when the queue with this uid current arrives.
    var pending: (uid: String, autoplay: Bool, fade: Double)?
    /// When the current pin's safety clock started (nil while the item isn't ready yet: the clock starts then).
    var seekClock: Date?
    /// The last observation ignored while pinned (to tell "still seeking" from "playing elsewhere").
    var staleObservation: Double?
    /// Where the last seek landed, until playback moves on from it: the display never drops below it meanwhile.
    var seekLanding: Double?
    /// A seek made while playing, still waiting to play at the new spot.
    var seekWaitSince: Date?
    /// The player halted (see `BackendEvent.halted`) at this time; nudges so far for the current halt.
    var haltedSince: Date?
    var haltKicks = 0
    /// The watchdog first flagged the current stall here (cleared when the position moves).
    var stallSince: Date?
    /// An audio-session interruption (call, Siri, another app) is in progress.
    public private(set) var interrupted = false
    /// Playback was wanted when the interruption began: it resumes when it ends with `shouldResume`.
    public private(set) var resumeAfterInterruption = false
    var online = true
    /// Last time the position moved (or a play/load/seek gave the player a fresh chance): the watchdog's clock.
    var progressAt = Date.distantPast
    var lastProgressPosition: Double = -1
    /// A user play went to an already loaded player: it must move within `playCheckAfter`.
    var verifyPlaySince: Date?
    /// Watchdog rebuilds since the position last moved.
    public private(set) var watchdogRebuilds = 0
    /// A load failed offline: waiting for the network since then (once per item).
    var networkWaitSince: Date?
    var networkWaitUsed = false
    /// No new preload before this time (after a failed one).
    var preloadRetryAt = Date.distantPast
    /// The pending index change is an advance (next / end of song), retried once if the index change fails.
    var pendingAdvance = false
    /// The loaded item has really played (its position moved while playing) since it was loaded or advanced to.
    public private(set) var audioConfirmed = false
    /// Since when the loaded item is due to play: its source resolved (or the gapless advance handed it over), or
    /// the last user play on it.
    var sourceAt: Date?
    /// Per song: sources whose copy failed this session (see `LoadRequest.skipSources`).
    public private(set) var sourceSkips: [String: Set<SourceId>] = [:]
    /// The next candidate last seen for the loaded item: a change while it plays prepares the new one at once.
    var lastNext: (loaded: String, next: String?)?
    var eagerPreload: String?
    var advanceRetried = false
    let random: any RandomSource

    public init(random: any RandomSource = SystemRandom()) {
        self.random = random
    }

    /// Whether the app must not be suspended now: playback is wanted and either no audio is flowing (a load, a
    /// buffer, a halt, the queue hop, a next item that hasn't played yet) or the current song ends within
    /// `boundaryLead` seconds. The engine holds a `UIApplication` background task while this is true, so it is begun
    /// BEFORE the song ends and ends only once the next song is audibly playing.
    public var needsBackgroundTime: Bool {
        guard snapshot.playing else { return pending != nil }
        if pending != nil { return true }
        if snapshot.phase != .playing || snapshot.buffering { return true }
        if loadedUID != nil && !audioConfirmed { return true }
        let d = snapshot.duration
        if loadedUID != nil, d > 0, !snapshot.isLive, d - realPosition <= Self.boundaryLead { return true }
        return false
    }

    /// Sources the walk must skip for `videoId` (failed copies this session).
    public func skippedSources(for videoId: String) -> Set<SourceId> {
        sourceSkips[videoId] ?? []
    }

    /// A copy of `videoId` from `source` failed (item failed, never started, file unreadable): later walks for the
    /// song go to the next source. Returns whether anything new was learned.
    @discardableResult
    public mutating func sourceFailed(videoId: String, source: AudioSource?) -> Bool {
        switch source {
        case .local?:
            return skipLocal.insert(videoId).inserted
        case .plex?, .jellyfin?:
            let id: SourceId = source == .plex ? .plex : .jellyfin
            if sourceSkips.count > 300 { sourceSkips = [:] }
            return sourceSkips[videoId, default: []].insert(id).inserted
        default:
            return false
        }
    }

    /// The item whose audio is loaded: the current queue item, or (between a gapless advance and the queue hop
    /// arriving) the item the backend already moved to.
    func loadedItem() -> QueueItem? {
        if let cur = queue.current, cur.uid == loadedUID { return cur }
        if let p = pending, p.uid == loadedUID { return queue.items.first { $0.uid == p.uid } }
        return nil
    }

    /// A queue hop is under way to an item that isn't loaded yet (the old song ended; the next one is about to load).
    /// After a gapless advance the hop is only bookkeeping: the loaded item is the new one and its events count.
    var hopToUnloaded: Bool { pending != nil && pending?.uid != loadedUID }

    // MARK: settings

    public mutating func setQuality(budget: Int?, netKbps: Int?, now: Date) -> [PlayerAction] {
        self.budget = budget
        snapshot.qualityBudget = budget
        snapshot.netKbps = netKbps
        return preloadCheck(now: now)
    }

    public mutating func setCrossfade(_ seconds: Double) {
        crossfadeSeconds = min(max(seconds, 0), 12)
    }

    /// Marks whether the currently loaded queue is a local-cache fallback shuffle (prevents endless fallback loops).
    public mutating func markLocalFallbackActive(_ active: Bool) {
        inLocalCacheFallback = active
    }

    /// Clears the local-cache fallback guard when the user starts a normal queue.
    public mutating func clearLocalFallback() {
        inLocalCacheFallback = false
    }

    /// Called by the engine when `.fallbackToLocalCache` found zero locally playable cached or folder tracks.
    public mutating func localCacheFallbackEmpty() -> [PlayerAction] {
        inLocalCacheFallback = false
        stopAfterFailure()
        return [.pause, .toast(Self.emptyLocalFallbackToast)]
    }

    // MARK: queue

    /// The queue changed (local mutation result or `.queue` broadcast). `play`: the user asked to play what is now
    /// current (list tap, jump, radio, play now).
    public mutating func queueChanged(_ q: Queue, play: Bool = false, now: Date) -> [PlayerAction] {
        let oldProfile = queue.profile
        let hadQueue = queue.version > 0 || !queue.items.isEmpty
        queue = q
        var actions: [PlayerAction] = []
        var autoplayOverride: Bool?
        var fade: Double = 0
        if let p = pending {
            if q.current?.uid == p.uid {
                pending = nil
                pendingAdvance = false
                advanceRetried = false
                autoplayOverride = p.autoplay
                fade = p.fade
            } else if q.items.contains(where: { $0.uid == p.uid }) && !play {
                // An intermediate queue (autofill, art update) from before our index change: wait for it.
                actions += reconcilePreload(now: now)
                return actions
            } else {
                // (`pendingAdvance` stays: if the index change then fails, the advance is worked out again.)
                pending = nil
            }
        }
        guard let cur = q.current else {
            actions += endSession()
            if loadedUID != nil || track != nil { actions += [.stopAudio] }
            if preloaded != nil { actions.append(.cancelPreload) }
            goIdle()
            return actions
        }
        let profileSwitched = hadQueue && q.profile != oldProfile
        if cur.uid != loadedUID && cur.uid != snapshot.currentUID || (loadedUID != nil && cur.uid != loadedUID) || profileSwitched {
            var autoplay = autoplayOverride ?? (play || snapshot.playing)
            if play {
                autoplay = true
                failedInARow = 0
                youtubeFailuresInARow = 0
                youtubeQueryFailures = 0
                inLocalCacheFallback = false
            }
            if profileSwitched && !play {
                autoplay = false
                actions.append(.pause)
            }
            actions += endSession()
            if autoplay {
                actions += beginSession(cur.track)
                actions += beginLoad(cur, autoplay: true, startAt: 0, fade: fade, recovery: 0, now: now)
            } else {
                if loadedUID != nil { actions.append(.stopAudio) }
                showLazy(cur, now: now)
            }
        } else if play {
            inLocalCacheFallback = false
            actions += userPlay(now: now)
        } else if loadedUID == nil, cur.uid == snapshot.currentUID {
            track = cur.track
        }
        actions += reconcilePreload(now: now)
        return actions
    }

    /// The engine's `setIndex` failed (the queue changed under it): forget the pending follow. An advance (end of a
    /// song, next) is worked out again once against the refreshed queue, so a song that ended never leaves the
    /// player silent with the play intent on.
    public mutating func indexChangeFailed(now: Date) -> [PlayerAction] {
        let advance = pendingAdvance
        pending = nil
        pendingAdvance = false
        guard advance, snapshot.playing, !advanceRetried else { return [] }
        advanceRetried = true
        return next(auto: true, toastAtEnd: false, fade: 0, now: now)
    }

    /// Launch: the saved spot of the restored (paused, not loaded) current item. The first play starts there.
    /// Ignored when the item changed, something is already loaded, or the spot is near either end.
    public mutating func restorePosition(_ position: Double, uid: String) {
        guard loadedUID == nil, snapshot.currentUID == uid, !snapshot.playing, position.isFinite, position >= 1 else { return }
        let d = snapshot.duration
        if d > 0, position > d - 5 { return }
        pendingStart = position
        realPosition = position
        snapshot.position = position
    }

    // MARK: user actions

    /// A user play (in-app, lock screen, headphones, CarPlay, an interruption ending with shouldResume).
    /// `backendUsable`: the engine's player holds this item in a state that can play (not failed, not empty, not a dead
    /// player). From EVERY state this leads to a load or a play: a wedged, halted, failed or empty player is rebuilt
    /// for the current queue item at the last known spot instead of being nudged.
    public mutating func userPlay(now: Date, backendUsable: Bool = true) -> [PlayerAction] {
        guard let cur = queue.current else { return [] }
        failedInARow = 0
        youtubeFailuresInARow = 0
        youtubeQueryFailures = 0
        // The user (or an interruption ending with shouldResume) decides now.
        interrupted = false
        resumeAfterInterruption = false
        haltedSince = nil
        haltKicks = 0
        if cur.uid != loadedUID || snapshot.phase == .failed {
            // A queue hop that never arrived doesn't hold the user's play back.
            pending = nil
            pendingAdvance = false
            networkWaitSince = nil
            var actions = endSession()
            actions += beginSession(cur.track)
            actions += beginLoad(cur, autoplay: true, startAt: pendingStart, fade: 0, recovery: 0, now: now)
            return actions
        }
        if !backendUsable || isStuck(now: now) {
            let why = !backendUsable ? "the player can't play its item" : "no progress for \(Int(now.timeIntervalSince(progressAt))) s"
            watchdogRebuilds = 0
            return [.log("play: \(why); rebuilding \(cur.track.videoId) at \(Int(lastKnownPosition)) s")]
                + rebuild(cur, now: now)
        }
        snapshot.playing = true
        resetWatch(now)
        markProgress(now)
        verifyPlaySince = now
        if sourceAt != nil { sourceAt = now }
        return [.play]
    }

    /// Whether the player looks wedged to a user action: a load that produced nothing for `stuckLoadAfter`, or the
    /// play intent without the position moving for `stuckAfter` (outside a load still within its first seconds).
    func isStuck(now: Date) -> Bool {
        if networkWaitSince != nil || interrupted { return false }
        if snapshot.phase == .loading, audioSince == nil, let s = loadStartedAt {
            return now.timeIntervalSince(s) >= Self.stuckLoadAfter
        }
        guard snapshot.playing else { return false }
        return now.timeIntervalSince(progressAt) >= Self.stuckAfter
    }

    /// Where a rebuild starts: the pinned seek target, else the real position of the loaded item, else the saved spot.
    var lastKnownPosition: Double {
        if let t = seekTarget { return t }
        if loadedUID != nil { return realPosition }
        return pendingStart
    }

    /// Builds the current item again from scratch (new players, a fresh resolve through the source walk) at the last
    /// known spot, playing.
    mutating func rebuild(_ cur: QueueItem, now: Date) -> [PlayerAction] {
        var at = lastKnownPosition
        let d = snapshot.duration
        if d > 0, at > d - 1 { at = max(0, d - 1) }
        let sameItem = loadedUID == cur.uid
        pending = nil
        pendingAdvance = false
        advanceRetried = false
        interrupted = false
        var actions: [PlayerAction] = []
        if !sameItem || session == nil {
            actions += endSession()
            actions += beginSession(cur.track)
        }
        actions += beginLoad(cur, autoplay: true, startAt: at, fade: 0, recovery: sameItem ? recoveries : 0, now: now,
                             keepRecoveries: sameItem, rebuild: true)
        return actions
    }

    mutating func markProgress(_ now: Date) {
        progressAt = now
    }

    /// A pause asked for by the user or a remote command (lock screen, CarPlay, AirPods, headphones out). It stays
    /// paused: no internal transition turns it back on, and an interruption ending doesn't resume it.
    public mutating func userPause() -> [PlayerAction] {
        resumeAfterInterruption = false
        return pause()
    }

    /// An audio-session interruption began (phone call, Siri, an alarm, another app's audio): pause, remembering
    /// whether playback was wanted. The play intent is read before the system's own pause can reach the machine.
    public mutating func interruptionBegan() -> [PlayerAction] {
        if !interrupted { resumeAfterInterruption = snapshot.playing }
        interrupted = true
        return pause()
    }

    /// The interruption ended: resume only when iOS says `shouldResume` and playback was wanted when it began.
    public mutating func interruptionEnded(shouldResume: Bool, now: Date) -> [PlayerAction] {
        let resume = resumeAfterInterruption && shouldResume
        interrupted = false
        resumeAfterInterruption = false
        return resume ? userPlay(now: now) : []
    }

    /// The device went online or offline (path monitor). Back online: a load waiting for the network goes again at
    /// the same spot, a stall from the outage gets a fresh chance (the stream resumes by itself), a failed preload
    /// is tried at once.
    public mutating func setOnline(_ isOnline: Bool, now: Date) -> [PlayerAction] {
        let was = online
        online = isOnline
        guard isOnline, !was else { return [] }
        if networkWaitSince != nil, let cur = queue.current, cur.uid == loadedUID, snapshot.playing {
            networkWaitSince = nil
            return beginLoad(cur, autoplay: true, startAt: realPosition, fade: 0, recovery: recoveries, now: now, keepRecoveries: true)
        }
        if stallSince != nil { stallSince = now }
        preloadRetryAt = .distantPast
        return preloadCheck(now: now)
    }

    mutating func pause() -> [PlayerAction] {
        snapshot.playing = false
        if snapshot.phase == .playing || snapshot.phase == .stalled { snapshot.phase = .paused }
        snapshot.buffering = false
        seekWaitSince = nil
        watchTime = -1
        haltedSince = nil
        haltKicks = 0
        stallSince = nil
        verifyPlaySince = nil
        if networkWaitSince != nil {
            // The failed load isn't retried while paused: the next play loads again at the same spot.
            networkWaitSince = nil
            loadedUID = nil
            pendingStart = realPosition
            snapshot.phase = .paused
        }
        return [.pause]
    }

    /// Play/pause (in-app button, wired headphones' togglePlayPause, AirPods). A player that shows the play intent but
    /// is wedged (no progress for `stuckAfter`) gets a play (a rebuild), not a pause: the press is meant to get sound.
    public mutating func userToggle(now: Date, backendUsable: Bool = true) -> [PlayerAction] {
        if snapshot.playing && !isStuck(now: now) && (backendUsable || snapshot.phase == .loading) { return userPause() }
        return userPlay(now: now, backendUsable: backendUsable)
    }

    /// The next button (`toastAtEnd`: the in-app button says "End of queue"; remote commands and auto-advance don't).
    public mutating func userNext(toastAtEnd: Bool = true, now: Date) -> [PlayerAction] {
        failedInARow = 0
        youtubeFailuresInARow = 0
        youtubeQueryFailures = 0
        return next(auto: !toastAtEnd, toastAtEnd: toastAtEnd, fade: 0, now: now)
    }

    /// 4 s rule: restart when past 4 s or at the first item, else the previous item.
    public mutating func userPrevious(now: Date) -> [PlayerAction] {
        let pos = seekTarget ?? (loadedUID == nil ? snapshot.position : realPosition)
        if pos > Self.previousRestartAfter || queue.index == 0 || queue.items.count < 2 {
            return userSeek(to: 0, now: now)
        }
        failedInARow = 0
        youtubeFailuresInARow = 0
        youtubeQueryFailures = 0
        let target = queue.index - 1
        guard queue.items.indices.contains(target) else { return userSeek(to: 0, now: now) }
        pending = (queue.items[target].uid, true, 0)
        pendingAdvance = false
        return [.setIndex(target)]
    }

    public mutating func userSeek(to seconds: Double, now: Date) -> [PlayerAction] {
        guard seconds.isFinite, queue.current != nil, !snapshot.isLive else { return [] }
        let d = snapshot.duration
        let to = max(0, d > 0 ? min(seconds, d - 0.5) : seconds)
        quiet(now)
        markProgress(now)
        snapshot.position = to
        guard loadedUID != nil else {
            pendingStart = to
            realPosition = to
            return []
        }
        pin(to, now: now)
        realPosition = to
        if snapshot.playing { seekWaitSince = now }
        resetWatch(now)
        return [.seek(to)]
    }

    /// The source of a song changed (audio source sheet): reload it at the same spot if it's the one playing.
    public mutating func reloadSource(videoId: String, now: Date) -> [PlayerAction] {
        var actions: [PlayerAction] = []
        skipLocal.remove(videoId)
        sourceSkips[videoId] = nil
        if let p = preloaded, queue.items.first(where: { $0.uid == p.uid })?.track.videoId == videoId {
            preloaded = nil
            actions.append(.cancelPreload)
        }
        guard let cur = queue.current, cur.track.videoId == videoId, loadedUID == cur.uid else { return actions }
        actions += beginLoad(cur, autoplay: snapshot.playing, startAt: realPosition, fade: 0, recovery: 0, now: now)
        return actions
    }

    /// AVAudioSession media services were reset: rebuild and reload at the same position.
    public mutating func mediaServicesReset(now: Date) -> [PlayerAction] {
        preloaded = nil
        guard let cur = queue.current, loadedUID == cur.uid else { return [] }
        return beginLoad(cur, autoplay: snapshot.playing, startAt: realPosition, fade: 0, recovery: 0, now: now)
    }

    // MARK: backend events

    public mutating func handle(_ event: BackendEvent, now: Date) -> [PlayerAction] {
        switch event {
        case .preloadDownloaded(let uid):
            if preloaded?.uid == uid { preloadDownloaded = true }
            return []
        case .preloadFailed(let uid, let source, _):
            guard preloaded?.uid == uid else { return [] }
            let videoId = queue.items.first { $0.uid == uid }?.track.videoId
            let learned = videoId.map { sourceFailed(videoId: $0, source: source) } ?? false
            preloaded = nil
            preloadDownloaded = false
            // With a source to skip the next copy is prepared at once; otherwise after the usual pause.
            preloadRetryAt = learned ? .distantPast : now.addingTimeInterval(Self.preloadRetryAfter)
            return preloadCheck(now: now)
        case .sourceResolved(let g, let source, let kbps, let isLive, let isLocal):
            guard g == generation else { return [] }
            snapshot.source = source
            snapshot.streamKbps = kbps ?? QualityController.typicalKbps(source, budget: budget)
            snapshot.isLive = isLive
            sourceIsLocal = isLocal
            sourceAt = now
            if isLive { snapshot.duration = 0 }
            return []
        case .loadFailed(let g, let error):
            guard g == generation else { return [] }
            return loadFailed(error, now: now)
        case .readyToPlay(let g, let duration):
            guard g == generation else { return [] }
            if let d = duration, d.isFinite, d > 0, !snapshot.isLive { snapshot.duration = d }
            audioSince = now
            if seekTarget != nil, seekClock == nil { seekClock = now }
            if snapshot.phase == .loading {
                if snapshot.playing {
                    snapshot.buffering = true
                } else {
                    snapshot.phase = .paused
                    snapshot.buffering = false
                }
            }
            return preloadCheck(now: now)
        case .playing(let g):
            guard g == generation else { return [] }
            snapshot.phase = .playing
            snapshot.playing = true
            snapshot.buffering = false
            // Playing again after waiting (a seek into a range still downloading): no loading state from the seek.
            seekWaitSince = nil
            haltedSince = nil
            haltKicks = 0
            stallSince = nil
            if audioSince == nil { audioSince = now }
            var actions: [PlayerAction] = []
            if var s = session, let e = s.start(now: now, position: realPosition, duration: snapshot.duration, source: snapshot.source) {
                session = s
                actions.append(.report(e))
            }
            return actions
        case .paused(let g):
            guard g == generation, snapshot.phase != .loading else { return [] }
            snapshot.playing = false
            snapshot.buffering = false
            seekWaitSince = nil
            snapshot.phase = .paused
            watchTime = -1
            haltedSince = nil
            stallSince = nil
            return []
        case .halted(let g):
            // Not a pause: keep the intent and show buffering; `tick` nudges the player, then reloads it. During a
            // load only once the item is ready (before that the backend holds it paused on purpose).
            // Not while a queue hop is on its way (the old item ended; the next one is about to load).
            guard g == generation, snapshot.playing, !hopToUnloaded, snapshot.phase != .loading || audioSince != nil else { return [] }
            snapshot.buffering = true
            if snapshot.phase == .playing { snapshot.phase = .stalled }
            if haltedSince == nil { haltedSince = now }
            return []
        case .waiting(let g):
            guard g == generation, snapshot.playing else { return [] }
            snapshot.buffering = true
            if snapshot.phase == .playing { snapshot.phase = .stalled }
            return []
        case .time(let g, let position, let buffered):
            guard g == generation, position.isFinite else { return [] }
            return time(position: position, buffered: buffered, now: now)
        case .seekCompleted(let g, let target):
            // Only the completion of the seek that is pinned now (an older chased seek finishing doesn't unpin).
            guard g == generation, let t = seekTarget, abs(t - target) < 0.001 else { return [] }
            unpin()
            realPosition = target
            snapshot.position = target
            return []
        case .ended(let g, let advancedTo):
            guard g == generation else { return [] }
            return ended(advancedTo: advancedTo, now: now)
        case .failed(let g, let message):
            guard g == generation else { return [] }
            Log.info("player: item failed: \(message)")
            return itemFailed(now: now)
        }
    }

    /// Called every ~500 ms with the backend's current time (nil when nothing is loaded): the stall watchdog and
    /// the next-track warm-up.
    public mutating func tick(now: Date, position: Double?) -> [PlayerAction] {
        var actions: [PlayerAction] = []
        if let since = seekWaitSince, snapshot.playing, now.timeIntervalSince(since) >= Self.seekBufferingAfter {
            // Seeking into a range that isn't downloaded yet: show the loading state while the bar holds the target.
            snapshot.buffering = true
        }
        if !warmed, loadedUID != nil, let started = loadStartedAt, now.timeIntervalSince(started) >= Self.warmDelay {
            warmed = true
            if let n = nextCandidate(), preloaded?.uid != n.uid { actions.append(.warm(n.track)) }
        }
        if let since = networkWaitSince {
            // Offline after a failed load: `setOnline` retries; past the wait the recovery ladder takes over (it may
            // skip to a song that plays offline: cached, music folder).
            if now.timeIntervalSince(since) >= Self.networkWait {
                networkWaitSince = nil
                actions += loadFailed(.network("Still offline"), now: now)
            }
            return actions
        }
        if snapshot.playing, !interrupted, !audioConfirmed, loadedUID != nil, let s = sourceAt,
           snapshot.source == .plex || snapshot.source == .jellyfin,
           now.timeIntervalSince(s) >= Self.libraryStartTimeout, let item = loadedItem() {
            // A library item that never started (an unreachable server, a transcode that never answered, a dead
            // pre-inserted item after the boundary): the next source plays this song, right away.
            sourceAt = nil
            return actions + [.log("\(snapshot.source?.rawValue ?? "library") item silent \(Int(Self.libraryStartTimeout)) s after it was due; next source for \(item.track.videoId)")]
                + fallBack(item, now: now)
        }
        if snapshot.playing, snapshot.phase == .loading, audioSince == nil, loadedUID != nil, let started = loadStartedAt,
           now.timeIntervalSince(started) >= Self.loadTimeout {
            Log.info("player: no audio \(Int(Self.loadTimeout)) s into the load; recovering")
            loadStartedAt = now
            actions += loadFailed(.network("The song took too long to load"), now: now)
            return actions
        }
        if let since = haltedSince, snapshot.playing, !interrupted, !hopToUnloaded, now.timeIntervalSince(since) >= Self.haltKickAfter {
            if haltKicks < Self.maxHaltKicks {
                haltKicks += 1
                haltedSince = now
                actions.append(.play)
            } else {
                Log.info("player: still halted after \(haltKicks) nudges; reloading at the same spot")
                haltedSince = nil
                haltKicks = 0
                actions += itemFailed(now: now)
            }
            return actions
        }
        if let position, loadedUID != nil, abs(position - lastProgressPosition) > 0.05 {
            if snapshot.playing, snapshot.phase == .playing, lastProgressPosition >= 0, position > lastProgressPosition, seekTarget == nil {
                audioConfirmed = true
            }
            lastProgressPosition = position
            if snapshot.playing { progressAt = now }
        }
        if let w = watchdog(now: now) {
            return actions + w
        }
        guard let position, loadedUID != nil, snapshot.playing,
              snapshot.phase == .playing || snapshot.phase == .stalled || snapshot.phase == .loading
        else {
            watchTime = -1
            return actions
        }
        if position != watchTime {
            if watchTime >= 0, snapshot.phase == .stalled, position > watchTime {
                snapshot.phase = .playing
                snapshot.buffering = false
                stallSince = nil
            }
            watchTime = position
            watchSince = now
            stallSince = nil
            return actions
        }
        if now < quietUntil { return actions }
        let started = position >= 1
        var since = watchSince
        if !started {
            guard let arrived = audioSince else { return actions }
            since = max(since, arrived)
        }
        if now.timeIntervalSince(since) > (started ? Self.stallMidSong : Self.stallAtStart) {
            watchSince = now
            snapshot.buffering = true
            if snapshot.phase == .playing { snapshot.phase = .stalled }
            if stallSince == nil { stallSince = now }
            actions.append(.stalled(streamKbps: snapshot.streamKbps))
        }
        if let s = stallSince, !sourceIsLocal, now.timeIntervalSince(s) >= Self.stallReloadAfter {
            // Stuck for good (a dead URL, a stream that stopped answering): reload at the same spot. The outage was
            // waited for already, so a failing load goes straight down the ladder.
            Log.info("player: stalled \(Int(Self.stallReloadAfter)) s; reloading at the same spot")
            stallSince = nil
            networkWaitUsed = true
            actions += itemFailed(now: now)
        }
        return actions
    }

    /// The last line of defence (see `watchdogAfter`): the play intent is on, the position hasn't moved, and nothing
    /// that is genuinely under way explains it. A stuck queue hop is worked out again once; otherwise the current item
    /// is rebuilt from scratch at the last known spot; after `maxWatchdogRebuilds` without progress it is skipped.
    mutating func watchdog(now: Date) -> [PlayerAction]? {
        guard snapshot.playing, !interrupted, networkWaitSince == nil, let cur = loadedItem() ?? queue.current else { return nil }
        let limit = verifyPlaySince != nil ? Self.playCheckAfter : Self.watchdogAfter
        let quietFor = now.timeIntervalSince(progressAt)
        guard quietFor >= limit else { return nil }
        // Genuinely under way: a load within its timeout (the load timeout takes over), a remote stall within its reload
        // time (the stall reload takes over), halt nudges (they reload by themselves).
        if snapshot.phase == .loading, audioSince == nil, let s = loadStartedAt, now.timeIntervalSince(s) < Self.loadTimeout { return nil }
        if let s = stallSince, !sourceIsLocal, now.timeIntervalSince(s) < Self.stallReloadAfter + 1, verifyPlaySince == nil { return nil }
        if haltedSince != nil, !hopToUnloaded { return nil }
        markProgress(now)
        verifyPlaySince = nil
        watchdogRebuilds += 1
        let at = Int(lastKnownPosition)
        if hopToUnloaded, pendingAdvance, watchdogRebuilds == 1 {
            // The song ended and the hop to the next one never arrived: work the advance out again.
            pending = nil
            pendingAdvance = false
            advanceRetried = false
            return [.log("watchdog: queue hop stuck for \(Int(quietFor)) s; advancing again")]
                + next(auto: true, toastAtEnd: false, fade: 0, now: now)
        }
        if watchdogRebuilds > Self.maxWatchdogRebuilds, loadedUID == cur.uid {
            watchdogRebuilds = 0
            return [.log("watchdog: \(cur.track.videoId) still silent after \(Self.maxWatchdogRebuilds) rebuilds; skipping")]
                + giveUp(cur, now: now)
        }
        return [.log("watchdog: no progress for \(Int(quietFor)) s (phase \(snapshot.phase.rawValue)); rebuilding \(cur.track.videoId) at \(at) s")]
            + rebuild(cur, now: now)
    }

    // MARK: internals

    mutating func time(position: Double, buffered: [ClosedRange<Double>], now: Date) -> [PlayerAction] {
        snapshot.buffered = buffered
        if let target = seekTarget {
            guard seekObservationLands(position, target: target, now: now) else {
                // From before the seek (or an older chased seek): the bar stays at the target.
                staleObservation = position
                return []
            }
            unpin()
        }
        realPosition = position
        snapshot.position = position
        if abs(position - lastProgressPosition) > 0.05 {
            if snapshot.playing, snapshot.phase == .playing, position > lastProgressPosition {
                // Real playback: the watchdog's budget starts again.
                watchdogRebuilds = 0
                verifyPlaySince = nil
                if lastProgressPosition >= 0 { audioConfirmed = true }
            }
            lastProgressPosition = position
            if snapshot.playing { progressAt = now }
        }
        if let landing = seekLanding {
            if position > landing + 0.2 || position < landing - Self.seekLandWindow {
                // Playing on from the new spot (or somewhere else entirely): back to plain observations.
                seekLanding = nil
                if seekWaitSince != nil {
                    seekWaitSince = nil
                    if snapshot.playing, snapshot.phase == .playing || snapshot.phase == .stalled {
                        snapshot.phase = .playing
                        snapshot.buffering = false
                    }
                }
            } else {
                // Still at the new spot (seeking, or waiting for its data): never a step back from the target.
                snapshot.position = max(position, landing)
            }
        }
        if position >= 10 { youtubeQueryFailures = 0 }
        if position >= Self.failuresResetAfter {
            failedInARow = 0
            youtubeFailuresInARow = 0
        }
        var actions: [PlayerAction] = []
        if snapshot.phase == .playing, var s = session,
           let e = s.progress(now: now, position: position, duration: snapshot.duration, source: snapshot.source) {
            session = s
            actions.append(.report(e))
        }
        actions += preloadCheck(now: now)
        actions += crossfadeCheck(now: now)
        return actions
    }

    mutating func ended(advancedTo: String?, now: Date) -> [PlayerAction] {
        failedInARow = 0
        youtubeFailuresInARow = 0
        youtubeQueryFailures = 0
        clearTransitions()
        var actions = endSession(position: snapshot.duration > 0 ? snapshot.duration : realPosition)
        guard let cur = queue.current, cur.uid == loadedUID else { return actions }
        if queue.repeatMode == .one {
            actions += beginSession(cur.track)
            restartAtZero(now: now)
            quiet(now)
            resetWatch(now)
            actions.append(.restartCurrent)
            return actions
        }
        guard let target = nextIndex() else {
            // End of queue: stop at the end; the next play starts the song again.
            snapshot.playing = false
            snapshot.buffering = false
            snapshot.phase = .paused
            clearSeek()
            snapshot.position = snapshot.duration
            loadedUID = nil
            pendingStart = 0
            actions.append(.pause)
            return actions
        }
        let item = queue.items[target]
        if item.uid == cur.uid {
            actions += beginSession(cur.track)
            restartAtZero(now: now)
            actions.append(.restartCurrent)
            return actions
        }
        if let adv = advancedTo, adv == item.uid {
            // Gapless: the backend already plays the pre-inserted item.
            generation += 1
            resetForNewItem(item, now: now)
            snapshot.phase = .playing
            snapshot.playing = true
            snapshot.buffering = false
            preloaded = nil
            preloadDownloaded = false
            pending = (item.uid, true, 0)
            pendingAdvance = true
            actions += beginSession(item.track)
            actions.append(.adoptPreloaded(uid: item.uid, generation: generation))
            actions.append(.setIndex(target))
            return actions
        }
        pending = (item.uid, true, 0)
        pendingAdvance = true
        actions.append(.setIndex(target))
        return actions
    }

    mutating func next(auto: Bool, toastAtEnd: Bool, fade: Double, now: Date) -> [PlayerAction] {
        guard let target = nextIndex() else {
            var actions: [PlayerAction] = []
            if toastAtEnd { actions.append(.toast(Self.endOfQueueToast)) }
            snapshot.playing = false
            snapshot.buffering = false
            if snapshot.phase != .idle && snapshot.phase != .failed { snapshot.phase = .paused }
            actions.append(.pause)
            return actions
        }
        let item = queue.items[target]
        if item.uid == queue.current?.uid {
            var actions = endSession()
            actions += beginSession(item.track)
            if loadedUID == item.uid {
                restartAtZero(now: now)
                snapshot.playing = true
                actions.append(.restartCurrent)
            } else {
                actions += beginLoad(item, autoplay: true, startAt: 0, fade: 0, recovery: 0, now: now)
            }
            return actions
        }
        pending = (item.uid, true, fade)
        pendingAdvance = true
        return [.setIndex(target)]
    }

    /// Index of the item after the current one (repeat all wraps), nil at the end.
    func nextIndex() -> Int? {
        guard !queue.items.isEmpty else { return nil }
        if queue.items.indices.contains(queue.index + 1) { return queue.index + 1 }
        if queue.repeatMode == .all { return 0 }
        return nil
    }

    /// What to prepare next: never with repeat one, never the current item itself.
    func nextCandidate() -> QueueItem? {
        guard queue.repeatMode != .one, let i = nextIndex(), let cur = queue.current else { return nil }
        let item = queue.items[i]
        return item.uid == cur.uid ? nil : item
    }

    private func isYouTubeLikeFailure(_ cur: QueueItem) -> Bool {
        snapshot.source != .local && snapshot.source != .cache && !MediaID.isLocalId(cur.track.videoId)
    }

    mutating func itemFailed(now: Date) -> [PlayerAction] {
        // The loaded item (also right after a gapless advance, before the queue hop arrived: a failure of the item
        // the player just moved to must not be dropped).
        guard let cur = loadedItem() else { return [] }
        guard snapshot.playing else {
            // A paused player whose copy failed stays quiet (and never skips); the next play reloads.
            loadedUID = nil
            pendingStart = realPosition
            snapshot.phase = .paused
            snapshot.buffering = false
            return []
        }
        if snapshot.source == .local || snapshot.source == .plex || snapshot.source == .jellyfin {
            return fallBack(cur, now: now)
        }
        if snapshot.source == .cache, skipCacheFor != cur.track.videoId {
            skipCacheFor = cur.track.videoId
            return beginLoad(cur, autoplay: true, startAt: realPosition, fade: 0, recovery: recoveries, now: now, keepRecoveries: true)
        }
        if isYouTubeLikeFailure(cur) {
            youtubeQueryFailures += 1
        }
        if recoveries < Self.maxRecoveries {
            recoveries += 1
            return beginLoad(cur, autoplay: true, startAt: realPosition, fade: 0, recovery: recoveries, now: now, keepRecoveries: true)
        }
        return giveUp(cur, now: now)
    }

    mutating func loadFailed(_ error: YTPError, now: Date) -> [PlayerAction] {
        guard error != .cancelled, let cur = loadedItem() else { return [] }
        if case .notConfigured(let m) = error, m.hasPrefix("No audio source is on") {
            stopAfterFailure()
            return [.pause, .toast(m)]
        }
        guard snapshot.playing else {
            loadedUID = nil
            snapshot.phase = .paused
            snapshot.buffering = false
            return []
        }
        if case .network = error, !online, !networkWaitUsed {
            // Offline (airplane mode, a tunnel): keep the play intent and wait for the network rather than burning
            // the ladder; `setOnline` loads again at the same spot, `tick` gives up after `networkWait`.
            networkWaitUsed = true
            networkWaitSince = now
            snapshot.phase = .loading
            snapshot.buffering = true
            return []
        }
        if isYouTubeLikeFailure(cur) {
            youtubeQueryFailures += 1
        }
        switch error {
        case .network, .http, .urlRejected, .unavailable, .decoding:
            if recoveries < Self.maxRecoveries {
                recoveries += 1
                return beginLoad(cur, autoplay: true, startAt: realPosition, fade: 0, recovery: recoveries, now: now, keepRecoveries: true)
            }
        default:
            break
        }
        return giveUp(cur, now: now)
    }

    /// The loaded copy from a folder or a library failed: the same song plays from the next source (at the same spot
    /// for a library stream; a folder file may be another cut, so from the start), keeping the recovery budget.
    mutating func fallBack(_ cur: QueueItem, now: Date) -> [PlayerAction] {
        let source = snapshot.source
        sourceFailed(videoId: cur.track.videoId, source: source)
        let at = source == .local ? 0 : realPosition
        return beginLoad(cur, autoplay: true, startAt: at, fade: 0, recovery: recoveries, now: now, keepRecoveries: true)
    }

    mutating func giveUp(_ cur: QueueItem, now: Date) -> [PlayerAction] {
        let isYouTube = isYouTubeLikeFailure(cur)
        failedInARow += 1
        if isYouTube {
            youtubeFailuresInARow += 1
        }
        if failedInARow >= Self.maxFailedInARow {
            let shouldFallback = fallbackToCacheOnFailure
                && !inLocalCacheFallback
                && (youtubeFailuresInARow >= Self.maxFailedInARow || youtubeQueryFailures >= Self.maxFailedInARow)
            failedInARow = 0
            youtubeFailuresInARow = 0
            youtubeQueryFailures = 0
            if shouldFallback {
                inLocalCacheFallback = true
                clearTransitions()
                markProgress(now)
                return [.fallbackToLocalCache]
            }
            stopAfterFailure()
            return [.pause, .toast(Self.stoppedToast)]
        }
        if fallbackToCacheOnFailure
            && !inLocalCacheFallback
            && youtubeQueryFailures >= Self.maxFailedInARow
            && nextIndex() == nil {
            failedInARow = 0
            youtubeFailuresInARow = 0
            youtubeQueryFailures = 0
            inLocalCacheFallback = true
            clearTransitions()
            markProgress(now)
            return [.fallbackToLocalCache]
        }
        var actions: [PlayerAction] = [.toast(Self.skippingToast(cur.track.title))]
        actions += endSession()
        let n = next(auto: true, toastAtEnd: false, fade: 0, now: now)
        if nextIndex() == nil { stopAfterFailure() }
        actions += n
        return actions
    }

    mutating func stopAfterFailure() {
        inLocalCacheFallback = false
        clearTransitions()
        snapshot.playing = false
        snapshot.buffering = false
        snapshot.phase = .failed
        loadedUID = nil
        pendingStart = realPosition
    }

    mutating func preloadCheck(now: Date) -> [PlayerAction] {
        guard let cur = queue.current, cur.uid == loadedUID, let n = nextCandidate() else { return [] }
        let d = snapshot.duration
        guard d > 0, !snapshot.isLive else { return [] }
        let fullyLoaded = sourceIsLocal || (snapshot.buffered.last.map { $0.upperBound >= d - 1 } ?? false)
        let nearEnd = d - realPosition < Self.preloadWindow + crossfadeSeconds
        let eager = eagerPreload == n.uid && audioSince != nil
        guard fullyLoaded || nearEnd || eager else { return [] }
        let key = "\(n.uid)|\(budget.map(String.init) ?? "-")"
        if let p = preloaded, p.uid == n.uid {
            // A new budget rebuilds the prepared item, but never once it's downloaded or the boundary is close (the
            // pre-inserted item must be there and buffered when the song ends, above all in the background).
            if p.key == key || preloadDownloaded || d - realPosition < Self.preloadKeepNearEnd { return [] }
        } else if now < preloadRetryAt {
            return []
        }
        preloaded = (n.uid, key)
        preloadDownloaded = false
        eagerPreload = nil
        return [.preload(n.track, uid: n.uid, key: key)]
    }

    /// Preparing the next item failed (resolve or item): forget it, so it is tried again after `preloadRetryAfter`
    /// instead of leaving the boundary to a cold load.
    public mutating func preloadFailed(uid: String, now: Date) {
        guard preloaded?.uid == uid else { return }
        preloaded = nil
        preloadDownloaded = false
        preloadRetryAt = now.addingTimeInterval(Self.preloadRetryAfter)
    }

    /// The next item changed (queue edit): drop a stale preload, maybe prepare the new one.
    mutating func reconcilePreload(now: Date) -> [PlayerAction] {
        var actions: [PlayerAction] = []
        if let loaded = loadedUID {
            // Up next changed under the song that is playing (radio, play next, a queue edit): prepare the new next
            // song now rather than in the last minute.
            let next = nextCandidate()?.uid
            if let last = lastNext, last.loaded == loaded, last.next != next, let next { eagerPreload = next }
            lastNext = (loaded, next)
        }
        if let p = preloaded, p.uid != nextCandidate()?.uid {
            preloaded = nil
            preloadDownloaded = false
            actions.append(.cancelPreload)
        }
        actions += preloadCheck(now: now)
        return actions
    }

    mutating func crossfadeCheck(now: Date) -> [PlayerAction] {
        guard crossfadeSeconds > 0, snapshot.phase == .playing, crossfadeStartedFor != generation, pending == nil,
              queue.repeatMode != .one, queue.items.indices.contains(queue.index + 1), seekTarget == nil
        else { return [] }
        let d = snapshot.duration
        guard d >= crossfadeSeconds * 2 + 5 else { return [] }
        let remaining = d - realPosition
        guard remaining <= crossfadeSeconds, remaining > 0.2 else { return [] }
        crossfadeStartedFor = generation
        return next(auto: true, toastAtEnd: false, fade: remaining, now: now)
    }

    mutating func beginLoad(_ item: QueueItem, autoplay: Bool, startAt: Double, fade: Double, recovery: Int, now: Date,
                            keepRecoveries: Bool = false, rebuild: Bool = false) -> [PlayerAction] {
        generation += 1
        let sameItem = loadedUID == item.uid
        resetForNewItem(item, now: now, keepRecoveries: keepRecoveries)
        if !sameItem { skipCacheFor = nil }
        snapshot.phase = .loading
        snapshot.playing = autoplay
        snapshot.buffering = true
        snapshot.position = startAt
        realPosition = startAt
        snapshot.source = nil
        snapshot.streamKbps = nil
        snapshot.isLive = false
        snapshot.buffered = []
        pendingStart = 0
        // The backend seeks to a start past 0.5 s once the item is ready; the bar holds it until then.
        if startAt > 0.5 { pin(startAt, now: now) }
        if preloaded?.uid == item.uid || rebuild { preloaded = nil; preloadDownloaded = false }
        let req = LoadRequest(track: item.track, uid: item.uid, generation: generation, autoplay: autoplay, startAt: startAt,
                              fadeSeconds: fade, recovery: recovery, skipLocal: skipLocal.contains(item.track.videoId),
                              skipCache: skipCacheFor == item.track.videoId, rebuild: rebuild,
                              skipSources: skippedSources(for: item.track.videoId))
        return [.load(req)]
    }

    mutating func resetForNewItem(_ item: QueueItem, now: Date, keepRecoveries: Bool = false) {
        if !keepRecoveries { recoveries = 0 }
        if item.uid != loadedUID {
            networkWaitUsed = false
            watchdogRebuilds = 0
        }
        // Every load gives the player a fresh watchdog budget (the load timeout covers the load itself).
        progressAt = now
        lastProgressPosition = -1
        verifyPlaySince = nil
        haltedSince = nil
        haltKicks = 0
        stallSince = nil
        networkWaitSince = nil
        loadedUID = item.uid
        track = item.track
        audioConfirmed = false
        sourceAt = nil
        eagerPreload = nil
        // Nothing of the previous item carries over: no seek pin, no buffered ranges, position 0, its own duration
        // (from the track until the player reports the real one). Observations tagged with an older generation
        // are dropped in `handle`.
        clearSeek()
        snapshot.buffered = []
        crossfadeStartedFor = nil
        sourceIsLocal = false
        audioSince = nil
        loadStartedAt = now
        warmed = false
        watchTime = -1
        quiet(now)
        snapshot.currentUID = item.uid
        snapshot.duration = item.track.duration.map(Double.init) ?? 0
        snapshot.position = 0
        realPosition = 0
    }

    /// The current item is shown paused without loading anything (launch, queue edits while paused).
    mutating func showLazy(_ item: QueueItem, now: Date) {
        clearTransitions()
        loadedUID = nil
        track = item.track
        clearSeek()
        pendingStart = 0
        realPosition = 0
        snapshot.phase = .paused
        snapshot.playing = false
        snapshot.buffering = false
        snapshot.position = 0
        snapshot.duration = item.track.duration.map(Double.init) ?? 0
        snapshot.source = nil
        snapshot.streamKbps = nil
        snapshot.buffered = []
        snapshot.isLive = false
        snapshot.currentUID = item.uid
    }

    /// Forgets halts, stalls and network waits (nothing is loaded any more).
    mutating func clearTransitions() {
        haltedSince = nil
        haltKicks = 0
        stallSince = nil
        networkWaitSince = nil
    }

    mutating func goIdle() {
        clearTransitions()
        inLocalCacheFallback = false
        youtubeFailuresInARow = 0
        youtubeQueryFailures = 0
        pendingAdvance = false
        generation += 1
        loadedUID = nil
        track = nil
        preloaded = nil
        preloadDownloaded = false
        clearSeek()
        pending = nil
        realPosition = 0
        pendingStart = 0
        snapshot = PlayerSnapshot(qualityBudget: snapshot.qualityBudget, netKbps: snapshot.netKbps)
    }

    mutating func beginSession(_ track: Track) -> [PlayerAction] {
        let actions = endSession()
        session = ListeningSession(id: random.sessionID(), track: track)
        return actions
    }

    mutating func endSession(position: Double? = nil) -> [PlayerAction] {
        guard let s = session else { return [] }
        session = nil
        return [.report(s.end(position: position ?? realPosition, duration: snapshot.duration, source: snapshot.source))]
    }

    /// Repeat / restart of the loaded item: shown at 0 at once; the end-of-song observations still on their way
    /// until the backend's seek to 0 lands are ignored.
    mutating func restartAtZero(now: Date) {
        markProgress(now)
        clearSeek()
        pin(0, now: now)
        realPosition = 0
        snapshot.position = 0
        snapshot.buffered = snapshot.buffered.filter { $0.lowerBound <= 0.5 }
    }

    /// Pins the displayed position to a seek target (see `seekTarget`).
    mutating func pin(_ target: Double, now: Date) {
        seekGeneration += 1
        seekTarget = target
        seekLanding = target
        staleObservation = nil
        // The safety clock runs once the item is ready (a seek during a load waits for the load first).
        seekClock = audioSince != nil ? now : nil
    }

    /// The pinned seek reached the player (its completion, or a fitting observation).
    mutating func unpin() {
        seekTarget = nil
        seekClock = nil
        staleObservation = nil
    }

    /// Forgets every seek (a new item, idle).
    mutating func clearSeek() {
        unpin()
        seekLanding = nil
        seekWaitSince = nil
    }

    /// Whether a time observation made while pinned shows the player at (or past) the seek: near the target, or,
    /// after the safety timeout, playing somewhere (moving), or after the hard timeout anything.
    func seekObservationLands(_ position: Double, target: Double, now: Date) -> Bool {
        if abs(position - target) <= Self.seekLandWindow { return true }
        guard let clock = seekClock else { return false }
        let pinnedFor = now.timeIntervalSince(clock)
        if pinnedFor >= Self.seekPinHardTimeout { return true }
        if pinnedFor >= Self.seekPinTimeout, let last = staleObservation, abs(position - last) > 0.05 { return true }
        return false
    }

    mutating func quiet(_ now: Date) { quietUntil = now.addingTimeInterval(Self.quietWindow) }

    mutating func resetWatch(_ now: Date) {
        watchTime = -1
        watchSince = now
        stallSince = nil
    }
}
