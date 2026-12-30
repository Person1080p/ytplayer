import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

struct Harness {
    var m = PlayerStateMachine(random: SeededRandom(seed: 7))
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var version = 0

    static func queue(_ n: Int, index: Int = 0, repeatMode: RepeatMode = .off, version: Int = 1) -> Queue {
        Queue(items: (0..<n).map { QueueItem(uid: "u\($0)", track: Track(videoId: "vid\($0)xxxxx", title: "T\($0)", artist: "A", duration: 200)) },
              index: index, version: version, repeatMode: repeatMode)
    }

    mutating func advance(_ s: Double) { now += s }

    @discardableResult
    mutating func setQueue(_ n: Int, index: Int = 0, repeatMode: RepeatMode = .off, play: Bool = false) -> [PlayerAction] {
        version += 1
        return m.queueChanged(Self.queue(n, index: index, repeatMode: repeatMode, version: version), play: play, now: now)
    }

    @discardableResult
    mutating func event(_ e: BackendEvent) -> [PlayerAction] { m.handle(e, now: now) }

    var gen: Int { m.generation }

    /// Loads the current item and reports it playing.
    @discardableResult
    mutating func startPlaying(_ n: Int = 3, index: Int = 0, repeatMode: RepeatMode = .off) -> [PlayerAction] {
        var a = setQueue(n, index: index, repeatMode: repeatMode, play: true)
        a += event(.sourceResolved(generation: gen, source: .youtube, kbps: 130, isLive: false, isLocal: false))
        a += event(.readyToPlay(generation: gen, duration: 200))
        a += event(.playing(generation: gen))
        return a
    }
}

func loads(_ a: [PlayerAction]) -> [LoadRequest] {
    a.compactMap { if case .load(let r) = $0 { return r } else { return nil } }
}
func toasts(_ a: [PlayerAction]) -> [String] {
    a.compactMap { if case .toast(let t) = $0 { return t } else { return nil } }
}
func reports(_ a: [PlayerAction]) -> [PlaybackEvent.Kind] {
    a.compactMap { if case .report(let e) = $0 { return e.event } else { return nil } }
}
func setIndexes(_ a: [PlayerAction]) -> [Int] {
    a.compactMap { if case .setIndex(let i) = $0 { return i } else { return nil } }
}

