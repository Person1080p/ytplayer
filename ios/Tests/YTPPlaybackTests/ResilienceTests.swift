import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

/// No state may need a relaunch (device report on 1.0.53: every switch between the music folder, Plex and the cache
/// left the player dead, and even Play didn't revive it). From every state a user play leads to a load or a play;
/// a wedged, failed or empty player is rebuilt; the watchdog rebuilds a silent player with the play intent.
@Suite struct ResilienceTests {
    func isPlayOrLoad(_ a: [PlayerAction]) -> Bool {
        a.contains(.play) || !loads(a).isEmpty
    }

    func logs(_ a: [PlayerAction]) -> [String] {
        a.compactMap { if case .log(let l) = $0 { return l } else { return nil } }
    }

    /// Plays the current item from `source` (resolved, ready, playing, at `at` s).
    func play(_ h: inout Harness, source: AudioSource, local: Bool, at: Double = 5) {
        h.event(.sourceResolved(generation: h.gen, source: source, kbps: local ? nil : 320, isLive: false, isLocal: local))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: at, buffered: [0...200]))
    }

    /// Harnesses in every state the machine can be in.
    func states() -> [(String, Harness)] {
        var out: [(String, Harness)] = []
        var lazy = Harness()
        lazy.setQueue(3, index: 1)
        out.append(("restored, nothing loaded", lazy))

        var loading = Harness()
        loading.setQueue(3, play: true)
        out.append(("loading", loading))

        var loadingPaused = loading
        _ = loadingPaused.m.userPause()
        out.append(("loading, paused", loadingPaused))

        var playing = Harness()
        playing.startPlaying(3)
        playing.event(.time(generation: playing.gen, position: 30, buffered: []))
        out.append(("playing", playing))

        var paused = playing
        _ = paused.m.userPause()
        paused.event(.paused(generation: paused.gen))
        out.append(("paused", paused))

        var stalled = playing
        stalled.event(.waiting(generation: stalled.gen))
        out.append(("stalled", stalled))

        var halted = playing
        halted.event(.halted(generation: halted.gen))
        out.append(("halted", halted))

        var failed = Harness()
        failed.setQueue(3, play: true)
        failed.event(.loadFailed(generation: failed.gen, error: .notConfigured(PlaybackSourceResolver.noSourceMessage)))
        out.append(("failed", failed))

        var offline = Harness()
        offline.setQueue(3, play: true)
        _ = offline.m.setOnline(false, now: offline.now)
        offline.event(.loadFailed(generation: offline.gen, error: .network("offline")))
        out.append(("waiting for the network", offline))

        var hop = playing
        hop.event(.time(generation: hop.gen, position: 199, buffered: []))
        hop.event(.ended(generation: hop.gen, advancedTo: nil))
        out.append(("queue hop that never arrived", hop))

        var end = Harness()
        end.startPlaying(1)
        end.event(.ended(generation: end.gen, advancedTo: nil))
        out.append(("end of queue", end))

        var interrupted = playing
        _ = interrupted.m.interruptionBegan()
        out.append(("interrupted", interrupted))

        var seeking = playing
        _ = seeking.m.userSeek(to: 120, now: seeking.now)
        out.append(("seek pinned", seeking))

        var idleAfterFailures = Harness()
        idleAfterFailures.startPlaying(3)
        for _ in 0..<PlayerStateMachine.maxFailedInARow * 3 {
            idleAfterFailures.event(.failed(generation: idleAfterFailures.gen, message: "x"))
            idleAfterFailures.event(.loadFailed(generation: idleAfterFailures.gen, error: .network("x")))
        }
        out.append(("stopped after failures", idleAfterFailures))
        return out
    }

    @Test func fromEveryStateAUserPlayLoadsOrPlays() {
        for (name, base) in states() {
            for later in [0.0, 1, 20, 120] {
                var h = base
                h.advance(later)
                let a = h.m.userPlay(now: h.now)
                #expect(isPlayOrLoad(a), "\(name) +\(later) s: \(a)")
                #expect(h.m.snapshot.playing, "\(name) +\(later) s: the play intent is on")
            }
        }
    }

    @Test func aPlayOnAnUnusablePlayerRebuildsFromEveryState() {
        for (name, base) in states() {
            var h = base
            h.advance(1)
            let a = h.m.userPlay(now: h.now, backendUsable: false)
            let l = loads(a)
            #expect(l.count == 1 && l[0].autoplay, "\(name): \(a)")
            #expect(h.m.snapshot.playing && h.m.snapshot.phase == .loading, "\(name)")
            // Something loaded already (not a first load): the pipeline is built again from scratch.
            if !base.m.snapshot.playing && base.m.loadedUID == nil { continue }
            if base.m.loadedUID != nil && base.m.snapshot.phase != .failed { #expect(l[0].rebuild, "\(name)") }
        }
    }

    @Test func aRebuildResumesAtTheLastKnownSpot() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 87, buffered: []))
        _ = h.m.userPause()
        h.event(.paused(generation: h.gen))
        let l = loads(h.m.userPlay(now: h.now, backendUsable: false))
        #expect(l.count == 1 && l[0].rebuild && l[0].startAt == 87 && l[0].uid == "u0" && l[0].autoplay)
        // A pinned seek wins over the stale position.
        var s = Harness()
        s.startPlaying(3)
        s.event(.time(generation: s.gen, position: 10, buffered: []))
        _ = s.m.userSeek(to: 150, now: s.now)
        let r = loads(s.m.userPlay(now: s.now, backendUsable: false))
        #expect(r.count == 1 && r[0].startAt == 150)
    }

    @Test func aPlayOnAPlayerThatShowsPlayingButIsSilentRebuilds() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 40, buffered: []))
        // Within a few seconds a play is just a play.
        h.advance(2)
        #expect(h.m.userPlay(now: h.now) == [.play])
        // The intent is on but nothing moved for `stuckAfter`: a play rebuilds instead of nudging a dead player.
        h.advance(PlayerStateMachine.stuckAfter)
        let a = h.m.userPlay(now: h.now)
        let l = loads(a)
        #expect(l.count == 1 && l[0].rebuild && l[0].startAt == 40)
        #expect(!logs(a).isEmpty)
    }

    // MARK: watchdog

    @Test func theWatchdogRebuildsASilentPlayerThenSkips() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 61, buffered: []))
        // The player lost its item (no time at all): nothing for `watchdogAfter`, then a rebuild at the same spot.
        var a: [PlayerAction] = []
        var t = 0.0
        while loads(a).isEmpty && t < 60 {
            h.advance(0.5)
            t += 0.5
            a = h.m.tick(now: h.now, position: nil)
        }
        #expect(t == PlayerStateMachine.watchdogAfter)
        var l = loads(a)
        #expect(l.count == 1 && l[0].rebuild && l[0].startAt == 61 && l[0].autoplay && l[0].uid == "u0")
        #expect(logs(a).first?.hasPrefix("watchdog") == true)
        // The rebuilt item never produces audio either: the load timeout takes it down the ladder first...
        h.advance(PlayerStateMachine.loadTimeout)
        l = loads(h.m.tick(now: h.now, position: nil))
        #expect(l.count == 1 && l[0].startAt == 61)
        // ...and after `maxWatchdogRebuilds` silent rebuilds the song is skipped.
        var skipped = false
        for _ in 0..<400 where !skipped {
            h.advance(0.5)
            let x = h.m.tick(now: h.now, position: nil)
            if !toasts(x).isEmpty || !setIndexes(x).isEmpty { skipped = true }
        }
        #expect(skipped)
    }

    @Test func theWatchdogLeavesGenuineWaitsAlone() {
        // Paused: never.
        var p = Harness()
        p.startPlaying(3)
        _ = p.m.userPause()
        p.event(.paused(generation: p.gen))
        p.advance(120)
        #expect(loads(p.m.tick(now: p.now, position: 30)).isEmpty)
        // A load within its timeout: the load timeout decides, not the watchdog.
        var l = Harness()
        l.setQueue(3, play: true)
        l.advance(PlayerStateMachine.loadTimeout - 1)
        #expect(loads(l.m.tick(now: l.now, position: nil)).isEmpty)
        // Waiting for the network.
        var o = Harness()
        o.setQueue(3, play: true)
        _ = o.m.setOnline(false, now: o.now)
        o.event(.loadFailed(generation: o.gen, error: .network("offline")))
        o.advance(PlayerStateMachine.networkWait - 1)
        #expect(loads(o.m.tick(now: o.now, position: nil)).isEmpty)
        // An interruption (a call): the play intent is off.
        var c = Harness()
        c.startPlaying(3)
        _ = c.m.interruptionBegan()
        c.advance(300)
        #expect(loads(c.m.tick(now: c.now, position: 30)).isEmpty)
        // Playing normally: the position moves, no rebuild ever.
        var n = Harness()
        n.startPlaying(3)
        var pos = 0.0
        for _ in 0..<200 {
            n.advance(0.5)
            pos += 0.5
            n.event(.time(generation: n.gen, position: pos, buffered: []))
            #expect(loads(n.m.tick(now: n.now, position: pos)).isEmpty)
        }
    }

    @Test func aPlayHandedToALoadedPlayerIsCheckedSooner() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 20, buffered: []))
        _ = h.m.userPause()
        h.event(.paused(generation: h.gen))
        #expect(h.m.userPlay(now: h.now) == [.play])
        // The player took the play but nothing moves: rebuilt after `playCheckAfter`, not the full watchdog time.
        h.advance(PlayerStateMachine.playCheckAfter - 0.5)
        #expect(loads(h.m.tick(now: h.now, position: 20)).isEmpty)
        h.advance(0.5)
        let l = loads(h.m.tick(now: h.now, position: 20))
        #expect(l.count == 1 && l[0].rebuild && l[0].startAt == 20)
    }

    @Test func aStuckQueueHopIsWorkedOutAgainThenRebuilt() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 199, buffered: []))
        #expect(setIndexes(h.event(.ended(generation: h.gen, advancedTo: nil))) == [1])
        // The hop never arrives (and the backend's halt is ignored while it is on its way).
        h.event(.halted(generation: h.gen))
        h.advance(PlayerStateMachine.watchdogAfter)
        let again = h.m.tick(now: h.now, position: nil)
        #expect(setIndexes(again) == [1])
        // Still nothing: the current item is rebuilt (it ends again and the advance runs on its end).
        h.advance(PlayerStateMachine.watchdogAfter)
        let l = loads(h.m.tick(now: h.now, position: nil))
        #expect(l.count == 1 && l[0].rebuild && l[0].uid == "u0")
        // A queue that finally arrives with the next song current loads it, playing.
        let n = loads(h.m.queueChanged(Harness.queue(3, index: 1, version: 50), now: h.now))
        #expect(n.count == 1 && n[0].uid == "u1" && n[0].autoplay)
    }

    // MARK: source transitions (folder → Plex → cache → YouTube)

    @Test func sourceTransitionsAtBoundariesNeverLeaveItDead() {
        var h = Harness()
        h.setQueue(4, play: true)
        play(&h, source: .local, local: true)
        // A folder file is fully local: the next song (Plex) is prepared at once.
        let pre = h.m.preloaded
        #expect(pre?.uid == "u1")
        // Gapless into the prepared Plex item.
        h.event(.time(generation: h.gen, position: 199.9, buffered: [0...200]))
        let adv = h.event(.ended(generation: h.gen, advancedTo: "u1"))
        #expect(adv.contains(.adoptPreloaded(uid: "u1", generation: h.gen)) && setIndexes(adv) == [1])
        #expect(h.m.snapshot.playing)
        #expect(loads(h.m.queueChanged(Harness.queue(4, index: 1, version: 10), now: h.now)).isEmpty)
        h.event(.sourceResolved(generation: h.gen, source: .plex, kbps: 320, isLive: false, isLocal: false))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 3, buffered: [0...40]))
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.source == .plex)
        #expect(h.m.userPlay(now: h.now) == [.play])
        // Plex → cache without a prepared item (the preload failed): a cold load at the boundary, still playing.
        h.m.preloadFailed(uid: "u2", now: h.now)
        h.event(.time(generation: h.gen, position: 199.5, buffered: [0...200]))
        #expect(setIndexes(h.event(.ended(generation: h.gen, advancedTo: nil))) == [2])
        var l = loads(h.m.queueChanged(Harness.queue(4, index: 2, version: 11), now: h.now))
        #expect(l.count == 1 && l[0].uid == "u2" && l[0].autoplay && l[0].startAt == 0)
        play(&h, source: .cache, local: true, at: 1)
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.source == .cache && h.m.snapshot.playing)
        // Cache → YouTube: the old item's late events (older generation) can't stop the new one.
        h.event(.time(generation: h.gen, position: 199.5, buffered: [0...200]))
        let old = h.gen
        let hop = h.event(.ended(generation: h.gen, advancedTo: nil))
        if setIndexes(hop) == [3] {
            l = loads(h.m.queueChanged(Harness.queue(4, index: 3, version: 12), now: h.now))
        } else {
            l = loads(hop)
        }
        #expect(l.count == 1 && l[0].uid == "u3" && l[0].autoplay)
        #expect(h.event(.paused(generation: old)).isEmpty && h.event(.failed(generation: old, message: "late")).isEmpty)
        play(&h, source: .youtube, local: false, at: 2)
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.source == .youtube && h.m.snapshot.playing)
        // At no point did the watchdog have to step in, and a play is a play.
        #expect(h.m.watchdogRebuilds == 0)
        #expect(h.m.userPlay(now: h.now) == [.play])
    }

    @Test func sourceTransitionsMidSongKeepPlayingAndRecover() {
        var h = Harness()
        h.startPlaying(3)
        play(&h, source: .local, local: true, at: 50)
        // The source sheet moves the song from the folder to Plex mid-song: reloaded at the same spot, playing.
        var l = loads(h.m.reloadSource(videoId: "vid0xxxxx", now: h.now))
        #expect(l.count == 1 && l[0].startAt == 50 && l[0].autoplay)
        h.event(.sourceResolved(generation: h.gen, source: .plex, kbps: 320, isLive: false, isLocal: false))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.seekCompleted(generation: h.gen, target: 50))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 51, buffered: []))
        #expect(h.m.snapshot.phase == .playing && h.m.snapshot.position == 51)
        // The Plex stream breaks: recovery at the same spot; this time the cache copy answers.
        l = loads(h.event(.failed(generation: h.gen, message: "connection lost")))
        #expect(l.count == 1 && l[0].startAt == 51 && l[0].autoplay && !l[0].skipCache)
        h.event(.sourceResolved(generation: h.gen, source: .cache, kbps: 130, isLive: false, isLocal: true))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.seekCompleted(generation: h.gen, target: 51))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 52, buffered: [0...200]))
        #expect(h.m.snapshot.source == .cache && h.m.snapshot.playing)
        // The cache file fails: YouTube itself, same spot.
        l = loads(h.event(.failed(generation: h.gen, message: "bad file")))
        #expect(l.count == 1 && l[0].skipCache && l[0].startAt == 52 && l[0].autoplay)
        // That load is cancelled under it by a transport (not by a newer load): it must still report back. The
        // engine turns that into a load failure, which goes down the ladder instead of loading forever.
        let r = loads(h.event(.loadFailed(generation: h.gen, error: .unavailable("The song stopped loading"))))
        #expect(r.count == 1 && r[0].autoplay)
        // And if the backend goes silent at any point after a switch, a play rebuilds it.
        h.event(.sourceResolved(generation: h.gen, source: .youtube, kbps: 130, isLive: false, isLocal: false))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.advance(1)
        let p = loads(h.m.userPlay(now: h.now, backendUsable: false))
        #expect(p.count == 1 && p[0].rebuild)
    }

    // MARK: toggle

    @Test func togglePlayPause() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 10, buffered: []))
        h.advance(1)
        #expect(h.m.userToggle(now: h.now) == [.pause])
        h.event(.paused(generation: h.gen))
        #expect(!h.m.snapshot.playing)
        #expect(h.m.userToggle(now: h.now) == [.play])
        #expect(h.m.snapshot.playing)
        // Shows playing but is silent: the press is meant to get sound, so it rebuilds instead of pausing.
        h.advance(PlayerStateMachine.stuckAfter + 1)
        let l = loads(h.m.userToggle(now: h.now))
        #expect(l.count == 1 && l[0].rebuild && h.m.snapshot.playing)
        // A fresh load (just tapped, buffering) is paused by a toggle like anything else.
        var f = Harness()
        f.setQueue(3, play: true)
        f.advance(2)
        #expect(f.m.userToggle(now: f.now) == [.pause])
        #expect(!f.m.snapshot.playing)
        // Restored queue, nothing loaded: a toggle loads and plays at the saved spot.
        var r = Harness()
        r.setQueue(3, index: 2)
        r.m.restorePosition(33, uid: "u2")
        let rl = loads(r.m.userToggle(now: r.now))
        #expect(rl.count == 1 && rl[0].uid == "u2" && rl[0].startAt == 33 && rl[0].autoplay)
        // Playing with an unusable player: toggle plays (rebuild), it doesn't pause a player that makes no sound.
        var u = Harness()
        u.startPlaying(3)
        u.event(.time(generation: u.gen, position: 70, buffered: []))
        u.advance(1)
        let ul = loads(u.m.userToggle(now: u.now, backendUsable: false))
        #expect(ul.count == 1 && ul[0].rebuild && ul[0].startAt == 70)
    }

    // MARK: song radio

    @Test func radioOnTheCurrentSongKeepsItPlaying() {
        var h = Harness()
        h.startPlaying(3, index: 1)
        h.event(.time(generation: h.gen, position: 95, buffered: [0...200]))
        let gen = h.gen
        // The queue manager kept the current item (same uid) and replaced only what comes after it.
        var q = Harness.queue(3, index: 1, version: 30)
        q.items = Array(q.items.prefix(2)) + (0..<30).map {
            QueueItem(uid: "r\($0)", track: Track(videoId: "radio\($0)xxxx", title: "R\($0)", artist: "B", duration: 180))
        }
        let a = h.m.queueChanged(q, now: h.now)
        #expect(loads(a).isEmpty && !a.contains(.pause) && !a.contains(.stopAudio) && !a.contains(.restartCurrent))
        #expect(h.gen == gen && h.m.snapshot.position == 95 && h.m.snapshot.playing && h.m.snapshot.phase == .playing)
        #expect(h.m.snapshot.currentUID == "u1")
        // The prepared next item follows the new up next.
        h.event(.time(generation: h.gen, position: 175, buffered: [0...200]))
        #expect(h.m.preloaded?.uid == "r0")
    }

    @Test func radioOnAnotherSongPlaysItFromTheStart() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 95, buffered: []))
        var q = Harness.queue(1, version: 31)
        q.items = [QueueItem(uid: "seed", track: Track(videoId: "seedxxxxxxx", title: "S", artist: "B", duration: 200))]
            + (0..<30).map { QueueItem(uid: "r\($0)", track: Track(videoId: "radio\($0)xxxx", title: "R\($0)", artist: "B")) }
        let l = loads(h.m.queueChanged(q, play: true, now: h.now))
        #expect(l.count == 1 && l[0].uid == "seed" && l[0].startAt == 0 && l[0].autoplay)
    }
}

