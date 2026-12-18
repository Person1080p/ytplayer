#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

struct DownloadedLibraryItem: Identifiable, Hashable {
    enum Origin: String {
        case downloaded = "Downloaded"
        case cached = "Cached"
        case folder = "Folder"
    }
    let track: Track
    let origin: Origin
    var id: String { track.videoId }
}

private struct LibraryArtistGroup: Identifiable, Hashable {
    let artist: String
    let tracks: [Track]
    let thumbnail: String?
    var id: String { artist.lowercased() }
}

private struct LibraryAlbumGroup: Identifiable, Hashable {
    let album: String
    let artist: String
    let tracks: [Track]
    let thumbnail: String?
    var id: String { "\(artist.lowercased())::\(album.lowercased())" }
}

@MainActor
@Observable
final class LibraryModel {
    var entries: [LikedEntry] = []
    var downloaded: [DownloadedLibraryItem] = []
    var jobs: [ImportJob] = []
    var loaded = false
    var downloadedLoaded = false
    var failure: LoadFailure?

    func reload(filter: LikedFilter) async {
        do {
            let list = try await AppEnvironment.shared.data.library.liked(filter)
            if Task.isCancelled { return }
            entries = list
            failure = nil
        } catch { if let f = LoadFailure.from(error) { failure = f } }
        loaded = true
    }

    func reloadDownloaded() async {
        let env = AppEnvironment.shared
        let org = PlaylistOrganizationStore(db: env.store.db, clock: SystemClock(), changes: env.changes)
        let freshIDs = await env.audioCache.freshVideoIDs()
        let pinnedIDs = org.explicitlyDownloadedVideoIDs()
        let offlineCacheIDs = freshIDs.union(pinnedIDs)

        let dbTracks = org.cachedTracks(videoIDs: offlineCacheIDs)
        var tracksById: [String: Track] = Dictionary(uniqueKeysWithValues: dbTracks.map { ($0.videoId, $0) })
        for e in entries {
            if let t = e.track, offlineCacheIDs.contains(t.videoId), tracksById[t.videoId] == nil {
                tracksById[t.videoId] = t
            }
        }

        var items: [DownloadedLibraryItem] = []
        var seen = Set<String>()

        for id in pinnedIDs where seen.insert(id).inserted {
            if let t = tracksById[id] {
                items.append(DownloadedLibraryItem(track: t, origin: .downloaded))
            }
        }
        for id in freshIDs where seen.insert(id).inserted {
            if let t = tracksById[id] {
                items.append(DownloadedLibraryItem(track: t, origin: .cached))
            }
        }
        for row in env.data.folder.rows() where row.playable && seen.insert(row.id).inserted {
            let t = Track(
                videoId: row.id,
                title: row.title,
                artist: row.artist,
                album: row.album,
                duration: row.duration,
                thumbnail: row.cover == nil ? nil : "ytp-folder://" + row.id
            )
            items.append(DownloadedLibraryItem(track: t, origin: .folder))
        }

        if Task.isCancelled { return }
        downloaded = items
        downloadedLoaded = true
    }

