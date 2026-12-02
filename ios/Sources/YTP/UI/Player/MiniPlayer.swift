#if os(iOS)
import SwiftUI
import YTPCore

/// Mini player (spec-ui 5.1). Hidden when nothing is queued.
struct MiniPlayerBar: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model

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
            .onTapGesture { withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = true } }
            // Swipe up drags Now Playing open (it follows the finger); a horizontal swipe skips tracks.
            .modifier(NowPlayingDragGesture(startOpen: false, simultaneous: true) { dx in
                if dx < -50 { player.next() } else if dx > 50 { player.previous() }
            })
            .contextMenu {
                Button { model.sheet = .queue } label: { Label("Show queue", systemImage: "list.bullet") }
            }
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
                    // Eased between the 4 Hz position updates.
                    Rectangle().fill(Theme.accent).frame(width: min(1, max(0, snap.position / d)) * w)
                        .animation(.linear(duration: 0.25), value: snap.position)
                }
            }
            // A new identity per track: the bar starts at the new track's 0 instead of sliding back from where the
            // previous one was (it resets in the same frame as the title, Now Playing and the lock screen).
            .id(snap.currentUID)
        }
        .frame(height: 2)
    }
}
#endif
