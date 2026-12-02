#if os(iOS)
import SwiftUI
import YTPCore

/// Source / loading badge (spec-ui 3.7).
struct SourceBadge: View {
    let snapshot: PlayerSnapshot

    var body: some View {
        if snapshot.buffering && snapshot.playing {
            pill("Loading", bg: Theme.bg3, fg: Theme.muted)
        } else if let source = snapshot.source {
            let kbps: String = {
                if snapshot.qualityBudget != nil, let k = snapshot.streamKbps { return " · \(k) kbps" }
                return ""
            }()
            pill(source.label + kbps, bg: color(source).bg, fg: color(source).fg)
                .accessibilityLabel(source == .cache ? "Cached. Copy saved on this device from a recent YouTube play\(kbps)" : source.label + kbps)
        }
    }

    private func color(_ s: AudioSource) -> (bg: Color, fg: Color) {
        switch s {
        case .youtube: return (Theme.youtubeBadge, .white)
        case .jellyfin: return (Theme.jellyfinBadge, .white)
        case .local: return (Theme.folderBadge, .white)
        case .cache: return (Theme.ok, Color(hex: 0x111111))
        case .plex: return (Theme.plex, Color(hex: 0x111111))
        }
    }

    private func pill(_ text: String, bg: Color, fg: Color) -> some View {
        Text(text.uppercased()).font(.ytp(10, .bold)).tracking(0.4).foregroundStyle(fg)
            .padding(.vertical, 2).padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 4).fill(bg))
            .lineLimit(1)
    }
}

/// Play / pause button with the loading ring while `buffering && playing` (spec-ui 2.4, 5.4).
struct PlayPauseButton: View {
    let size: CGFloat
    let glyph: CGFloat
    var ringInset: CGFloat = -5
    var ringWidth: CGFloat = 2.5
    @Environment(PlayerEngine.self) private var player
    @State private var spin = false

    var body: some View {
        let snap = player.snapshot
        Button { player.toggle() } label: {
            ZStack {
                Circle().fill(Theme.text)
                Image(systemName: snap.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: glyph, weight: .bold)).foregroundStyle(Theme.bg)
                    .offset(x: snap.playing ? 0 : glyph * 0.06)
                if snap.buffering && snap.playing {
                    Circle().trim(from: 0, to: 0.25)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                        .padding(ringInset)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                        .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spin)
                        .onAppear { spin = true }
                        .onDisappear { spin = false }
                }
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play/pause")
    }
}

/// Heart (spec-ui 3.6). Filled when in the library or loved on Last.fm.
struct HeartButton: View {
    let track: Track
    var size: CGFloat = 22
    @Environment(AppModel.self) private var model
    @State private var loved: Bool?
    @State private var busy = false

    var body: some View {
        let liked = model.likedIDs.contains(track.videoId) || loved == true
        Button {
            guard !busy else { return }
            busy = true
            Task {
                let state = await model.setLiked(track, liked: !liked)
                if let state { loved = state.lastfmLoved }
                busy = false
            }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: size)).foregroundStyle(liked ? Theme.accent : Theme.text)
                .frame(width: 40, height: 40).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(liked ? "Remove from library" : "Add to library")
        .accessibilityAddTraits(liked ? .isSelected : [])
        .task(id: track.videoId) {
            loved = nil
            loved = await AppEnvironment.shared.data.library.likedState(videoId: track.videoId).lastfmLoved
        }
    }
}

/// Fresh start switch (spec-ui 4.11).
struct ProfileToggle: View {
    var compact = false
    @Environment(AppModel.self) private var model
    @State private var busy = false

    var body: some View {
        let on = model.status.profile.active == .fresh
        HStack(spacing: 8) {
            Text("Fresh start").font(.ytp(compact ? 13 : 15, .medium)).foregroundStyle(on ? Theme.accent : Theme.text)
            Toggle("Fresh start", isOn: Binding(get: { on }, set: { set($0) }))
                .labelsHidden().tint(Theme.accent).disabled(busy)
                .scaleEffect(compact ? 0.8 : 0.9)
        }
        .accessibilityHint("Listen as a brand-new user: no listening history, not signed in to YouTube, no scrobbling")
    }

    private func set(_ fresh: Bool) {
        busy = true
        Task {
            do {
                _ = try await AppEnvironment.shared.data.profiles.setActive(fresh ? .fresh : .main)
                model.showToast(fresh ? "Fresh start on — recommendations without your history" : "Back to your profile")
            } catch { model.showError(error) }
            busy = false
        }
    }
}
#endif
