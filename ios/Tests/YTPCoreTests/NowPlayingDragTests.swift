import Testing
@testable import YTPCore

@Suite struct NowPlayingDragTests {
    @Test func progressClamps() {
        #expect(abs(NowPlayingDrag.progress(startOpen: false, translationY: -400, height: 800) - 0.5) < 1e-9)
        #expect(NowPlayingDrag.progress(startOpen: false, translationY: 50, height: 800) == 0)
        #expect(abs(NowPlayingDrag.progress(startOpen: true, translationY: 200, height: 800) - 0.75) < 1e-9)
        #expect(NowPlayingDrag.progress(startOpen: true, translationY: -200, height: 800) == 1)
    }
    @Test func release() {
        #expect(NowPlayingDrag.shouldOpen(progress: 0.4, startOpen: false, velocityY: 0))
        #expect(!NowPlayingDrag.shouldOpen(progress: 0.3, startOpen: false, velocityY: 0))
        #expect(NowPlayingDrag.shouldOpen(progress: 0.1, startOpen: false, velocityY: -900))
        #expect(!NowPlayingDrag.shouldOpen(progress: 0.9, startOpen: true, velocityY: 900))
        #expect(NowPlayingDrag.shouldOpen(progress: 0.7, startOpen: true, velocityY: 0))
        #expect(!NowPlayingDrag.shouldOpen(progress: 0.6, startOpen: true, velocityY: 0))
    }
    @Test func intent() {
        #expect(NowPlayingDrag.isVertical(dx: 2, dy: -10))
        #expect(!NowPlayingDrag.isVertical(dx: 10, dy: 8))
    }
}