    /// Polls every 3 s while a job runs (spec-ui 4.3).
    func pollJobs() async {
        let imports = AppEnvironment.shared.data.imports
        while !Task.isCancelled {
            jobs = await imports.jobs()
            guard jobs.contains(where: { $0.status == .running }) else { break }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    var recentJobs: [ImportJob] {
        let now = Int(Date().timeIntervalSince1970)
        return jobs.filter { $0.status == .running || now - ($0.finishedAt ?? $0.startedAt) < 600 }
            .filter { $0.provider != ImportProvider.local }
    }
}

private struct FilterKey: Hashable {
    var q: String
    var provider: String?
    var unmatched: Bool
    var tick: Int
}

/// Library: multi-mode browser (Songs, Artists, Albums, Downloaded) with sorting, multi-select bulk actions,
/// imports, and track matching (spec-ui 4.3).
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var lib = LibraryModel()

    @State private var browseMode: LibraryBrowseMode = .songs
    @State private var sortOrder: TrackSortOrder = .dateAdded
    @State private var sortAscending = false

    @State private var selecting = false
    @State private var selectedEntryIDs: Set<Int> = []
    @State private var confirmBulkRemove = false

    @State private var importOpen = false
    @State private var query = ""
    @State private var provider: String?
    @State private var unmatchedOnly = false
    @State private var matchEntry: LikedEntry?
    @State private var retrying = false

    @State private var selectedArtist: LibraryArtistGroup?
    @State private var selectedAlbum: LibraryAlbumGroup?

    private let providers = [ImportProvider.local, ImportProvider.ytmusic, ImportProvider.lastfm, ImportProvider.listenbrainz,
                             ImportProvider.librefm, ImportProvider.customScrobble, ImportProvider.spotify,
                             ImportProvider.deezer, ImportProvider.demus, ImportProvider.file, ImportProvider.lastfmSync,
                             ImportProvider.listenbrainzSync, ImportProvider.librefmSync, ImportProvider.customScrobbleSync]

    private let albumGridColumns = [
        GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 14, alignment: .top)
    ]

    private var narrowed: Bool { provider != nil || unmatchedOnly }
    private var filtering: Bool { !query.isEmpty || narrowed }

    private var sortedEntries: [LikedEntry] {
        PlaylistOrganizationStore.sortLikedEntries(lib.entries, by: sortOrder, ascending: sortAscending)
    }

    private var playable: [Track] {
        sortedEntries.compactMap { isUnmatched($0) ? nil : $0.track }
    }

    private var artistGroups: [LibraryArtistGroup] {
        PlaylistOrganizationStore.groupByArtist(lib.entries).map {
            LibraryArtistGroup(artist: $0.artist, tracks: $0.tracks, thumbnail: $0.thumbnail)
        }
    }

    private var albumGroups: [LibraryAlbumGroup] {
        PlaylistOrganizationStore.groupByAlbum(lib.entries).map {
            LibraryAlbumGroup(album: $0.album, artist: $0.artist, tracks: $0.tracks, thumbnail: $0.thumbnail)
        }
    }

    private var filteredDownloaded: [DownloadedLibraryItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? lib.downloaded : lib.downloaded.filter {
            $0.track.title.lowercased().contains(q)
                || $0.track.artist.lowercased().contains(q)
                || ($0.track.album?.lowercased().contains(q) ?? false)
        }
        let sortedTracks = PlaylistOrganizationStore.sortTracks(base.map(\.track), by: sortOrder, ascending: sortAscending)
        let originById = Dictionary(uniqueKeysWithValues: base.map { ($0.track.videoId, $0.origin) })
        return sortedTracks.compactMap { t in
            originById[t.videoId].map { DownloadedLibraryItem(track: t, origin: $0) }
        }
    }

    private var selectedEntries: [LikedEntry] {
        sortedEntries.filter { selectedEntryIDs.contains($0.id) }
    }

    private var selectedPlayableTracks: [Track] {
        selectedEntries.compactMap { isUnmatched($0) ? nil : $0.track }
    }

    private func isUnmatched(_ e: LikedEntry) -> Bool { e.status == .unmatched || e.status == .error || e.track == nil }
    private var unmatchedCount: Int { lib.entries.filter { $0.status == .unmatched || $0.status == .error }.count }
    private var running: Bool { lib.jobs.contains { $0.status == .running } }
    private var showEmpty: Bool {
        browseMode != .downloaded && lib.loaded && lib.entries.isEmpty && !filtering && lib.failure == nil && lib.downloaded.isEmpty
    }

