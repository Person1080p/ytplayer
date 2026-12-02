#if os(iOS)
import SwiftUI
import YTPCore

@MainActor
@Observable
final class HomeModel {
    var shelves: [Shelf] = []
    var discover: [Shelf] = []
    var folderTracks: [Track] = []
    var continuation: String?
    var loading = false
    var loadingMore = false
    var failure: LoadFailure?
    var moreFailed = false
    var moreError = ""
    var loadedOnce = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var folderCount = -1

    /// Stale pages are dropped with a generation counter (spec-ui 7).
    func load(refresh: Bool, youtubeOn: Bool) async {
        generation += 1
        let gen = generation
        loading = true
        if refresh { continuation = nil; loadingMore = false } // a refresh supersedes any in-flight page
        failure = nil
        moreFailed = false
        let music = AppEnvironment.shared.data.music
        async let personal: [Shelf] = youtubeOn ? ((try? await music.discover()) ?? []) : []
        do {
            let feed = try await music.home(refresh: refresh)
            let mixes = await personal
            guard gen == generation else { return }
            shelves = feed.shelves.renderable
            continuation = feed.continuation
            discover = mixes.renderable
        } catch {
            let mixes = await personal
            guard gen == generation else { return }
            if let f = LoadFailure.from(error) { failure = f }
            discover = mixes.renderable
            if refresh == false { shelves = [] }
        }
        if gen == generation {
            loading = false
            loadedOnce = true
        }
    }

    func loadMore() async {
        guard let token = continuation, !loadingMore, !loading else { return }
        let gen = generation
        loadingMore = true
        moreFailed = false
        // Whatever happens (stale page, error, cancel) the flag is cleared, or paging would stay wedged for good.
        defer { if gen == generation { loadingMore = false } }
        do {
            let feed = try await AppEnvironment.shared.data.music.homeMore(token: token)
            guard gen == generation else { return }
            // An empty page ends the feed.
            let page = feed.shelves.renderable
            if page.isEmpty && feed.shelves.isEmpty { continuation = nil } else {
                shelves += page
                // A page whose shelves were all unrenderable still moves on to the next token (never loops: the token changes).
                continuation = feed.continuation
            }
        } catch {
            if gen == generation, let f = LoadFailure.from(error) { moreFailed = true; moreError = f.message }
        }
    }

    /// Distance, in points, from the bottom of the visible area to the end of the content; the second paging trigger.
    func scrolled(contentBottom: CGFloat, viewport: CGFloat) async {
        guard viewport > 0, contentBottom - viewport < viewport * 1.5 else { return }
        await loadMoreIfNeeded()
    }

    /// Changes whenever a new page request may become possible, so the bottom sentinel re-evaluates while still on screen.
    /// `loadingMore` must NOT be part of it: `.task(id:)` cancels its task when the id changes, so flipping it at the
    /// start of `loadMore` cancelled the very request that had just started, and the next page never arrived.
    var pagingKey: String { "\(shelves.count)-\(continuation ?? "end")-\(loading)-\(moreFailed)" }

    /// Index of the shelf that, once on screen, asks for the next page: about 3 shelves before the end.
    var prefetchIndex: Int { max(0, shelves.count - 3) }

    func loadMoreIfNeeded() async {
        guard !moreFailed else { return } // a failure waits for the retry row, never loops
        // Not tied to the sentinel's task: a page that was asked for completes even if the shelf scrolls away.
        await Task { await self.loadMore() }.value
    }

    /// 20 random songs from the music folder, picked once per visit and re-picked when the song count changes.
    func refreshFolderShelf(enabled: Bool, trackCount: Int) {
        guard enabled, trackCount > 0 else { folderTracks = []; folderCount = -1; return }
        guard trackCount != folderCount else { return }
        folderCount = trackCount
        folderTracks = AppEnvironment.shared.data.folder.randomRows(20).map { row in
            LibraryItem(source: .local, itemId: row.id, title: row.title, artist: row.artist, albumArtist: row.albumArtist,
                        album: row.album, duration: row.duration, codec: row.codec,
                        thumbnail: row.cover == nil ? nil : "ytp-folder://\(row.id)").track
        }
    }
}

extension Array where Element == Shelf {
    /// Shelves worth drawing: items without a title are dropped, and a shelf left with no items disappears entirely.
    var renderable: [Shelf] {
        compactMap { shelf in
            let items = shelf.items.filter { !$0.title.trimmingCharacters(in: .whitespaces).isEmpty }
            return items.isEmpty ? nil : Shelf(title: shelf.title, items: items, rows: shelf.rows)
        }
    }
}

