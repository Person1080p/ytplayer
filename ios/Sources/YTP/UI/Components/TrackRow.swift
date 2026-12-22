#if os(iOS)
import SwiftUI
import YTPCore

/// Press-and-hold menu (spec-ui 3.3): 0.5 s, 10 pt tolerance, haptic. The long press swallows the touch-up,
/// so the tap never fires after the menu opened.
/// Shrinks a little while the finger is down (`Motion.pressScale`, or `pressScale` given), like a press-scale button.
struct PressMenu: ViewModifier {
    let track: Track?
    var pressScale: CGFloat = Motion.rowPressScale
    let onTap: () -> Void
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        // No `onPressingChanged:` on the long press (and so no press-scale here): with it, the long-press gesture
        // claims the touch on touch-down and the tap never fires: songs on Home/Library/Search stopped playing in
        // 1.0.60. This is the pre-1.0.60 gesture pair, which works; Buttons keep their press-scale style.
        content
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .onLongPressGesture(minimumDuration: 0.5, maximumDistance: 10) {
                guard let track else { return }
                Haptics.light()
                model.openMenu(track)
            }
            .accessibilityAddTraits(.isButton)
    }
}

extension View {
    func pressMenu(track: Track?, pressScale: CGFloat = Motion.rowPressScale, onTap: @escaping () -> Void) -> some View {
        modifier(PressMenu(track: track, pressScale: pressScale, onTap: onTap))
    }

    /// Trackpad / mouse right-click and long-press context menu for a track (iPadOS & iOS).
    func trackContextMenu(_ track: Track?) -> some View {
        modifier(TrackContextMenuModifier(track: track))
    }
}

private struct TrackContextMenuModifier: ViewModifier {
    let track: Track?
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    @ViewBuilder
    func body(content: Content) -> some View {
        if let track {
            let liked = model.likedIDs.contains(track.videoId)
            content.contextMenu {
                Button {
                    Task { await player.enqueue([track], at: .now) }
                } label: {
                    Label("Play now", systemImage: "play.fill")
                }
                Button {
                    Task { await player.enqueue([track], at: .next) }
                } label: {
                    Label("Play next", systemImage: "text.insert")
                }
                Button {
                    Task { await player.enqueue([track], at: .end) }
                } label: {
                    Label("Add to queue", systemImage: "list.bullet")
                }
                Button {
                    model.requestStartRadio(from: track)
                } label: {
                    Label("Start radio", systemImage: "dot.radiowaves.left.and.right")
                }
                Button {
                    model.openPicker([track])
                } label: {
                    Label("Add to playlist…", systemImage: "music.note.list")
                }
                Button {
                    Task { await model.setLiked(track, liked: !liked) }
                } label: {
                    Label(liked ? "Remove from library" : "Add to library", systemImage: liked ? "heart.slash" : "heart")
                }
                Divider()
                Button {
                    model.openMenu(track)
                } label: {
                    Label("More options…", systemImage: "ellipsis.circle")
                }
            }
        } else {
            content
        }
    }
}

struct MoreButton: View {
    let track: Track
    /// Puts the button in a glass circle of this size (Now Playing header).
    var glassDiameter: CGFloat?
    @Environment(AppModel.self) private var model
    var body: some View {
        if let d = glassDiameter {
            Button { model.openMenu(track) } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold))
            }
            .buttonStyle(.glassCircle(d, style: .clear))
            .accessibilityLabel("More")
        } else {
            Button { model.openMenu(track) } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).rotationEffect(.degrees(90))
                    .foregroundStyle(Theme.muted).frame(width: 40, height: 40).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More")
        }
    }
}

/// One song row (spec-ui 3.2).
struct TrackRow: View {
    let track: Track
    var active: Bool?
    var dim = false
    var leading: AnyView?
    var trailing: AnyView?
    var showMore = true
    let onPlay: () -> Void

    @Environment(PlayerEngine.self) private var player
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let isActive = active ?? (player.queue.current?.track.videoId == track.videoId)
        HStack(spacing: 6) {
            if let leading { leading }
            HStack(spacing: 12) {
                CoverView(src: track.thumbnail, size: 48, videoId: track.videoId, track: track)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.ytp(15, .medium)).foregroundStyle(isActive ? Theme.accent : Theme.text).lineLimit(1)
                    HStack(spacing: 5) {
                        TrackDownloadBadge(videoId: track.videoId)
                        Text(subtitle).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if sizeClass == .regular {
                    Text(Format.time(track.duration)).font(.ytp(13).monospacedDigit()).foregroundStyle(Theme.muted)
                }
            }
            .pressMenu(track: track, onTap: onPlay)
            .accessibilityElement(children: .combine)
            if let trailing { trailing }
            if showMore { MoreButton(track: track) }
        }
        .padding(4)
        .frame(minHeight: 60)
        .opacity(dim ? 0.5 : 1)
        .trackContextMenu(track)
    }

    private var subtitle: String {
        if let album = track.album, !album.isEmpty { return "\(track.artist) · \(album)" }
        return track.artist
    }
}

/// Plain vertical list of `TrackRow`s (spec-ui 3.2 `TrackList`).
struct TrackList: View {
    let tracks: [Track]
    let onPlay: (Int) -> Void
    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
                TrackRow(track: t) { onPlay(i) }
            }
        }
    }
}
#endif
