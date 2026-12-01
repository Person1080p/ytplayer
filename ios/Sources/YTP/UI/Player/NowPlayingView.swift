#if os(iOS)
import SwiftUI
import YTPCore

/// Full-screen Now Playing (spec-ui 5.2).
struct NowPlayingView: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    @State private var dragIsVertical: Bool?

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if let item = player.queue.current {
                backdrop(item.track)
                content(item.track)
            } else {
                Color.clear.onAppear { model.nowPlayingOpen = false }
            }
        }
        .preferredColorScheme(.dark)
    }

    /// Interactive drag-to-dismiss on the header and artwork only (the seek bar, controls and any scrolling
    /// content are outside this region). Intent is decided in the first points; horizontal drags are ignored.
    private var dismissDrag: some Gesture {
        let h = Double(UIScreen.main.bounds.height)
        return DragGesture(minimumDistance: 8)
            .onChanged { v in
                if dragIsVertical == nil {
                    dragIsVertical = NowPlayingDrag.isVertical(dx: v.translation.width, dy: v.translation.height)
                }
                guard dragIsVertical == true else { return }
                model.nowPlayingDrag = NowPlayingDrag.progress(startOpen: true, translationY: v.translation.height, height: h)
            }
            .onEnded { v in
                let vertical = dragIsVertical == true
                dragIsVertical = nil
                guard vertical else { model.nowPlayingDrag = nil; return }
                let p = NowPlayingDrag.progress(startOpen: true, translationY: v.translation.height, height: h)
                let open = NowPlayingDrag.shouldOpen(progress: p, startOpen: true, velocityY: v.velocity.height)
                withAnimation(.interpolatingSpring(stiffness: 220, damping: 28)) {
                    model.nowPlayingOpen = open
                    model.nowPlayingDrag = nil
                }
            }
    }

    private func backdrop(_ track: Track) -> some View {
        GeometryReader { g in
            CoverView(src: track.thumbnail, size: max(g.size.width, g.size.height), radius: 0)
                .frame(width: g.size.width, height: g.size.height).clipped()
                .scaleEffect(1.3).blur(radius: 60).saturation(1.4).opacity(0.35)
        }
        .ignoresSafeArea().allowsHitTesting(false)
    }

    private func content(_ track: Track) -> some View {
        let snap = player.snapshot
        return VStack(spacing: 0) {
            VStack(spacing: 12) {
                header(track)
                GeometryReader { g in
                    let side = max(120, min(400, g.size.width * 0.78, g.size.height))
                    CoverView(src: track.thumbnail, size: side, videoId: track.videoId, radius: 14)
                        .shadow(color: .black.opacity(0.5), radius: 30, y: 20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(dismissDrag)
            meta(track, snap).padding(.top, 14)
            SeekBar(position: snap.position, duration: snap.duration, buffered: snap.buffered) { player.seek(to: $0) }
                .padding(.top, 10)
            controls(track).padding(.top, 8)
            Button { Task { await player.playRadio(from: track) } } label: {
                Label("Start radio from this song", systemImage: "dot.radiowaves.left.and.right")
            }
            .buttonStyle(.pill()).padding(.top, 14)
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 24).padding(.bottom, 16)
    }

    private func header(_ track: Track) -> some View {
        HStack {
            Button { withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) { model.nowPlayingOpen = false } } label: {
                Image(systemName: "chevron.down").font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.text)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Close")
            Spacer()
            Caption("Now playing")
            Spacer()
            MoreButton(track: track).frame(width: 44)
        }
        .padding(.top, 4)
    }

    private func meta(_ track: Track, _ snap: PlayerSnapshot) -> some View {
        VStack(spacing: 6) {
            Text(track.title).font(.ytp(22, .bold)).foregroundStyle(Theme.text).multilineTextAlignment(.center).lineLimit(2)
            HStack(spacing: 0) {
                if model.youtubeOn && !track.artist.isEmpty {
                    Button { model.goToArtist(named: track.artist) } label: { Text(track.artist) }
                        .buttonStyle(LinkButtonStyle(color: Theme.muted)).accessibilityHint("Go to artist")
                } else {
                    Text(track.artist)
                }
                if let album = track.album, !album.isEmpty { Text(" · \(album)") }
            }
            .font(.ytp(15)).foregroundStyle(Theme.muted).lineLimit(1)
            SourceBadge(snapshot: snap).frame(minHeight: 18)
        }
        .frame(maxWidth: .infinity)
    }

    private func controls(_ track: Track) -> some View {
        HStack {
            HeartButton(track: track, size: 22)
            Spacer()
            Button { player.previous() } label: {
                Image(systemName: "backward.end.fill").font(.system(size: 30)).foregroundStyle(Theme.text).frame(width: 48, height: 48)
            }.buttonStyle(.plain).accessibilityLabel("Previous")
            Spacer()
            PlayPauseButton(size: 72, glyph: 34, ringInset: -7, ringWidth: 3)
            Spacer()
            Button { player.next() } label: {
                Image(systemName: "forward.end.fill").font(.system(size: 30)).foregroundStyle(Theme.text).frame(width: 48, height: 48)
            }.buttonStyle(.plain).accessibilityLabel("Next")
            Spacer()
            Button {
                model.nowPlayingOpen = false
                model.tab = .queue
            } label: {
                Image(systemName: "list.bullet").font(.system(size: 22)).foregroundStyle(Theme.text).frame(width: 40, height: 40)
            }.buttonStyle(.plain).accessibilityLabel("Queue")
        }
        .frame(maxWidth: 420)
    }
}
#endif