private struct HomeBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Home, "Listen now" (spec-ui 4.1).
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var home = HomeModel()
    @State private var viewport: CGFloat = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                if model.status.profile.active == .fresh {
                    Notice("**Fresh start** — you're listening as a brand-new user: no history, not signed in to YouTube, nothing scrobbled or added to your YouTube history. Recommendations build up from what you play here.", style: .fresh)
                        .padding(.bottom, 12)
                }
                if tokenProblem { tokenNote.padding(.bottom, 12) }
                RestoreBackupCard()
                ForEach(Array(home.discover.enumerated()), id: \.offset) { _, shelf in
                    ShelfView(title: shelf.title, items: shelf.items, rows: shelf.rows)
                }
                if !home.folderTracks.isEmpty {
                    ShelfView(title: "From your music folder", items: home.folderTracks.map { HomeItem.song($0) })
                }
                states
                ForEach(Array(home.shelves.enumerated()), id: \.offset) { i, shelf in
                    ShelfView(title: shelf.title, items: shelf.items, rows: shelf.rows)
                        .task(id: i == home.prefetchIndex ? home.pagingKey : "") {
                            // About 3 shelves from the end is on screen (lazy stack): prefetch the next page.
                            // Re-runs when a page lands (the key changes), never when loadingMore flips.
                            if i == home.prefetchIndex { await home.loadMoreIfNeeded() }
                        }
                }
                footer
                pagingSentinel
            }
            .padding(.horizontal, Metrics.page)
            .padding(.bottom, 16)
            .background(GeometryReader { g in
                Color.clear.preference(key: HomeBottomKey.self, value: g.frame(in: .named("homeScroll")).maxY)
            })
        }
        .coordinateSpace(name: "homeScroll")
        .background(GeometryReader { g in Color.clear.onAppear { viewport = g.size.height }.onChange(of: g.size.height) { _, h in viewport = h } })
        .onPreferenceChange(HomeBottomKey.self) { bottom in
            // Second trigger: within 1.5 screens of the end, whatever the sentinel did.
            Task { await home.scrolled(contentBottom: bottom, viewport: viewport) }
        }
        .refreshable { await home.load(refresh: true, youtubeOn: model.youtubeOn) }
        .statusBarBackdrop()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .task(id: "\(model.youtubeOn)-\(model.statusLoaded)-\(model.profileGeneration)") {
            guard model.statusLoaded else { return }
            await home.load(refresh: false, youtubeOn: model.youtubeOn)
        }
        .onChange(of: model.status.folder.tracks, initial: true) { _, count in
            home.refreshFolderShelf(enabled: folderOn, trackCount: count)
        }
        .onChange(of: folderOn) { _, _ in home.refreshFolderShelf(enabled: folderOn, trackCount: model.status.folder.tracks) }
    }

    private var folderOn: Bool { model.prefs.isOn(.local) && model.status.folder.state == .ready }

    private var tokenProblem: Bool {
        model.youtubeOn && model.status.ytmusic.authenticated && model.status.ytmusic.expiredSince != nil
    }

    private var header: some View {
        HStack(spacing: 8) {
            PageTitle("Listen now")
            Spacer(minLength: 4)
            ProfileToggle(compact: true)
            if tokenProblem {
                Button { model.showSignIn = true } label: {
                    Label("Token Expired", systemImage: "exclamationmark.triangle.fill")
                        .font(.ytp(12, .semibold)).foregroundStyle(Color(hex: 0xff6b6b))
                        .padding(.vertical, 5).padding(.horizontal, 10)
                        .background(Capsule().fill(Theme.missing.opacity(0.14)))
                        .overlay(Capsule().stroke(Theme.missing.opacity(0.5), lineWidth: 1))
                }.buttonStyle(.plain)
            }
            Button(home.loading ? "Refreshing…" : "Refresh") { Task { await home.load(refresh: true, youtubeOn: model.youtubeOn) } }
                .buttonStyle(.pill(small: true)).disabled(home.loading)
                .accessibilityHint(model.youtubeOn ? "Get a fresh feed from YouTube Music" : "Build the feed again from your libraries")
        }
    }

    private var tokenNote: some View {
        let since = model.status.ytmusic.expiredSince.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .omitted) } ?? ""
        return Notice("Your YouTube Music sign-in has expired: since \(since), YouTube treats the app as a signed-out visitor, so Home shows general picks instead of your mixes, and your likes and history aren't used. Tap “Token Expired” to sign in again.", style: .warning)
    }

    @ViewBuilder private var states: some View {
        if let f = home.failure {
            if f.offline {
                MutedText("Your mixes and recommendations will appear here once you're connected.", size: 14).padding(.vertical, 8)
            } else {
                ErrorLine(f.message).padding(.vertical, 8)
            }
        }
        if home.loading && home.shelves.isEmpty && home.discover.isEmpty { Spinner() }
    }

    /// After the last shelf: asks for the next page when it appears and again whenever the paging state changes while it is still on screen.
    @ViewBuilder private var pagingSentinel: some View {
        if home.continuation != nil || home.loadingMore {
            Color.clear.frame(height: 1)
                .onAppear { Task { await home.loadMoreIfNeeded() } }
                .task(id: home.pagingKey) { await home.loadMoreIfNeeded() }
        }
    }

    @ViewBuilder private var footer: some View {
        if home.loadingMore { Spinner().frame(maxWidth: .infinity, minHeight: 44) }
        if home.moreFailed {
            HStack(spacing: 4) {
                Text(home.moreError.isEmpty ? "Couldn't load more." : "Couldn't load more: \(home.moreError)").foregroundStyle(Theme.muted)
                Button("Try again") { Task { await home.loadMore() } }.buttonStyle(LinkButtonStyle())
            }.font(.ytp(14)).padding(.vertical, 8)
        }
        if home.loadedOnce, !home.loading, home.shelves.isEmpty, home.failure == nil || home.failure?.offline == false {
            if !model.youtubeOn {
                HStack(spacing: 0) {
                    Text("YouTube is off, so Home is built from your libraries and what you play. Connect Plex or Jellyfin, or add a music folder, in ")
                        .foregroundStyle(Theme.muted)
                    Button("Settings") { model.settingsAnchor = "sources"; model.tab = .settings }.buttonStyle(LinkButtonStyle())
                    Text(".").foregroundStyle(Theme.muted)
                }.font(.ytp(14)).padding(.vertical, 8)
            }
        }
        if home.loadedOnce, model.youtubeOn, model.status.profile.active != .fresh, home.shelves.count + home.discover.count < 3, !model.status.ytmusic.authenticated {
            MutedText("Tip: sign in to YouTube Music in Settings for personalised mixes, Quick picks and your Supermix.", size: 14)
                .padding(.vertical, 8)
        }
    }
}
#endif
