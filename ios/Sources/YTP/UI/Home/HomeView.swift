#if os(iOS)
import SwiftUI
import YTPCore
import YTPData

@MainActor
@Observable
final class HomeModel {
    /// The one ordered list of shelves (personal, folder, feed). See `HomeSections` for the identity rules.
    var sections = HomeSections()
    var continuation: String?
    var loading = false
    var loadingMore = false
    var failure: LoadFailure?
    var moreFailed = false
    var moreError = ""
    var loadedOnce = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var folderCount = -1
    @ObservationIgnored private var loadedKey: String?
    /// Last geometry reported by the scroll view, for re-checking the paging trigger after a page that added nothing.
    @ObservationIgnored private var contentBottom: CGFloat = 0
    @ObservationIgnored private var viewport: CGFloat = 0

    var hasShelves: Bool { !sections.feed.isEmpty }

    /// Called by the view's `.task`. Coming back to Home (from a pushed page or another tab) re-runs the task; a feed
    /// that already loaded for the same key is kept as is, with its pages and the scroll position.
    func appeared(key: String, youtubeOn: Bool) async {
        if key == loadedKey, loadedOnce, failure == nil { recheckSoon(); return }
        loadedKey = key
        await load(refresh: false, youtubeOn: youtubeOn)
    }

    /// Stale pages are dropped with a generation counter (spec-ui 7).
    func load(refresh: Bool, youtubeOn: Bool) async {
        generation += 1
        let gen = generation
        loading = true
        if refresh { continuation = nil; loadingMore = false } // a refresh supersedes any in-flight page
        failure = nil
        moreFailed = false
        let music = AppEnvironment.shared.data.music
        async let personal: [Shelf]? = youtubeOn ? (try? await music.discover()) : []
        do {
            let feed = try await music.home(refresh: refresh)
            let mixes = await personal
            guard gen == generation else { return }
            // Personal shelves and the feed land together, in one update, so nothing is inserted above shelves already
            // on screen later. A failed Discover keeps the previous personal shelves rather than collapsing them.
            if let mixes { sections.setPersonal(mixes) }
            sections.setFeed(feed.shelves)
            continuation = feed.continuation
        } catch {
            let mixes = await personal
            guard gen == generation else { return }
            if Task.isCancelled || LoadFailure.from(error) == nil {
                // Cancelled (the view went away mid-load): leave everything as it was and load again next time.
                loading = false
                loadedKey = nil
                return
            }
            failure = LoadFailure.from(error)
            if let mixes { sections.setPersonal(mixes) }
            if refresh == false { sections.setFeed([]); continuation = nil }
        }
        if gen == generation {
            loading = false
            loadedOnce = true
            recheckSoon()
        }
    }

    /// Re-checks the trigger with the last known geometry after the layout had a moment to account for new content
    /// (a page that finished, a first page shorter than the screen, a revisit). Single-flight and token guards in
    /// `checkPaging` keep this from looping.
    func recheckSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            self.checkPaging()
        }
    }

    var footerState: HomeFooter {
        HomeFooter.state(loadedOnce: loadedOnce, loading: loading, loadingMore: loadingMore, moreFailed: moreFailed,
                         hasContinuation: continuation != nil, hasFeed: hasShelves, failed: failure != nil)
    }

    func loadMore() async {
        guard let token = continuation, !loadingMore, !loading else { return }
        let gen = generation
        loadingMore = true
        moreFailed = false
        var addedNothing = false
        // Whatever happens (stale page, error, cancel) the flag is cleared, or paging would stay wedged for good.
        defer {
            if gen == generation {
                loadingMore = false
                // A page with no drawable shelves doesn't change the content height, so no new geometry arrives:
                // re-check with the last one (the token changed, and an empty feed page ends paging, so this never loops).
                if addedNothing { recheckSoon() }
            }
        }
        do {
            let feed = try await AppEnvironment.shared.data.music.homeMore(token: token)
            guard gen == generation else { return }
            if feed.shelves.isEmpty {
                continuation = nil // an empty page ends the feed
            } else {
                let before = sections.feed.count
                sections.appendFeed(feed.shelves)
                continuation = feed.continuation
                addedNothing = sections.feed.count == before
                if !addedNothing { recheckSoon() }
            }
        } catch {
            if gen == generation, let f = LoadFailure.from(error) { moreFailed = true; moreError = f.message }
        }
    }

    /// The single paging trigger (`HomePaging.triggerDistance`), fed by the scroll view's geometry.
    func scrolled(contentBottom: CGFloat, viewport: CGFloat) {
        self.contentBottom = contentBottom
        self.viewport = viewport
        checkPaging()
    }

    private func checkPaging() {
        // Cheap checks first: this runs on every scroll frame and only starts a request when one is possible.
        guard continuation != nil, !loadingMore, !loading, !moreFailed else { return } // a failure waits for the retry row
        guard HomePaging.shouldLoad(contentBottom: Double(contentBottom), viewport: Double(viewport)) else { return }
        // Not tied to any view's task: a page that was asked for completes even if Home scrolls or goes away.
        Task { await self.loadMore() }
    }

    /// 20 random songs from the music folder, picked once per visit and re-picked when the song count changes.
    func refreshFolderShelf(enabled: Bool, trackCount: Int) {
        guard enabled, trackCount > 0 else { sections.setFolder(nil); folderCount = -1; return }
        guard trackCount != folderCount else { return }
        folderCount = trackCount
        let tracks = AppEnvironment.shared.data.folder.randomRows(20).map { row in
            LibraryItem(source: .local, itemId: row.id, title: row.title, artist: row.artist, albumArtist: row.albumArtist,
                        album: row.album, duration: row.duration, codec: row.codec,
                        thumbnail: row.cover == nil ? nil : "ytp-folder://\(row.id)").track
        }
        sections.setFolder(tracks.isEmpty ? nil : Shelf(title: HomeSections.folderTitle, items: tracks.map { HomeItem.song($0) }))
    }
}

