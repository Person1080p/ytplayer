#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

/// Detail view for an imported playlist from ListenBrainz, Libre.fm, Last.fm, or a custom scrobble server.
struct ScrobblePlaylistView: View {
    let id: String
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var playlist: ScrobblePlaylist?
    @State private var loading = true
    @State private var syncing = false
    @State private var failure: LoadFailure?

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
                        Button { sync() } label: {
                            Label(syncing ? "Syncing…" : "Sync now", systemImage: "arrow.triangle.2.circlepath")
                        }.disabled(syncing || loading)
                        Button { saveLocal(p) } label: {
                            Label("Save as local playlist", systemImage: "plus.square.on.square")
                        }.disabled(p.tracks.isEmpty)
                        if let url = externalURL(for: p) {
                            Link(destination: url) { Label("Open on \(ScrobbleTargetID.displayName(p.serviceId))", systemImage: "link") }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("More")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task { await load(refresh: false) }
    }

    @ViewBuilder private func content(_ p: ScrobblePlaylist) -> some View {
        let serviceName = ScrobbleTargetID.displayName(p.serviceId)
        let by = p.creator.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
        HStack(spacing: 14) {
            CoverView(src: p.thumbnail ?? p.tracks.first?.thumbnail, size: 120, radius: 8, track: p.tracks.first)
            VStack(alignment: .leading, spacing: 6) {
                Text(p.name).font(.ytp(22, .bold)).foregroundStyle(Theme.text).lineLimit(3)
                MutedText("\(serviceName)\(by) · \(p.tracks.count) song\(p.tracks.count == 1 ? "" : "s") · synced \(Format.ago(p.syncedAt, now: Int(Date().timeIntervalSince1970)))")
            }
        }.padding(.top, 8)
        FlowRow {
            PlayActions(tracks: p.tracks)
        }
        if p.tracks.isEmpty && !loading { MutedText("This playlist has no tracks.", size: 14) }
        ForEach(Array(p.tracks.enumerated()), id: \.offset) { i, t in
            TrackRow(track: t) { Task { await player.play(tracks: p.tracks, startingAt: i) } }
        }
    }

    private func externalURL(for p: ScrobblePlaylist) -> URL? {
        guard !p.remoteId.hasPrefix("virtual:") else { return nil }
        if p.serviceId == ScrobbleTargetID.listenbrainz {
            return URL(string: "https://listenbrainz.org/playlist/\(p.remoteId)")
        }
        return nil
    }

    private func load(refresh: Bool) async {
        loading = true
        failure = nil
        do { playlist = try await AppEnvironment.shared.data.playlists.scrobblePlaylist(id: id, refresh: refresh) }
        catch { failure = LoadFailure.from(error) }
        loading = false
    }

    private func sync() {
        syncing = true
        Task {
            await load(refresh: true)
            if failure == nil { model.showToast("Playlist synced") }
            syncing = false
        }
    }

    private func saveLocal(_ p: ScrobblePlaylist) {
        Task {
            do {
                let created = try await AppEnvironment.shared.data.playlists.saveScrobblePlaylistLocally(id: p.id)
                model.showToast("Saved “\(created.name)” to your playlists")
            } catch { model.showError(error) }
        }
    }
}

/// Sheet listing remote playlists (e.g. ListenBrainz Created-for-you mixes & user playlists, or smart lists) to import.
struct ScrobblePlaylistBrowserSheet: View {
    let serviceId: String
    let onImported: (ScrobblePlaylist) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var items: [ScrobbleRemotePlaylist] = []
    @State private var loading = true
    @State private var importingId: String?
    @State private var failure: LoadFailure?
    @State private var pasteURL = ""

    private var serviceName: String { ScrobbleTargetID.displayName(serviceId) }
    private var supportsURL: Bool { serviceId == ScrobbleTargetID.listenbrainz || serviceId == ScrobbleTargetID.custom }
    private var createdForYou: [ScrobbleRemotePlaylist] { items.filter(\.isCreatedForYou) }
    private var userPlaylists: [ScrobbleRemotePlaylist] { items.filter { !$0.isCreatedForYou && !$0.id.hasPrefix("virtual:") } }
    private var smartLists: [ScrobbleRemotePlaylist] { items.filter { $0.id.hasPrefix("virtual:") } }

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
                }
                if let f = failure {
                    ErrorLine(f.message).listRowBackground(Theme.bg2)
                }
                if !createdForYou.isEmpty {
                    Section("Created for you") {
                        ForEach(createdForYou) { row($0) }
                    }
                }
                if !userPlaylists.isEmpty {
                    Section("Your playlists") {
                        ForEach(userPlaylists) { row($0) }
                    }
                }
                if !smartLists.isEmpty {
                    Section("Account lists") {
                        ForEach(smartLists) { row($0) }
                    }
                }
                if supportsURL {
                    Section {
                        TextField("Playlist link or UUID", text: $pasteURL)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(importingId == "__url__" ? "Importing…" : "Import from link") { importFromURL() }
                            .disabled(pasteURL.trimmingCharacters(in: .whitespaces).isEmpty || importingId != nil)
                    } header: {
                        Text("By link")
                    } footer: {
                        Text("Paste any \(serviceName) playlist URL or UUID to import it.")
                    }
                    .listRowBackground(Theme.bg2)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .tint(Theme.accent)
            .navigationTitle("\(serviceName) playlists")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task { await load() }
        }
    }

    @ViewBuilder private func row(_ item: ScrobbleRemotePlaylist) -> some View {
        let busy = importingId == item.id
        HStack(spacing: 12) {
            Image(systemName: item.isCreatedForYou ? "sparkles" : (item.id.hasPrefix("virtual:") ? "music.note.list" : "list.bullet.rectangle"))
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.accent))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.ytp(15, .medium)).foregroundStyle(Theme.text).lineLimit(2)
                if let sub = subtitle(item) {
                    Text(sub).font(.ytp(13)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if busy {
                ProgressView()
            } else {
                Button("Import") { importItem(item) }
                    .buttonStyle(.pill(.primary, small: true))
                    .disabled(importingId != nil)
            }
        }
        .listRowBackground(Theme.bg2)
    }

    private func subtitle(_ item: ScrobbleRemotePlaylist) -> String? {
        var parts: [String] = []
        if let s = item.subtitle, !s.isEmpty { parts.append(s) }
        if let c = item.trackCount, c > 0 { parts.append("\(c) songs") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        failure = nil
        do { items = try await AppEnvironment.shared.data.playlists.browseScrobblePlaylists(serviceId: serviceId) }
        catch { failure = LoadFailure.from(error) }
        loading = false
    }

    private func importItem(_ item: ScrobbleRemotePlaylist) {
        importingId = item.id
        Task {
            do {
                let p = try await AppEnvironment.shared.data.playlists.importScrobblePlaylist(serviceId: serviceId, remoteId: item.id)
                model.showToast("Imported “\(p.name)” (\(p.tracks.count) songs)")
                dismiss()
                onImported(p)
            } catch { model.showError(error) }
            importingId = nil
        }
    }

    private func importFromURL() {
        let raw = pasteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        importingId = "__url__"
        Task {
            do {
                let p = try await AppEnvironment.shared.data.playlists.importListenBrainzPlaylistURL(raw, serviceId: serviceId)
                model.showToast("Imported “\(p.name)” (\(p.tracks.count) songs)")
                dismiss()
                onImported(p)
            } catch { model.showError(error) }
            importingId = nil
        }
    }
}
#endif
