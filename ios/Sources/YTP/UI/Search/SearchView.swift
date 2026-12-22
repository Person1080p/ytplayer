#if os(iOS)
import SwiftUI
import YTPCore
import YTPData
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
    var immediate: Int
}

/// Search (spec-ui 4.2): SQLite search history, instant local autocomplete suggestions, and YouTube/library results.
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

    @State private var recents: [SearchHistoryEntry] = []
    @State private var localTracks: [Track] = []
    @State private var suggestions: [String] = []
    @State private var submittedQuery: String = ""
    @State private var immediateRunToken = 0

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var link: YouTubeLink? { model.youtubeOn && !trimmed.isEmpty ? YouTubeLinks.parse(trimmed) : nil }
    private var tabs: [SearchTab] { model.youtubeOn ? SearchTab.allCases : [.all, .songs] }

    private var historyStore: SearchHistoryStore {
        let env = AppEnvironment.shared
        return SearchHistoryStore(db: env.store.db, clock: env.store.clock, changes: env.changes)
    }

    private var showSuggestions: Bool {
        focused && !trimmed.isEmpty && link == nil && !suggestions.isEmpty && submittedQuery.caseInsensitiveCompare(trimmed) != .orderedSame
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                PageTitle("Search")
                searchBox
                if showSuggestions {
                    suggestionsCard
                }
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
        .task(id: SearchKey(q: trimmed, tab: tab, youtube: model.youtubeOn, immediate: immediateRunToken)) { await run() }
        .task(id: trimmed) { await updateSuggestions() }
        .task {
            migrateLegacyRecentsIfNeeded()
            reloadRecents()
            await loadLocalTracks()
        }
        .onAppear {
            reloadRecents()
            if query.isEmpty && model.searchRequest == nil { focused = true }
        }
        .onChange(of: model.searchRequest, initial: true) { _, req in
            guard let req else { return }
            query = req.q
            submittedQuery = req.q.trimmingCharacters(in: .whitespacesAndNewlines)
            tab = SearchTab(rawValue: req.tab ?? "all") ?? .all
            model.searchRequest = nil
            immediateRunToken += 1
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
                Button {
                    query = ""
                    submittedQuery = ""
                    suggestions = []
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
                }.buttonStyle(.plain).accessibilityLabel("Clear")
            }
        }
        .padding(.vertical, 11).padding(.horizontal, 16)
        .glassSurface(Capsule(), interactive: true)
        .overlay(Capsule().stroke(Theme.accent.opacity(focused ? 0.9 : 0), lineWidth: 1.5).allowsHitTesting(false))
        .motion(Motion.snappy, value: focused)
    }

    /// Enter on a video link plays it with radio; otherwise records search history and runs immediately.
    private func submit() {
        focused = false
        let q = trimmed
        guard !q.isEmpty else { return }
        submittedQuery = q
        suggestions = []
        remember(q)
        if let t = linkTrack {
            Task { await player.playRadio(from: t) }
        } else {
            immediateRunToken += 1
        }
    }

    private func pickQuery(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        query = q
        submittedQuery = q
        suggestions = []
        focused = false
        remember(q)
        immediateRunToken += 1
    }

    private func remember(_ text: String? = nil) {
        let q = (text ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, link == nil else { return }
        historyStore.record(query: q)
        reloadRecents()
    }

    private func removeRecent(_ entry: SearchHistoryEntry) {
        historyStore.remove(query: entry.query)
        reloadRecents()
    }

    private func clearRecents() {
        historyStore.clear()
        UserDefaults.standard.removeObject(forKey: "ytp.recentSearches")
        recents = []
    }

    private func reloadRecents() {
        recents = historyStore.recent(limit: 20)
    }

    private func migrateLegacyRecentsIfNeeded() {
        guard historyStore.recent(limit: 1).isEmpty,
              let legacy = UserDefaults.standard.stringArray(forKey: "ytp.recentSearches"),
              !legacy.isEmpty else { return }
        for item in legacy.reversed() {
            historyStore.record(query: item)
        }
        UserDefaults.standard.removeObject(forKey: "ytp.recentSearches")
    }

    private func loadLocalTracks() async {
        let store = historyStore
        let loaded = await Task.detached(priority: .utility) { store.localTracks(limit: 400) }.value
        localTracks = loaded
    }

    private func updateSuggestions() async {
        let q = trimmed
        guard !q.isEmpty, link == nil else {
            suggestions = []
            return
        }
        // Short debounce so fast typing feels crisp without unnecessary work on every keystroke.
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard !Task.isCancelled else { return }
        let store = historyStore
        let pool = localTracks
        let next = await Task.detached(priority: .userInitiated) {
            store.suggestions(for: q, libraryTracks: pool, limit: 6)
        }.value
        guard !Task.isCancelled else { return }
        suggestions = next.filter { $0.caseInsensitiveCompare(q) != .orderedSame }
    }

    // MARK: Suggestions & Recent Searches

    private var suggestionsCard: some View {
        let recentKeys = Set(recents.map { $0.query.lowercased() })
        return VStack(spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element) { idx, item in
                let isPast = recentKeys.contains(item.lowercased())
                Button { pickQuery(item) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isPast ? "clock.arrow.circlepath" : "magnifyingglass")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isPast ? Theme.accent : Theme.muted)
                            .frame(width: 20)
                        Text(item)
                            .font(.ytp(15))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.left")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.muted)
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressScaleRow)
                if idx < suggestions.count - 1 {
                    Divider().overlay(Theme.line).padding(.leading, 42)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
    }

    @ViewBuilder private var recentSearchesSection: some View {
        MutedText(model.youtubeOn ? "Songs, artists and albums" : "Songs in your libraries", size: 14)
        if !recents.isEmpty {
            HStack {
                SectionTitle("Recent searches")
                Spacer()
                Button("Clear history") { clearRecents() }
                    .buttonStyle(LinkButtonStyle())
                    .font(.ytp(14, .medium))
            }
            .padding(.top, 4)
            VStack(spacing: 0) {
                ForEach(Array(recents.enumerated()), id: \.element.id) { idx, entry in
                    HStack(spacing: 10) {
                        Button { pickQuery(entry.query) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 15))
                                    .foregroundStyle(Theme.muted)
                                    .frame(width: 22)
                                Text(entry.query)
                                    .font(.ytp(15))
                                    .foregroundStyle(Theme.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button { removeRecent(entry) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Theme.muted)
                                .frame(width: 32, height: 32)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(entry.query)")
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .contextMenu {
                        Button("Search") { pickQuery(entry.query) }
                        Button("Remove from history", role: .destructive) { removeRecent(entry) }
                    }
                    if idx < recents.count - 1 {
                        Divider().overlay(Theme.line).padding(.leading, 44)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bg2))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 1))
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if trimmed.isEmpty {
            recentSearchesSection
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
        if let fb = results?.fallback {
            let detail = fb.isEmpty ? "" : " (\(fb))"
            return "YouTube search isn't working right now\(detail), so these are songs from your libraries and your downloaded copies."
        }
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
                inner.pressMenu(track: item.track) {
                    focused = false
                    remember()
                    if let t = item.track { Task { await player.playRadio(from: t) } }
                }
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
            } else if limit != nil, !songs.isEmpty {
                Button("See all") { tab = .songs }.buttonStyle(.pill(small: true))
            }
        }
        let shown = limit.map { Array(songs.prefix($0)) } ?? songs
        ForEach(shown, id: \.videoId) { t in
            TrackRow(track: t) {
                focused = false
                remember()
                Task { await player.playRadio(from: t) }
            }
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
        // Skip debounce when the user explicitly submitted or tapped a recent/suggestion.
        let isImmediate = submittedQuery.caseInsensitiveCompare(q) == .orderedSame
        if !isImmediate {
            // Debounce (docs/YOUTUBE-BUDGET.md): typing cancels this task, so only a query the user paused on for
            // 500 ms reaches YouTube; the catalog searches only the libraries below 2 characters.
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
        }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        let data = AppEnvironment.shared.data
        let local = tab == .all || tab == .songs
        let folder: [Track] = local ? ((try? await data.folder.search(q, limit: 20)) ?? []) : []
        do {
            let r = try await data.music.searchAll(q, filter: tab.filter, allowShortQuery: isImmediate)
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
