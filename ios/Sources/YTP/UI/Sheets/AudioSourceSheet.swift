#if os(iOS)
import SwiftUI
import YTPCore

/// "Change audio source" (spec-ui 4.10).
struct AudioSourceSheet: View {
    let track: Track
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    @State private var tab: AudioSourceTabs.Tab?
    @State private var sentence: (text: String, red: Bool)?
    @State private var libraryPlays: LibrarySourceId?
    @State private var ytMatch: YoutubeMatch?
    @State private var choice: LibraryChoice?
    @State private var query = ""
    @State private var searching = false
    @State private var yt: [(track: Track, kind: String)] = []
    @State private var searched = false
    @State private var busy = false
    @State private var error: String?

    private var tabs: [AudioSourceTabs.Tab] { AudioSourceTabs.available(for: track, status: model.status) }
    private var data: AppEnvironment { AppEnvironment.shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    CoverView(src: track.thumbnail, size: 52, videoId: track.videoId, track: track)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Change audio source").font(.ytp(16, .semibold)).foregroundStyle(Theme.text)
                        Text("\(track.title) · \(track.artist) · \(Format.time(track.duration))")
                            .font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(2)
                    }
                }
                if tabs.isEmpty {
                    MutedText("Turn on YouTube or connect a library (Plex, Jellyfin or a music folder) in Settings → Audio sources to choose where this song plays from.", size: 14)
                } else {
                    if let sentence { Text(sentence.text).font(.ytp(13)).foregroundStyle(sentence.red ? Theme.danger : Theme.muted) }
                    if tabs.count > 1 { SegmentedTabs(items: tabs.map { ($0, $0.label) }, selection: Binding(get: { tab ?? tabs[0] }, set: { tab = $0 })) }
                    if let error { ErrorLine(error) }
                    switch tab ?? tabs[0] {
                    case .youtube: youtubePane
                    case .library(let lib): libraryPane(lib)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 20).padding(.top, 8)
        }
        .task { await initial() }
        .task(id: tab) { await onTabChange() }
    }

    // MARK: Loading

    private func initial() async {
        let start = tabs
        let order = model.prefs.enabledOrder
        var playing: LibrarySourceId?
        var text: (String, Bool)?
        for source in order {
            switch source {
            case .youtube:
                break
            case .plex, .jellyfin, .local:
                guard playing == nil, let lib = LibrarySourceId.allCases.first(where: { $0.sourceId == source }),
                      model.status.isConnected(source),
                      let src = data.data.librarySources.first(where: { $0.id == lib }),
                      let item = try? await src.findItem(for: track) else { continue }
                playing = lib
                text = ("Plays from \(lib.name): \(item.title) · \(item.artist).", false)
            }
            if playing != nil || source == .youtube { break }
        }
        libraryPlays = playing
        do {
            let match = await data.data.youtubeMatches.youtubeMatch(videoId: track.videoId)
            ytMatch = match
            if text == nil {
                let cached = await data.audioCache.freshVideoIDs().contains(track.videoId)
                if match.missing && playing == nil { text = ("No audio found for this song. Pick a source below.", true) }
                else if cached { text = ("Plays from the copy saved on this device.", false) }
                else { text = (youtubeSentence(match), false) }
            }
        }
        sentence = text
        if tab == nil {
            if let playing, start.contains(.library(playing)) {
                tab = .library(playing)
            } else if start.contains(.youtube) {
                tab = .youtube
            } else {
                tab = start.first
            }
        }
    }

    private func youtubeSentence(_ m: YoutubeMatch) -> String {
        switch m.kind {
        case .picked: return "Plays from a YouTube video you picked" + (m.track.map { ": \($0.title) · \($0.artist)" } ?? "") + "."
        case .selfVideo: return "Plays from YouTube (its own video)."
        case .matched: return "Plays from YouTube: \(m.track?.title ?? "") · \(m.track?.artist ?? "")."
        case .none: return "Nothing was found on YouTube. Pick a video below."
        default: return "Found on YouTube the first time it plays, or pick one below."
        }
    }

    private func onTabChange() async {
        error = nil
        yt = []
        searched = false
        guard let t = tab ?? tabs.first else { return }
        switch t {
        case .youtube:
            query = "\(Format.firstArtist(track.artist)) \(track.title)"
            if ytMatch?.kind == YoutubeMatch.Kind.none || ytMatch?.missing == true { await searchYouTube() }
        case .library(let lib):
            query = track.title
            choice = nil
            if let src = data.data.librarySources.first(where: { $0.id == lib }) {
                do {
                    choice = try await src.choice(for: track)
                } catch {
                    self.error = LoadFailure.from(error)?.message ?? YTPError.wrap(error).message
                }
            }
        }
    }

    // MARK: YouTube

    @ViewBuilder private var youtubePane: some View {
        if let lib = libraryPlays {
            Text("\(lib.name) plays this song now: it comes before YouTube in Settings → Audio sources. To use YouTube, choose “Never use \(lib.name) for this song” on the \(lib.tabLabel) tab.")
                .font(.ytp(13)).foregroundStyle(Theme.warn)
        }
        if let cur = ytMatch?.track ?? (ytMatch?.kind == .selfVideo ? track : nil) { matchRow(cur, label: nil, current: true, action: {}) }
        if MediaID.isYouTubeId(track.videoId) { MutedText("Wrong video? Search YouTube and pick the right one; this song plays from it from now on.") }
        searchForm("Search YouTube", running: searching) { Task { await searchYouTube() } }
        ForEach(yt, id: \.track.videoId) { r in
            matchRow(r.track, label: r.kind, current: r.track.videoId == currentYouTubeId) { Task { await useYouTube(r.track) } }
        }
        if searched && yt.isEmpty && !searching { MutedText("Nothing on YouTube for that. Try fewer words.") }
        if MediaID.isYouTubeId(track.videoId) {
            if ytMatch?.kind == .picked {
                Button(busy ? "Switching…" : "Go back to the song's own video") { Task { await lookAgain() } }
                    .buttonStyle(LinkButtonStyle()).font(.ytp(14)).disabled(busy)
            }
        } else {
            Button(busy ? "Looking…" : "Let the app look again automatically") { Task { await lookAgain() } }
                .buttonStyle(LinkButtonStyle()).font(.ytp(14)).disabled(busy)
        }
    }

    private func searchYouTube() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searching = true
        error = nil
        let music = data.data.music
        async let songsResult: Result<[Track], Error> = {
            do { return .success(try await music.searchSongs(q, limit: 10)) }
            catch { return .failure(error) }
        }()
        async let videosResult: Result<[Track], Error> = {
            do { return .success(try await music.searchVideos(q, limit: 10)) }
            catch { return .failure(error) }
        }()
        let sr = await songsResult
        let vr = await videosResult
        var found: [(track: Track, kind: String)] = []
        var firstError: Error?
        switch sr {
        case .success(let tracks): found += tracks.map { (track: $0, kind: "Song") }
        case .failure(let e): firstError = firstError ?? e
        }
        switch vr {
        case .success(let tracks): found += tracks.map { (track: $0, kind: "Video") }
        case .failure(let e): firstError = firstError ?? e
        }
        if found.isEmpty, let firstError {
            self.error = LoadFailure.from(firstError)?.message ?? YTPError.wrap(firstError).message
        }
        var seen = Set<String>()
        yt = found.filter { !MediaID.isLibraryOnlyId($0.track.videoId) && seen.insert($0.track.videoId).inserted }
        searched = true
        searching = false
    }

    /// The video the song plays from now (a pick, a match, or its own video).
    private var currentYouTubeId: String? {
        ytMatch?.track?.videoId ?? (ytMatch?.kind == .selfVideo ? track.videoId : nil)
    }

    private func useYouTube(_ t: Track) async {
        busy = true
        do {
            _ = try await data.data.youtubeMatches.setYouTubeMatch(videoId: track.videoId, track: t)
            await applied("Plays from YouTube: \(t.title)")
        } catch { self.error = YTPError.wrap(error).message }
        busy = false
    }

    /// "Go back to the song's own video" (clears the pick) or, for songs from other services, "look again".
    private func lookAgain() async {
        busy = true
        do {
            let m = try await data.data.youtubeMatches.retryYouTubeMatch(videoId: track.videoId)
            ytMatch = m
            if MediaID.isYouTubeId(track.videoId) { await applied("Back to the song's own video") }
            else if m.kind == .matched, let t = m.track { await applied("Found: \(t.title)") } else {
                model.showToast("Still nothing on YouTube: pick a video below")
                await searchYouTube()
            }
        } catch { self.error = YTPError.wrap(error).message }
        busy = false
    }

    // MARK: Library

    @ViewBuilder private func libraryPane(_ lib: LibrarySourceId) -> some View {
        let name = lib.name
        let source = model.status.prefs.isOn(lib.sourceId)
        if !source {
            Text("\(name) is turned off in Settings → Audio sources, so nothing plays from it until it's on again.")
                .font(.ytp(13)).foregroundStyle(Theme.warn)
        }
        if let c = choice {
            FlowRow {
                if c.mode != .auto { Button("Back to automatic") { Task { await setMode(lib, .auto) } }.buttonStyle(.pill(small: true)) }
                if c.mode != .off { Button("Never use \(name) for this song") { Task { await setMode(lib, .off) } }.buttonStyle(.pill(small: true)) }
            }
            MutedText(modeText(c, name))
            searchForm("Search \(lib.tabLabel)", running: searching) { Task { await searchLibrary(lib) } }
            ForEach(c.candidates, id: \.track.videoId) { cand in
                let id = MediaID.libraryItem(cand.track.videoId)?.itemId
                matchRow(cand.track, label: nil, current: id != nil && id == c.current, extra: cand.live ? "live" : nil) {
                    Task { await pick(lib, cand.track) }
                }
            }
            if c.candidates.isEmpty && !searching { MutedText("Nothing in \(name) for that. Try a shorter search (just the title).") }
        } else if error == nil { Spinner() }
    }

    private func modeText(_ c: LibraryChoice, _ name: String) -> String {
        switch c.mode {
        case .off: return "Never plays from \(name). Pick a track below to change that."
        case .picked: return "Plays the \(name) track you picked. “Back to automatic” lets the app choose again."
        case .auto: return c.current != nil
            ? "Plays the highlighted \(name) track when \(name) is its first source. Pick another to always use that one."
            : "No \(name) copy matched automatically. Pick one to use it."
        }
    }

    private func searchLibrary(_ lib: LibrarySourceId) async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let src = data.data.librarySources.first(where: { $0.id == lib }) else { return }
        searching = true
        do {
            let found = try await src.search(q, limit: 30)
            var c = choice ?? LibraryChoice()
            c.candidates = found.map { LibraryChoice.Candidate(track: $0, score: 1, live: false) }
            choice = c
        } catch { self.error = YTPError.wrap(error).message }
        searching = false
    }

    private func setMode(_ lib: LibrarySourceId, _ mode: LibraryChoice.Mode) async {
        guard let src = data.data.librarySources.first(where: { $0.id == lib }) else { return }
        do {
            try await src.clearMatch(videoId: track.videoId, mode: mode)
            await applied(mode == .auto ? "Back to automatic \(lib.name) matching" : "Won't play from \(lib.name)")
        } catch { self.error = YTPError.wrap(error).message }
    }

    private func pick(_ lib: LibrarySourceId, _ t: Track) async {
        guard let src = data.data.librarySources.first(where: { $0.id == lib }),
              let itemId = MediaID.libraryItem(t.videoId)?.itemId else { return }
        do {
            _ = try await src.setMatch(videoId: track.videoId, itemId: itemId)
            await applied("Plays from \(lib.name): \(t.album ?? t.title)")
        } catch { self.error = YTPError.wrap(error).message }
    }

    // MARK: Shared

    private func applied(_ message: String) async {
        let playing = player.queue.current?.track.videoId == track.videoId
        model.showToast(playing ? message + " — switching now" : message)
        await player.reloadSource(videoId: track.videoId)
        model.closeSheet()
    }

    private func searchForm(_ button: String, running: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            TextField("", text: $query).ytpField().submitLabel(.search).onSubmit(action)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(running ? "Searching…" : button, action: action).buttonStyle(.pill(small: true)).disabled(running)
        }
    }

    private func matchRow(_ t: Track, label: String?, current: Bool, extra: String? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button { if !current { action() } } label: {
                HStack(spacing: 12) {
                    CoverView(src: t.thumbnail, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).font(.ytp(15, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                        Text([label, t.album, t.artist, Format.time(t.duration), extra].compactMap { $0 }.joined(separator: " · "))
                            .font(.ytp(12)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }.buttonStyle(.plain).disabled(busy || current).accessibilityLabel(current ? "\(t.title), plays from this now" : "Use \(t.title)")
            if current { Text("current").font(.ytp(12)).foregroundStyle(Theme.muted) }
            else { Button("Use this", action: action).buttonStyle(.pill(small: true)).disabled(busy) }
        }
        .padding(.vertical, 2)
    }
}

extension LibrarySourceId {
    /// User-visible name (`SOURCE_LABELS` on the web): "Music folder", not the tab's short "Folder".
    var name: String { self == .local ? "Music folder" : tabLabel }
}
#endif
