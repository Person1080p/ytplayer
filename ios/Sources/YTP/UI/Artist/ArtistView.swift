#if os(iOS)
import SwiftUI
import YTPCore

/// Artist page (spec-ui 4.5).
struct ArtistView: View {
    let id: String
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var page: ArtistPage?
    @State private var loading = true
    @State private var failure: LoadFailure?
    @State private var expanded = false
    @State private var reveals = RevealTracker()
    @State private var following = false

    @Environment(\.verticalSizeClass) private var vsc

    var body: some View {
        Group {
            if vsc == .compact, let page {
                // Landscape: the hero (cover, name, play buttons) on the left, the songs and shelves on the right.
                HStack(alignment: .top, spacing: 16) {
                    ScrollView {
                        hero(page).padding(.leading, Metrics.page).padding(.bottom, 24)
                    }
                    .frame(width: 300)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            if let f = failure, !f.offline { ErrorLine(f.message) }
                            rest(page)
                        }
                        .padding(.trailing, Metrics.page).padding(.bottom, 24).padding(.top, 8)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if loading && page == nil { artistSkeleton }
                        if let f = failure, !f.offline { ErrorLine(f.message) }
                        if failure?.offline == true { MutedText("You appear to be offline.", size: 14) }
                        if let page { content(page) }
                    }
                    .padding(.horizontal, Metrics.page).padding(.bottom, 24)
                }
            }
        }
        .background(alignment: .top) { HeroBackdrop(src: page?.thumbnail) }
        .navigationBarTitleDisplayMode(.inline)
        .motion(Motion.fade, value: loading)
        .task(id: id) { await load() }
    }

    private var artistSkeleton: some View {
        VStack(spacing: 12) {
            SkeletonBlock(width: 190, height: 190, radius: 95)
            SkeletonBlock(width: 180, height: 26, radius: 8)
            SkeletonBlock(width: 120, height: 12, radius: 4)
            SkeletonRows(count: 4)
        }
        .frame(maxWidth: .infinity).padding(.top, 8).shimmer()
        .accessibilityHidden(true)
    }

    @ViewBuilder private func content(_ page: ArtistPage) -> some View {
        hero(page)
        rest(page)
    }

    private func hero(_ page: ArtistPage) -> some View {
        VStack(spacing: 10) {
            CoverView(src: page.thumbnail, size: vsc == .compact ? 130 : min(200, UIScreen.main.bounds.width * 0.44), round: true)
            Text(page.name).font(.ytp(vsc == .compact ? 26 : 32, .bold)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
            if let stats = page.stats, !stats.isEmpty { MutedText(stats) }
            GlassGroup(spacing: 8) {
                FlowRow {
                    Button { Task { await player.play(tracks: page.topSongs, startingAt: 0) } } label: { Label("Play", systemImage: "play.fill") }
                        .buttonStyle(.glassCapsule(prominent: true)).disabled(page.topSongs.isEmpty)
                    Button { Task { await shuffle(page) } } label: { Label("Shuffle", systemImage: "shuffle") }.buttonStyle(.glassCapsule())
                    if page.radioPlaylistId != nil {
                        Button { Task { await radio(page) } } label: { Label("Radio", systemImage: "dot.radiowaves.left.and.right") }.buttonStyle(.glassCapsule())
                    }
                    Button { toggleFollow(page) } label: {
                        Label(following ? "Following" : "Follow", systemImage: following ? "checkmark.circle.fill" : "bell")
                    }
                    .buttonStyle(.glassCapsule(prominent: following))
                    Button {
                        ShareService.shareArtist(id: page.id, name: page.name)
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.glassCapsule())
                }
            }
        }
        .frame(maxWidth: .infinity).padding(.top, 8)
        .revealOnce(id: "\(id)-hero", tracker: reveals)
        .onAppear { following = AppEnvironment.shared.data.followedArtists.isFollowing(name: page.name) }
    }

    private func toggleFollow(_ page: ArtistPage) {
        let store = AppEnvironment.shared.data.followedArtists
        if following {
            store.unfollow(name: page.name)
            following = false
            model.showToast("Unfollowed \(page.name)")
        } else {
            store.follow(name: page.name, artistId: page.id, thumbnail: page.thumbnail)
            following = true
            model.showToast("Following \(page.name) for new releases")
        }
    }

    @ViewBuilder private func rest(_ page: ArtistPage) -> some View {
        if !page.topSongs.isEmpty {
            HStack(spacing: 8) {
                SectionTitle("Top songs")
                Spacer()
                IconButton(symbol: "list.bullet", label: "Add to queue", size: 15) {
                    Task { await player.enqueue(page.topSongs, at: .end) }
                }
                if let sid = page.songsPlaylistId {
                    NavigationLink(value: Route.collection(id: sid, title: "\(page.name) · Songs")) { Text("See all") }.buttonStyle(.pill(small: true))
                }
            }
            TrackList(tracks: page.topSongs) { i in Task { await player.play(tracks: page.topSongs, startingAt: i) } }
        }
        ForEach(Array(page.shelves.enumerated()), id: \.element.title) { _, shelf in
            ShelfView(title: shelf.title, items: shelf.items, moreRoute: moreRoute(shelf, artist: page.name))
        }
        if let d = page.description, !d.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("About")
                Text(d).font(.ytp(14)).foregroundStyle(Theme.muted).lineSpacing(4).lineLimit(expanded ? nil : 3)
                if d.count > 120 { Button(expanded ? "Less" : "More") { expanded.toggle() }.buttonStyle(LinkButtonStyle()).font(.ytp(14, .semibold)) }
            }
        }
    }

    private func moreRoute(_ shelf: ArtistShelf, artist: String) -> Route? {
        guard let more = shelf.more else { return nil }
        if more.browseId.hasPrefix("VL") { return .collection(id: String(more.browseId.dropFirst(2)), title: "\(artist) · \(shelf.title)") }
        return .browse(id: more.browseId, params: more.params, title: "\(artist) · \(shelf.title)")
    }

    private func load() async {
        loading = true
        failure = nil
        do { page = try await AppEnvironment.shared.data.music.artist(id: id) } catch { failure = LoadFailure.from(error) }
        if !Task.isCancelled { loading = false }
    }

    private func shuffle(_ page: ArtistPage) async {
        var songs = page.topSongs
        if let sid = page.songsPlaylistId, let all = try? await AppEnvironment.shared.data.music.playlist(id: sid), !all.isEmpty { songs = all }
        await player.play(tracks: songs.shuffled(), startingAt: 0)
    }

    private func radio(_ page: ArtistPage) async {
        guard let rid = page.radioPlaylistId else { return }
        do {
            let tracks = try await AppEnvironment.shared.data.music.playlist(id: rid)
            if tracks.isEmpty { model.showToast("No radio for this artist") } else { await player.play(tracks: tracks, startingAt: 0) }
        } catch { model.showError(error) }
    }
}

