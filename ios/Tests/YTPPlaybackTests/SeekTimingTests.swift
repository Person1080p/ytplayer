import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

/// Seek pinning, stale observations and the reset on a track change (device feedback round 4), plus the time labels.
@Suite struct SeekTimingTests {
    // MARK: seek pin

    @Test func seekJumpsAtOnceAndAdvancesFromTheTargetWithoutAJump() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        let before = h.m.seekGeneration
        #expect(h.m.userSeek(to: 100, now: h.now) == [.seek(100)])
        #expect(h.m.seekGeneration == before + 1)
        #expect(h.m.snapshot.position == 100)
        // An observation from before the seek: ignored, the bar stays at the target.
        h.event(.time(generation: h.gen, position: 5.25, buffered: []))
        #expect(h.m.snapshot.position == 100 && h.m.seekTarget == 100)
        h.event(.seekCompleted(generation: h.gen, target: 100))
        #expect(h.m.seekTarget == nil && h.m.snapshot.position == 100)
        // Landed a hair early (or still waiting for data there): never a step back from the target.
        h.event(.time(generation: h.gen, position: 99.98, buffered: []))
        #expect(h.m.snapshot.position == 100)
        h.event(.time(generation: h.gen, position: 100, buffered: []))
        #expect(h.m.snapshot.position == 100)
        // Then it plays on smoothly from there.
        h.event(.time(generation: h.gen, position: 100.25, buffered: []))
        #expect(h.m.snapshot.position == 100.25)
        h.event(.time(generation: h.gen, position: 100.5, buffered: []))
        #expect(h.m.snapshot.position == 100.5)
    }

    @Test func firstObservationAtTheTargetUnpinsBeforeTheCompletion() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        _ = h.m.userSeek(to: 100, now: h.now)
        h.event(.time(generation: h.gen, position: 100.05, buffered: []))
        #expect(h.m.seekTarget == nil)
        h.event(.time(generation: h.gen, position: 100.3, buffered: []))
        #expect(h.m.snapshot.position == 100.3)
        // A completion arriving after that doesn't pull the bar back to the target.
        h.event(.seekCompleted(generation: h.gen, target: 100))
        #expect(h.m.snapshot.position == 100.3)
    }

    @Test func aNewerSeekReplacesTheOlderPin() {
        var h = Harness()
        h.startPlaying(3)
        _ = h.m.userSeek(to: 100, now: h.now)
        _ = h.m.userSeek(to: 150, now: h.now)
        // The older (chased) seek finishing and an observation at its spot don't unpin the newer one.
        h.event(.seekCompleted(generation: h.gen, target: 100))
        h.event(.time(generation: h.gen, position: 100.1, buffered: []))
        #expect(h.m.seekTarget == 150 && h.m.snapshot.position == 150)
        h.event(.seekCompleted(generation: h.gen, target: 150))
        #expect(h.m.seekTarget == nil && h.m.snapshot.position == 150)
    }

    @Test func safetyTimeoutBelievesAPlayerPlayingElsewhere() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        _ = h.m.userSeek(to: 100, now: h.now)
        h.advance(1)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        h.advance(2.5)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        #expect(h.m.snapshot.position == 100, "past the soft timeout but not moving: still seeking")
        h.event(.time(generation: h.gen, position: 5.25, buffered: []))
        #expect(h.m.seekTarget == nil && h.m.snapshot.position == 5.25, "moving somewhere else: believed")
    }

    @Test func hardTimeoutBelievesAnyObservation() {
        var h = Harness()
        h.startPlaying(3)
        _ = h.m.userPause()
        _ = h.m.userSeek(to: 100, now: h.now)
        h.advance(5)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        #expect(h.m.snapshot.position == 100)
        h.advance(6)
        h.event(.time(generation: h.gen, position: 5, buffered: []))
        #expect(h.m.seekTarget == nil && h.m.snapshot.position == 5)
    }

    @Test func aSeekDuringALoadStartsItsClockWhenTheItemIsReady() {
        var h = Harness()
        h.setQueue(3, play: true)
        _ = h.m.userSeek(to: 50, now: h.now)
        #expect(h.m.seekTarget == 50)
        h.advance(20)
        h.event(.time(generation: h.gen, position: 0, buffered: []))
        #expect(h.m.snapshot.position == 50, "no timeout before the item is ready")
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.time(generation: h.gen, position: 0, buffered: []))
        #expect(h.m.snapshot.position == 50)
        h.event(.seekCompleted(generation: h.gen, target: 50))
        #expect(h.m.seekTarget == nil && h.m.snapshot.position == 50)
    }

    @Test func aLoadsStartSpotIsPinnedUntilTheBackendGetsThere() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 12, buffered: []))
        let r = loads(h.event(.failed(generation: h.gen, message: "x")))
        #expect(r.first?.startAt == 12)
        #expect(h.m.seekTarget == 12)
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.time(generation: h.gen, position: 0, buffered: []))
        #expect(h.m.snapshot.position == 12)
        h.event(.seekCompleted(generation: h.gen, target: 12))
        h.event(.time(generation: h.gen, position: 12.25, buffered: []))
        #expect(h.m.seekTarget == nil && h.m.snapshot.position == 12.25)
    }

    @Test func slowSeekShowsLoadingUntilPlaybackMovesOn() {
        var h = Harness()
        h.startPlaying(3)
        h.event(.time(generation: h.gen, position: 5, buffered: [0...20]))
        _ = h.m.userSeek(to: 100, now: h.now)
        h.advance(0.1)
        _ = h.m.tick(now: h.now, position: 100)
        #expect(!h.m.snapshot.buffering, "a quick seek doesn't flash the loading state")
        h.advance(0.4)
        _ = h.m.tick(now: h.now, position: 100)
        #expect(h.m.snapshot.buffering)
        h.event(.seekCompleted(generation: h.gen, target: 100))
        h.event(.time(generation: h.gen, position: 100, buffered: [0...20, 100...101]))
        #expect(h.m.snapshot.buffering && h.m.snapshot.position == 100, "waiting for data at the new spot")
        h.event(.time(generation: h.gen, position: 100.3, buffered: [0...20, 100...110]))
        #expect(!h.m.snapshot.buffering && h.m.snapshot.phase == .playing && h.m.snapshot.position == 100.3)
    }

    @Test func pausedSeekNeverShowsLoading() {
        var h = Harness()
        h.startPlaying(3)
        _ = h.m.userPause()
        _ = h.m.userSeek(to: 100, now: h.now)
        h.advance(1)
        _ = h.m.tick(now: h.now, position: 100)
        #expect(!h.m.snapshot.buffering)
    }

    // MARK: track change

    static func mixedQueue(index: Int, version: Int) -> Queue {
        let durations = [200, 339, 3723]
        return Queue(items: durations.enumerated().map { i, d in
            QueueItem(uid: "u\(i)", track: Track(videoId: "vid\(i)xxxxx", title: "T\(i)", artist: "A", duration: d))
        }, index: index, version: version)
    }

    @Test func nextResetsPositionDurationAndBufferedAtOnce() {
        var h = Harness()
        _ = h.m.queueChanged(Self.mixedQueue(index: 0, version: 1), play: true, now: h.now)
        h.event(.readyToPlay(generation: h.gen, duration: 200.4))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 150, buffered: [0...190]))
        _ = h.m.userSeek(to: 120, now: h.now)
        let old = h.gen
        #expect(setIndexes(h.m.userNext(now: h.now)) == [1])
        _ = h.m.queueChanged(Self.mixedQueue(index: 1, version: 2), now: h.now)
        #expect(h.gen == old + 1)
        #expect(h.m.snapshot.currentUID == "u1")
        #expect(h.m.snapshot.position == 0)
        #expect(h.m.snapshot.duration == 339, "the track's length until the player reports the real one")
        #expect(h.m.snapshot.buffered.isEmpty)
        #expect(h.m.seekTarget == nil)
        // Late callbacks of the previous item are dropped.
        h.event(.time(generation: old, position: 150.25, buffered: [0...190]))
        h.event(.seekCompleted(generation: old, target: 120))
        #expect(h.m.snapshot.position == 0 && h.m.snapshot.buffered.isEmpty)
        h.event(.readyToPlay(generation: h.gen, duration: 339.2))
        #expect(h.m.snapshot.duration == 339.2)
    }

    @Test func gaplessAdvanceResetsAtOnce() {
        var h = Harness()
        _ = h.m.queueChanged(Self.mixedQueue(index: 0, version: 1), play: true, now: h.now)
        h.event(.readyToPlay(generation: h.gen, duration: 200))
        h.event(.playing(generation: h.gen))
        h.event(.time(generation: h.gen, position: 199.9, buffered: [0...200]))
        let old = h.gen
        let a = h.event(.ended(generation: old, advancedTo: "u1"))
        #expect(a.contains(.adoptPreloaded(uid: "u1", generation: old + 1)))
        #expect(h.m.snapshot.currentUID == "u1" && h.m.snapshot.position == 0)
        #expect(h.m.snapshot.duration == 339 && h.m.snapshot.buffered.isEmpty)
        h.event(.time(generation: old, position: 200, buffered: [0...200]))
        #expect(h.m.snapshot.position == 0)
        h.event(.time(generation: h.gen, position: 0.25, buffered: [0...30]))
        #expect(h.m.snapshot.position == 0.25)
    }

    @Test func repeatOneShowsZeroAndIgnoresTheEndOfTheSong() {
        var h = Harness()
        h.startPlaying(3, repeatMode: .one)
        h.event(.time(generation: h.gen, position: 199.8, buffered: [0...200]))
        let a = h.event(.ended(generation: h.gen, advancedTo: nil))
        #expect(a.contains(.restartCurrent))
        #expect(h.m.snapshot.position == 0)
        h.event(.time(generation: h.gen, position: 199.9, buffered: [0...200]))
        #expect(h.m.snapshot.position == 0)
        h.event(.seekCompleted(generation: h.gen, target: 0))
        h.event(.time(generation: h.gen, position: 0.25, buffered: [0...200]))
        #expect(h.m.snapshot.position == 0.25)
    }

    // MARK: time labels

    @Test func elapsedAndTotalLabels() {
        #expect(PlaybackClock.elapsed(0, duration: 339) == "0:00")
        #expect(PlaybackClock.elapsed(47.9, duration: 339) == "0:47")
        #expect(PlaybackClock.elapsed(400, duration: 339) == "5:39")
        #expect(PlaybackClock.total(339.9) == "5:39")
        #expect(PlaybackClock.total(0) == "–:––")
        #expect(PlaybackClock.trailing(position: 47.3, duration: 339.9, showRemaining: false) == "5:39")
    }

    @Test func remainingLabels() {
        #expect(PlaybackClock.remaining(position: 0, duration: 339) == "-5:39")
        #expect(PlaybackClock.remaining(position: 47.3, duration: 339.9) == "-4:52")
        #expect(PlaybackClock.remaining(position: 199, duration: 200) == "-0:01")
        #expect(PlaybackClock.remaining(position: 200, duration: 200) == "-0:00")
        #expect(PlaybackClock.remaining(position: 250, duration: 200) == "-0:00")
        #expect(PlaybackClock.remaining(position: 0, duration: 3723) == "-1:02:03")
        #expect(PlaybackClock.remaining(position: 3, duration: 3605) == "-1:00:02")
        #expect(PlaybackClock.remaining(position: 3, duration: 0) == "–:––")
        #expect(PlaybackClock.remaining(position: .nan, duration: 60) == "-1:00")
        #expect(PlaybackClock.trailing(position: 47.3, duration: 339.9, showRemaining: true) == "-4:52")
    }

    @Test func elapsedPlusRemainingAlwaysAddsUpToTheTotal() {
        let d = 339.9
        for p in stride(from: 0.0, through: d, by: 0.7) {
            let r = PlaybackClock.remainingSeconds(position: p, duration: d) ?? -1
            #expect(Int(p.rounded(.down)) + r == 339)
        }
    }

    @Test func voiceOverValue() {
        #expect(PlaybackClock.accessibilityValue(position: 47, duration: 339, showRemaining: false) == "0:47 of 5:39")
        #expect(PlaybackClock.accessibilityValue(position: 47, duration: 339, showRemaining: true) == "0:47, 4:52 remaining")
        #expect(PlaybackClock.accessibilityValue(position: 3, duration: 0, showRemaining: true) == "0:03")
    }
}