@Suite struct StateMachineTests {
    @Test func launchRestoresPausedWithoutLoading() {
        var h = Harness()
        let a = h.setQueue(3, index: 1)
        #expect(loads(a).isEmpty)
        #expect(h.m.snapshot.phase == .paused)
        #expect(!h.m.snapshot.playing)
        #expect(h.m.snapshot.currentUID == "u1")
        #expect(h.m.snapshot.duration == 200)
        let p = h.m.userPlay(now: h.now)
        let l = loads(p)
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].autoplay && l[0].recovery == 0)
        #expect(h.m.snapshot.phase == .loading && h.m.snapshot.playing && h.m.snapshot.buffering)
    }

    @Test func previousFollowsTheFourSecondRule() {
        var h = Harness()
        h.startPlaying(3, index: 1)
        h.event(.time(generation: h.gen, position: 10, buffered: []))
        #expect(h.m.userPrevious(now: h.now) == [.seek(0)])
        h.event(.seekCompleted(generation: h.gen, target: 0))
        h.event(.time(generation: h.gen, position: 3, buffered: []))
        #expect(setIndexes(h.m.userPrevious(now: h.now)) == [0])
        var first = Harness()
        first.startPlaying(3, index: 0)
        first.event(.time(generation: first.gen, position: 1, buffered: []))
        #expect(first.m.userPrevious(now: first.now) == [.seek(0)])
    }

    @Test func endOfQueueToastOnlyForUserNext() {
        var h = Harness()
        h.startPlaying(2, index: 1)
        let user = h.m.userNext(toastAtEnd: true, now: h.now)
        #expect(toasts(user) == [PlayerStateMachine.endOfQueueToast])
        #expect(user.contains(.pause))
        var r = Harness()
        r.startPlaying(2, index: 1)
        let remote = r.m.userNext(toastAtEnd: false, now: r.now)
        #expect(toasts(remote).isEmpty)
        var e = Harness()
        e.startPlaying(2, index: 1)
        let ended = e.event(.ended(generation: e.gen, advancedTo: nil))
        #expect(toasts(ended).isEmpty)
        #expect(reports(ended) == [.end])
        #expect(!e.m.snapshot.playing)
        #expect(e.m.loadedUID == nil)
        #expect(loads(e.m.userPlay(now: e.now)).first?.startAt == 0)
    }

    @Test func recoveryLadderThenSkipThenStopAfterThree() {
        var h = Harness()
        h.startPlaying(4)
        h.event(.time(generation: h.gen, position: 12, buffered: []))
        let r1 = loads(h.event(.failed(generation: h.gen, message: "x")))
        #expect(r1.count == 1 && r1[0].recovery == 1 && r1[0].startAt == 12 && r1[0].uid == "u0")
        let r2 = loads(h.event(.failed(generation: h.gen, message: "x")))
        #expect(r2.count == 1 && r2[0].recovery == 2)
        let skip = h.event(.failed(generation: h.gen, message: "x"))
        #expect(toasts(skip) == [PlayerStateMachine.skippingToast("T0")])
        #expect(setIndexes(skip) == [1])
        #expect(h.m.failedInARow == 1)
        // The queue moves on; the next song fails three times as well.
        let l = loads(h.m.queueChanged(Harness.queue(4, index: 1, version: 10), now: h.now))
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].autoplay && l[0].recovery == 0)
        for _ in 0..<2 { _ = h.event(.failed(generation: h.gen, message: "x")) }
        #expect(setIndexes(h.event(.failed(generation: h.gen, message: "x"))) == [2])
        _ = h.m.queueChanged(Harness.queue(4, index: 2, version: 11), now: h.now)
        for _ in 0..<2 { _ = h.event(.failed(generation: h.gen, message: "x")) }
        let stop = h.event(.failed(generation: h.gen, message: "x"))
        #expect(toasts(stop) == [PlayerStateMachine.stoppedToast])
        #expect(setIndexes(stop).isEmpty)
        #expect(stop.contains(.pause))
        #expect(h.m.failedInARow == 0)
        #expect(!h.m.snapshot.playing)
    }

    @Test func failuresResetAfterThirtySecondsAndOnUserPlay() {
        var h = Harness()
        h.startPlaying(4)
        for _ in 0..<3 { _ = h.event(.failed(generation: h.gen, message: "x")) }
        #expect(h.m.failedInARow == 1)
        _ = h.m.queueChanged(Harness.queue(4, index: 1, version: 10), now: h.now)
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 31, buffered: []))
        #expect(h.m.failedInARow == 0)
    }

    @Test func pausedPlayerNeverSkipsOnError() {
        var h = Harness()
        h.startPlaying(3)
        _ = h.m.userPause()
        let a = h.event(.failed(generation: h.gen, message: "x"))
        #expect(a.isEmpty)
        #expect(h.m.loadedUID == nil)
        #expect(h.m.queue.index == 0)
        #expect(loads(h.m.userPlay(now: h.now)).count == 1)
    }

    @Test func staleGenerationsAreIgnored() {
        var h = Harness()
        h.startPlaying(3)
        let old = h.gen
        _ = h.m.queueChanged(Harness.queue(3, index: 1, version: 10), now: h.now)
        #expect(h.gen == old + 1)
        #expect(h.event(.playing(generation: old)).isEmpty)
        #expect(h.event(.failed(generation: old, message: "x")).isEmpty)
        #expect(h.event(.ended(generation: old, advancedTo: nil)).isEmpty)
        #expect(h.m.snapshot.phase == .loading)
    }

    @Test func seekTargetIsPinnedUntilItsSeekCompletes() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        #expect(h.m.userSeek(to: 300, now: h.now) == [.seek(199.5)])   // clamped to duration - 0.5
        #expect(h.m.userSeek(to: 100, now: h.now) == [.seek(100)])
        #expect(h.m.snapshot.position == 100)
        h.event(.time(generation: h.gen, position: 5.5, buffered: []))
        #expect(h.m.snapshot.position == 100)
        h.event(.seekCompleted(generation: h.gen, target: 199.5))   // the older seek finishing
        h.event(.time(generation: h.gen, position: 5.6, buffered: []))
        #expect(h.m.snapshot.position == 100)
        h.event(.seekCompleted(generation: h.gen, target: 100))
        h.event(.time(generation: h.gen, position: 100.5, buffered: []))
        #expect(h.m.snapshot.position == 100.5)
        #expect(h.m.userSeek(to: .nan, now: h.now).isEmpty)
    }

    @Test func stallWatchdogThresholdsAndQuietWindow() {
        var h = Harness()
        h.startPlaying(3)
        // Start of the song: held at 0 needs 5 s after audio began arriving, and the 4 s quiet window applies.
        _ = h.m.tick(now: h.now, position: 0)
        h.advance(4.5)
        #expect(h.m.tick(now: h.now, position: 0).isEmpty)
        h.advance(1)
        let s = h.m.tick(now: h.now, position: 0)
        #expect(s == [.stalled(streamKbps: 130)])
        #expect(h.m.snapshot.buffering)
        h.advance(0.5)
        #expect(h.m.tick(now: h.now, position: 0).isEmpty, "each stall counted once")
        // Mid-song: 2 s without moving.
        h.advance(1)
        _ = h.m.tick(now: h.now, position: 50)
        #expect(!h.m.snapshot.buffering)
        h.advance(1.5)
        #expect(!h.m.tick(now: h.now, position: 50).contains(.stalled(streamKbps: 130)))
        h.advance(1)
        #expect(h.m.tick(now: h.now, position: 50) == [.stalled(streamKbps: 130)])
        // After a seek the quiet window holds it off.
        _ = h.m.userSeek(to: 120, now: h.now)
        _ = h.m.tick(now: h.now, position: 120)
        h.advance(3)
        #expect(h.m.tick(now: h.now, position: 120).isEmpty)
        // Paused: never a stall.
        _ = h.m.userPause()
        h.advance(10)
        #expect(h.m.tick(now: h.now, position: 120).isEmpty)
    }

    @Test func preloadTriggersOnceAndRedoesOnlyForANewBudget() {
        var h = Harness()
        h.startPlaying(3)
        #expect(h.event(.time(generation: h.gen, position: 100, buffered: [0...120])).filter { if case .preload = $0 { return true }; return false }.isEmpty)
        let a = h.event(.time(generation: h.gen, position: 171, buffered: [0...190]))
        #expect(a.contains(.preload(Harness.queue(3).items[1].track, uid: "u1", key: "u1|-")))
        #expect(h.event(.time(generation: h.gen, position: 172, buffered: [0...190])).isEmpty)
        let b = h.m.setQuality(budget: 96, netKbps: 200, now: h.now)
        #expect(b == [.preload(Harness.queue(3).items[1].track, uid: "u1", key: "u1|96")])
        h.event(.preloadDownloaded(uid: "u1"))
        #expect(h.m.setQuality(budget: 48, netKbps: 100, now: h.now).isEmpty)
        // Fully downloaded current song: preload right away.
        var f = Harness()
        f.startPlaying(3)
        #expect(f.event(.time(generation: f.gen, position: 10, buffered: [0...199.5])).contains { if case .preload = $0 { return true }; return false })
        // Local source: preload at once.
        var l = Harness()
        l.setQueue(3, play: true)
        l.event(.sourceResolved(generation: l.gen, source: .local, kbps: nil, isLive: false, isLocal: true))
        #expect(l.event(.readyToPlay(generation: l.gen, duration: 200)).contains { if case .preload = $0 { return true }; return false })
    }

    @Test func queueEditCancelsAStalePreload() {
        var h = Harness()
        h.startPlaying(3)
        _ = h.event(.time(generation: h.gen, position: 180, buffered: []))
        var q = Harness.queue(3, version: 20)
        q.items.remove(at: 1)
        let a = h.m.queueChanged(q, now: h.now)
        #expect(a.first == .cancelPreload)
        #expect(a.contains(.preload(q.items[1].track, uid: "u2", key: "u2|-")))
        #expect(loads(a).isEmpty)
    }

    @Test func gaplessAdvanceAdoptsThePreloadedItem() {
        var h = Harness()
        h.startPlaying(3)
        _ = h.event(.time(generation: h.gen, position: 180, buffered: []))
        let old = h.gen
        let a = h.event(.ended(generation: old, advancedTo: "u1"))
        #expect(a.contains(.adoptPreloaded(uid: "u1", generation: old + 1)))
        #expect(setIndexes(a) == [1])
        #expect(reports(a) == [.end])
        #expect(h.m.snapshot.currentUID == "u1")
        let follow = h.m.queueChanged(Harness.queue(3, index: 1, version: 30), now: h.now)
        #expect(loads(follow).isEmpty)
        #expect(reports(h.event(.playing(generation: h.gen))) == [.start])
    }

    @Test func endedWithoutPreloadAdvancesThroughTheQueue() {
        var h = Harness()
        h.startPlaying(3)
        let a = h.event(.ended(generation: h.gen, advancedTo: nil))
        #expect(setIndexes(a) == [1])
        // An intermediate queue from before the index change doesn't reload the old song.
        #expect(loads(h.m.queueChanged(Harness.queue(4, index: 0, version: 30), now: h.now)).isEmpty)
        let l = loads(h.m.queueChanged(Harness.queue(4, index: 1, version: 31), now: h.now))
        #expect(l.count == 1 && l[0].uid == "u1" && l[0].autoplay)
    }

    @Test func repeatOneAndAll() {
        var one = Harness()
        one.startPlaying(3, repeatMode: .one)
        _ = one.event(.time(generation: one.gen, position: 190, buffered: [0...199]))
        #expect(one.m.preloaded == nil, "repeat one never preloads")
        let a = one.event(.ended(generation: one.gen, advancedTo: nil))
        #expect(a.contains(.restartCurrent))
        #expect(setIndexes(a).isEmpty)
        #expect(reports(a) == [.end])
        #expect(one.m.session != nil)
        // The next button still goes to the next song.
        #expect(setIndexes(one.m.userNext(now: one.now)) == [1])

        var all = Harness()
        all.startPlaying(3, index: 2, repeatMode: .all)
        #expect(setIndexes(all.event(.ended(generation: all.gen, advancedTo: nil))) == [0])
        var single = Harness()
        single.startPlaying(1, repeatMode: .all)
        #expect(single.event(.ended(generation: single.gen, advancedTo: nil)).contains(.restartCurrent))
    }

    @Test func reportCadence() {
        var h = Harness()
        let a = h.startPlaying(3)
        #expect(reports(a) == [.start])
        h.advance(10)
        #expect(reports(h.event(.time(generation: h.gen, position: 10, buffered: []))).isEmpty)
        h.advance(6)
        #expect(reports(h.event(.time(generation: h.gen, position: 16, buffered: []))) == [.progress])
        // Playing again after a pause doesn't send a second start.
        _ = h.m.userPause()
        h.event(.paused(generation: h.gen))
        _ = h.m.userPlay(now: h.now)
        #expect(reports(h.event(.playing(generation: h.gen))).isEmpty)
    }

    @Test func emptyQueueGoesIdle() {
        var h = Harness()
        h.startPlaying(2)
        let a = h.m.queueChanged(Queue(items: [], index: 0, version: 50), now: h.now)
        #expect(a.contains(.stopAudio))
        #expect(reports(a) == [.end])
        #expect(h.m.snapshot.phase == .idle)
        #expect(h.m.snapshot.currentUID == nil)
    }

    @Test func loadFailuresPermanentSkipTransientRecover() {
        var h = Harness()
        h.setQueue(3, play: true)
        let r = loads(h.event(.loadFailed(generation: h.gen, error: .network("offline"))))
        #expect(r.count == 1 && r[0].recovery == 1)
        let skip = h.event(.loadFailed(generation: h.gen, error: .notFound("Not found in YouTube. Pick a copy with ⋯ → Change audio source.")))
        #expect(setIndexes(skip) == [1])
        #expect(toasts(skip) == [PlayerStateMachine.skippingToast("T0")])
        var off = Harness()
        off.setQueue(3, play: true)
        let stop = off.event(.loadFailed(generation: off.gen, error: .notConfigured(PlaybackSourceResolver.noSourceMessage)))
        #expect(toasts(stop) == [PlaybackSourceResolver.noSourceMessage])
        #expect(setIndexes(stop).isEmpty)
        #expect(!off.m.snapshot.playing)
    }

    @Test func localFileFailureRetriesWithoutTheFolder() {
        var h = Harness()
        h.setQueue(3, play: true)
        h.event(.sourceResolved(generation: h.gen, source: .local, kbps: nil, isLive: false, isLocal: true))
        h.event(.playing(generation: h.gen))
        let l = loads(h.event(.failed(generation: h.gen, message: "x")))
        #expect(l.count == 1 && l[0].skipLocal && l[0].recovery == 0)
        #expect(h.m.recoveries == 0)
    }

    @Test func crossfadeStartsTheNextSongEarly() {
        var h = Harness()
        h.m.setCrossfade(6)
        h.startPlaying(3)
        #expect(setIndexes(h.event(.time(generation: h.gen, position: 190, buffered: []))).isEmpty)
        let a = h.event(.time(generation: h.gen, position: 195, buffered: []))
        #expect(setIndexes(a) == [1])
        #expect(setIndexes(h.event(.time(generation: h.gen, position: 195.5, buffered: []))).isEmpty, "started once")
        let l = loads(h.m.queueChanged(Harness.queue(3, index: 1, version: 40), now: h.now))
        #expect(l.count == 1 && l[0].fadeSeconds == 5)
    }

    @Test func warmsTheNextTrackEightSecondsIn() {
        var h = Harness()
        h.startPlaying(3)
        h.advance(7)
        #expect(h.m.tick(now: h.now, position: 7).filter { if case .warm = $0 { return true }; return false }.isEmpty)
        h.advance(1.5)
        #expect(h.m.tick(now: h.now, position: 8.5).contains(.warm(Harness.queue(3).items[1].track)))
        h.advance(1)
        #expect(h.m.tick(now: h.now, position: 9.5).filter { if case .warm = $0 { return true }; return false }.isEmpty)
    }

    @Test func profileSwitchLoadsPaused() {
        var h = Harness()
        h.startPlaying(3)
        var q = Harness.queue(2, version: 60)
        q.profile = .fresh
        q.items = q.items.map { var i = $0; i.uid = "f" + i.uid; return i }
        let a = h.m.queueChanged(q, now: h.now)
        #expect(a.contains(.pause))
        #expect(loads(a).isEmpty)
        #expect(!h.m.snapshot.playing)
        #expect(h.m.snapshot.currentUID == "fu0")
    }

    @Test func userSeekWhileNothingLoadedStartsThere() {
        var h = Harness()
        h.setQueue(3)
        #expect(h.m.userSeek(to: 42, now: h.now).isEmpty)
        #expect(h.m.snapshot.position == 42)
        #expect(loads(h.m.userPlay(now: h.now)).first?.startAt == 42)
    }

    @Test func restoredPositionIsWhereTheFirstPlayStarts() {
        var h = Harness()
        h.setQueue(3, index: 1)
        h.m.restorePosition(73, uid: "u0")          // not the current item: ignored
        #expect(h.m.snapshot.position == 0)
        h.m.restorePosition(198, uid: "u1")         // too close to the end: ignored
        #expect(h.m.snapshot.position == 0)
        h.m.restorePosition(73, uid: "u1")
        #expect(h.m.snapshot.position == 73)
        #expect(loads(h.m.userPlay(now: h.now)).first?.startAt == 73)
    }

    @Test func restoredPositionNeverMovesALoadedItem() {
        var h = Harness()
        h.startPlaying(3)
        h.m.restorePosition(73, uid: "u0")
        #expect(h.m.snapshot.position == 0)
    }

    @Test func threeYoutubeFailuresTriggerLocalCacheFallbackWhenEnabled() {
        var h = Harness()
        h.m.fallbackToCacheOnFailure = true
        h.startPlaying(4)
        // Song 0 fails 3 times (initial + 2 recoveries) -> skips to song 1.
        for _ in 0..<2 { _ = h.event(.failed(generation: h.gen, message: "429")) }
        let skip0 = h.event(.failed(generation: h.gen, message: "429"))
        #expect(setIndexes(skip0) == [1])
        #expect(!skip0.contains(.fallbackToLocalCache))
        #expect(h.m.youtubeFailuresInARow == 1)

        // Song 1 fails -> skips to song 2.
        _ = h.m.queueChanged(Harness.queue(4, index: 1, version: 10), now: h.now)
        for _ in 0..<2 { _ = h.event(.loadFailed(generation: h.gen, error: .network("429"))) }
        let skip1 = h.event(.loadFailed(generation: h.gen, error: .network("429")))
        #expect(setIndexes(skip1) == [2])
        #expect(!skip1.contains(.fallbackToLocalCache))
        #expect(h.m.youtubeFailuresInARow == 2)

        // Song 2 fails -> 3rd consecutive YouTube song failure triggers local cache shuffle fallback.
        _ = h.m.queueChanged(Harness.queue(4, index: 2, version: 11), now: h.now)
        for _ in 0..<2 { _ = h.event(.loadFailed(generation: h.gen, error: .network("429"))) }
        let fallback = h.event(.loadFailed(generation: h.gen, error: .network("429")))
        #expect(fallback == [.fallbackToLocalCache])
        #expect(!fallback.contains(.pause))
        #expect(toasts(fallback).isEmpty)
        #expect(h.m.inLocalCacheFallback)
        #expect(h.m.failedInARow == 0)
        #expect(h.m.youtubeFailuresInARow == 0)
        #expect(h.m.youtubeQueryFailures == 0)
    }

    @Test func threeYoutubeFailuresStopNormallyWhenFallbackDisabled() {
        var h = Harness()
        h.m.fallbackToCacheOnFailure = false
        h.startPlaying(4)
        for idx in 0..<2 {
            if idx > 0 { _ = h.m.queueChanged(Harness.queue(4, index: idx, version: 10 + idx), now: h.now) }
            for _ in 0..<3 { _ = h.event(.loadFailed(generation: h.gen, error: .network("429"))) }
        }
        _ = h.m.queueChanged(Harness.queue(4, index: 2, version: 12), now: h.now)
        for _ in 0..<2 { _ = h.event(.loadFailed(generation: h.gen, error: .network("429"))) }
        let stop = h.event(.loadFailed(generation: h.gen, error: .network("429")))
        #expect(stop.contains(.pause))
        #expect(toasts(stop) == [PlayerStateMachine.stoppedToast])
        #expect(!stop.contains(.fallbackToLocalCache))
        #expect(!h.m.inLocalCacheFallback)
        #expect(!h.m.snapshot.playing)
    }

    @Test func singleSongQueueTriggersFallbackAfterThreeYoutubeQueryFailures() {
        var h = Harness()
        h.m.fallbackToCacheOnFailure = true
        h.setQueue(1, play: true)
        // Initial attempt fails -> recovery 1.
        let r1 = loads(h.event(.loadFailed(generation: h.gen, error: .network("429"))))
        #expect(r1.count == 1 && r1[0].recovery == 1)
        #expect(h.m.youtubeQueryFailures == 1)
        // Recovery 1 fails -> recovery 2.
        let r2 = loads(h.event(.loadFailed(generation: h.gen, error: .network("429"))))
        #expect(r2.count == 1 && r2[0].recovery == 2)
        #expect(h.m.youtubeQueryFailures == 2)
        // Recovery 2 fails (3rd YouTube query failure) with no next item -> fallback to local cache.
        let fallback = h.event(.loadFailed(generation: h.gen, error: .network("429")))
        #expect(fallback == [.fallbackToLocalCache])
        #expect(h.m.inLocalCacheFallback)
        #expect(h.m.youtubeQueryFailures == 0)
    }

    @Test func localCacheFallbackLoopGuardStopsInsteadOfLooping() {
        var h = Harness()
        h.m.fallbackToCacheOnFailure = true
        h.setQueue(4, play: true)
        // Simulate engine having loaded a fallback shuffle queue.
        h.m.markLocalFallbackActive(true)
        #expect(h.m.inLocalCacheFallback)

        for idx in 0..<2 {
            if idx > 0 { _ = h.m.queueChanged(Harness.queue(4, index: idx, version: 20 + idx), now: h.now) }
            for _ in 0..<3 { _ = h.event(.loadFailed(generation: h.gen, error: .unavailable("bad"))) }
        }
        _ = h.m.queueChanged(Harness.queue(4, index: 2, version: 22), now: h.now)
        for _ in 0..<2 { _ = h.event(.loadFailed(generation: h.gen, error: .unavailable("bad"))) }
        let stop = h.event(.loadFailed(generation: h.gen, error: .unavailable("bad")))
        #expect(stop.contains(.pause))
        #expect(toasts(stop) == [PlayerStateMachine.stoppedToast])
        #expect(!stop.contains(.fallbackToLocalCache))
        #expect(!h.m.inLocalCacheFallback)
        #expect(!h.m.snapshot.playing)
    }

    @Test func localCacheFallbackEmptyPausesAndToasts() {
        var h = Harness()
        h.m.fallbackToCacheOnFailure = true
        h.setQueue(1, play: true)
        for _ in 0..<2 { _ = h.event(.loadFailed(generation: h.gen, error: .network("429"))) }
        #expect(h.event(.loadFailed(generation: h.gen, error: .network("429"))) == [.fallbackToLocalCache])
        #expect(h.m.inLocalCacheFallback)

        let empty = h.m.localCacheFallbackEmpty()
        #expect(empty == [.pause, .toast("YouTube failed 3 times · no local cached songs available")])
        #expect(!h.m.inLocalCacheFallback)
        #expect(!h.m.snapshot.playing)
        #expect(h.m.snapshot.phase == .failed)
    }

    @Test func newUserQueueClearsLocalFallbackGuard() {
        var h = Harness()
        h.m.fallbackToCacheOnFailure = true
        h.setQueue(1, play: true)
        for _ in 0..<3 { _ = h.event(.loadFailed(generation: h.gen, error: .network("429"))) }
        #expect(h.m.inLocalCacheFallback)
        // Starting a fresh non-fallback queue clears the guard so fallback works again later.
        _ = h.setQueue(2, index: 0, play: true)
        #expect(!h.m.inLocalCacheFallback)
    }
}