/// Resolves a name to an artist id, then replaces itself with the artist page (spec-ui 4.5).
struct ArtistByNameView: View {
    let name: String
    @Environment(AppModel.self) private var model
    @State private var failure: String?
    @State private var notFound = false

    var body: some View {
        VStack(spacing: 12) {
            if notFound {
                ErrorLine("No artist page found for “\(name)”.")
                Button("Search for “\(name)”") {
                    var p = model.paths[model.tab] ?? []
                    if !p.isEmpty { p.removeLast() }
                    model.paths[model.tab] = p
                    model.openSearch(q: name)
                }.buttonStyle(.pill())
            } else if let failure {
                ErrorLine(failure)
            } else {
                Spinner()
            }
        }
        .padding(Metrics.page).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: name) {
            do {
                if let id = try await AppEnvironment.shared.data.music.artistLookup(name: name) {
                    model.replaceTop(with: .artist(id: id))
                } else { notFound = true }
            } catch { failure = LoadFailure.from(error)?.message }
        }
    }
}

/// Discography and other "See all" grids.
struct BrowseGridView: View {
    let id: String
    let params: String?
    let title: String?
    @State private var page: GridPage?
    @State private var loading = true
    @State private var failure: LoadFailure?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                PageTitle(title ?? page?.title ?? "")
                if loading && page == nil { SkeletonGrid() }
                if let f = failure, !f.offline { ErrorLine(f.message) }
                if let page {
                    if page.items.isEmpty { MutedText("Nothing here.", size: 14) } else { CardGrid(items: page.items) }
                }
            }
            .padding(.horizontal, Metrics.page).padding(.bottom, 24)
        }
        .navigationBarTitleDisplayMode(.inline)
        .motion(Motion.fade, value: loading)
        .task(id: id + (params ?? "")) {
            loading = true
            do { page = try await AppEnvironment.shared.data.music.browseGrid(id: id, params: params) } catch { failure = LoadFailure.from(error) }
            if !Task.isCancelled { loading = false }
        }
    }
}
#endif
