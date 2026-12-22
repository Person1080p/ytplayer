#if os(iOS)
import SwiftUI
import UIKit
import YTPCore

/// Imported Spotify playlist (spec-ui 4.6), with the Chosic long-list export adapted to the document picker.
struct SpotifyPlaylistView: View {
    let id: String
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var playlist: SpotifyPlaylist?
    @State private var loading = true
    @State private var syncing = false
    @State private var failure: LoadFailure?
    @State private var chosic = false
    @State private var picking = false

    private var link: String { "https://open.spotify.com/playlist/\(id)" }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let p = playlist { content(p) }
                if loading { Spinner() }
                if let f = failure, !f.offline { ErrorLine(f.message) }
            }
            .padding(.horizontal, Metrics.page).padding(.bottom, 16)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let p = playlist {
                    Menu {
                        Button { sync(p) } label: { Label(syncing ? "Syncing…" : loading ? "Loading list…" : "Sync now", systemImage: "arrow.triangle.2.circlepath") }
                            .disabled(syncing || loading)
                        Button { model.openPicker(p.tracks) } label: { Label("Save a copy", systemImage: "plus.square.on.square") }
                            .disabled(p.tracks.isEmpty)
                        if let url = URL(string: link) { Link(destination: url) { Label("Open in Spotify", systemImage: "link") } }
                    } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("More")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task { await load(refresh: false) }
        .onChange(of: chosic) { _, open in
            if open { model.awaitingSpotifyExport = id } else if model.awaitingSpotifyExport == id { model.awaitingSpotifyExport = nil }
        }
        .onChange(of: model.spotifyExportTick) { _, _ in
            chosic = false
            Task { await load(refresh: false) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: DocumentPicker.csvTypes) { result in
            guard case .success(let url) = result else { return }
            guard url.pathExtension.lowercased() == "csv" else {
                model.showToast("That isn't a CSV file (export the playlist as CSV)"); return
            }
            Task { await apply(url) }
        }
    }

    /// Backfills live artwork discovered during playback (in `player.queue.items`) into Spotify tracks lacking thumbnails.
    private func displayedTracks(for p: SpotifyPlaylist) -> [Track] {
        var liveArt: [String: String] = [:]
        for item in player.queue.items {
            if let thumb = item.track.thumbnail, !thumb.isEmpty {
                liveArt[item.track.videoId] = thumb
            }
        }
        guard !liveArt.isEmpty else { return p.tracks }
        return p.tracks.map { t in
            guard (t.thumbnail == nil || t.thumbnail?.isEmpty == true), let art = liveArt[t.videoId] else { return t }
            var copy = t
            copy.thumbnail = art
            return copy
        }
    }

    @ViewBuilder private func content(_ p: SpotifyPlaylist) -> some View {
        let tracks = displayedTracks(for: p)
        HStack(spacing: 14) {
            CoverView(src: p.thumbnail ?? tracks.first?.thumbnail, size: 120, radius: 8)
            VStack(alignment: .leading, spacing: 6) {
                Text(p.name).font(.ytp(22, .bold)).foregroundStyle(Theme.text).lineLimit(3)
                MutedText("Spotify · \(p.owner ?? "Spotify") · \(tracks.count) songs · synced \(Format.ago(p.syncedAt, now: Int(Date().timeIntervalSince1970)))")
            }
        }.padding(.top, 8)
        if let note = p.note, !note.isEmpty { Notice(note) }
        FlowRow {
            PlayActions(tracks: tracks)
        }
        if chosic { chosicBox }
        if tracks.isEmpty && !loading { MutedText("This playlist is empty on Spotify.", size: 14) }
        ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
            TrackRow(track: t) { Task { await player.play(tracks: tracks, startingAt: i) } }
        }
    }

    private var chosicBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Full list through Chosic")
            Text(link).font(.system(size: 13, design: .monospaced)).foregroundStyle(Theme.text).padding(6)
                .background(RoundedRectangle(cornerRadius: 4).fill(Theme.bg3)).textSelection(.enabled)
            MutedText("Paste the link into Chosic's exporter, download the CSV, then open it with YTP (Share → YTP, or choose it here).")
            FlowRow {
                Button("Copy again") { UIPasteboard.general.string = link; model.showToast("Link copied") }.buttonStyle(.pill(small: true))
                Button("Or choose the CSV") { picking = true }.buttonStyle(.pill(.primary, small: true))
                Button("Not now") { chosic = false }.buttonStyle(.pill(small: true))
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.bg2))
    }

    private func load(refresh: Bool) async {
        loading = true
        do { playlist = try await AppEnvironment.shared.data.playlists.spotifyPlaylist(id: id, refresh: refresh) }
        catch { failure = LoadFailure.from(error) }
        loading = false
    }

    private func sync(_ p: SpotifyPlaylist) {
        if p.tracks.count >= 100 || p.source == .export {
            UIPasteboard.general.string = link
            model.showToast("Playlist link copied")
            chosic = true
            model.safariURL = URL(string: "https://www.chosic.com/spotify-playlist-exporter/")
        }
        syncing = true
        Task { await load(refresh: true); syncing = false }
    }

    private func apply(_ url: URL) async {
        do {
            let file = try DocumentPicker.read(url)
            let csv = String(decoding: file.data, as: UTF8.self)
            let p = try await AppEnvironment.shared.data.playlists.applySpotifyExport(id: id, csv: csv)
            playlist = p
            chosic = false
            model.showToast("Loaded all \(p.tracks.count) songs from the export")
        } catch { model.showError(error) }
    }
}
#endif
