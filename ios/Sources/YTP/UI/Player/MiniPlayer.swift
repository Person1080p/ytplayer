#if os(iOS)
import SwiftUI
import YTPCore

/// Mini player (spec-ui 5.1). Hidden when nothing is queued.
///
/// Two hosts share `MiniPlayerContent` and `MiniPlayerInteractions`:
/// - iOS 26.1+: `MiniPlayerAccessory`, the system tab bar accessory (Liquid Glass capsule above the tab bar that
///   moves inline when the tab bar minimises on scroll). The system insets the pages for it.
/// - iOS 17-26.0: `MiniPlayerBar`, a floating glass capsule overlaid above the tab bar; pages reserve room for it
///   with `MiniPlayerClearance`.
enum MiniPlayerHost {
    /// Whether the system tab bar accessory hosts the mini player (else the floating `MiniPlayerBar`).
    /// In landscape (compact height) the tab bar is replaced by a side rail, so the floating capsule is used.
    static func usesSystemAccessory(compactHeight: Bool = false) -> Bool {
        if compactHeight { return false }
        if #available(iOS 26.1, *) { return true }
        return false
    }
}

/// The floating glass mini player (iOS 17 - 26.0), overlaid at the bottom of each tab's NavigationStack.
struct MiniPlayerBar: View {
    /// Whether this tab is the selected one (only that one reports its cover frame for the artwork flight).
    var active = true
    @Environment(PlayerEngine.self) private var player
    @Environment(\.verticalSizeClass) private var vsc
    private var compactHeight: Bool { vsc == .compact }

    var body: some View {
        if let item = player.queue.current {
            MiniPlayerContent(item: item, compact: false, reportsCover: active)
                .padding(.leading, 8).padding(.trailing, 6)
                .frame(height: Metrics.miniHeight)
                .glassSurface(Capsule(), interactive: true)
                .contentShape(Capsule())
                .modifier(MiniPlayerInteractions())
                .frame(maxWidth: compactHeight ? 560 : .infinity)
                .padding(.horizontal, 10).padding(.bottom, compactHeight ? 8 : 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// The mini player as the system tab bar accessory (iOS 26.1+): the system draws the glass capsule.
@available(iOS 26.1, *)
struct MiniPlayerAccessory: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        if let item = player.queue.current {
            MiniPlayerContent(item: item, compact: placement == .inline, reportsCover: true)
                .padding(.leading, placement == .inline ? 6 : 8).padding(.trailing, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The system accessory glass is nearly clear over busy artwork: a dark scrim inside it (like Apple
                // Music's) keeps the title, artist and play button legible.
                .background { Capsule().fill(Color.black.opacity(0.45)).allowsHitTesting(false) }
                .contentShape(Rectangle())
                .modifier(MiniPlayerInteractions())
        }
    }
}

/// Tap opens Now Playing, a swipe up drags it open (it follows the finger), a horizontal swipe skips, a long press
/// shows the queue menu.
struct MiniPlayerInteractions: ViewModifier {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .onTapGesture { withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = true } }
            .modifier(NowPlayingDragGesture(startOpen: false, simultaneous: true) { dx in
                if dx < -50 { player.next() } else if dx > 50 { player.previous() }
            })
            .contextMenu {
                Button { model.openQueue() } label: { Label("Show queue", systemImage: "list.bullet") }
            }
            .accessibilityElement(children: .contain)
            .accessibilityHint("Opens Now Playing")
            .accessibilityAction(named: "Open Now Playing") { model.nowPlayingOpen = true }
    }
}

/// Cover, title / artist (sliding at a track change), play-pause with a progress ring, next.
struct MiniPlayerContent: View {
    let item: QueueItem
    /// The tab bar accessory's inline (minimised tab bar) placement: smaller, no source badge, no next button.
    var compact = false
    /// Report the cover's frame to the Now Playing panel (the artwork flies from / to it).
    var reportsCover = true
    @Environment(PlayerEngine.self) private var player
    @Environment(NowPlayingPanel.self) private var panel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var nextTaps = 0

    var body: some View {
        let snap = player.snapshot
        let track = item.track
        HStack(spacing: compact ? 8 : 11) {
            CoverView(src: track.thumbnail, size: compact ? 30 : 42, videoId: track.videoId,
                      radius: compact ? 6 : NowPlayingFlight.miniRadius, crossfade: true, track: track)
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if reportsCover { panel.miniCover = frame }
                }
            ZStack(alignment: .leading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.ytp(compact ? 14 : 15, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    if !compact {
                        HStack(spacing: 6) {
                            // `.secondary` gets the glass's vibrant treatment, so the artist stays legible over
                            // bright content showing through the capsule.
                            Text(track.artist).font(.ytp(13, .medium)).foregroundStyle(Color.white.opacity(0.78)).lineLimit(1)
                            SourceBadge(snapshot: snap)
                        }
                    }
                }
                .id(track.videoId)
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .opacity.combined(with: .offset(y: 10)),
                    removal: .opacity.combined(with: .offset(y: -10))))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .motion(Motion.smooth, value: track.videoId)
            MiniPlayButton(diameter: compact ? 32 : 38)
            if !compact {
                Button {
                    nextTaps += 1
                    player.next()
                } label: {
                    Image(systemName: "forward.fill").font(.system(size: 19, weight: .semibold)).foregroundStyle(Theme.text)
                        .symbolEffect(.bounce, options: .speed(1.4), value: reduceMotion ? 0 : nextTaps)
                        .frame(width: 40, height: 40).contentShape(Circle())
                }
                .buttonStyle(.pressScale)
                .accessibilityLabel("Next")
            }
        }
    }
}

/// The mini player's play / pause: the glyph inside a thin ring that fills with the song's progress (eased between
/// the 4 Hz position updates); a spinning arc while loading.
private struct MiniPlayButton: View {
    var diameter: CGFloat = 38
    @Environment(PlayerEngine.self) private var player
    @State private var spin = false
    @State private var taps = 0

    var body: some View {
        let snap = player.snapshot
        let frac = snap.duration > 0 ? min(1, max(0, snap.position / snap.duration)) : 0
        Button {
            taps += 1
            player.toggle()
        } label: {
            ZStack {
                Circle().fill(Color.black.opacity(0.35))
                Circle().stroke(Color.white.opacity(0.28), lineWidth: 2.5)
                if snap.buffering && snap.playing {
                    Circle().trim(from: 0, to: 0.25)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(spin ? 360 : 0))
                        .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spin)
                        .onAppear { spin = true }
                        .onDisappear { spin = false }
                } else {
                    Circle().trim(from: 0, to: frac)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.25), value: snap.position)
                        // A new identity per track: the ring starts at the new track's 0 instead of unwinding.
                        .id(snap.currentUID)
                }
                Image(systemName: snap.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: diameter * 0.4, weight: .bold)).foregroundStyle(Theme.text)
                    .contentTransition(.symbolEffect(.replace))
                    .offset(x: snap.playing ? 0 : diameter * 0.03)
            }
            .frame(width: diameter, height: diameter)
            .padding(3)
            .contentShape(Circle())
        }
        .buttonStyle(.pressScale)
        .sensoryFeedback(.impact(weight: .medium), trigger: taps)
        .accessibilityLabel("Play/pause")
        .accessibilityValue(snap.playing ? "Playing" : "Paused")
    }
}
#endif