    var body: some View {
        Group {
            if showEmpty {
                List {
                    ContentUnavailableView {
                        Label("Your library is empty", systemImage: "heart.slash")
                    } description: {
                        Text("Import your liked songs from YouTube Music, Last.fm, ListenBrainz, Libre.fm, Deezer or a file.")
                    } actions: {
                        Button("Import songs") { importOpen = true }.buttonStyle(.pill(.primary))
                    }
                    .padding(.top, 80)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    ForEach(lib.recentJobs) { JobCard(job: $0).listRowBackground(Color.clear).listRowSeparator(.hidden) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                list
            }
        }
        .background(Theme.bg)
        .navigationTitle("Library")
        .navigationBarTitleDisplayMode(.large)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar { toolbarItems }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: searchPrompt)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting && browseMode == .songs {
                bulkActionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.snappy, value: selecting)
        .onChange(of: browseMode) { _, mode in
            if mode != .songs && selecting { exitSelection() }
            if mode == .downloaded { Task { await lib.reloadDownloaded() } }
        }
        .task(id: FilterKey(q: query, provider: provider, unmatched: unmatchedOnly, tick: model.libraryTick)) {
            if !query.isEmpty { try? await Task.sleep(nanoseconds: 200_000_000) }
            if Task.isCancelled { return }
            await lib.reload(filter: filter)
            await lib.reloadDownloaded()
        }
        .task(id: model.libraryTick) { await lib.pollJobs() }
        .onChange(of: model.libraryImportOpen, initial: true) { _, open in
            if open { importOpen = true; model.libraryImportOpen = false }
        }
        .sheet(isPresented: $importOpen) {
            NavigationStack {
                ImportPanel(jobs: lib.recentJobs, onStarted: { model.libraryTick += 1 })
                    .navigationTitle("Import songs").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { importOpen = false } } }
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
            .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
        .sheet(item: $matchEntry) { entry in
            MatchSheet(entry: entry) { model.libraryTick += 1 }
                .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg2).preferredColorScheme(.dark)
        }
        .sheet(item: $selectedArtist) { group in
            LibraryArtistSheet(group: group)
                .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
        .sheet(item: $selectedAlbum) { group in
            LibraryAlbumSheet(group: group)
                .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
        .confirmationDialog(
            "Remove \(selectedEntryIDs.count) song\(selectedEntryIDs.count == 1 ? "" : "s") from your library?",
            isPresented: $confirmBulkRemove,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { removeSelected() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var searchPrompt: String {
        switch browseMode {
        case .songs: return "Filter liked tracks"
        case .artists: return "Filter library artists"
        case .albums: return "Filter library albums"
        case .downloaded: return "Filter downloaded tracks"
        }
    }

    // MARK: - Main List

    private var list: some View {
        List {
            modeSelectorRow.plainRow(top: 0, bottom: 8)
            header.plainRow(top: 0, bottom: 8)
            ForEach(lib.recentJobs) { JobCard(job: $0).plainRow(bottom: 8) }
            if let f = lib.failure, !f.offline, browseMode != .downloaded { ErrorLine(f.message).plainRow() }

            switch browseMode {
            case .songs:
                songsContent
            case .artists:
                artistsContent
            case .albums:
                albumsContent
            case .downloaded:
                downloadedContent
            }
        }
        .pageList()
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await lib.reload(filter: filter)
            await lib.reloadDownloaded()
        }
    }

    private var modeSelectorRow: some View {
        SegmentedTabs(
            items: LibraryBrowseMode.allCases.map { ($0, $0.title) },
            selection: $browseMode
        )
    }

    // MARK: - Songs Mode

    @ViewBuilder private var songsContent: some View {
        if !lib.loaded {
            SkeletonRows(count: 8).plainRow()
        } else if sortedEntries.isEmpty {
            if filtering {
                ContentUnavailableView.search.plainRow()
            } else {
                ContentUnavailableView {
                    Label("No liked songs yet", systemImage: "heart.slash")
                } description: {
                    Text("Heart songs as you listen or import your library.")
                } actions: {
                    Button("Import songs") { importOpen = true }.buttonStyle(.pill(.primary))
                }
                .padding(.top, 24)
                .plainRow()
            }
        } else {
            ForEach(sortedEntries) { entry in
                songRow(entry).plainRow()
                    .swipeActions(edge: .trailing) {
                        if !selecting {
                            Button(role: .destructive) { remove(entry) } label: { Label("Remove", systemImage: "trash") }
                            Button { matchEntry = entry } label: { Label(matchLabel(entry), systemImage: "arrow.triangle.2.circlepath") }.tint(Theme.accent2)
                        }
                    }
                    .contextMenu { if !selecting { menu(entry) } }
            }
        }
    }

    // MARK: - Artists Mode

    @ViewBuilder private var artistsContent: some View {
        if !lib.loaded {
            SkeletonRows(count: 6).plainRow()
        } else if artistGroups.isEmpty {
            ContentUnavailableView {
                Label(filtering ? "No matching artists" : "No artists yet", systemImage: "music.mic")
            } description: {
                Text(filtering ? "Try clearing your search or filter." : "Matched songs in your library will be grouped by artist here.")
            }
            .padding(.top, 32)
            .plainRow()
        } else {
            ForEach(artistGroups) { group in
                Button { selectedArtist = group } label: {
                    HStack(spacing: 12) {
                        CoverView(src: group.thumbnail, size: 48, round: true, track: group.tracks.first)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.artist)
                                .font(.ytp(15, .medium))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                            Text("\(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s")")
                                .font(.ytp(13))
                                .foregroundStyle(Theme.muted)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.muted)
                    }
                    .padding(4)
                    .frame(minHeight: 58)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .plainRow()
                .contextMenu {
                    Button { Task { await player.play(tracks: group.tracks, startingAt: 0) } } label: {
                        Label("Play \(group.artist)", systemImage: "play.fill")
                    }
                    Button { Task { await player.play(tracks: group.tracks.shuffled(), startingAt: 0) } } label: {
                        Label("Shuffle", systemImage: "shuffle")
                    }
                    if model.youtubeOn {
                        Button { model.goToArtist(named: group.artist) } label: {
                            Label("Open Artist Page", systemImage: "person.wave.2")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Albums Mode

    @ViewBuilder private var albumsContent: some View {
        if !lib.loaded {
            SkeletonRows(count: 6).plainRow()
        } else if albumGroups.isEmpty {
            ContentUnavailableView {
                Label(filtering ? "No matching albums" : "No albums found", systemImage: "square.stack")
            } description: {
                Text(filtering ? "Try clearing your search or filter." : "Songs with album metadata in your library appear here.")
            }
            .padding(.top, 32)
            .plainRow()
        } else {
            LazyVGrid(columns: albumGridColumns, spacing: 16) {
                ForEach(albumGroups) { group in
                    Button { selectedAlbum = group } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            CoverView(src: group.thumbnail, size: 152, radius: 10, track: group.tracks.first)
                                .frame(maxWidth: .infinity)
                            Text(group.album)
                                .font(.ytp(14, .semibold))
                                .foregroundStyle(Theme.text)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text("\(group.artist) · \(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s")")
                                .font(.ytp(12))
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressScale)
                }
            }
            .padding(.top, 4)
            .plainRow()
        }
    }

    // MARK: - Downloaded Mode

    @ViewBuilder private var downloadedContent: some View {
        if !lib.downloadedLoaded {
            SkeletonRows(count: 6).plainRow()
        } else if filteredDownloaded.isEmpty {
            ContentUnavailableView {
                Label(query.isEmpty ? "No offline songs" : "No matching downloads", systemImage: "arrow.down.circle")
            } description: {
                Text(query.isEmpty
                     ? "Cached YouTube plays, explicitly downloaded tracks, and files in your Music Folder appear here for offline playback."
                     : "No offline tracks match “\(query)”.")
            }
            .padding(.top, 32)
            .plainRow()
        } else {
            let tracks = filteredDownloaded.map(\.track)
            ForEach(Array(filteredDownloaded.enumerated()), id: \.element.id) { idx, item in
                TrackRow(
                    track: item.track,
                    trailing: AnyView(originBadge(item.origin))
                ) {
                    Task { await player.play(tracks: tracks, startingAt: idx) }
                }
                .plainRow()
            }
        }
    }

    private func originBadge(_ origin: DownloadedLibraryItem.Origin) -> some View {
        let color: Color = switch origin {
        case .downloaded: Theme.accent
        case .cached: Theme.ok
        case .folder: Theme.folderBadge
        }
        return Text(origin.rawValue)
            .font(.ytp(10, .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.16)))
    }

    private var filter: LikedFilter {
        LikedFilter(provider: provider, status: unmatchedOnly ? .unmatched : nil, query: query.isEmpty ? nil : query)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        if selecting && browseMode == .songs {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { exitSelection() }
                    .fontWeight(.semibold)
            }
        } else {
            if browseMode == .songs {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Select") {
                        selectedEntryIDs.removeAll()
                        selecting = true
                    }
                    .disabled(sortedEntries.isEmpty)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { importOpen = true } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                    Button { Task { await player.enqueue(activePlayableTracks, at: .end) } } label: { Label("Queue all", systemImage: "list.bullet") }
                        .disabled(activePlayableTracks.isEmpty)
                    if unmatchedCount > 0 {
                        Button { retry() } label: { Label("Retry unmatched (\(unmatchedCount))", systemImage: "arrow.clockwise") }
                            .disabled(running || retrying)
                    }
                    Divider()
                    sortMenuContent
                    Divider()
                    Picker("Source", selection: $provider) {
                        Text("All sources").tag(String?.none)
                        ForEach(providers, id: \.self) { p in Text(ImportProvider.displayName(p)).tag(String?.some(p)) }
                    }
                    Toggle("Unmatched only", isOn: $unmatchedOnly)
                } label: {
                    Image(systemName: narrowed ? "ellipsis.circle.fill" : "ellipsis.circle")
                }.accessibilityLabel("More")
            }
        }
    }

    @ViewBuilder private var sortMenuContent: some View {
        Menu {
            ForEach(TrackSortOrder.allCases) { order in
                Button {
                    if sortOrder == order {
                        sortAscending.toggle()
                    } else {
                        sortOrder = order
                        sortAscending = (order != .dateAdded)
                    }
                } label: {
                    if sortOrder == order {
                        Label(order.title, systemImage: sortAscending ? "arrow.up" : "arrow.down")
                    } else {
                        Text(order.title)
                    }
                }
            }
        } label: {
            Label("Sort: \(sortOrder.title)", systemImage: "arrow.up.arrow.down")
        }
    }

    // MARK: - Header

    private var activePlayableTracks: [Track] {
        switch browseMode {
        case .songs, .artists, .albums:
            return playable
        case .downloaded:
            return filteredDownloaded.map(\.track)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(subtitle).font(.ytp(12)).foregroundStyle(Theme.muted)
                    .contentTransition(.numericText()).motion(Motion.smooth, value: subtitle)
                Spacer(minLength: 6)
                if browseMode == .songs || browseMode == .downloaded {
                    Menu {
                        ForEach(TrackSortOrder.allCases) { order in
                            Button {
                                if sortOrder == order {
                                    sortAscending.toggle()
                                } else {
                                    sortOrder = order
                                    sortAscending = (order != .dateAdded)
                                }
                            } label: {
                                if sortOrder == order {
                                    Label(order.title, systemImage: sortAscending ? "arrow.up" : "arrow.down")
                                } else {
                                    Text(order.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                                .font(.system(size: 10, weight: .bold))
                            Text(sortOrder.title)
                                .font(.ytp(12, .semibold))
                        }
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Theme.bg3))
                    }
                    .buttonStyle(.plain)
                }
            }

            if browseMode == .songs || browseMode == .downloaded {
                GlassGroup(spacing: 12) {
                    HStack(spacing: 12) {
                        bigButton("Play", "play.fill", primary: true) {
                            let list = activePlayableTracks
                            Task { await player.play(tracks: list, startingAt: 0) }
                        }
                        bigButton("Shuffle", "shuffle", primary: false) {
                            let list = activePlayableTracks.shuffled()
                            Task { await player.play(tracks: list, startingAt: 0) }
                        }
                    }
                }
            }
        }
    }

    private var subtitle: String {
        switch browseMode {
        case .songs:
            var parts = ["\(playable.count.formatted()) songs"]
            if unmatchedCount > 0 { parts.append("\(unmatchedCount) unmatched") }
            if let p = provider { parts.append(ImportProvider.displayName(p)) }
            if unmatchedOnly { parts.append("unmatched only") }
            return parts.joined(separator: " · ")
        case .artists:
            return "\(artistGroups.count.formatted()) artist\(artistGroups.count == 1 ? "" : "s") in library"
        case .albums:
            return "\(albumGroups.count.formatted()) album\(albumGroups.count == 1 ? "" : "s") in library"
        case .downloaded:
            return "\(filteredDownloaded.count.formatted()) offline song\(filteredDownloaded.count == 1 ? "" : "s") ready to play"
        }
    }

    private func bigButton(_ title: String, _ symbol: String, primary: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassCapsule(prominent: primary)).disabled(activePlayableTracks.isEmpty)
    }

    // MARK: - Bulk Action Bar

    private var bulkActionBar: some View {
        VStack(spacing: 8) {
            HStack {
                Text("\(selectedEntryIDs.count) selected")
                    .font(.ytp(13, .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                Button(selectedEntryIDs.count == sortedEntries.count ? "Deselect All" : "Select All") {
                    if selectedEntryIDs.count == sortedEntries.count {
                        selectedEntryIDs.removeAll()
                    } else {
                        selectedEntryIDs = Set(sortedEntries.map(\.id))
                    }
                }
                .font(.ytp(13, .semibold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            HStack(spacing: 8) {
                bulkButton("Playlist", symbol: "music.note.list", disabled: selectedPlayableTracks.isEmpty) {
                    let chosen = selectedPlayableTracks
                    exitSelection()
                    model.openPicker(chosen)
                }
                bulkButton("Play Next", symbol: "text.insert", disabled: selectedPlayableTracks.isEmpty) {
                    let chosen = selectedPlayableTracks
                    Task { await player.enqueue(chosen, at: .next) }
                    model.showToast("Playing \(chosen.count) song\(chosen.count == 1 ? "" : "s") next")
                    exitSelection()
                }
                bulkButton("Queue", symbol: "list.bullet", disabled: selectedPlayableTracks.isEmpty) {
                    let chosen = selectedPlayableTracks
                    Task { await player.enqueue(chosen, at: .end) }
                    model.showToast("Added \(chosen.count) song\(chosen.count == 1 ? "" : "s") to queue")
                    exitSelection()
                }
                bulkButton("Remove", symbol: "trash", destructive: true, disabled: selectedEntryIDs.isEmpty) {
                    confirmBulkRemove = true
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func bulkButton(_ label: String, symbol: String, destructive: Bool = false, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                Text(label).font(.ytp(11, .medium)).lineLimit(1)
            }
            .foregroundStyle(destructive ? Theme.danger : Theme.text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }

    // MARK: - Rows & Actions

    private func matchLabel(_ e: LikedEntry) -> String {
        isUnmatched(e) ? (model.youtubeOn ? "Find on YouTube" : "Find match") : "Match again"
    }

    @ViewBuilder private func menu(_ e: LikedEntry) -> some View {
        if let t = e.track, !isUnmatched(e) {
            Button { Task { await player.play(tracks: playable, startingAt: playable.firstIndex(where: { $0.videoId == t.videoId }) ?? 0) } } label: { Label("Play", systemImage: "play") }
            Button { model.openMenu(t) } label: { Label("Track options…", systemImage: "ellipsis.circle") }
        }
        Button { matchEntry = e } label: { Label(matchLabel(e), systemImage: "arrow.triangle.2.circlepath") }
        Button(role: .destructive) { remove(e) } label: { Label("Remove from library", systemImage: "trash") }
    }

    private func songRow(_ e: LikedEntry) -> some View {
        let unmatched = isUnmatched(e)
        let active = !unmatched && player.queue.current?.track.videoId == e.track?.videoId
        let isSelected = selectedEntryIDs.contains(e.id)
        return HStack(spacing: 12) {
            if selecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21))
                    .foregroundStyle(isSelected ? Theme.accent : Theme.muted)
                    .frame(width: 26)
            }
            CoverView(src: e.track?.thumbnail, size: 48, videoId: e.track?.videoId, track: e.track)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.track?.title ?? e.title).font(.ytp(15, .medium)).lineLimit(1)
                    .foregroundStyle(active ? Theme.accent : unmatched ? Theme.text.opacity(0.65) : Theme.text)
                Text(e.track?.artist ?? e.artist).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            if unmatched {
                Text(e.status == .error ? "Retry" : "No match").font(.ytp(11, .semibold)).foregroundStyle(Theme.danger)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(Theme.danger.opacity(0.15)))
            } else if UIDevice.current.userInterfaceIdiom == .pad {
                Text(ImportProvider.displayName(e.provider) + (e.status == .manual ? " · ✓" : e.status == .deferred ? " · on play" : ""))
                    .font(.ytp(12)).foregroundStyle(Theme.muted)
            }
        }
        .padding(4).frame(minHeight: 60).contentShape(Rectangle())
        .onTapGesture {
            if selecting {
                if isSelected { selectedEntryIDs.remove(e.id) } else { selectedEntryIDs.insert(e.id) }
                return
            }
            if unmatched { matchEntry = e; return }
            let list = playable
            let i = list.firstIndex(where: { $0.videoId == e.track?.videoId }) ?? 0
            Task { await player.play(tracks: list, startingAt: i) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func exitSelection() {
        selecting = false
        selectedEntryIDs.removeAll()
    }

    private func remove(_ e: LikedEntry) {
        Task {
            do {
                try await AppEnvironment.shared.data.library.removeEntry(id: e.id)
                model.showToast("Removed “\(e.title)” from your library")
                await lib.reload(filter: filter)
                await model.loadLibraryIDs()
            } catch { model.showError(error) }
        }
    }

    private func removeSelected() {
        let ids = Array(selectedEntryIDs)
        guard !ids.isEmpty else { return }
        exitSelection()
        Task {
            var removed = 0
            for id in ids {
                if (try? await AppEnvironment.shared.data.library.removeEntry(id: id)) != nil {
                    removed += 1
                }
            }
            model.showToast("Removed \(removed) song\(removed == 1 ? "" : "s") from your library")
            await lib.reload(filter: filter)
            await model.loadLibraryIDs()
        }
    }

    private func retry() {
        retrying = true
        let n = unmatchedCount
        Task {
            do {
                _ = try await AppEnvironment.shared.data.imports.rematch()
                model.showToast("Retrying \(n) unmatched tracks")
                model.libraryTick += 1
            } catch { model.showError(error) }
            retrying = false
        }
    }
}

// MARK: - Artist & Album Library Sheets

private struct LibraryArtistSheet: View {
    let group: LibraryArtistGroup
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var pinned = false

    private var org: PlaylistOrganizationStore {
        PlaylistOrganizationStore(db: AppEnvironment.shared.store.db, clock: SystemClock(), changes: AppEnvironment.shared.changes)
    }

    var body: some View {
        NavigationStack {
            List {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        CoverView(src: group.thumbnail, size: 72, round: true, track: group.tracks.first)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.artist).font(.ytp(20, .bold)).foregroundStyle(Theme.text).lineLimit(2)
                            MutedText("\(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s") in your library")
                        }
                    }
                    GlassGroup(spacing: 8) {
                        FlowRow {
                            Button {
                                Task { await player.play(tracks: group.tracks, startingAt: 0) }
                            } label: { Label("Play", systemImage: "play.fill") }
                                .buttonStyle(.glassCapsule(prominent: true))
                            Button {
                                Task { await player.play(tracks: group.tracks.shuffled(), startingAt: 0) }
                            } label: { Label("Shuffle", systemImage: "shuffle") }
                                .buttonStyle(.glassCapsule())
                            if model.youtubeOn {
                                Button {
                                    dismiss()
                                    model.goToArtist(named: group.artist)
                                } label: { Label("Open Artist Page", systemImage: "person.wave.2") }
                                    .buttonStyle(.glassCapsule())
                            }
                        }
                    }
                }
                .plainRow(top: 8, bottom: 10)

                ForEach(Array(group.tracks.enumerated()), id: \.element.videoId) { idx, t in
                    TrackRow(track: t) {
                        Task { await player.play(tracks: group.tracks, startingAt: idx) }
                    }
                    .plainRow()
                }
            }
            .sheetList()
            .navigationTitle(group.artist)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { togglePin() } label: {
                        Image(systemName: pinned ? "pin.fill" : "pin")
                            .foregroundStyle(pinned ? Theme.accent : Theme.text)
                    }
                    .accessibilityLabel(pinned ? "Unpin artist" : "Pin artist")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                pinned = org.isPinned(kind: .artist, itemId: group.id)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func togglePin() {
        let item = PinnedItem(
            kind: .artist,
            itemId: group.id,
            title: group.artist,
            subtitle: "Artist · \(group.tracks.count) songs in library",
            thumbnail: group.thumbnail
        )
        pinned = org.togglePin(item)
        Haptics.light()
        model.showToast(pinned ? "Pinned \(group.artist)" : "Unpinned \(group.artist)")
    }
}

private struct LibraryAlbumSheet: View {
    let group: LibraryAlbumGroup
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var pinned = false

    private var org: PlaylistOrganizationStore {
        PlaylistOrganizationStore(db: AppEnvironment.shared.store.db, clock: SystemClock(), changes: AppEnvironment.shared.changes)
    }

    var body: some View {
        NavigationStack {
            List {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        CoverView(src: group.thumbnail, size: 84, radius: 10, track: group.tracks.first)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.album).font(.ytp(20, .bold)).foregroundStyle(Theme.text).lineLimit(2)
                            Text(group.artist).font(.ytp(14)).foregroundStyle(Theme.muted).lineLimit(1)
                            MutedText("\(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s") in your library")
                        }
                    }
                    GlassGroup(spacing: 8) {
                        FlowRow {
                            PlayActions(tracks: group.tracks)
                        }
                    }
                }
                .plainRow(top: 8, bottom: 10)

                ForEach(Array(group.tracks.enumerated()), id: \.element.videoId) { idx, t in
                    TrackRow(track: t) {
                        Task { await player.play(tracks: group.tracks, startingAt: idx) }
                    }
                    .plainRow()
                }
            }
            .sheetList()
            .navigationTitle(group.album)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { togglePin() } label: {
                        Image(systemName: pinned ? "pin.fill" : "pin")
                            .foregroundStyle(pinned ? Theme.accent : Theme.text)
                    }
                    .accessibilityLabel(pinned ? "Unpin album" : "Pin album")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                pinned = org.isPinned(kind: .album, itemId: group.id)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func togglePin() {
        let item = PinnedItem(
            kind: .album,
            itemId: group.id,
            title: group.album,
            subtitle: group.artist,
            thumbnail: group.thumbnail
        )
        pinned = org.togglePin(item)
        Haptics.light()
        model.showToast(pinned ? "Pinned “\(group.album)”" : "Unpinned “\(group.album)”")
    }
}

struct JobCard: View {
    let job: ImportJob
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ImportProvider.displayName(job.provider)).font(.ytp(15, .semibold)).foregroundStyle(Theme.text)
                Spacer()
                Text(status).font(.ytp(13)).foregroundStyle(job.status == .failed ? Theme.danger : Theme.muted)
            }
            if job.status == .running {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.line)
                        Capsule().fill(Theme.accent).frame(width: job.total > 0 ? g.size.width * min(1, Double(job.done) / Double(job.total)) : 0)
                    }
                }.frame(height: 4)
            }
            if let note = job.note, !note.isEmpty { MutedText(note, size: 12) }
            if let e = job.error, !e.isEmpty { Text(e).font(.ytp(12)).foregroundStyle(Theme.danger) }
        }
        .padding(12).background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
    }

    private var status: String {
        let base = job.status == .running ? "\(job.done)/\(job.total > 0 ? String(job.total) : "?")" : job.status.rawValue
        return base + " · \(job.matched) matched"
    }
}
#endif
