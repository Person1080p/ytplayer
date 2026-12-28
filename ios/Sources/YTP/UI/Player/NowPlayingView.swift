#if os(iOS)
import SwiftUI
import YTPCore

/// Full-screen Now Playing content (spec-ui 5.2). `NowPlayingHost` supplies the panel surface (background,
/// backdrop, rounded corners) and the offset; this view lays out inside the safe area.
struct NowPlayingView: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var vsc
    @AppStorage(LyricsPrefs.openKey) private var lyricsOpen = false
    @AppStorage(LyricsPrefs.showButtonKey) private var lyricsButton = true

    var body: some View {
        if let item = player.queue.current {
            content(item.track)
        } else {
            Color.clear.onAppear { model.nowPlayingOpen = false }
        }
    }

    /// The header, artwork and title block drag the panel down; so does the panel surface behind every gap (see
    /// `NowPlayingHost`). The seek bar, the transport controls and the radio button keep their touches.
    @ViewBuilder
    private func content(_ track: Track) -> some View {
        if vsc == .compact { landscape(track) } else { portrait(track) }
    }

    /// The artwork area; the lyrics (a scroll view, so no panel drag) or video replace it, the transport stays.
    private func artworkArea(_ track: Track) -> some View {
        ZStack {
            GeometryReader { g in
                // Fills the height the rest leaves over, so the controls never clip on short screens (SE).
                let side = max(0, min(400, g.size.width, g.size.height))
                NowPlayingArtwork(track: track, side: side)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .opacity(showLyrics || player.videoSwitch.isVideoMode ? 0 : 1)
            .contentShape(Rectangle())
            .modifier(NowPlayingDragGesture(startOpen: true))
            if player.videoSwitch.isVideoMode && !showLyrics {
                ZStack {
                    VideoPlayerSurface(controller: player.videoSwitch)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    if case .loading = player.videoSwitch.state {
                        ProgressView().tint(.white)
                    } else if case .unavailable(let msg) = player.videoSwitch.state {
                        Text(msg).font(.ytp(13)).foregroundStyle(Theme.muted).padding()
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if case .ready = player.videoSwitch.state {
                        Button {
                            Haptics.light()
                            player.videoSwitch.aspectFill.toggle()
                        } label: {
                            Label(
                                player.videoSwitch.aspectFill ? "Fit" : "Fill",
                                systemImage: player.videoSwitch.aspectFill
                                    ? "arrow.down.right.and.arrow.up.left"
                                    : "arrow.up.left.and.arrow.down.right"
                            )
                            .font(.ytp(11, .semibold))
                        }
                        .buttonStyle(.glassCapsule(small: true, style: .clear))
                        .padding(10)
                        .accessibilityLabel(player.videoSwitch.aspectFill ? "Fit video" : "Fill video")
                        .help(player.videoSwitch.aspectFill ? "Switch video to Fit" : "Switch video to Fill")
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
            if showLyrics {
                LyricsView(track: track).transition(.opacity)
            }
        }
        .motion(Motion.fade, value: showLyrics)
        .motion(Motion.fade, value: player.videoSwitch.isVideoMode)
    }

    private func radioButton(_ track: Track, compact: Bool = false) -> some View {
        let dev = model.status.device
        let speedActive = abs(dev.playbackSpeed - 1.0) > 0.01
        let fxActive = dev.eqEnabled || speedActive || dev.monoAudio || abs(dev.stereoBalance) > 0.01
        let timerActive = player.sleepTimer.isActive
        let repeatMode = player.queue.repeatMode
        let repeatSymbol = repeatMode == .one ? "repeat.1" : "repeat"
        let repeatLabel = repeatMode == .off ? "Repeat: Off" : repeatMode == .all ? "Repeat: All" : "Repeat: One"
        let circleSize: CGFloat = compact ? 30 : 34
        return HStack(spacing: compact ? 6 : 8) {
            Button { model.openAudioEffects() } label: {
                Label(speedActive ? String(format: "%.2g×", dev.playbackSpeed) : "EQ", systemImage: "slider.vertical.3")
            }
            .buttonStyle(.glassCapsule(small: true, style: .clear))
            .foregroundStyle(fxActive ? Theme.accent : Theme.text)
            .accessibilityLabel("Audio effects and equalizer")

            Button { model.openSleepTimer() } label: {
                Label(player.sleepTimer.remainingText ?? "Sleep", systemImage: timerActive ? "moon.zzz.fill" : "moon.zzz")
            }
            .buttonStyle(.glassCapsule(small: true, style: .clear))
            .foregroundStyle(timerActive ? Theme.accent : Theme.text)
            .accessibilityLabel("Sleep timer")

            Button {
                Haptics.light()
                player.cycleRepeat()
            } label: {
                Image(systemName: repeatSymbol)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.glassCircle(circleSize, style: .clear, foreground: repeatMode == .off ? Theme.muted : Theme.accent))
            .accessibilityLabel(repeatLabel)
            .help(repeatLabel)

            Button { model.openConnectDevices() } label: {
                Image(systemName: "hifispeaker.2")
            }
            .buttonStyle(.glassCircle(circleSize, style: .clear))
            .accessibilityLabel("Connected devices")

            Button { model.openLyricsShare(track) } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.glassCircle(circleSize, style: .clear))
            .accessibilityLabel("Share lyrics card")

            Button { model.requestStartRadio(from: track) } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
            }
            .buttonStyle(.glassCircle(circleSize, style: .clear))
            .accessibilityLabel("Start radio from this song")
        }
    }

    private func portrait(_ track: Track) -> some View {
        let snap = player.snapshot
        return VStack(spacing: 0) {
            VStack(spacing: 12) {
                header(track)
                    .contentShape(Rectangle())
                    .modifier(NowPlayingDragGesture(startOpen: true))
                artworkArea(track)
            }
            meta(track, snap)
                .padding(.top, 14)
                .contentShape(Rectangle())
                .modifier(NowPlayingDragGesture(startOpen: true))
            SeekBar(position: snap.position, duration: snap.duration, buffered: snap.buffered, isLive: snap.isLive, glass: true) { player.seek(to: $0) }
                .padding(.top, 10)
            controls(track).padding(.top, 10)
            radioButton(track).padding(.top, 16)
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 24)
        .padding(.top, 4)
        // Comfortable clearance above the home indicator (the safe area already excludes it).
        .padding(.bottom, 18)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    /// Landscape (iPhone): artwork or lyrics on the left, everything else on the right. The panel drag still works
    /// from the header, the artwork and the title block.
    private func landscape(_ track: Track) -> some View {
        let snap = player.snapshot
        return HStack(spacing: 28) {
            artworkArea(track)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 0) {
                header(track)
                    .contentShape(Rectangle())
                    .modifier(NowPlayingDragGesture(startOpen: true))
                Spacer(minLength: 4)
                meta(track, snap)
                    .contentShape(Rectangle())
                    .modifier(NowPlayingDragGesture(startOpen: true))
                Spacer(minLength: 6)
                SeekBar(position: snap.position, duration: snap.duration, buffered: snap.buffered, isLive: snap.isLive, glass: true) { player.seek(to: $0) }
                controls(track).padding(.top, 6)
                radioButton(track, compact: true).padding(.top, 8)
                Spacer(minLength: 4)
            }
            .frame(maxWidth: 440)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private func header(_ track: Track) -> some View {
        HStack {
            Button { withAnimation(NowPlayingPanel.toggleAnimation) { model.nowPlayingOpen = false } } label: {
                Image(systemName: "chevron.down").font(.system(size: 16, weight: .bold))
            }
            .buttonStyle(.glassCircle(40, style: .clear))
            .accessibilityLabel("Close")
            OutputRouteButton(diameter: 40)
            Spacer()
            if player.videoSwitch.canShowVideo(for: track) {
                VStack(spacing: 2) {
                    Button {
                        if lyricsOpen { lyricsOpen = false }
                        player.videoSwitch.toggle(
                            videoId: track.videoId,
                            position: player.snapshot.position,
                            isPlaying: player.snapshot.playing,
                            playbackRate: model.status.device.playbackSpeed
                        )
                    } label: {
                        Label(player.videoSwitch.isVideoMode ? "Video" : "Audio",
                              systemImage: player.videoSwitch.isVideoMode ? "play.rectangle.fill" : "music.note")
                            .font(.ytp(12, .semibold))
                    }
                    .buttonStyle(.glassCapsule(small: true, style: .clear))
                    .foregroundStyle(player.videoSwitch.isVideoMode ? Theme.accent : Theme.text)
                    .accessibilityLabel(player.videoSwitch.isVideoMode ? "Switch to audio" : "Switch to video")
                    NowPlayingRouteCaption(showTitle: false)
                }
            } else {
                NowPlayingRouteCaption()
            }
            Spacer()
            if lyricsButton {
                Button { lyricsOpen.toggle() } label: {
                    Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble").font(.system(size: 16, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.glassCircle(40, style: .clear, foreground: showLyrics ? Theme.accent : Theme.text))
                .motion(Motion.snappy, value: showLyrics)
                .accessibilityLabel(showLyrics ? "Hide lyrics" : "Show lyrics")
            }
            MoreButton(track: track, glassDiameter: 40)
        }
    }

    private var showLyrics: Bool { lyricsOpen && lyricsButton }

    private func meta(_ track: Track, _ snap: PlayerSnapshot) -> some View {
        VStack(spacing: 6) {
            // A track change slides the old title/artist out and the new one in (a fade under Reduce Motion). The
            // ZStack overlaps the outgoing and incoming text so the layout never jumps.
            ZStack {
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
                }
                .id(track.videoId)
                .transition(metaTransition)
            }
            .motion(Motion.smooth, value: track.videoId)
            LyricsPreviewLine(track: track).opacity(showLyrics ? 0 : 1).motion(Motion.fade, value: showLyrics)
            SourceBadge(snapshot: snap).frame(minHeight: 18)
        }
        .frame(maxWidth: .infinity)
    }

    private var metaTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(insertion: .opacity.combined(with: .offset(x: 36)),
                           removal: .opacity.combined(with: .offset(x: -36)))
    }

    private func controls(_ track: Track) -> some View {
        GlassGroup(spacing: 24) {
            HStack {
                HeartButton(track: track, size: 19, glassDiameter: 46)
                Spacer(minLength: 4)
                TransportButton(symbol: "backward.fill", label: "Previous", diameter: 58, glyph: 22) { player.previous() }
                Spacer(minLength: 4)
                PlayPauseButton(size: 76, glyph: 30, ringInset: -6, ringWidth: 3)
                Spacer(minLength: 4)
                TransportButton(symbol: "forward.fill", label: "Next", diameter: 58, glyph: 22) { player.next() }
                Spacer(minLength: 4)
                // Opens the queue sheet over Now Playing (Apple Music style); the panel stays open underneath.
                TransportButton(symbol: "list.bullet", label: "Queue", diameter: 46, glyph: 17) { model.openQueue() }
            }
        }
        .frame(maxWidth: 420)
    }
}

/// The Now Playing artwork. Its natural (open) frame is measured on an empty stand-in, and the artwork itself is an
/// overlay placed by `ArtworkFlightEffect`, so the flight's own transform never feeds back into the measurement.
/// Shrinks a little with a closer shadow while paused and springs back on play (Apple Music); the image
/// cross-fades at a track change.
private struct NowPlayingArtwork: View {
    let track: Track
    let side: CGFloat
    @Environment(\.nowPlayingFlight) private var flight
    @Environment(PlayerEngine.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var natural: CGRect = .zero

    var body: some View {
        let paused = player.snapshot.playing ? 0.0 : 1.0
        Color.clear
            .frame(width: side, height: side)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(NowPlayingFlight.space)) } action: { natural = $0 }
            .overlay {
                CoverView(src: track.thumbnail, size: side, videoId: track.videoId, radius: 0, crossfade: true, track: track)
                    .modifier(ArtworkFlightEffect(offset: flight.offset, paused: reduceMotion ? 0 : paused,
                                                  flight: flight, natural: natural))
                    .animation(Motion.bouncy.speed(0.8), value: paused)
            }
            .accessibilityHidden(true)
    }
}

/// Round glass transport button (previous / next / queue) with a bounce on every tap.
struct TransportButton: View {
    let symbol: String
    let label: String
    var diameter: CGFloat = 56
    var glyph: CGFloat = 22
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            Image(systemName: symbol).font(.system(size: glyph, weight: .semibold))
                .symbolEffect(.bounce, options: .speed(1.4), value: reduceMotion ? 0 : taps)
        }
        .buttonStyle(.glassCircle(diameter, style: .clear))
        .accessibilityLabel(label)
    }
}

/// Blurred artwork behind Now Playing; drawn by the host inside the panel's rounded surface. Its colours show
/// through the glass controls; a dark gradient keeps the text legible. Cross-fades at a track change.
struct NowPlayingBackdrop: View {
    let track: Track
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { g in
            ZStack {
                CoverView(src: track.thumbnail, size: max(g.size.width, g.size.height), radius: 0, crossfade: true, track: track)
                    .frame(width: g.size.width, height: g.size.height).clipped()
                    .scaleEffect(1.4).blur(radius: 70).saturation(1.7)
                    .opacity(reduceTransparency ? 0.25 : 0.8)
                LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.35), .black.opacity(0.65)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
    }
}
#endif
