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
    /// Shelves that already played their entrance (fade-and-rise once, not on every scroll).
    @ObservationIgnored let reveals = RevealTracker()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var folderCount = -1
    @ObservationIgnored private var loadedKey: String?
    /// Discover's answer when it lands while the feed is still loading (picked up by `load`); nil = not yet.
    @ObservationIgnored private var pendingPersonal: (gen: Int, shelves: [Shelf]?)?
    /// Last answer of the scroll-geometry trigger (iOS 18+): the bottom of the content is near.
    @ObservationIgnored private var geometryNear = false
    /// The token of the end-of-feed sentinel row while the LazyVStack has it realised (it is near the screen).
    @ObservationIgnored private var sentinelOnScreen: String?

    /// How long the feed waits for Discover so both land in one update. Discover is cached, so this normally costs
    /// nothing; when it has to ask YouTube (or waits on the governor) the feed is shown without it, and paging isn't
    /// held up behind `loading`.
    static let personalGrace: Duration = .milliseconds(2500)

    var hasShelves: Bool { !sections.feed.isEmpty }

    /// Called by the view's `.task`. Coming back to Home (from a pushed page or another tab) re-runs the task; a feed
    /// that already loaded for the same key is kept as is, with its pages and the scroll position.
    func appeared(key: String, youtubeOn: Bool) async {
        if key == loadedKey, loadedOnce, failure == nil { recheck(); return }
        loadedKey = key
        await load(refresh: false, youtubeOn: youtubeOn)
    }

    /// Stale pages are dropped with a generation counter (spec-ui 7).
    func load(refresh: Bool, youtubeOn: Bool) async {
        generation += 1
        let gen = generation
        loading = true
        // Any page in flight belongs to the old generation and won't clear its own flag, so clear it here (or a
        // revisit that reloads mid-page would leave paging wedged for good).
        loadingMore = false
        moreFailed = false
        failure = nil
        pendingPersonal = nil
        let previous = continuation
        if refresh { continuation = nil } // a refresh supersedes the old pages
        let music = AppEnvironment.shared.data.music
        let discover = Task { @MainActor [weak self] in
            let shelves: [Shelf]? = youtubeOn ? (try? await music.discover()) : []
            self?.personalLanded(shelves, gen: gen)
        }
        do {
            let feed = try await music.home(refresh: refresh)
            await waitForPersonal(gen)
            guard gen == generation else { return }
            // Personal shelves and the feed land together, in one update, so nothing is inserted above shelves already
            // on screen later. A failed Discover keeps the previous personal shelves rather than collapsing them.
            takePersonal(gen)
            sections.setFeed(feed.shelves)
            continuation = feed.continuation
        } catch {
            guard gen == generation else { return }
            if Task.isCancelled || LoadFailure.from(error) == nil {
                // Cancelled (the view went away mid-load): leave everything as it was and load again next time.
                discover.cancel()
                if refresh { continuation = previous }
                loading = false
                loadedKey = nil
                return
            }
            await waitForPersonal(gen)
            guard gen == generation else { return }
            failure = LoadFailure.from(error)
            takePersonal(gen)
            // A failed refresh keeps the pages on screen, so it keeps their token too.
            if refresh { continuation = previous } else { sections.setFeed([]); continuation = nil }
        }
        loading = false
        loadedOnce = true
        recheckAfterLayout()
    }

    private func waitForPersonal(_ gen: Int) async {
        let deadline = ContinuousClock.now + Self.personalGrace
        while pendingPersonal == nil, gen == generation, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func takePersonal(_ gen: Int) {
        if let p = pendingPersonal, p.gen == gen, let shelves = p.shelves { sections.setPersonal(shelves) }
        pendingPersonal = nil
    }

    private func personalLanded(_ shelves: [Shelf]?, gen: Int) {
        guard gen == generation else { return }
        if loading {
            pendingPersonal = (gen, shelves)
        } else if let shelves {
            sections.setPersonal(shelves) // later than the grace period: the feed is already showing
        }
    }

    var footerState: HomeFooter {
        HomeFooter.state(loadedOnce: loadedOnce, loading: loading, loadingMore: loadingMore, moreFailed: moreFailed,
                         hasContinuation: continuation != nil, hasFeed: hasShelves, failed: failure != nil)
    }

    private var canLoadMore: Bool {
        HomePaging.canLoadMore(hasContinuation: continuation != nil, loading: loading, loadingMore: loadingMore,
                               moreFailed: moreFailed)
    }

    func loadMore() async {
        guard canLoadMore, let token = continuation else { return }
        let gen = generation
        loadingMore = true
        moreFailed = false
        let feed: HomeFeed
        do {
            feed = try await AppEnvironment.shared.data.music.homeMore(token: token)
        } catch {
            // A stale generation's page is dropped: `load` already reset the flags for the new one.
            guard gen == generation else { return }
            loadingMore = false
            if let f = LoadFailure.from(error) { moreFailed = true; moreError = f.message }
            return // no re-check: a failure waits for the retry row, a cancel for the next scroll
        }
        guard gen == generation else { return }
        let before = sections.feed.count
        sections.appendFeed(feed.shelves)
        continuation = HomePaging.next(after: token, shelves: feed.shelves.count, continuation: feed.continuation)
        loadingMore = false
        // A page that added nothing drawable leaves the layout as it was, so the signals are still current; after one
        // that added shelves they are only current once the layout has taken them in.
        if sections.feed.count == before { recheck() } else { recheckAfterLayout() }
    }

    /// The retry row: clears the failure (which holds the triggers back) and asks for the same page again.
    func retryMore() {
        moreFailed = false
        nearBottom()
    }

    /// The paging trigger, from either signal (scroll geometry on iOS 18+, the end-of-feed sentinel on all versions).
    /// Not tied to any view's task: a page that was asked for completes even if Home scrolls or goes away.
    func nearBottom() {
        guard canLoadMore else { return } // cheap: the geometry signal can call this often
        Task { await self.loadMore() }
    }

    /// Re-evaluates the trigger when something changed without a scroll (a page or the first page landed, a revisit):
    /// loads only while one of the signals still says the bottom is near.
    private func recheck() {
        if geometryNear || (sentinelOnScreen != nil && sentinelOnScreen == continuation) { nearBottom() }
    }

    /// `recheck` once the layout (and so the geometry signal) has caught up with new content. Without the wait a
    /// page would see the "near" left over from before it landed and chain-load the whole feed.
    private func recheckAfterLayout() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            self.recheck()
        }
    }

    func geometryChanged(near: Bool) {
        geometryNear = near
        if near { nearBottom() }
    }

    func sentinelAppeared(_ token: String) {
        sentinelOnScreen = token
        nearBottom()
    }

    func sentinelDisappeared(_ token: String) {
        if sentinelOnScreen == token { sentinelOnScreen = nil }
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

/// The iOS 18+ paging signal: `onScrollGeometryChange` reports whether the bottom of the content is within
/// `HomePaging.triggerDistance` screens of the bottom of the unobscured area (the scroll view's bottom content inset
/// is the tab bar + mini-player clearance). The action only runs when that answer flips; `HomeModel.recheck` covers a
/// page that lands while it stays true. iOS 17 relies on the sentinel row alone.
private struct NearBottomTrigger: ViewModifier {
    let home: HomeModel

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { geo in
                HomePaging.isNearBottom(offset: Double(geo.contentOffset.y), container: Double(geo.containerSize.height),
                                        content: Double(geo.contentSize.height), insets: Double(geo.contentInsets.bottom))
            } action: { _, near in
                home.geometryChanged(near: near)
            }
        } else {
            content
        }
    }
}

