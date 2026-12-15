#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Device prefs for lyrics (Settings → Playback & quality → Lyrics). Plain `UserDefaults` / `@AppStorage`.
enum LyricsPrefs {
    static let showButtonKey = "lyrics.showButton"
    static let preferSyncedKey = "lyrics.preferSynced"
    /// Whether Now Playing is showing the lyrics instead of the artwork (kept across songs and launches).
    static let openKey = "lyrics.open"
}

/// What the lyrics area shows for the current song.
private enum LyricsState: Equatable {
    case loading, loaded(Lyrics), none, offline
}

/// Spotify-style lyrics in place of the Now Playing artwork. Loads through `LyricsService` (cache, LRCLIB, then
/// YouTube Music because this view is open), follows the playback position, and prefetches the next song's lyrics
/// (LRCLIB only) while it is on screen.
struct LyricsView: View {
    let track: Track
    @Environment(PlayerEngine.self) private var player
    @AppStorage(LyricsPrefs.preferSyncedKey) private var preferSynced = true
    @State private var state: LyricsState = .loading
    @State private var attempt = 0

    var body: some View {
        let service = AppEnvironment.shared.data.lyrics
        Group {
            switch state {
            case .loading: LyricsSkeleton()
            case .none: LyricsMessage(symbol: "text.quote", title: "No lyrics found", detail: "There are no lyrics for this song yet.")
            case .offline:
                LyricsMessage(symbol: "wifi.slash", title: "Can't load lyrics", detail: "You appear to be offline.", retry: { attempt += 1 })
            case .loaded(let lyrics):
                LyricsBody(lyrics: lyrics, synced: lyrics.isSynced && preferSynced)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motion(Motion.fade, value: state)
        .task(id: "\(track.videoId)#\(attempt)") {
            if let hit = service.cached(track), case .found(let l) = hit { state = .loaded(l) } else { state = .loading }
            let result = await service.lyrics(for: track, allowYouTube: true)
            if Task.isCancelled { return }
            switch result {
            case .found(let l): state = .loaded(l)
            case .notFound: state = .none
            case .offline: state = .offline
            }
            // Next song, only while the lyrics are on screen; LRCLIB only (no YouTube call).
            if let next = player.queue.nextItem?.track, !Task.isCancelled {
                _ = await service.lyrics(for: next, allowYouTube: false)
            }
        }
    }
}

/// Reads the playback position and hands only the active line index to the scroller.
private struct LyricsBody: View {
    let lyrics: Lyrics
    let synced: Bool
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        if synced {
            // A small look-ahead so the highlight lands as the line starts rather than just after.
            let active = LyricsLookup.currentLine(in: lyrics.lines, at: player.snapshot.position + 0.2)
            SyncedLyrics(lines: lyrics.lines, credit: lyrics.credit, active: active) { player.seek(to: $0) }
        } else {
            PlainLyrics(text: lyrics.plainText, credit: lyrics.credit)
        }
    }
}

private struct SyncedLyrics: View {
    let lines: [LyricLine]
    let credit: String
    let active: Int?
    let seek: (Double) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    @State private var resumeTask: Task<Void, Never>?
    private let anchor = UnitPoint(x: 0.5, y: 0.33)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Color.clear.frame(height: 90)
                    ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                        lineView(i, line).id(i)
                    }
                    LyricsCredit(text: credit).padding(.top, 24)
                    Color.clear.frame(height: 160)
                }
                .padding(.horizontal, 4)
            }
            .scrollIndicators(.hidden)
            // iOS 17 has no scroll-phase API: a simultaneous drag marks "the user is scrolling".
            .simultaneousGesture(DragGesture(minimumDistance: 6)
                .onChanged { _ in userScrolling() }
                .onEnded { _ in userScrolling() })
            .mask(edgeFade)
            .overlay(alignment: .bottom) {
                if !following, active != nil {
                    Button { resume(proxy, animated: true) } label: { Label("Back to current line", systemImage: "arrow.up.and.down.text.horizontal") }
                        .buttonStyle(.glassCapsule(small: true, style: .regular))
                        .padding(.bottom, 8)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .motion(Motion.snappy, value: following)
            .onChange(of: active) { _, _ in if following { scroll(proxy, animated: true) } }
            .onAppear { scroll(proxy, animated: false) }
            .onDisappear { resumeTask?.cancel() }
        }
    }

    private func lineView(_ i: Int, _ line: LyricLine) -> some View {
        let state: Int = active.map { i == $0 ? 0 : (i > $0 ? 1 : 2) } ?? 1   // 0 current, 1 upcoming, 2 past
        let isCurrent = state == 0
        return Button {
            seek(line.time)
            resume(nil, animated: true)
        } label: {
            Text(line.text.isEmpty ? "♪" : line.text)
                .font(.ytp(28, .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .scaleEffect(isCurrent || reduceMotion ? 1 : 0.84, anchor: .leading)
                .opacity(isCurrent ? 1 : (state == 1 ? 0.5 : 0.28))
                .contentTransition(.opacity)
                .motion(Motion.smooth, value: state)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(line.text.isEmpty ? "Instrumental break" : line.text)
        .accessibilityHint("Plays from here")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private var edgeFade: some View {
        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.07),
                               .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }

    private func scroll(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let active else { return }
        if animated {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : Motion.smooth) { proxy.scrollTo(active, anchor: anchor) }
        } else {
            proxy.scrollTo(active, anchor: anchor)
        }
    }

    /// Manual scrolling pauses the follow for a few seconds, then it springs back by itself.
    private func userScrolling() {
        following = false
        resumeTask?.cancel()
        resumeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { following = true }
        }
    }

    private func resume(_ proxy: ScrollViewProxy?, animated: Bool) {
        resumeTask?.cancel()
        following = true
        if let proxy { scroll(proxy, animated: animated) }
    }
}

