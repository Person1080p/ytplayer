#if os(iOS)
import SwiftUI
import YTPCore

/// Playlists list (spec-ui 4.6), reached from Library and by deep link.
struct PlaylistsView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var lists: [PlaylistSummary] = []
    @State private var linked: [LinkedPlaylist] = []
    @State private var spotify: [SpotifySummary] = []
    @State private var loaded = false
    @State private var name = ""
    @State private var spotifyURL = ""
    @State private var importing = false

    private let grid = [GridItem(.adaptive(minimum: 148), spacing: 14, alignment: .top)]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                PageTitle("Playlists")
                createRow
                if loaded && lists.isEmpty { MutedText("No playlists yet. Use ⋯ → “Add to playlist” on any track.", size: 14) }
                LazyVGrid(columns: grid, alignment: .leading, spacing: 18) {
                    ForEach(lists) { p in
                        NavigationLink(value: Route.playlist(id: p.id)) { card(p.thumbnail, p.name, "\(p.count) track\(p.count == 1 ? "" : "s")") }.buttonStyle(.plain)
                    }
                }
                linkedSection
                spotifySection
            }
            .padding(.horizontal, Metrics.page).padding(.bottom, 16)
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func card(_ art: String?, _ title: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverView(src: art, size: 148, radius: 8)
            Text(title).font(.ytp(14, .semibold)).foregroundStyle(Theme.text).lineLimit(2)
            Text(sub).font(.ytp(12)).foregroundStyle(Theme.muted).lineLimit(2)
        }.frame(width: 148, alignment: .leading)
    }

    private var createRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("New playlist", text: $name).ytpField().submitLabel(.done).onSubmit { create(tracks: []) }
                Button { create(tracks: []) } label: { Label("Create", systemImage: "plus") }
                    .buttonStyle(.pill(.primary)).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Button("Save current queue") { create(tracks: player.queue.items.map(\.track), useDefaultName: true) }
                .buttonStyle(.pill()).disabled(player.queue.items.isEmpty)
        }
    }

    @ViewBuilder private var linkedSection: some View {
        if model.youtubeOn && !linked.isEmpty {
            SectionTitle("From YouTube Music")
            MutedText("Linked playlists and albums open from YouTube Music, so they stay up to date.")
            LazyVGrid(columns: grid, alignment: .leading, spacing: 18) {
                ForEach(linked) { l in
                    ZStack(alignment: .topTrailing) {
                        NavigationLink(value: Route.collection(id: l.id, title: l.title)) {
                            card(l.thumbnail, l.title, l.subtitle ?? (l.id.hasPrefix("MPRE") ? "Album" : "Playlist"))
                        }.buttonStyle(.plain)
                        removeButton("Remove \(l.title)") {
                            Task {
                                do { try await AppEnvironment.shared.data.playlists.unlink(id: l.id); model.showToast("Removed “\(l.title)” from Playlists"); await load() }
                                catch { model.showError(error) }
                            }
                        }
                    }
                }
            }
        } else if !model.youtubeOn && !linked.isEmpty {
            MutedText("Your \(linked.count) linked YouTube Music playlist\(linked.count == 1 ? " is" : "s are") hidden while YouTube is off (Settings → Audio sources).", size: 12)
        } else if model.youtubeOn && loaded {
            MutedText("Open a playlist or album from Home or Search and use “Link in Playlists” to keep it here.", size: 13)
        }
    }

    private var spotifySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("From Spotify")
            HStack(spacing: 8) {
                TextField("Paste a Spotify playlist link", text: $spotifyURL).ytpField().keyboardType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button(importing ? "Importing…" : "Import") { importSpotify() }
                    .buttonStyle(.pill(.primary)).disabled(importing || spotifyURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            MutedText("The list stays in sync with Spotify. Songs are found on YouTube (or in Plex) only when they play. Spotify shows the first 100 songs; for longer playlists, “Sync now” on the playlist gets the rest through Chosic.", size: 12)
            LazyVGrid(columns: grid, alignment: .leading, spacing: 18) {
                ForEach(spotify) { s in
                    ZStack(alignment: .topTrailing) {
                        NavigationLink(value: Route.spotify(id: s.id)) {
                            card(s.thumbnail, s.name, "\(s.count) songs" + (s.owner.map { " · \($0)" } ?? ""))
                        }.buttonStyle(.plain)
                        removeButton("Remove \(s.name)") {
                            Task {
                                do { try await AppEnvironment.shared.data.playlists.removeSpotify(id: s.id); model.showToast("Removed “\(s.name)”"); await load() }
                                catch { model.showError(error) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func removeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .frame(width: 28, height: 28).background(Circle().fill(Color.black.opacity(0.65)))
        }
        .buttonStyle(.plain).padding(6).accessibilityLabel(label)
    }

    private func load() async {
        let svc = AppEnvironment.shared.data.playlists
        do { lists = try await svc.list() } catch { model.showError(error) }
        linked = (try? await svc.linked()) ?? []
        spotify = (try? await svc.spotifyPlaylists()) ?? []
        loaded = true
    }

    private func create(tracks: [Track], useDefaultName: Bool = false) {
        var n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty, useDefaultName { n = "Queue \(Date().formatted(date: .abbreviated, time: .omitted))" }
        guard !n.isEmpty else { return }
        Task {
            do {
                _ = try await AppEnvironment.shared.data.playlists.create(name: n, tracks: tracks)
                model.showToast("Created \(n)")
                name = ""
                await load()
            } catch { model.showError(error) }
        }
    }

    private func importSpotify() {
        importing = true
        let url = spotifyURL.trimmingCharacters(in: .whitespaces)
        Task {
            do {
                let p = try await AppEnvironment.shared.data.playlists.importSpotify(url: url)
                model.showToast("Imported “\(p.name)” (\(p.tracks.count) songs)")
                spotifyURL = ""
                await load()
                model.push(.spotify(id: p.id))
            } catch { model.showError(error) }
            importing = false
        }
    }
}
#endif
