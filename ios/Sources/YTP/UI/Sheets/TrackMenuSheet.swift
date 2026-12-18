#if os(iOS)
import SwiftUI
import YTPCore

/// Which audio-source tabs exist for a song (spec-ui 4.10): YouTube while on and the song isn't library-only,
/// then each connected library except the song's own.
enum AudioSourceTabs {
    enum Tab: Hashable {
        case youtube
        case library(LibrarySourceId)
        var label: String {
            switch self {
            case .youtube: return "YouTube"
            case .library(let l): return l.tabLabel
            }
        }
    }

    static func available(for track: Track, status: AppStatus) -> [Tab] {
        let own = MediaID.ownLibrary(track.videoId)
        var out: [Tab] = []
        for pref in status.prefs.sources {
            switch pref.id {
            case .youtube:
                if status.prefs.youtubeEnabled && !MediaID.isLibraryOnlyId(track.videoId) { out.append(.youtube) }
            case .plex, .jellyfin, .local:
                guard let lib = LibrarySourceId.allCases.first(where: { $0.sourceId == pref.id }), lib != own,
                      status.isConnected(pref.id) else { continue }
                out.append(.library(lib))
            }
        }
        return out
    }
}

/// ⋯ / long-press sheet (spec-ui 4.10).
struct TrackMenuSheet: View {
    let track: Track
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        let liked = model.likedIDs.contains(track.videoId)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                CoverView(src: track.thumbnail, size: 52, videoId: track.videoId, track: track)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.ytp(16, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Text(track.artist).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            ScrollView {
                VStack(spacing: 0) {
                    row("play.fill", "Play now") { Task { await player.enqueue([track], at: .now) }; model.closeSheet() }
                    row("text.insert", "Play next") { Task { await player.enqueue([track], at: .next) }; model.closeSheet() }
                    row("list.bullet", "Add to queue") { Task { await player.enqueue([track], at: .end) }; model.closeSheet() }
                    row("dot.radiowaves.left.and.right", "Start radio") { Task { await player.playRadio(from: track) }; model.closeSheet() }
                    row("music.note.list", "Add to playlist…") { model.openPicker([track]) }
                    TrackDownloadActionRow(track: track) { model.closeSheet() }
                    row(liked ? "heart.fill" : "heart", liked ? "Remove from library" : "Add to library", tint: liked ? Theme.accent : Theme.text) {
                        Task { await model.setLiked(track, liked: !liked) }
                        model.closeSheet()
                    }
                    if model.youtubeOn && !track.artist.isEmpty {
                        row("magnifyingglass", "Go to \(Format.firstArtist(track.artist))") { model.goToArtist(named: track.artist) }
                    }
                    if let album = track.album, !album.isEmpty {
                        row("square.stack", "Go to album “\(album)”") { model.goToAlbum(named: album, artist: track.artist) }
                    }
                    row("info.circle", "Song credits & info") { model.openTrackInfo(track) }
                    row("square.and.arrow.up", "Share song") {
                        model.closeSheet()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { ShareService.share(track: track) }
                    }
                    row("quote.bubble", "Share lyrics card…") { model.openLyricsShare(track) }
                    row("photo", "Change artwork…") { model.openArtwork(track) }
                    if !AudioSourceTabs.available(for: track, status: model.status).isEmpty {
                        row("arrow.triangle.2.circlepath", "Change audio source…") { model.openAudioSource(track) }
                    }
                    Divider().overlay(Theme.line).padding(.vertical, 6)
                    row("hand.thumbsdown", "Dislike song", tint: Theme.muted) {
                        AppEnvironment.shared.data.contentFilters.dislikeTrack(track)
                        model.showToast("Disliked “\(track.title)”")
                        model.closeSheet()
                    }
                    row("eye.slash", "Hide this song", tint: Theme.muted) {
                        AppEnvironment.shared.data.contentFilters.hideTrack(track)
                        model.showToast("Hidden from recommendations")
                        model.closeSheet()
                    }
                    if !track.artist.isEmpty {
                        let artist = Format.firstArtist(track.artist)
                        row("person.slash", "Don't play \(artist)", tint: Theme.muted) {
                            AppEnvironment.shared.data.contentFilters.blockArtist(artist)
                            model.showToast("Won't recommend \(artist)")
                            model.closeSheet()
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 14)
            }
        }
        .padding(.top, 8)
    }

    private func row(_ symbol: String, _ title: String, tint: Color = Theme.text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(tint).frame(width: 24)
                    .contentTransition(.symbolEffect(.replace))
                Text(title).font(.ytp(16)).foregroundStyle(Theme.text)
                Spacer()
            }
            .padding(.vertical, 13).padding(.horizontal, 10).contentShape(Rectangle())
        }
        .buttonStyle(.pressScaleRow)
    }
}

