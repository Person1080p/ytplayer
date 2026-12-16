#if os(iOS)
import SwiftUI
import YTPCore
import YTPYouTube

enum SearchTab: String, CaseIterable, Hashable {
    case all, songs, artists, albums
    var label: String { rawValue.capitalized }
    var filter: SearchFilter? {
        switch self {
        case .all: return nil
        case .songs: return .songs
        case .artists: return .artists
        case .albums: return .albums
        }
    }
}

private struct SearchKey: Hashable {
    var q: String
    var tab: SearchTab
    var youtube: Bool
}

/// Search (spec-ui 4.2).
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var query = ""
    @State private var tab: SearchTab = .all
    @State private var results: SearchResults?
    @State private var folderSongs: [Track] = []
    @State private var loading = false
    @State private var failure: LoadFailure?
    @State private var linkTrack: Track?
    @State private var linkList: String?
    @State private var linkLoading = false
    @FocusState private var focused: Bool
    @State private var recents: [String] = UserDefaults.standard.stringArray(forKey: "ytp.recentSearches") ?? []

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var link: YouTubeLink? { model.youtubeOn && !trimmed.isEmpty ? YouTubeLinks.parse(trimmed) : nil }
    private var tabs: [SearchTab] { model.youtubeOn ? SearchTab.allCases : [.all, .songs] }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                PageTitle("Search")
                searchBox
                if !trimmed.isEmpty, link == nil {
                    SegmentedTabs(items: tabs.map { ($0, $0.label) }, selection: $tab)
                }
                content
            }
            .padding(.horizontal, Metrics.page).padding(.bottom, 24)
            // Fill the screen so empty space is tappable; row buttons and links still take their own taps first.
            .motion(Motion.fade, value: loading)
            .frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height * 0.75, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture { focused = false }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar(.hidden, for: .navigationBar)
        .task(id: SearchKey(q: trimmed, tab: tab, youtube: model.youtubeOn)) { await run() }
        .onAppear { if query.isEmpty && model.searchRequest == nil { focused = true } }
        .onChange(of: model.searchRequest, initial: true) { _, req in
            guard let req else { return }
            query = req.q
            tab = SearchTab(rawValue: req.tab ?? "all") ?? .all
            model.searchRequest = nil
        }
        .onChange(of: model.youtubeOn) { _, _ in if !tabs.contains(tab) { tab = .all } }
    }

    private var searchBox: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 18)).foregroundStyle(Theme.muted)
            TextField("", text: $query, prompt: Text(model.youtubeOn ? "Songs, artists, albums, or a YouTube link" : "Songs in your libraries").foregroundStyle(Theme.muted))
                .font(.ytp(16)).foregroundStyle(Theme.text).tint(Theme.accent)
                .submitLabel(.search).focused($focused)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.webSearch)
                .onSubmit { submit() }
            if !query.isEmpty {
                Button { query = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
                }.buttonStyle(.plain).accessibilityLabel("Clear")
            }
        }
        .padding(.vertical, 11).padding(.horizontal, 16)
        .glassSurface(Capsule(), interactive: true)
        .overlay(Capsule().stroke(Theme.accent.opacity(focused ? 0.9 : 0), lineWidth: 1.5).allowsHitTesting(false))
        .motion(Motion.snappy, value: focused)
    }

    /// Enter on a video link plays it with radio.
    private func submit() {
        focused = false
        remember()
        if let t = linkTrack { Task { await player.playRadio(from: t) } }
    }

    private func remember() {
        guard !trimmed.isEmpty, link == nil else { return }
        recents = Array(([trimmed] + recents.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }).prefix(8))
        UserDefaults.standard.set(recents, forKey: "ytp.recentSearches")
    }

    private func clearRecents() {
        recents = []
        UserDefaults.standard.removeObject(forKey: "ytp.recentSearches")
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if trimmed.isEmpty {
            MutedText(model.youtubeOn ? "Songs, artists and albums" : "Songs in your libraries", size: 14)
            if !recents.isEmpty {
                HStack {
                    SectionTitle("Recent")
                    Spacer()
                    Button("Clear") { clearRecents() }.buttonStyle(LinkButtonStyle())
                }
                GlassGroup(spacing: 8) {
                    FlowRow {
                        ForEach(recents, id: \.self) { r in
                            Button { query = r; focused = false } label: {
                                GlassChip(r, systemImage: "clock.arrow.circlepath")
                            }.buttonStyle(.pressScale)
                        }
                    }
                }
            }
        } else if link != nil {
            linkContent
        } else {
            if let notice { Notice(notice) }
            if results == nil && folderSongs.isEmpty && failure == nil { SkeletonRows(count: 7) }
            if let f = failure, folderSongs.isEmpty {
                if f.offline { MutedText("You appear to be offline.", size: 14) } else { ErrorLine(f.message) }
            }
            if let results { resultsView(results) } else if !folderSongs.isEmpty { songsSection(songs: mergedSongs(.empty), limit: nil) }
        }
    }

    private var notice: String? {
        if !model.youtubeOn { return "YouTube is off (Settings → Audio sources), so these are songs from your libraries." }
        if results?.fallback != nil { return "YouTube search isn't working right now, so these are songs from your libraries and your downloaded copies." }
        return nil
    }

    @ViewBuilder private var linkContent: some View {
        if linkLoading { SkeletonRows(count: 1) }
        if let t = linkTrack {
            topResult(HomeItem(kind: .song, title: t.title, subtitle: t.artist, thumbnail: t.thumbnail, videoId: t.videoId, track: t),
                      heading: "From the link")
            if let list = linkList {
                Button("Open the playlist this link is from") {
                    model.push(.collection(id: list, title: nil), on: .search)
                    query = ""
                }.buttonStyle(.pill())
            }
        }
        if let f = failure, !f.offline { ErrorLine(f.message) }
    }

    @ViewBuilder private func resultsView(_ r: SearchResults) -> some View {
        let songs = mergedSongs(r)
        let empty = songs.isEmpty && r.artists.isEmpty && r.albums.isEmpty && r.playlists.isEmpty && r.videos.isEmpty && r.top == nil
        switch tab {
        case .all:
            if let top = r.top { topResult(top) }
            if !songs.isEmpty { songsSection(songs: songs, limit: 5) }
            if !r.artists.isEmpty { ShelfView(title: "Artists", items: r.artists) }
            if !r.albums.isEmpty { ShelfView(title: "Albums", items: r.albums) }
            if !r.videos.isEmpty { ShelfView(title: "Videos", items: r.videos.map { HomeItem(kind: .video, title: $0.title, subtitle: $0.artist, thumbnail: $0.thumbnail, videoId: $0.videoId, track: $0) }) }
            if !r.playlists.isEmpty { ShelfView(title: "Playlists", items: r.playlists) }
        case .songs:
            songsSection(songs: songs, limit: nil)
        case .artists:
            CardGrid(items: prepend(r.top, kind: .artist, to: r.artists))
        case .albums:
            CardGrid(items: prepend(r.top, kind: .album, to: r.albums))
        }
        if empty && !loading { emptyText }
    }

    private var emptyText: some View {
        MutedText(!model.youtubeOn ? "Nothing matching in your libraries." : results?.fallback != nil ? "Nothing matching in your libraries or the audio cache." : "No results.", size: 14)
    }

    private func prepend(_ top: HomeItem?, kind: HomeItem.Kind, to items: [HomeItem]) -> [HomeItem] {
        guard let top, top.kind == kind, !items.contains(top) else { return items }
        return [top] + items
    }

    private func topResult(_ item: HomeItem, heading: String? = nil) -> some View {
        let label: String = {
            switch item.kind {
            case .artist: return "Artist"
            case .album: return "Album"
            case .playlist: return "Playlist"
            case .song: return "Song"
            case .video: return "Video"
            }
        }()
        let inner = HStack(spacing: 14) {
            CoverView(src: item.thumbnail, size: 96, round: item.kind == .artist, videoId: item.track?.videoId, radius: 8, track: item.track)
            VStack(alignment: .leading, spacing: 4) {
                Caption(heading ?? "Top result · \(label)")
                Text(item.title).font(.ytp(22, .bold)).foregroundStyle(Theme.text).lineLimit(2)
                if !item.subtitle.isEmpty { Text(item.subtitle).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(2) }
            }
            Spacer(minLength: 0)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.bg2))
        return Group {
            if let route = itemRoute(item) {
                NavigationLink(value: route) { inner }.buttonStyle(.pressScale)
            } else {
                inner.pressMenu(track: item.track) { focused = false; if let t = item.track { Task { await player.playRadio(from: t) } } }
            }
        }
    }

    @ViewBuilder private func songsSection(songs: [Track], limit: Int?) -> some View {
        HStack {
            SectionTitle("Songs")
            Spacer()
            if tab == .songs {
                Button("Add all to queue") {
                    Task { await player.enqueue(songs, at: .end) }
                }.buttonStyle(.pill(small: true)).disabled(songs.isEmpty)
            } else if let limit, songs.count > limit {
                Button("See all") { tab = .songs }.buttonStyle(.pill(small: true))
            }
        }
        let shown = limit.map { Array(songs.prefix($0)) } ?? songs
        ForEach(shown, id: \.videoId) { t in
            TrackRow(track: t) { focused = false; Task { await player.playRadio(from: t) } }
        }
    }

    // MARK: Merging and loading

    private func key(_ t: Track) -> String {
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        return norm(Format.firstArtist(t.artist)) + "|" + norm(t.title)
    }

    /// Folder songs first, de-duplicated against server songs by `primaryArtist|normalizedTitle`.
    private func mergedSongs(_ r: SearchResults) -> [Track] {
        guard tab == .all || tab == .songs else { return r.songs }
        var seen = Set<String>()
        var out: [Track] = []
        for t in folderSongs + r.songs where seen.insert(key(t)).inserted { out.append(t) }
        return out
    }

    private func run() async {
        failure = nil
        linkTrack = nil
        linkList = nil
        let q = trimmed
        guard !q.isEmpty else { results = nil; folderSongs = []; loading = false; return }
        if let link {
            results = nil
            await handle(link)
            return
        }
        // Debounce (docs/YOUTUBE-BUDGET.md): typing cancels this task, so only a query the user paused on for
        // 500 ms reaches YouTube; the catalog searches only the libraries below 2 characters.
        do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        let data = AppEnvironment.shared.data
        let local = tab == .all || tab == .songs
        let folder: [Track] = local ? ((try? await data.folder.search(q, limit: 20)) ?? []) : []
        do {
            let r = try await data.music.searchAll(q, filter: tab.filter)
            guard !Task.isCancelled else { return }
            folderSongs = folder
            results = r
        } catch {
            guard !Task.isCancelled else { return }
            folderSongs = folder
            results = nil
            failure = LoadFailure.from(error)
        }
    }

    private func handle(_ link: YouTubeLink) async {
        switch link {
        case .video(let id, let list):
            linkLoading = true
            defer { linkLoading = false }
            do {
                let t = try await AppEnvironment.shared.data.music.track(videoId: id)
                guard !Task.isCancelled else { return }
                linkTrack = t
                linkList = list
            } catch {
                if let f = LoadFailure.from(error) { failure = LoadFailure(message: "Couldn't load that video: \(f.message)", offline: f.offline) }
            }
        default:
            // Non-video links open after a 400 ms pause so half-typed links don't navigate.
            do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            let route: Route
            switch link {
            case .playlist(let id): route = .collection(id: id, title: nil)
            case .album(let id): route = .collection(id: id, title: nil)
            case .artist(let id): route = .artist(id: id)
            case .video: return
            }
            query = ""
            model.push(route, on: .search)
        }
    }
}
#endif