/// Home, "Listen now" (spec-ui 4.1).
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(PlayerEngine.self) private var player
    @State private var home = HomeModel()
    @State private var unseenReleases = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                quickBar.padding(.bottom, 14)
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
                        .revealOnce(id: section.id, tracker: home.reveals)
                }
                states
                ForEach(home.sections.feed) { section in
                    ShelfView(title: section.shelf.title, items: section.shelf.items, rows: section.shelf.rows)
                        .revealOnce(id: section.id, tracker: home.reveals)
                }
                // The paging sentinel (all iOS versions): the LazyVStack realises it only when it is about to come on
                // screen, i.e. when the end of the feed is close. Its id is the token, so after each page a fresh one
                // takes its place and fires again once it, too, comes near.
                if let token = home.continuation {
                    Color.clear.frame(height: 1)
                        .onAppear { home.sentinelAppeared(token) }
                        .onDisappear { home.sentinelDisappeared(token) }
                        .id("sentinel:\(token)")
                }
                footer
            }
            .padding(.horizontal, Metrics.page)
            .padding(.bottom, 16)
        }
        // The safe-area inset from MiniPlayerClearance (applied outside this view) becomes the scroll view's bottom
        // content inset, so the footer scrolls up above the mini player and the trigger measures from its top edge.
        .modifier(NearBottomTrigger(home: home))
        .refreshable { await home.load(refresh: true, youtubeOn: model.youtubeOn) }
        .statusBarBackdrop()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .task(id: "\(model.youtubeOn)-\(model.statusLoaded)-\(model.profileGeneration)") {
            unseenReleases = AppEnvironment.shared.data.followedArtists.unseenCount()
            guard model.statusLoaded else { return }
            await home.appeared(key: "\(model.youtubeOn)-\(model.profileGeneration)", youtubeOn: model.youtubeOn)
        }
        .onChange(of: model.status.folder.tracks, initial: true) { _, count in
            home.refreshFolderShelf(enabled: folderOn, trackCount: count)
        }
        .onChange(of: folderOn) { _, _ in home.refreshFolderShelf(enabled: folderOn, trackCount: model.status.folder.tracks) }
    }

    private var folderOn: Bool { model.prefs.isOn(.local) && model.status.folder.state == .ready }

    private var quickBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button { Task { _ = await player.playLocalCacheShuffle() } } label: {
                    Label("Local Play", systemImage: "shuffle")
                        .font(.ytp(13, .semibold))
                }
                .buttonStyle(.glassCapsule(prominent: true, small: true))
                .accessibilityHint("Shuffle songs from your local music and cache")

                Button { model.push(.whatsNew) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: unseenReleases > 0 ? "bell.badge.fill" : "bell")
                        Text(unseenReleases > 0 ? "What's New (\(unseenReleases))" : "What's New")
                    }
                    .font(.ytp(13, .semibold))
                }
                .buttonStyle(.glassCapsule(small: true))

                Button { model.push(.stats) } label: {
                    Label("Recap", systemImage: "chart.bar.xaxis")
                        .font(.ytp(13, .semibold))
                }
                .buttonStyle(.glassCapsule(small: true))

                Button { model.push(.history) } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                        .font(.ytp(13, .semibold))
                }
                .buttonStyle(.glassCapsule(small: true))

                Button { model.push(.socialHub) } label: {
                    Label("Jam & Collab", systemImage: "person.2.wave.2")
                        .font(.ytp(13, .semibold))
                }
                .buttonStyle(.glassCapsule(small: true))

                Button { model.openConnectDevices() } label: {
                    Label("Devices", systemImage: "hifispeaker.2")
                        .font(.ytp(13, .semibold))
                }
                .buttonStyle(.glassCapsule(small: true))
            }
            .padding(.vertical, 2)
        }
    }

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
                .buttonStyle(.glassCapsule(small: true)).disabled(home.loading)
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
                VStack(alignment: .leading, spacing: 10) {
                    MutedText("Your mixes and recommendations will appear here once you're connected.", size: 14)
                    Button { Task { _ = await player.playLocalCacheShuffle() } } label: {
                        Label("Shuffle local cache", systemImage: "shuffle")
                    }
                    .buttonStyle(.glassCapsule(small: true))
                }
                .padding(.vertical, 8)
            } else {
                ErrorLine(f.message).padding(.vertical, 8)
            }
        }
        if home.loading && home.sections.all.isEmpty {
            // Skeleton shelves while the first feed loads (shimmer; static under Reduce Motion).
            VStack(alignment: .leading, spacing: 0) {
                SkeletonShelf()
                SkeletonShelf()
            }
            .transition(.opacity)
            .accessibilityElement()
            .accessibilityLabel("Loading")
        }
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
                Button("Try again") { home.retryMore() }.buttonStyle(LinkButtonStyle())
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
