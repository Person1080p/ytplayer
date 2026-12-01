#if os(iOS)
import SwiftUI
import YTPCore

/// Mini player (spec-ui 5.1). Hidden when nothing is queued.
struct MiniPlayerBar: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    private enum DragMode { case undecided, vertical, horizontal }
    @State private var dragMode = DragMode.undecided
    private var screenHeight: Double { Double(UIScreen.main.bounds.height) }

    var body: some View {
        if let item = player.queue.current {
            let snap = player.snapshot
            HStack(spacing: 12) {
                CoverView(src: item.track.thumbnail, size: 44, videoId: item.track.videoId)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.track.title).font(.ytp(15, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.track.artist).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
                        SourceBadge(snapshot: snap)
                    }
                }
                Spacer(minLength: 0)
                PlayPauseButton(size: 40, glyph: 16)
                Button { player.next() } label: {
                    Image(systemName: "forward.end.fill").font(.system(size: 20)).foregroundStyle(Theme.text)
                        .frame(width: 40, height: 40).contentShape(Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("Next")
            }
            .padding(.horizontal, 10)
            .frame(height: Metrics.miniHeight)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2.opacity(0.97)))
            .overlay(alignment: .top) { progress(snap) }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) { model.nowPlayingOpen = true } }
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { v in
                        if dragMode == .undecided {
                            dragMode = NowPlayingDrag.isVertical(dx: v.translation.width, dy: v.translation.height) ? .vertical : .horizontal
                        }
                        if dragMode == .vertical {
                            model.nowPlayingDrag = NowPlayingDrag.progress(startOpen: false, translationY: v.translation.height, height: screenHeight)
                        }
                    }
                    .onEnded { v in
                        let mode = dragMode
                        dragMode = .undecided
                        if mode == .vertical {
                            let p = NowPlayingDrag.progress(startOpen: false, translationY: v.translation.height, height: screenHeight)
                            let open = NowPlayingDrag.shouldOpen(progress: p, startOpen: false, velocityY: v.velocity.height)
                            withAnimation(.interpolatingSpring(stiffness: 220, damping: 28)) {
                                model.nowPlayingOpen = open
                                model.nowPlayingDrag = nil
                            }
                        } else if mode == .horizontal {
                            let dx = v.translation.width
                            if dx < -50 { player.next() } else if dx > 50 { player.previous() }
                        }
                    }
            )
            .padding(.horizontal, 6).padding(.bottom, 4)
            .accessibilityElement(children: .contain)
            .accessibilityHint("Opens Now Playing")
            .accessibilityAction(named: "Open Now Playing") { model.nowPlayingOpen = true }
        }
    }

    private func progress(_ snap: PlayerSnapshot) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let d = snap.duration
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.line)
                if d > 0 {
                    ForEach(Array(snap.buffered.enumerated()), id: \.offset) { _, r in
                        let s = min(1, max(0, r.lowerBound / d)), e = min(1, max(0, r.upperBound / d))
                        Rectangle().fill(Theme.seekBuffered).frame(width: max(0, (e - s) * w)).offset(x: s * w)
                    }
                    Rectangle().fill(Theme.accent).frame(width: min(1, max(0, snap.position / d)) * w)
                        .animation(.linear(duration: 0.25), value: snap.position)
                }
            }
        }
        .frame(height: 2)
    }
}
#endif
