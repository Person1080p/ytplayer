#if os(iOS)
import SwiftUI
import YTPCore

/// Playlist, album or podcast (spec-ui 4.4).
struct CollectionView: View {
    let id: String
    let title: String?

    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var tracks: [Track] = []
    @State private var info: HeaderInfo?
    @State private var continuation: String?
    @State private var loading = true
    @State private var failure: LoadFailure?
    @State private var loadingMore = false
    @State private var moreFailed = false
    @State private var linked: Bool?
    @State private var linkBusy = false
    @State private var reveals = RevealTracker()

    private var isAlbum: Bool { id.hasPrefix("MPRE") }
    private var isPodcast: Bool { id.hasPrefix("MPSP") }

    @Environment(\.verticalSizeClass) private var vsc

    var body: some View {
        Group {
            if vsc == .compact {
                // Landscape: the hero and actions stay on the left, the track list scrolls on the right.
                HStack(alignment: .top, spacing: 16) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            header
                            if !tracks.isEmpty { actions }
                        }
                        .padding(.leading, Metrics.page).padding(.bottom, 24)
                    }
                    .frame(width: 320)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) { rows }
                            .padding(.trailing, Metrics.page).padding(.bottom, 24).padding(.top, 8)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        header
                        if !tracks.isEmpty { actions }
                        rows
                    }
                    .padding(.horizontal, Metrics.page).padding(.bottom, 24)
                }
            }
        }
        .background(alignment: .top) { HeroBackdrop(src: info?.thumbnail ?? tracks.first?.thumbnail) }
        .navigationBarTitleDisplayMode(.inline)
        .motion(Motion.fade, value: loading)
        .task(id: id) { await load() }
    }

    @ViewBuilder private var rows: some View {
        if loading && tracks.isEmpty { SkeletonRows() }
        if let f = failure, !f.offline { ErrorLine(f.message) }
        ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
            TrackRow(track: t) { Task { await player.play(tracks: tracks, startingAt: i) } }
                .revealOnce(id: "\(id)-\(i)", tracker: reveals, delay: Double(min(i, 8)) * 0.03)
                .onAppear { if isPodcast, i >= tracks.count - 3 { Task { await more() } } }
        }
        if loadingMore { Spinner() }
        if moreFailed {
            Button("Couldn't load more episodes. Try again") { Task { await more() } }.buttonStyle(LinkButtonStyle())
        }
    }

    private var heading: String {
        if let title, !title.isEmpty { return title }
        if let t = info?.title, !t.isEmpty { return t }
        if isPodcast, let a = tracks.first?.artist { return a }
        return isAlbum ? "Album" : isPodcast ? "Podcast" : "Playlist"
    }

    private var countText: String {
        if loading && tracks.isEmpty { return "Loading…" }
        if isPodcast {
            return "\(tracks.count) episode\(tracks.count == 1 ? "" : "s")" + (continuation != nil ? " so far, newest first" : "")
        }
        return "\(tracks.count) track\(tracks.count == 1 ? "" : "s")"
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            CoverView(src: info?.thumbnail ?? tracks.first?.thumbnail, size: 120, radius: 8)
            VStack(alignment: .leading, spacing: 6) {
                Text(heading).font(.ytp(22, .bold)).foregroundStyle(Theme.text).lineLimit(3)
                if isAlbum, let artist = info?.artist ?? tracks.first?.artist, !artist.isEmpty {
                    Button(artist) { model.push(.artistByName(Format.firstArtist(artist))) }
                        .buttonStyle(LinkButtonStyle(color: Theme.muted)).font(.ytp(15))
                }
                MutedText(countText, size: 13).contentTransition(.numericText()).motion(Motion.smooth, value: tracks.count)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    private var actions: some View {
        GlassGroup(spacing: 8) { FlowRow {
            PlayActions(tracks: tracks)
            CollectionDownloadButton(tracks: tracks, collectionId: "collection:\(id)")
            Button("Save a copy") { model.openPicker(tracks) }.buttonStyle(.glassCapsule())
            Button { toggleLink() } label: { Label(linked == true ? "Linked in Playlists" : "Link in Playlists", systemImage: linked == true ? "link.circle.fill" : "link") }
                .buttonStyle(.glassCapsule()).disabled(linkBusy)
                .accessibilityHint("Show this on your Playlists page. It opens from YouTube Music each time, so it stays up to date.")
            Button {
                if isAlbum {
                    ShareService.shareAlbum(id: id, title: heading, artist: info?.artist ?? tracks.first?.artist)
                } else {
                    ShareService.sharePlaylist(name: heading, remoteId: id, trackCount: tracks.count)
                }
            } label: { Label("Share", systemImage: "square.and.arrow.up") }
                .buttonStyle(.glassCapsule())
        } }
    }

    private func load() async {
        loading = true
        failure = nil
        tracks = []
        let music = AppEnvironment.shared.data.music
        linked = await AppEnvironment.shared.data.playlists.isLinked(id: id)
        do {
            if isPodcast {
                let page = try await music.podcast(id: id)
                tracks = page.tracks
                continuation = page.continuation
            } else {
                let wantInfo = title == nil || isAlbum
                async let infoTask: HeaderInfo? = wantInfo ? (try? await music.playlistInfo(id: id)) : nil
                tracks = try await music.playlist(id: id)
                info = await infoTask
            }
        } catch {
            failure = LoadFailure.from(error)
        }
        if !Task.isCancelled { loading = false }
    }

    private func more() async {
        guard let token = continuation, !loadingMore else { return }
        loadingMore = true
        moreFailed = false
        do {
            let page = try await AppEnvironment.shared.data.music.podcastMore(id: id, token: token)
            if page.tracks.isEmpty { continuation = nil } else {
                let known = Set(tracks.map(\.videoId))
                tracks += page.tracks.filter { !known.contains($0.videoId) }
                continuation = page.continuation
            }
        } catch { if LoadFailure.from(error) != nil { moreFailed = true } }
        loadingMore = false
    }

    private func toggleLink() {
        linkBusy = true
        let name = heading
        Task {
            let playlists = AppEnvironment.shared.data.playlists
            if linked == true {
                do {
                    try await playlists.unlink(id: id)
                    linked = false
                    model.showToast("Removed from Playlists")
                } catch { model.showToast("Couldn't remove the link: \(YTPError.wrap(error).message)") }
            } else {
                let subtitle = isAlbum ? (info?.artist ?? tracks.first?.artist) : info?.artist
                do {
                    _ = try await playlists.link(LinkedPlaylist(id: id, title: name, subtitle: subtitle,
                                                                thumbnail: info?.thumbnail ?? tracks.first?.thumbnail))
                    linked = true
                    model.showToast("“\(name)” is now in Playlists")
                } catch { model.showToast("Couldn't link it: \(YTPError.wrap(error).message)") }
            }
            linkBusy = false
        }
    }
}

#endif
