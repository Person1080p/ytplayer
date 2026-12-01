import Testing
@testable import YTPCore

@Suite struct NowPlayingDragTests {
    @Test func offsetTracksFingerAndClamps() {
        // 1:1 tracking from either resting position.
        #expect(NowPlayingDrag.offset(startOpen: true, translationY: 200, height: 800) == 200)
        #expect(NowPlayingDrag.offset(startOpen: false, translationY: -300, height: 800) == 500)
        // Dragging down on the mini player does not move the panel below its closed position.
        #expect(NowPlayingDrag.offset(startOpen: false, translationY: 50, height: 800) == 800)
        #expect(NowPlayingDrag.offset(startOpen: true, translationY: 900, height: 800) == 800)
    }

    @Test func rubberBandAboveOpen() {
        let a = NowPlayingDrag.offset(startOpen: true, translationY: -50, height: 800)
        let b = NowPlayingDrag.offset(startOpen: true, translationY: -200, height: 800)
        let c = NowPlayingDrag.offset(startOpen: false, translationY: -2000, height: 800)
        #expect(a < 0 && a > -50)                         // resists
        #expect(b < a)                                    // still follows the finger
        #expect(c > -NowPlayingDrag.rubberLimit)          // never past the limit
        #expect(NowPlayingDrag.rubberBand(0) == 0)
    }

    @Test func progress() {
        #expect(abs(NowPlayingDrag.progress(offset: 200, height: 800) - 0.75) < 1e-9)
        #expect(NowPlayingDrag.progress(offset: -30, height: 800) == 1)
        #expect(NowPlayingDrag.progress(offset: 900, height: 800) == 0)
    }

    @Test func dismissRelease() {
        let h = 800.0
        #expect(!NowPlayingDrag.shouldOpen(startOpen: true, translationY: 240, velocityY: 0, height: h))  // 30% travel
        #expect(NowPlayingDrag.shouldOpen(startOpen: true, translationY: 200, velocityY: 0, height: h))   // 25%: stays
        #expect(!NowPlayingDrag.shouldOpen(startOpen: true, translationY: 30, velocityY: 900, height: h)) // flick down
        // 25% travel still moving down at 500 pt/s: the projection carries it past the threshold.
        #expect(!NowPlayingDrag.shouldOpen(startOpen: true, translationY: 200, velocityY: 500, height: h))
        // Far down but flicked back up: stays open.
        #expect(NowPlayingDrag.shouldOpen(startOpen: true, translationY: 500, velocityY: -900, height: h))
        // Dragging up (rubber band) and releasing: stays open.
        #expect(NowPlayingDrag.shouldOpen(startOpen: true, translationY: -100, velocityY: -300, height: h))
    }

    @Test func openRelease() {
        let h = 800.0
        #expect(NowPlayingDrag.shouldOpen(startOpen: false, translationY: -240, velocityY: 0, height: h))
        #expect(!NowPlayingDrag.shouldOpen(startOpen: false, translationY: -150, velocityY: 0, height: h))
        #expect(NowPlayingDrag.shouldOpen(startOpen: false, translationY: -40, velocityY: -900, height: h))
        #expect(!NowPlayingDrag.shouldOpen(startOpen: false, translationY: -600, velocityY: 900, height: h))
        // Held mid-way and released slowly back down: closes.
        #expect(!NowPlayingDrag.shouldOpen(startOpen: false, translationY: -230, velocityY: 300, height: h))
    }

    @Test func springVelocityIsRelativeToDistance() {
        #expect(abs(NowPlayingDrag.springVelocity(from: 300, to: 800, velocity: 1000) - 2) < 1e-9)
        #expect(abs(NowPlayingDrag.springVelocity(from: 300, to: 0, velocity: 600) + 2) < 1e-9)  // moving away first
        #expect(NowPlayingDrag.springVelocity(from: 0.5, to: 0, velocity: 1000) == 0)
        #expect(NowPlayingDrag.springVelocity(from: 790, to: 800, velocity: 5000) == 20)       // clamped
    }

    @Test func intent() {
        #expect(NowPlayingDrag.isVertical(dx: 2, dy: -10))
        #expect(!NowPlayingDrag.isVertical(dx: 10, dy: 8))
    }
}
