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

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if loading { Spinner() }
                if let f = failure, !f.offline { ErrorLine(f.message) }
                if failure?.offline == true { MutedText("You appear to be offline.", size: 14) }
                if let page { content(page) }
            }
            .padding(.horizontal, Metrics.page).padding(.bottom, 24)
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: id) { await load() }
    }

    @ViewBuilder private func content(_ page: ArtistPage) -> some View {
        VStack(spacing: 10) {
            CoverView(src: page.thumbnail, size: min(200, UIScreen.main.bounds.width * 0.44), round: true)
            Text(page.name).font(.ytp(32, .bold)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
            if let stats = page.stats, !stats.isEmpty { MutedText(stats) }
            FlowRow {
                Button { Task { await player.play(tracks: page.topSongs, startingAt: 0) } } label: { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(.pill(.primary)).disabled(page.topSongs.isEmpty)
                Button { Task { await shuffle(page) } } label: { Label("Shuffle", systemImage: "shuffle") }.buttonStyle(.pill())
                if page.radioPlaylistId != nil {
                    Button { Task { await radio(page) } } label: { Label("Radio", systemImage: "dot.radiowaves.left.and.right") }.buttonStyle(.pill())
                }
            }
        }
        .frame(maxWidth: .infinity).padding(.top, 8)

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
                if loading { Spinner() }
                if let f = failure, !f.offline { ErrorLine(f.message) }
                if let page {
                    if page.items.isEmpty { MutedText("Nothing here.", size: 14) } else { CardGrid(items: page.items) }
                }
            }
            .padding(.horizontal, Metrics.page).padding(.bottom, 24)
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: id + (params ?? "")) {
            loading = true
            do { page = try await AppEnvironment.shared.data.music.browseGrid(id: id, params: params) } catch { failure = LoadFailure.from(error) }
            if !Task.isCancelled { loading = false }
        }
    }
}
#endif