/// Add to playlist (spec-ui 4.10).
struct PlaylistPickerSheet: View {
    let tracks: [Track]
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var lists: [PlaylistSummary] = []
    @State private var busy = false
    @State private var pendingDuplicate: (playlist: PlaylistSummary, duplicateIDs: Set<String>)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tracks.count == 1 ? "Add to playlist" : "Add \(tracks.count) tracks")
                .font(.ytp(18, .bold)).foregroundStyle(Theme.text).padding(.top, 8)
            HStack(spacing: 8) {
                TextField("New playlist name", text: $name).ytpField().submitLabel(.done).onSubmit(create)
                Button { create() } label: { Label("Create", systemImage: "plus") }
                    .buttonStyle(.glassCapsule(prominent: true)).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(lists) { p in
                        Button { add(to: p) } label: {
                            HStack(spacing: 12) {
                                CoverView(src: p.thumbnail, size: 36)
                                Text(p.name).font(.ytp(15)).foregroundStyle(Theme.text).lineLimit(1)
                                Text("· \(p.count)").font(.ytp(13)).foregroundStyle(Theme.muted)
                                Spacer()
                            }
                            .padding(.vertical, 8).contentShape(Rectangle())
                        }.buttonStyle(.pressScaleRow).disabled(busy)
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 14)
        .task { lists = (try? await AppEnvironment.shared.data.playlists.list()) ?? [] }
        .confirmationDialog(
            duplicateDialogTitle,
            isPresented: Binding(get: { pendingDuplicate != nil }, set: { if !$0 { pendingDuplicate = nil } }),
            titleVisibility: .visible
        ) {
            if let pending = pendingDuplicate {
                let fresh = tracks.filter { !pending.duplicateIDs.contains($0.videoId) }
                if !fresh.isEmpty {
                    Button("Skip duplicates (\(fresh.count) new)") {
                        pendingDuplicate = nil
                        commitAdd(fresh, to: pending.playlist)
                    }
                }
                Button("Add anyway") {
                    pendingDuplicate = nil
                    commitAdd(tracks, to: pending.playlist)
                }
                Button("Cancel", role: .cancel) { pendingDuplicate = nil }
            }
        }
    }

    private var duplicateDialogTitle: String {
        guard let pending = pendingDuplicate else { return "" }
        let n = pending.duplicateIDs.count
        return n == 1
            ? "This song is already in “\(pending.playlist.name)”."
            : "\(n) songs are already in “\(pending.playlist.name)”."
    }

    private func create() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !busy else { return }
        busy = true
        Task {
            do {
                _ = try await AppEnvironment.shared.data.playlists.create(name: n, tracks: tracks)
                model.showToast("Created \(n)")
                model.closeSheet()
            } catch { model.showError(error) }
            busy = false
        }
    }

    private func add(to p: PlaylistSummary) {
        let dupes = AppEnvironment.shared.data.playlistOrg.duplicateVideoIDs(adding: tracks, toPlaylistId: p.id)
        if !dupes.isEmpty {
            pendingDuplicate = (p, dupes)
            return
        }
        commitAdd(tracks, to: p)
    }

    private func commitAdd(_ toAdd: [Track], to p: PlaylistSummary) {
        guard !toAdd.isEmpty else {
            model.showToast("All selected songs are already in \(p.name)")
            model.closeSheet()
            return
        }
        busy = true
        Task {
            do {
                _ = try await AppEnvironment.shared.data.playlists.append(id: p.id, toAdd)
                model.showToast("Added to \(p.name)")
                model.closeSheet()
            } catch { model.showError(error) }
            busy = false
        }
    }
}
#endif
