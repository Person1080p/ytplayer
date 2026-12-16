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
                    row(liked ? "heart.fill" : "heart", liked ? "Remove from library" : "Add to library", tint: liked ? Theme.accent : Theme.text) {
                        Task { await model.setLiked(track, liked: !liked) }
                        model.closeSheet()
                    }
                    if model.youtubeOn && !track.artist.isEmpty {
                        row("magnifyingglass", "Go to \(Format.firstArtist(track.artist))") { model.goToArtist(named: track.artist) }
                    }
                    row("photo", "Change artwork…") { model.openArtwork(track) }
                    if !AudioSourceTabs.available(for: track, status: model.status).isEmpty {
                        row("arrow.triangle.2.circlepath", "Change audio source…") { model.openAudioSource(track) }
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
        busy = true
        Task {
            do {
                _ = try await AppEnvironment.shared.data.playlists.append(id: p.id, tracks)
                model.showToast("Added to \(p.name)")
                model.closeSheet()
            } catch { model.showError(error) }
            busy = false
        }
    }
}
#endif