@Suite struct ResolverResilienceTests {
    final class HangingLibrary: LibrarySource, @unchecked Sendable {
        let id: LibrarySourceId
        let cancelled: Bool
        init(_ id: LibrarySourceId, cancelled: Bool = false) { self.id = id; self.cancelled = cancelled }
        func isReady() async -> Bool { true }
        func search(_ query: String, limit: Int) async throws -> [Track] { [] }
        func choice(for track: Track) async throws -> LibraryChoice { LibraryChoice() }
        func setMatch(videoId: String, itemId: String) async throws -> Track { throw YTPError.notFound("x") }
        func clearMatch(videoId: String, mode: LibraryChoice.Mode) async throws {}
        func findItem(for track: Track) async throws -> LibraryItem? {
            if cancelled { throw YTPError.cancelled }
            // An unreachable server that ignores cancellation for a long time.
            let until = Date().addingTimeInterval(5)
            while Date() < until { usleep(10_000) }
            return nil
        }
        func stream(for item: LibraryItem, budgetKbps: Int?) async throws -> LibraryStream { throw YTPError.notFound("x") }
    }

    let track = Track(videoId: "dQw4w9WgXcQ", title: "Song", artist: "Band", duration: 200)

    func make(_ plex: any LibrarySource, timeout: Double) -> PlaybackSourceResolver {
        let cache = AudioCacheStore(directory: tempDir(), settings: MemoryKV([SettingsKey.audioCacheHours: "3"]))
        return PlaybackSourceResolver(planner: FakePlanner(order: [.plex, .youtube]),
                                      libraries: [plex, FakeLibrary(.jellyfin), FakeLibrary(.local)], folder: FakeFolder(root: nil),
                                      cache: cache, youtube: FakeYouTube(), deferred: FakeDeferred(), missing: FakeMissing(),
                                      libraryLegTimeout: timeout)
    }

    @Test func aLibraryThatNeverAnswersDoesNotHoldTheWalk() async throws {
        let r = make(HangingLibrary(.plex), timeout: 0.2)
        let started = Date()
        let s = try await r.resolve(track, budgetKbps: nil)
        #expect(s.audioSource == .youtube)
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test func aStrayCancellationFromALegIsAFailureNotASilentStop() async throws {
        // The lookup threw `.cancelled` although nobody cancelled the load: the walk goes on to YouTube.
        let r = make(HangingLibrary(.plex, cancelled: true), timeout: 5)
        #expect(try await r.resolve(track, budgetKbps: nil).audioSource == .youtube)
        // A real cancellation still ends the walk quietly.
        let t = Task { try await make(HangingLibrary(.plex), timeout: 10).resolve(track, budgetKbps: nil) }
        t.cancel()
        await #expect(throws: (any Error).self) { _ = try await t.value }
    }
}