private struct HomeBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct HomeViewportKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Home, "Listen now" (spec-ui 4.1).
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var home = HomeModel()
    @State private var viewport: CGFloat = 0
    @State private var contentBottom: CGFloat = 0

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
                // Identity: every section id is unique across both ForEach blocks ("personal:…", "folder", "feed:…"),
                // so the LazyVStack never confuses two shelves or reuses one's cached height for another.
                ForEach(home.sections.top) { section in
                    ShelfView(title: section.shelf.title, items: section.shelf.items, rows: section.shelf.rows)
                }
                states
                ForEach(home.sections.feed) { section in
                    ShelfView(title: section.shelf.title, items: section.shelf.items, rows: section.shelf.rows)
                }
                footer
            }
            .padding(.horizontal, Metrics.page)
            .padding(.bottom, 16)
            .background(GeometryReader { g in
                Color.clear.preference(key: HomeBottomKey.self, value: g.frame(in: .named("homeScroll")).maxY)
            })
        }
        // Both numbers are in the "homeScroll" space (the ScrollView's own frame, content moving with the scroll):
        // the content's bottom, and the bottom of the ScrollView's visible area. The reader sits in the background of
        // the ScrollView, which respects the safe area, so with the mini-player clearance the visible bottom is the edge
        // above the mini player, not the screen edge.
        .background(GeometryReader { g in
            Color.clear.preference(key: HomeViewportKey.self, value: g.frame(in: .named("homeScroll")).maxY)
        })
        .coordinateSpace(name: "homeScroll")
        .onPreferenceChange(HomeViewportKey.self) { v in
            viewport = v
            Task { @MainActor in home.scrolled(contentBottom: contentBottom, viewport: v) }
        }
        .onPreferenceChange(HomeBottomKey.self) { bottom in
            contentBottom = bottom
            // The paging trigger: the end of the content is within HomePaging.triggerDistance screens.
            Task { @MainActor in home.scrolled(contentBottom: bottom, viewport: viewport) }
        }
        .onChange(of: home.loading) { _, now in if !now { home.recheckSoon() } }
        .onAppear { home.recheckSoon() }
        .refreshable { await home.load(refresh: true, youtubeOn: model.youtubeOn) }
        .statusBarBackdrop()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .task(id: "\(model.youtubeOn)-\(model.statusLoaded)-\(model.profileGeneration)") {
            guard model.statusLoaded else { return }
            await home.appeared(key: "\(model.youtubeOn)-\(model.profileGeneration)", youtubeOn: model.youtubeOn)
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
        if home.loading && home.sections.all.isEmpty { Spinner() }
    }

    @ViewBuilder private var footer: some View {
        if home.loadingMore { Spinner().frame(maxWidth: .infinity, minHeight: 44) }
        if home.footerState == .end {
            VStack(spacing: 6) {
                Label("You're all caught up", systemImage: "checkmark.circle")
                    .font(.ytp(14)).foregroundStyle(Theme.muted)
                Button("Refresh") { Task { await home.load(refresh: true, youtubeOn: model.youtubeOn) } }
                    .buttonStyle(LinkButtonStyle())
                    .font(.ytp(13))
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .padding(.vertical, 8)
        }
        if home.moreFailed {
            HStack(spacing: 4) {
                Text(home.moreError.isEmpty ? "Couldn't load more." : "Couldn't load more: \(home.moreError)").foregroundStyle(Theme.muted)
                Button("Try again") { Task { await home.loadMore() } }.buttonStyle(LinkButtonStyle())
            }.font(.ytp(14)).padding(.vertical, 8)
        }
        if home.loadedOnce, !home.loading, !home.hasShelves, home.failure == nil || home.failure?.offline == false {
            if !model.youtubeOn {
                HStack(spacing: 0) {
                    Text("YouTube is off, so Home is built from your libraries and what you play. Connect Plex or Jellyfin, or add a music folder, in ")
                        .foregroundStyle(Theme.muted)
                    Button("Settings") { model.settingsAnchor = "sources"; model.tab = .settings }.buttonStyle(LinkButtonStyle())
                    Text(".").foregroundStyle(Theme.muted)
                }.font(.ytp(14)).padding(.vertical, 8)
            }
        }
        if home.loadedOnce, model.youtubeOn, model.status.profile.active != .fresh, home.sections.feed.count + home.sections.personal.count < 3, !model.status.ytmusic.authenticated {
            MutedText("Tip: sign in to YouTube Music in Settings for personalised mixes, Quick picks and your Supermix.", size: 14)
                .padding(.vertical, 8)
        }
    }
}
#endif
