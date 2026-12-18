#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Playlists list (spec-ui 4.6): Pinned items, Folders, local playlists, linked YouTube Music playlists,
/// Spotify playlists, and scrobble-service playlists.
struct PlaylistsView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    @State private var lists: [PlaylistSummary] = []
    @State private var linked: [LinkedPlaylist] = []
    @State private var spotify: [SpotifySummary] = []
    @State private var scrobbleLists: [ScrobblePlaylistSummary] = []
    @State private var folders: [PlaylistFolder] = []
    @State private var metaById: [Int: PlaylistMeta] = [:]
    @State private var pinned: [PinnedItem] = []
    @State private var expandedFolders: Set<Int> = []
    @State private var coverReloadToken = 0
    @State private var loaded = false

    @State private var newOpen = false
    @State private var newName = ""
    @State private var newFolderOpen = false
    @State private var newFolderName = ""
    @State private var renamingFolder: PlaylistFolder?
    @State private var renameFolderText = ""
    @State private var editingPlaylist: PlaylistSummary?

    @State private var linkOpen = false
    @State private var linkText = ""
    @State private var spotifyOpen = false
    @State private var spotifyURL = ""
    @State private var lbURLOpen = false
    @State private var lbURL = ""
    @State private var browseService: String?
    @State private var importing = false
    @State private var pending: Deletion?

    private enum Deletion: Identifiable {
        case local(PlaylistSummary)
        case linked(LinkedPlaylist)
        case spotify(SpotifySummary)
        case scrobble(ScrobblePlaylistSummary)
        case folder(PlaylistFolder)

        var id: String {
            switch self {
            case .local(let p): "l\(p.id)"
            case .linked(let l): "y\(l.id)"
            case .spotify(let s): "s\(s.id)"
            case .scrobble(let r): "r\(r.id)"
            case .folder(let f): "f\(f.id)"
            }
        }
        var name: String {
            switch self {
            case .local(let p): p.name
            case .linked(let l): l.title
            case .spotify(let s): s.name
            case .scrobble(let r): r.name
            case .folder(let f): f.name
            }
        }
        var message: String? {
            if case .folder = self {
                return "Playlists inside this folder will be kept and moved back to Your Playlists."
            }
            return nil
        }
    }

    private var org: PlaylistOrganizationStore {
        PlaylistOrganizationStore(db: AppEnvironment.shared.store.db, clock: SystemClock(), changes: AppEnvironment.shared.changes)
    }

    private var hub: ScrobbleHub { AppEnvironment.shared.data.scrobble }
    private var enabledPlaylistServices: [ScrobbleTargetStatus] {
        _ = model.scrobbleTick
        return hub.status().filter { $0.connected && $0.playlistsEnabled }
    }
    private var visibleScrobbleLists: [ScrobblePlaylistSummary] {
        _ = model.scrobbleTick
        return scrobbleLists.filter { hub.isPlaylistsEnabled($0.serviceId) }
    }
    private var hiddenScrobbleCount: Int { scrobbleLists.count - visibleScrobbleLists.count }
    private var hiddenLinked: Bool { !model.youtubeOn && !linked.isEmpty }
    private var showLinked: Bool { model.youtubeOn && !linked.isEmpty }
    private var nothing: Bool {
        loaded && lists.isEmpty && !showLinked && spotify.isEmpty && visibleScrobbleLists.isEmpty && pinned.isEmpty && folders.isEmpty
    }

    private var validFolderIDs: Set<Int> { Set(folders.map(\.id)) }

    private var unfiledPlaylists: [PlaylistSummary] {
        lists.filter { p in
            guard let fid = metaById[p.id]?.folderId else { return true }
            return !validFolderIDs.contains(fid)
        }
    }

    private func playlists(in folderId: Int) -> [PlaylistSummary] {
        lists.filter { metaById[$0.id]?.folderId == folderId }
    }

    var body: some View {
        Group {
            if nothing {
                ContentUnavailableView {
                    Label("No playlists yet", systemImage: "music.note.list")
                } description: {
                    Text("Create one, or import from YouTube Music, Spotify, ListenBrainz, Libre.fm or Last.fm.")
                } actions: {
                    Button("New playlist") { newOpen = true }.buttonStyle(.pill(.primary))
                }
            } else {
                list
            }
        }
        .background(Theme.bg)
        .navigationTitle("Playlists")
        .navigationBarTitleDisplayMode(.large)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { newName = ""; newOpen = true } label: { Label("New playlist", systemImage: "plus") }
                    Button { newFolderName = ""; newFolderOpen = true } label: { Label("New folder", systemImage: "folder.badge.plus") }
                    Button { saveQueue() } label: { Label("Save current queue as playlist", systemImage: "list.bullet") }
                        .disabled(player.queue.items.isEmpty)
                    if model.youtubeOn {
                        Button { linkText = ""; linkOpen = true } label: { Label("Add YouTube Music link", systemImage: "play.rectangle") }
                    }
                    Button { spotifyURL = ""; spotifyOpen = true } label: { Label("Import Spotify playlist", systemImage: "arrow.down.circle") }
                    if !enabledPlaylistServices.isEmpty {
                        Divider()
                        ForEach(enabledPlaylistServices) { svc in
                            Button { browseService = svc.id } label: {
                                Label("Import from \(svc.name)…", systemImage: "waveform.badge.plus")
                            }
                        }
                    }
                    if !enabledPlaylistServices.contains(where: { $0.id == ScrobbleTargetID.listenbrainz }) {
                        Button { lbURL = ""; lbURLOpen = true } label: { Label("Import ListenBrainz link", systemImage: "waveform") }
                    }
                } label: { Image(systemName: "plus") }.accessibilityLabel("Add")
            }
        }
        .task(id: model.scrobbleTick) { await load() }
        .task { await observeChanges() }
        .sheet(item: $editingPlaylist) { p in
            PlaylistEditSheet(playlistId: p.id, initialName: p.name, fallbackThumbnail: p.thumbnail) {
                coverReloadToken += 1
                Task { await load() }
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
            .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
        .sheet(item: Binding(
            get: { browseService.map(ServiceIdent.init(id:)) },
            set: { browseService = $0?.id }
        )) { svc in
            ScrobblePlaylistBrowserSheet(serviceId: svc.id) { imported in
                Task { await load() }
                model.push(.scrobblePlaylist(id: imported.id))
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
            .ytpSheetBackground(Theme.bg).preferredColorScheme(.dark)
        }
        .alert("Import ListenBrainz playlist", isPresented: $lbURLOpen) {
            TextField("ListenBrainz playlist link or UUID", text: $lbURL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Import") { importListenBrainzURL(lbURL) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Songs are matched on YouTube (or your libraries) when they play.") }
        .alert("New playlist", isPresented: $newOpen) {
            TextField("Name", text: $newName)
            Button("Create") { create(name: newName, tracks: []) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New folder", isPresented: $newFolderOpen) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") { createFolder(name: newFolderName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename folder", isPresented: Binding(get: { renamingFolder != nil }, set: { if !$0 { renamingFolder = nil } })) {
            TextField("Folder name", text: $renameFolderText)
            Button("Save") {
                if let f = renamingFolder { renameFolder(f, to: renameFolderText) }
                renamingFolder = nil
            }
            Button("Cancel", role: .cancel) { renamingFolder = nil }
        }
        .alert("Add YouTube Music link", isPresented: $linkOpen) {
            TextField("Playlist or album link", text: $linkText).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Add") { addLink(linkText) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Opens from YouTube Music each time, so it stays up to date.") }
        .alert("Import Spotify playlist", isPresented: $spotifyOpen) {
            TextField("Spotify playlist link", text: $spotifyURL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Import") { importSpotify(spotifyURL) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Songs are found on YouTube (or Plex) when they play. Only the first 100 songs are imported; use “Sync now” on the playlist for longer ones.") }
        .confirmationDialog(
            pending.map { "Remove “\($0.name)”?" } ?? "",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { if let p = pending { delete(p) }; pending = nil }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            if let msg = pending?.message { Text(msg) }
        }
    }

    // MARK: - List

    private var list: some View {
        List {
            if !pinned.isEmpty {
                Section("Pinned") {
                    ForEach(pinned) { item in
                        pinnedRow(item)
                            .listRowBackground(Theme.bg2)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { unpin(item) } label: {
                                    Label("Unpin", systemImage: "pin.slash")
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) { unpin(item) } label: {
                                    Label("Unpin", systemImage: "pin.slash")
                                }
                            }
                    }
                }
            }

            if !folders.isEmpty {
                Section("Folders") {
                    ForEach(folders) { folder in
                        let inFolder = playlists(in: folder.id)
                        let expanded = expandedFolders.contains(folder.id)

                        Button {
                            withAnimation(Motion.snappy) {
                                if expanded { expandedFolders.remove(folder.id) } else { expandedFolders.insert(folder.id) }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Theme.accent.opacity(0.18))
                                        .frame(width: 44, height: 44)
                                    Image(systemName: expanded ? "folder.fill" : "folder")
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundStyle(Theme.accent)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.name)
                                        .font(.ytp(16, .semibold))
                                        .foregroundStyle(Theme.text)
                                        .lineLimit(1)
                                    Text("\(inFolder.count) playlist\(inFolder.count == 1 ? "" : "s")")
                                        .font(.ytp(13))
                                        .foregroundStyle(Theme.muted)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.muted)
                                    .rotationEffect(.degrees(expanded ? 90 : 0))
                            }
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.bg2)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { pending = .folder(folder) } label: { Label("Delete", systemImage: "trash") }
                        }
                        .contextMenu {
                            Button {
                                renameFolderText = folder.name
                                renamingFolder = folder
                            } label: { Label("Rename folder", systemImage: "pencil") }
                            Button(role: .destructive) { pending = .folder(folder) } label: { Label("Delete folder", systemImage: "trash") }
                        }

                        if expanded {
                            if inFolder.isEmpty {
                                Text("No playlists in this folder yet. Long-press a playlist to move it here.")
                                    .font(.ytp(13))
                                    .foregroundStyle(Theme.muted)
                                    .padding(.leading, 16)
                                    .listRowBackground(Theme.bg2.opacity(0.75))
                            } else {
                                ForEach(inFolder) { p in
                                    localPlaylistRow(p, indented: true)
                                }
                            }
                        }
                    }
                }
            }

            if !unfiledPlaylists.isEmpty {
                Section(folders.isEmpty ? "Your playlists" : "Other playlists") {
                    ForEach(unfiledPlaylists) { p in
                        localPlaylistRow(p, indented: false)
                    }
                }
            }

            if showLinked {
                Section {
                    ForEach(linked) { l in
                        NavigationLink(value: Route.collection(id: l.id, title: l.title)) {
                            rowLabel(l.thumbnail, l.title, "\(l.id.hasPrefix("MPRE") ? "Album" : "Playlist") · YouTube Music" + (l.subtitle.map { " · \($0)" } ?? ""))
                        }
                        .listRowBackground(Theme.bg2)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { pending = .linked(l) } label: { Label("Remove", systemImage: "trash") }
                        }
                        .contextMenu {
                            pinMenuButton(
                                kind: .linkedPlaylist,
                                itemId: l.id,
                                title: l.title,
                                subtitle: l.subtitle ?? "YouTube Music",
                                thumbnail: l.thumbnail
                            )
                            Button(role: .destructive) { pending = .linked(l) } label: { Label("Remove", systemImage: "trash") }
                        }
                    }
                } header: { Text("YouTube Music") } footer: { Text("Opens from YouTube Music, so it stays up to date.") }
            } else if hiddenLinked {
                Section { } footer: { Text("\(linked.count) linked YouTube Music playlist\(linked.count == 1 ? " is" : "s are") hidden while YouTube is off.") }
            }

            if !spotify.isEmpty {
                Section {
                    ForEach(spotify) { s in
                        NavigationLink(value: Route.spotify(id: s.id)) {
                            rowLabel(s.thumbnail, s.name, "Playlist · \(s.count) songs · Spotify")
                        }
                        .listRowBackground(Theme.bg2)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { pending = .spotify(s) } label: { Label("Remove", systemImage: "trash") }
                        }
                        .contextMenu {
                            pinMenuButton(
                                kind: .spotifyPlaylist,
                                itemId: s.id,
                                title: s.name,
                                subtitle: "Spotify · \(s.count) songs",
                                thumbnail: s.thumbnail
                            )
                            Button(role: .destructive) { pending = .spotify(s) } label: { Label("Remove", systemImage: "trash") }
                        }
                    }
                } header: { Text("Spotify") } footer: { Text("Spotify shows the first 100 songs; use “Sync now” on a playlist for the rest.") }
            }

            if !visibleScrobbleLists.isEmpty {
                Section {
                    ForEach(visibleScrobbleLists) { r in
                        NavigationLink(value: Route.scrobblePlaylist(id: r.id)) {
                            rowLabel(r.thumbnail, r.name, "Playlist · \(r.count) song\(r.count == 1 ? "" : "s") · \(ScrobbleTargetID.displayName(r.serviceId))")
                        }
                        .listRowBackground(Theme.bg2)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { pending = .scrobble(r) } label: { Label("Remove", systemImage: "trash") }
                        }
                        .contextMenu {
                            pinMenuButton(
                                kind: .scrobblePlaylist,
                                itemId: r.id,
                                title: r.name,
                                subtitle: "\(ScrobbleTargetID.displayName(r.serviceId)) · \(r.count) songs",
                                thumbnail: r.thumbnail
                            )
                            Button(role: .destructive) { pending = .scrobble(r) } label: { Label("Remove", systemImage: "trash") }
                        }
                    }
                } header: { Text("Scrobbling services") } footer: { Text("Open a playlist and use “Sync now” to pull updates from the service.") }
            } else if hiddenScrobbleCount > 0 {
                Section { } footer: { Text("\(hiddenScrobbleCount) imported playlist\(hiddenScrobbleCount == 1 ? " is" : "s are") hidden by your Scrobbling settings.") }
            }
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden).background(Theme.bg)
        .scrollDismissesKeyboard(.interactively)
        .overlay(alignment: .top) {
            if !loaded {
                SkeletonRows(count: 7).padding(.horizontal, Metrics.page).padding(.top, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(Theme.bg)
                    .transition(.opacity)
            }
        }
        .motion(Motion.fade, value: loaded)
        .refreshable { await load() }
    }

    // MARK: - Row Builders

    private func localPlaylistRow(_ p: PlaylistSummary, indented: Bool) -> some View {
        let meta = metaById[p.id]
        let isPinned = (meta?.pinned == true) || org.isPinned(kind: .playlist, itemId: String(p.id))
        let baseSub = "Playlist · \(p.count) song\(p.count == 1 ? "" : "s")"
        let sub = (meta?.description.flatMap { $0.isEmpty ? nil : $0 }).map { "\(baseSub) · \($0)" } ?? baseSub

        return NavigationLink(value: Route.playlist(id: p.id)) {
            HStack(spacing: 12) {
                PlaylistCoverView(
                    customCoverPath: meta?.customCoverPath,
                    fallbackThumbnail: p.thumbnail,
                    size: indented ? 48 : 56,
                    radius: 6,
                    reloadToken: coverReloadToken
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(p.name).font(.ytp(16, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Text(sub).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1).contentTransition(.numericText())
                }
            }
            .padding(.leading, indented ? 12 : 0)
            .frame(minHeight: indented ? 48 : 56)
        }
        .listRowBackground(Theme.bg2)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { pending = .local(p) } label: { Label("Remove", systemImage: "trash") }
        }
        .contextMenu {
            Button { togglePinLocal(p) } label: {
                Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
            }
            Menu {
                Button { movePlaylist(p.id, toFolder: nil) } label: {
                    Label("No folder", systemImage: meta?.folderId == nil ? "checkmark" : "tray")
                }
                ForEach(folders) { f in
                    Button { movePlaylist(p.id, toFolder: f.id) } label: {
                        Label(f.name, systemImage: meta?.folderId == f.id ? "checkmark" : "folder")
                    }
                }
                Divider()
                Button {
                    newFolderName = ""
                    newFolderOpen = true
                } label: { Label("New folder…", systemImage: "folder.badge.plus") }
            } label: {
                Label("Move to folder…", systemImage: "folder")
            }
            Button { editingPlaylist = p } label: {
                Label("Edit cover & description…", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) { pending = .local(p) } label: { Label("Remove", systemImage: "trash") }
        }
    }

    @ViewBuilder
    private func pinnedRow(_ item: PinnedItem) -> some View {
        if let route = route(for: item) {
            NavigationLink(value: route) {
                pinnedRowLabel(item)
            }
        } else {
            Button { openPinnedFallback(item) } label: {
                pinnedRowLabel(item)
            }
            .buttonStyle(.plain)
        }
    }

    private func pinnedRowLabel(_ item: PinnedItem) -> some View {
        let localCover: String? = {
            if item.kind == .playlist, let pid = Int(item.itemId) {
                return metaById[pid]?.customCoverPath
            }
            return nil
        }()
        return HStack(spacing: 12) {
            if let localCover, !localCover.isEmpty {
                PlaylistCoverView(customCoverPath: localCover, fallbackThumbnail: item.thumbnail, size: 48, radius: 6, reloadToken: coverReloadToken)
            } else {
                CoverView(src: item.thumbnail, size: 48, round: item.kind == .artist, radius: 6)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.ytp(15, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                HStack(spacing: 5) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.accent)
                    Text(item.subtitle ?? pinnedKindLabel(item.kind))
                        .font(.ytp(12))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 50)
    }

    private func pinnedKindLabel(_ kind: PinnedItem.Kind) -> String {
        switch kind {
        case .playlist: return "Playlist"
        case .album: return "Album"
        case .artist: return "Artist"
        case .linkedPlaylist: return "YouTube Music"
        case .spotifyPlaylist: return "Spotify"
        case .scrobblePlaylist: return "Scrobble Playlist"
        }
    }

    private func route(for item: PinnedItem) -> Route? {
        switch item.kind {
        case .playlist:
            return Int(item.itemId).map { .playlist(id: $0) }
        case .linkedPlaylist:
            return .collection(id: item.itemId, title: item.title)
        case .spotifyPlaylist:
            return .spotify(id: item.itemId)
        case .scrobblePlaylist:
            return .scrobblePlaylist(id: item.itemId)
        case .artist:
            if item.itemId.hasPrefix("UC") { return .artist(id: item.itemId) }
            return .artistByName(item.title)
        case .album:
            if item.itemId.hasPrefix("MPRE") || item.itemId.hasPrefix("OLAK") {
                return .collection(id: item.itemId, title: item.title)
            }
            return nil
        }
    }

    private func openPinnedFallback(_ item: PinnedItem) {
        if item.kind == .album {
            let q = [item.title, item.subtitle].compactMap { $0 }.joined(separator: " ")
            model.openSearch(q: q, tab: "albums")
        }
    }

    private func pinMenuButton(kind: PinnedItem.Kind, itemId: String, title: String, subtitle: String?, thumbnail: String?) -> some View {
        let already = org.isPinned(kind: kind, itemId: itemId)
        return Button {
            let item = PinnedItem(kind: kind, itemId: itemId, title: title, subtitle: subtitle, thumbnail: thumbnail)
            let nowPinned = org.togglePin(item)
            reloadOrg()
            Haptics.light()
            model.showToast(nowPinned ? "Pinned “\(title)”" : "Unpinned “\(title)”")
        } label: {
            Label(already ? "Unpin" : "Pin", systemImage: already ? "pin.slash" : "pin")
        }
    }

    private func rowLabel(_ art: String?, _ title: String, _ sub: String) -> some View {
        HStack(spacing: 12) {
            CoverView(src: art, size: 56, radius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.ytp(16, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Text(sub).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1).contentTransition(.numericText())
            }
        }
        .frame(minHeight: 56)
    }

    // MARK: - Data Loading & Mutations

    private func observeChanges() async {
        let stream = AppEnvironment.shared.changes.changes()
        for await change in stream {
            switch change {
            case .playlists, .linkedPlaylists, .spotifyPlaylists, .scrobblePlaylists, .playlistMeta:
                await load()
            default:
                break
            }
        }
    }

    private func reloadOrg() {
        folders = org.folders()
        metaById = org.allMeta()
        pinned = org.pinnedItems()
    }

    private func load() async {
        let svc = AppEnvironment.shared.data.playlists
        do { lists = try await svc.list() } catch { model.showError(error) }
        linked = (try? await svc.linked()) ?? []
        spotify = (try? await svc.spotifyPlaylists()) ?? []
        scrobbleLists = (try? await svc.scrobblePlaylists()) ?? []
        reloadOrg()
        loaded = true
    }

    private func togglePinLocal(_ p: PlaylistSummary) {
        let wasPinned = (metaById[p.id]?.pinned == true) || org.isPinned(kind: .playlist, itemId: String(p.id))
        let next = !wasPinned
        org.setPlaylistPinned(p.id, pinned: next)
        if next {
            let item = PinnedItem(
                kind: .playlist,
                itemId: String(p.id),
                title: p.name,
                subtitle: "Playlist · \(p.count) song\(p.count == 1 ? "" : "s")",
                thumbnail: p.thumbnail
            )
            if !org.isPinned(kind: .playlist, itemId: String(p.id)) {
                org.togglePin(item)
            }
        } else {
            org.unpin(kind: .playlist, itemId: String(p.id))
        }
        reloadOrg()
        Haptics.light()
        model.showToast(next ? "Pinned “\(p.name)”" : "Unpinned “\(p.name)”")
    }

    private func unpin(_ item: PinnedItem) {
        org.unpin(kind: item.kind, itemId: item.itemId)
        reloadOrg()
        Haptics.light()
        model.showToast("Unpinned “\(item.title)”")
    }

    private func movePlaylist(_ playlistId: Int, toFolder folderId: Int?) {
        org.setFolder(playlistId: playlistId, folderId: folderId)
        if let folderId { expandedFolders.insert(folderId) }
        reloadOrg()
        Haptics.light()
        if let folderId, let name = folders.first(where: { $0.id == folderId })?.name {
            model.showToast("Moved to “\(name)”")
        } else {
            model.showToast("Removed from folder")
        }
    }

    private func createFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let created = try org.createFolder(name: trimmed)
            expandedFolders.insert(created.id)
            reloadOrg()
            Haptics.light()
            model.showToast("Created folder “\(created.name)”")
        } catch { model.showError(error) }
    }

    private func renameFolder(_ folder: PlaylistFolder, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try org.renameFolder(id: folder.id, name: trimmed)
            reloadOrg()
            model.showToast("Renamed folder to “\(trimmed)”")
        } catch { model.showError(error) }
    }

    private func saveQueue() {
        create(name: "Queue \(Date().formatted(date: .abbreviated, time: .omitted))", tracks: player.queue.items.map(\.track))
    }

    private func create(name: String, tracks: [Track]) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        Task {
            do {
                _ = try await AppEnvironment.shared.data.playlists.create(name: n, tracks: tracks)
                model.showToast("Created \(n)")
                await load()
            } catch { model.showError(error) }
        }
    }

    private func delete(_ d: Deletion) {
        Task {
            let svc = AppEnvironment.shared.data.playlists
            do {
                switch d {
                case .local(let p):
                    org.unpin(kind: .playlist, itemId: String(p.id))
                    try await svc.delete(id: p.id)
                    model.showToast("Deleted “\(p.name)”")
                case .linked(let l):
                    org.unpin(kind: .linkedPlaylist, itemId: l.id)
                    try await svc.unlink(id: l.id)
                    model.showToast("Removed “\(l.title)” from Playlists")
                case .spotify(let s):
                    org.unpin(kind: .spotifyPlaylist, itemId: s.id)
                    try await svc.removeSpotify(id: s.id)
                    model.showToast("Removed “\(s.name)”")
                case .scrobble(let r):
                    org.unpin(kind: .scrobblePlaylist, itemId: r.id)
                    try await svc.removeScrobblePlaylist(id: r.id)
                    model.showToast("Removed “\(r.name)”")
                case .folder(let f):
                    try org.deleteFolder(id: f.id)
                    expandedFolders.remove(f.id)
                    model.showToast("Deleted folder “\(f.name)”")
                }
                await load()
            } catch { model.showError(error) }
        }
    }

    /// Accepts a full music.youtube.com / youtube.com link (`list=` or `/browse/…`) or a bare playlist/album id.
    private func addLink(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var id: String?
        if let comps = URLComponents(string: text), let host = comps.host, host.contains("youtube") {
            id = comps.queryItems?.first(where: { $0.name == "list" })?.value
            if id == nil, comps.path.hasPrefix("/browse/") { id = String(comps.path.dropFirst("/browse/".count)) }
        } else if !text.isEmpty, !text.contains("/"), !text.contains(" ") {
            id = text
        }
        guard var pid = id, !pid.isEmpty else { model.showToast("That doesn't look like a YouTube Music playlist link"); return }
        if pid.hasPrefix("VL") { pid = String(pid.dropFirst(2)) }
        let final = pid
        Task {
            do {
                let info = try? await AppEnvironment.shared.data.music.playlistInfo(id: final)
                let title = info?.title ?? (final.hasPrefix("MPRE") ? "Album" : "Playlist")
                _ = try await AppEnvironment.shared.data.playlists.link(LinkedPlaylist(id: final, title: title, subtitle: info?.artist, thumbnail: info?.thumbnail))
                model.showToast("“\(title)” is now in Playlists")
                await load()
            } catch { model.showToast("Couldn't link it: \(YTPError.wrap(error).message)") }
        }
    }

    private func importSpotify(_ raw: String) {
        let url = raw.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty, !importing else { return }
        importing = true
        Task {
            do {
                let p = try await AppEnvironment.shared.data.playlists.importSpotify(url: url)
                model.showToast("Imported “\(p.name)” (\(p.tracks.count) songs)")
                await load()
                model.push(.spotify(id: p.id))
            } catch { model.showError(error) }
            importing = false
        }
    }

    private func importListenBrainzURL(_ raw: String) {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !importing else { return }
        importing = true
        Task {
            do {
                let p = try await AppEnvironment.shared.data.playlists.importListenBrainzPlaylistURL(url, serviceId: ScrobbleTargetID.listenbrainz)
                model.showToast("Imported “\(p.name)” (\(p.tracks.count) songs)")
                await load()
                model.push(.scrobblePlaylist(id: p.id))
            } catch { model.showError(error) }
            importing = false
        }
    }
}

private struct ServiceIdent: Identifiable { let id: String }
#endif