private struct PlainLyrics: View {
    let text: String
    let credit: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(text)
                    .font(.ytp(20, .semibold)).foregroundStyle(.white.opacity(0.92))
                    .lineSpacing(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
                LyricsCredit(text: credit).padding(.top, 28)
                Color.clear.frame(height: 40)
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.04),
                                     .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
    }
}

private struct LyricsCredit: View {
    let text: String
    var body: some View {
        Text(text).font(.ytp(12, .medium)).foregroundStyle(.white.opacity(0.55))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LyricsSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(Array([0.82, 0.6, 0.9, 0.5, 0.74, 0.66].enumerated()), id: \.offset) { _, w in
                GeometryReader { g in
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.16))
                        .frame(width: g.size.width * w, height: 26)
                }
                .frame(height: 26)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 40).padding(.horizontal, 4)
        .shimmer()
        .accessibilityLabel("Loading lyrics")
    }
}

private struct LyricsMessage: View {
    let symbol: String
    let title: String
    let detail: String
    var retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 34, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
            Text(title).font(.ytp(20, .bold)).foregroundStyle(.white)
            Text(detail).font(.ytp(15)).foregroundStyle(.white.opacity(0.65)).multilineTextAlignment(.center)
            if let retry {
                Button("Try again", action: retry).buttonStyle(.glassCapsule(small: true, style: .regular)).padding(.top, 6)
            }
        }
        .padding(24)
        .accessibilityElement(children: .combine)
    }
}

/// One dimmed line under the title in Now Playing while the lyrics are off: the current line of a song whose
/// lyrics are already in the cache (never starts a lookup by itself).
struct LyricsPreviewLine: View {
    let track: Track
    @Environment(PlayerEngine.self) private var player
    @AppStorage(LyricsPrefs.preferSyncedKey) private var preferSynced = true
    @State private var lines: [LyricLine] = []

    var body: some View {
        Group {
            if !lines.isEmpty && preferSynced {
                let idx = LyricsLookup.currentLine(in: lines, at: player.snapshot.position + 0.2)
                let text = idx.map { lines[$0].text } ?? ""
                Text(text.isEmpty ? "♪" : text)
                    .id(idx ?? -1)
                    .font(.ytp(14, .medium)).foregroundStyle(Theme.text.opacity(0.7))
                    .lineLimit(1)
                    .transition(.opacity)
                    .motion(Motion.fade, value: idx)
                    .frame(maxWidth: .infinity).frame(height: 18)
                    .accessibilityHidden(true)
            }
        }
        .task(id: track.videoId) {
            if case .found(let l)? = AppEnvironment.shared.data.lyrics.cached(track) { lines = l.lines } else { lines = [] }
        }
    }
}
#endif
