#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Playlists list (spec-ui 4.6), reached from Library and by deep link.
/// One uniform compact-row list (56 pt artwork); creation/import actions live in the toolbar "+" menu; delete is
/// swipe / context menu with a confirmation. Layout is plain `List` rows, so nothing here is height-sensitive.
struct PlaylistsView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var lists: [PlaylistSummary] = []
    @State private var linked: [LinkedPlaylist] = []
    @State private var spotify: [SpotifySummary] = []
    @State private var scrobbleLists: [ScrobblePlaylistSummary] = []
    @State private var loaded = false

    @State private var newOpen = false
    @State private var newName = ""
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
        case local(PlaylistSummary), linked(LinkedPlaylist), spotify(SpotifySummary), scrobble(ScrobblePlaylistSummary)
        var id: String {
            switch self {
            case .local(let p): "l\(p.id)"
            case .linked(let l): "y\(l.id)"
            case .spotify(let s): "s\(s.id)"
            case .scrobble(let r): "r\(r.id)"
            }
        }
        var name: String {
            switch self {
            case .local(let p): p.name
            case .linked(let l): l.title
            case .spotify(let s): s.name
            case .scrobble(let r): r.name
            }
        }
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
    private var nothing: Bool { loaded && lists.isEmpty && !showLinked && spotify.isEmpty && visibleScrobbleLists.isEmpty }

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
        .confirmationDialog(pending.map { "Remove “\($0.name)”?" } ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) { if let p = pending { delete(p) }; pending = nil }
            Button("Cancel", role: .cancel) { pending = nil }
        }
    }

    private var list: some View {
        List {
            if !lists.isEmpty {
                Section("Your playlists") {
                    ForEach(lists) { p in
                        NavigationLink(value: Route.playlist(id: p.id)) {
                            rowLabel(p.thumbnail, p.name, "Playlist · \(p.count) song\(p.count == 1 ? "" : "s")")
                        }
                        .modifier(RowActions { pending = .local(p) })
                    }
                }
            }
            if showLinked {
                Section {
                    ForEach(linked) { l in
                        NavigationLink(value: Route.collection(id: l.id, title: l.title)) {
                            rowLabel(l.thumbnail, l.title, "\(l.id.hasPrefix("MPRE") ? "Album" : "Playlist") · YouTube Music" + (l.subtitle.map { " · \($0)" } ?? ""))
                        }
                        .modifier(RowActions { pending = .linked(l) })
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
                        .modifier(RowActions { pending = .spotify(s) })
                    }
                } header: { Text("Spotify") } footer: { Text("Spotify shows the first 100 songs; use “Sync now” on a playlist for the rest.") }
            }
            if !visibleScrobbleLists.isEmpty {
                Section {
                    ForEach(visibleScrobbleLists) { r in
                        NavigationLink(value: Route.scrobblePlaylist(id: r.id)) {
                            rowLabel(r.thumbnail, r.name, "Playlist · \(r.count) song\(r.count == 1 ? "" : "s") · \(ScrobbleTargetID.displayName(r.serviceId))")
                        }
                        .modifier(RowActions { pending = .scrobble(r) })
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

    private func load() async {
        let svc = AppEnvironment.shared.data.playlists
        do { lists = try await svc.list() } catch { model.showError(error) }
        linked = (try? await svc.linked()) ?? []
        spotify = (try? await svc.spotifyPlaylists()) ?? []
        scrobbleLists = (try? await svc.scrobblePlaylists()) ?? []
        loaded = true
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
                case .local(let p): try await svc.delete(id: p.id); model.showToast("Deleted “\(p.name)”")
                case .linked(let l): try await svc.unlink(id: l.id); model.showToast("Removed “\(l.title)” from Playlists")
                case .spotify(let s): try await svc.removeSpotify(id: s.id); model.showToast("Removed “\(s.name)”")
                case .scrobble(let r): try await svc.removeScrobblePlaylist(id: r.id); model.showToast("Removed “\(r.name)”")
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

/// Swipe + context-menu delete that asks for confirmation through `onDelete`.
private struct RowActions: ViewModifier {
    let onDelete: () -> Void
    func body(content: Content) -> some View {
        content
            .listRowBackground(Theme.bg2)
            .swipeActions(edge: .trailing) { Button(role: .destructive, action: onDelete) { Label("Remove", systemImage: "trash") } }
            .contextMenu { Button(role: .destructive, action: onDelete) { Label("Remove", systemImage: "trash") } }
    }
}
#endif
