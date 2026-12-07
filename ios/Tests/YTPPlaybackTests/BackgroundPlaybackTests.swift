import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

/// The rules that keep playback going when the source changes, the player halts or stalls, or an interruption ends,
/// while a real pause stays a pause (background playback, device report 2026-12).
@Suite struct BackgroundPlaybackTests {
    func isPreload(_ a: PlayerAction) -> Bool {
        if case .preload = a { return true }
        return false
    }

    // MARK: internal reloads keep the play intent

    @Test func internalReloadKeepsThePlayIntentAndPosition() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 42, buffered: [0...60]))
        // The stream broke mid-song (expired URL, failed to play to its end): reload at the same spot, still playing.
        let r = loads(h.event(.failed(generation: h.gen, message: "expired")))
        #expect(r.count == 1 && r[0].autoplay && r[0].startAt == 42 && r[0].recovery == 1)
        // A YouTube recovery may come from the cache copy that completed meanwhile (the cache isn't skipped).
        #expect(!r[0].skipCache)
        #expect(h.m.snapshot.playing && h.m.snapshot.phase == .loading)
        // The reloaded item becomes ready and plays on.
        h.event(.sourceResolved(generation: h.gen, source: .cache, kbps: 130, isLive: false, isLocal: true))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.seekCompleted(generation: h.gen, target: 42))
        h.event(.playing(generation: h.gen))
        #expect(h.m.snapshot.playing && h.m.snapshot.phase == .playing && h.m.snapshot.source == .cache)
        // Media services reset: rebuilt and reloaded, playing.
        h.event(.time(generation: h.gen, position: 50, buffered: []))
        let m = loads(h.m.mediaServicesReset(now: h.now))
        #expect(m.count == 1 && m[0].autoplay && m[0].startAt == 50)
    }

    @Test func aFailingCacheCopyIsSkippedOnItsReload() {
        var h = Harness()
        h.setQueue(3, play: true)
        h.event(.sourceResolved(generation: h.gen, source: .cache, kbps: 130, isLive: false, isLocal: true))
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 30, buffered: []))
        let r = loads(h.event(.failed(generation: h.gen, message: "bad file")))
        #expect(r.count == 1 && r[0].skipCache && r[0].autoplay && r[0].startAt == 30)
    }

    // MARK: a source change mid-song doesn't pause

    @Test func sourceChangeMidSongReloadsPlaying() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 75, buffered: []))
        let a = h.m.reloadSource(videoId: "vid0xxxxx", now: h.now)
        let l = loads(a)
        #expect(l.count == 1 && l[0].autoplay && l[0].startAt == 75)
        #expect(!a.contains(.pause))
        #expect(h.m.snapshot.playing)
        // The old item's late pause/halt (older generation) can't stop the new one.
        #expect(h.event(.paused(generation: h.gen - 1)).isEmpty)
        #expect(h.m.snapshot.playing)
    }

    @Test func aHaltIsNudgedThenReloadedNeverPaused() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 60, buffered: []))
        // The player's rate dropped to 0 although nobody paused it (an item swap, a route change settling).
        #expect(h.event(.halted(generation: h.gen)).isEmpty)
        #expect(h.m.snapshot.playing && h.m.snapshot.buffering && h.m.snapshot.phase == .stalled)
        h.advance(1)
        #expect(!h.m.tick(now: h.now, position: 60).contains(.play))
        h.advance(0.6)
        #expect(h.m.tick(now: h.now, position: 60).contains(.play))
        // It starts again: back to playing.
        h.event(.playing(generation: h.gen))
        #expect(h.m.snapshot.phase == .playing && !h.m.snapshot.buffering)
        // A halt that nudges don't fix reloads the item at the same spot, still playing.
        h.event(.halted(generation: h.gen))
        for _ in 0..<PlayerStateMachine.maxHaltKicks {
            h.advance(PlayerStateMachine.haltKickAfter)
            #expect(h.m.tick(now: h.now, position: 60) == [.play])
        }
        h.advance(PlayerStateMachine.haltKickAfter)
        let r = loads(h.m.tick(now: h.now, position: 60))
        #expect(r.count == 1 && r[0].autoplay && r[0].startAt == 60 && r[0].recovery == 1)
        #expect(h.m.snapshot.playing)
    }

    @Test func noNudgeWhileTheQueueHopsToTheNextSong() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 199, buffered: []))
        // The song ended without a prepared next item: the queue hop is on its way, the player sits at the end.
        let a = h.event(.ended(generation: h.gen, advancedTo: nil))
        #expect(setIndexes(a) == [1])
        #expect(h.event(.halted(generation: h.gen)).isEmpty)
        h.advance(5)
        #expect(!h.m.tick(now: h.now, position: 200).contains(.play))
        // The hop arrives: the next song loads with the play intent.
        let l = loads(h.m.queueChanged(Harness.queue(3, index: 1, version: 40), now: h.now))
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].autoplay)
    }

    @Test func aFailedIndexChangeWorksTheAdvanceOutAgainOnce() {
        var h = Harness()
        h.startPlaying(4)
        h.event(.time(generation: h.gen, position: 199, buffered: []))
        #expect(setIndexes(h.event(.ended(generation: h.gen, advancedTo: nil))) == [1])
        // The queue changed under the hop (autoplay off dropped the tail): the advance runs again on the new queue.
        let retry = h.m.indexChangeFailed(now: h.now)
        #expect(setIndexes(retry) == [1])
        #expect(h.m.indexChangeFailed(now: h.now).isEmpty, "only once")
        // The next item was removed while the hop was on its way: the refreshed queue comes first, then the advance
        // runs on it (to what is next now).
        var g = Harness()
        g.startPlaying(4)
        g.event(.time(generation: g.gen, position: 199, buffered: []))
        #expect(setIndexes(g.event(.ended(generation: g.gen, advancedTo: nil))) == [1])
        var q = Harness.queue(4, version: 50)
        q.items.remove(at: 1)
        #expect(loads(g.m.queueChanged(q, now: g.now)).isEmpty)
        let again = g.m.indexChangeFailed(now: g.now)
        #expect(setIndexes(again) == [1])
        let l = loads(g.m.queueChanged(Harness.queue(4, index: 2, version: 51), now: g.now))
        #expect(l.count == 1 && l[0].uid == "u2" && l[0].autoplay)
        // A failed "previous" isn't turned into an advance.
        var p = Harness()
        p.startPlaying(3, index: 1)
        p.event(.time(generation: p.gen, position: 2, buffered: []))
        #expect(setIndexes(p.m.userPrevious(now: p.now)) == [0])
        #expect(p.m.indexChangeFailed(now: p.now).isEmpty)
    }

    // MARK: a stall is not a pause

    @Test func aStallIsNotAPause() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 80, buffered: []))
        h.advance(5)
        _ = h.m.tick(now: h.now, position: 80)
        h.event(.waiting(generation: h.gen))
        #expect(h.m.snapshot.playing && h.m.snapshot.buffering && h.m.snapshot.phase == .stalled)
        h.advance(2.5)
        #expect(h.m.tick(now: h.now, position: 80) == [.stalled(streamKbps: 130)])
        #expect(h.m.snapshot.playing)
        // Data arrives: it plays on from where it was.
        h.advance(1)
        _ = h.m.tick(now: h.now, position: 80.4)
        #expect(h.m.snapshot.phase == .playing && !h.m.snapshot.buffering && h.m.snapshot.playing)
    }

    @Test func aStallThatNeverEndsReloadsAtTheSameSpot() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 90, buffered: []))
        h.advance(5)
        _ = h.m.tick(now: h.now, position: 90)
        h.advance(2.5)
        #expect(h.m.tick(now: h.now, position: 90) == [.stalled(streamKbps: 130)])
        var reload: [LoadRequest] = []
        for _ in 0..<50 where reload.isEmpty {
            h.advance(0.5)
            reload = loads(h.m.tick(now: h.now, position: 90))
        }
        #expect(reload.count == 1 && reload[0].autoplay && reload[0].startAt == 90 && reload[0].recovery == 1)
        #expect(h.m.snapshot.playing)
        // A local file is never reloaded (or skipped) for a stall; only the watchdog rebuilds it, from the same source,
        // once it has been silent for `watchdogAfter`.
        var l = Harness()
        l.setQueue(3, play: true)
        l.event(.sourceResolved(generation: l.gen, source: .local, kbps: nil, isLive: false, isLocal: true))
        l.event(.readyToPlay(generation: l.gen, duration: 200))
        l.event(.playing(generation: l.gen))
        l.event(.time(generation: l.gen, position: 10, buffered: []))
        l.advance(5)
        var any: [LoadRequest] = []
        for _ in 0..<18 {
            l.advance(0.5)
            any += loads(l.m.tick(now: l.now, position: 10))
        }
        #expect(any.isEmpty)
        l.advance(PlayerStateMachine.watchdogAfter - 14)
        any = loads(l.m.tick(now: l.now, position: 10))
        #expect(any.count == 1 && any[0].rebuild && !any[0].skipLocal && any[0].startAt == 10 && any[0].autoplay)
    }

    @Test func aLoadThatNeverProducesAudioRecovers() {
        var h = Harness()
        h.setQueue(3, play: true)
        h.advance(PlayerStateMachine.loadTimeout - 1)
        #expect(loads(h.m.tick(now: h.now, position: nil)).isEmpty)
        h.advance(1)
        let r = loads(h.m.tick(now: h.now, position: nil))
        #expect(r.count == 1 && r[0].autoplay && r[0].recovery == 1)
    }

    // MARK: interruptions

    @Test func interruptionEndedWithShouldResumeResumes() {
        var h = Harness()
        h.startPlaying(3)
        // The system's own pause of the player may reach the machine before the interruption notification.
        h.event(.halted(generation: h.gen))
        let began = h.m.interruptionBegan()
        #expect(began == [.pause])
        #expect(!h.m.snapshot.playing && h.m.interrupted && h.m.resumeAfterInterruption)
        // No nudges while interrupted.
        h.advance(5)
        #expect(!h.m.tick(now: h.now, position: 10).contains(.play))
        let ended = h.m.interruptionEnded(shouldResume: true, now: h.now)
        #expect(ended == [.play])
        #expect(h.m.snapshot.playing && !h.m.interrupted)
        // Without shouldResume it stays paused.
        _ = h.m.interruptionBegan()
        #expect(h.m.interruptionEnded(shouldResume: false, now: h.now).isEmpty)
        #expect(!h.m.snapshot.playing)
    }

    @Test func interruptionDuringALoadResumesTheLoadedItem() {
        var h = Harness()
        h.setQueue(3, play: true)
        _ = h.m.interruptionBegan()
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        #expect(h.m.snapshot.phase == .paused)
        #expect(h.m.interruptionEnded(shouldResume: true, now: h.now) == [.play])
        #expect(h.m.snapshot.playing)
    }

    // MARK: a user pause stays paused

    @Test func aUserPauseStaysPaused() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 33, buffered: []))
        #expect(h.m.userPause() == [.pause])
        h.event(.paused(generation: h.gen))
        #expect(!h.m.snapshot.playing && h.m.snapshot.phase == .paused)
        // Nothing internal turns it back on: halts, buffering, the watchdog, an interruption ending.
        #expect(h.event(.halted(generation: h.gen)).isEmpty)
        #expect(h.event(.waiting(generation: h.gen)).isEmpty)
        h.advance(30)
        let t = h.m.tick(now: h.now, position: 33)
        #expect(!t.contains(.play) && loads(t).isEmpty && !t.contains(.stalled(streamKbps: 130)))
        _ = h.m.interruptionBegan()
        #expect(h.m.interruptionEnded(shouldResume: true, now: h.now).isEmpty)
        #expect(!h.m.snapshot.playing && h.m.snapshot.phase == .paused)
        // A user pause during an interruption also wins over shouldResume.
        var i = Harness()
        i.startPlaying(3)
        _ = i.m.interruptionBegan()
        _ = i.m.userPause()
        #expect(i.m.interruptionEnded(shouldResume: true, now: i.now).isEmpty)
        #expect(!i.m.snapshot.playing)
    }

    // MARK: offline

    @Test func aLoadFailingOfflineWaitsForTheNetwork() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 120, buffered: []))
        _ = h.m.setOnline(false, now: h.now)
        let r = loads(h.event(.failed(generation: h.gen, message: "offline")))
        #expect(r.count == 1 && r[0].startAt == 120)
        // The reload can't resolve while offline: it waits, keeping the intent, without burning the ladder.
        let wait = h.event(.loadFailed(generation: h.gen, error: .network("offline")))
        #expect(wait.isEmpty)
        #expect(h.m.snapshot.playing && h.m.snapshot.phase == .loading)
        h.advance(5)
        #expect(loads(h.m.tick(now: h.now, position: nil)).isEmpty)
        // Back online: loads again at the same spot.
        let back = loads(h.m.setOnline(true, now: h.now))
        #expect(back.count == 1 && back[0].autoplay && back[0].startAt == 120 && back[0].recovery == r[0].recovery)
        // Offline for longer than the wait: the ladder takes over (it may skip to a song that plays offline).
        var o = Harness()
        o.startPlaying(3)
        _ = o.m.setOnline(false, now: o.now)
        _ = o.event(.loadFailed(generation: o.gen, error: .network("offline")))
        o.advance(PlayerStateMachine.networkWait)
        let ladder = loads(o.m.tick(now: o.now, position: nil))
        #expect(ladder.count == 1 && ladder[0].recovery == 1)
    }

    // MARK: preloading for the boundary

    @Test func aFailedPreloadIsTriedAgainSoon() {
        var h = Harness()
        h.startPlaying(3)
        let first = h.event(.time(generation: h.gen, position: 10, buffered: [0...199.5]))
        #expect(first.contains(where: isPreload))
        h.m.preloadFailed(uid: "u1", now: h.now)
        h.advance(1)
        #expect(!h.event(.time(generation: h.gen, position: 11, buffered: [0...199.5])).contains(where: isPreload))
        h.advance(PlayerStateMachine.preloadRetryAfter)
        #expect(h.event(.time(generation: h.gen, position: 21, buffered: [0...199.5])).contains(where: isPreload))
    }

    @Test func thePreparedNextItemIsKeptNearTheBoundary() {
        var h = Harness()
        h.startPlaying(3)
        #expect(h.event(.time(generation: h.gen, position: 185, buffered: [])).contains(where: isPreload))
        // A new budget 15 s before the end doesn't tear down the pre-inserted item.
        #expect(h.m.setQuality(budget: 48, netKbps: 100, now: h.now).isEmpty)
        // The boundary: the backend already plays it.
        let a = h.event(.ended(generation: h.gen, advancedTo: "u1"))
        #expect(a.contains(.adoptPreloaded(uid: "u1", generation: h.gen)))
        #expect(h.m.snapshot.playing && h.m.snapshot.phase == .playing)
    }
}
