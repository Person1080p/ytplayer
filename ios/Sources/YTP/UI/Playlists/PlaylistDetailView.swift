#if os(iOS)
import SwiftUI
import YTPCore

/// A local playlist (spec-ui 4.6): inline rename, drag reorder, swipe/X remove.
struct PlaylistDetailView: View {
    let id: Int
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var playlist: Playlist?
    @State private var title = ""
    @State private var confirmDelete = false
    @State private var failure: LoadFailure?
    @FocusState private var renaming: Bool
    @State private var reveals = RevealTracker()

    private var tracks: [Track] { playlist?.tracks ?? [] }

    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    CoverView(src: tracks.first?.thumbnail, size: 120, radius: 8)
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Playlist name", text: $title).font(.ytp(22, .bold)).foregroundStyle(Theme.text)
                            .focused($renaming).submitLabel(.done).onSubmit { commitRename() }
                        MutedText("\(tracks.count) track\(tracks.count == 1 ? "" : "s") · tap the name to rename")
                            .contentTransition(.numericText()).motion(Motion.smooth, value: tracks.count)
                    }
                }
                GlassGroup(spacing: 8) { FlowRow {
                    PlayActions(tracks: tracks)
                    Button("Delete") { confirmDelete = true }.buttonStyle(.pill(.danger))
                } }
                if let f = failure, !f.offline { ErrorLine(f.message) }
            }.plainRow(top: 8, bottom: 8)
            ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
                TrackRow(track: t, trailing: AnyView(IconButton(symbol: "xmark", label: "Remove", size: 14, tint: Theme.muted) { remove(at: i) })) {
                    Task { await player.play(tracks: tracks, startingAt: i) }
                }
                .revealOnce(id: "\(id)-\(i)", tracker: reveals, delay: Double(min(i, 8)) * 0.03)
                .plainRow()
                .deleteDisabled(true)
                .swipeActions { Button(role: .destructive) { remove(at: i) } label: { Label("Remove", systemImage: "trash") } }
            }
            .onMove { from, to in
                guard var list = playlist?.tracks else { return }
                list.move(fromOffsets: from, toOffset: to)
                save(list)
            }
        }
        .pageList()
        .environment(\.editMode, .constant(.active))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onChange(of: renaming) { _, now in if !now { commitRename() } }
        .confirmationDialog("Delete “\(playlist?.name ?? "")”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    do { try await AppEnvironment.shared.data.playlists.delete(id: id); dismiss() } catch { model.showError(error) }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func load() async {
        do {
            let p = try await AppEnvironment.shared.data.playlists.playlist(id: id)
            playlist = p
            title = p.name
        } catch { failure = LoadFailure.from(error) }
    }

    private func commitRename() {
        let n = title.trimmingCharacters(in: .whitespaces)
        guard let p = playlist, !n.isEmpty, n != p.name else { title = playlist?.name ?? title; return }
        Task {
            do { playlist = try await AppEnvironment.shared.data.playlists.rename(id: id, to: n) } catch { model.showError(error); title = p.name }
        }
    }

    private func remove(at i: Int) {
        guard var list = playlist?.tracks, list.indices.contains(i) else { return }
        list.remove(at: i)
        save(list)
    }

    private func save(_ list: [Track]) {
        playlist?.tracks = list
        Task {
            do { playlist = try await AppEnvironment.shared.data.playlists.setTracks(id: id, list) } catch { model.showError(error); await load() }
        }
    }
}
#endif
