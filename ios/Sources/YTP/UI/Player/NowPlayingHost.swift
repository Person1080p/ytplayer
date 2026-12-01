#if os(iOS)
import SwiftUI
import YTPCore

/// Custom Now Playing presentation (replaces the full-screen cover): a root overlay whose offset follows a single
/// open fraction (0 = tucked into the mini player, 1 = full screen). While a finger drags, `model.nowPlayingDrag`
/// supplies the fraction; otherwise it is derived from `model.nowPlayingOpen` and animated by the caller.
struct NowPlayingHost: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let p = model.nowPlayingDrag ?? (model.nowPlayingOpen ? 1 : 0)
        GeometryReader { g in
            ZStack {
                Color.black.opacity(0.45 * p).ignoresSafeArea().allowsHitTesting(false)
                if player.queue.current != nil {
                    NowPlayingView()
                        .background(Theme.bg.ignoresSafeArea())
                        .clipShape(RoundedRectangle(cornerRadius: 12 + 24 * (1 - p), style: .continuous))
                        .ignoresSafeArea(edges: .bottom)
                        .offset(y: reduceMotion ? 0 : (1 - p) * g.size.height)
                        .opacity(reduceMotion ? p : 1)
                        .allowsHitTesting(p > 0.001)
                        .accessibilityHidden(!model.nowPlayingOpen)
                        .animation(reduceMotion ? .easeInOut(duration: 0.2) : nil, value: p)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .allowsHitTesting(p > 0.001)
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onChange(of: player.queue.current == nil) { _, none in
            if none { model.nowPlayingOpen = false; model.nowPlayingDrag = nil }
        }
    }
}
#endif
