import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("Discovery, Search & Stats")
struct DiscoveryStoresTests {

    // MARK: - Helpers

    private func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(year: Int, month: Int, day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        let cal = utcCalendar()
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func insertHistory(_ db: SQLiteDatabase, track: Track, playedAt: Int, source: String = "youtube",
                               scrobbled: Bool = false, profile: ListenerProfile = .main) throws {
        try db.execute("""
            INSERT OR REPLACE INTO tracks(video_id, title, artist, album, duration, thumbnail, updated_at)
            VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
            """, [track.videoId, track.title, track.artist, track.album, track.duration, track.thumbnail, playedAt])
        try db.execute("""
            INSERT INTO history(video_id, played_at, source, scrobbled, yt_reported, profile)
            VALUES(?1, ?2, ?3, ?4, 0, ?5)
            """, [track.videoId, playedAt, source, scrobbled ? 1 : 0, profile.rawValue])
    }

    // MARK: - SearchHistoryStore Tests

    @Test("SearchHistoryStore records, deduplicates case-insensitively, removes, and clears")
    func searchHistoryCRUD() throws {
        let clock = ManualClock(date(year: 2026, month: 12, day: 18, hour: 10))
        let store = try DataStore(url: nil, clock: clock)
        let history = SearchHistoryStore(db: store.db, clock: clock)

        history.record(query: "   ")
        #expect(history.recent().isEmpty)

        history.record(query: "Daft Punk")
        clock.advance(60)
        history.record(query: "Radiohead")
        clock.advance(60)
        // Re-recording with different casing should update & move to top without duplicating.
        history.record(query: "  daft punk ")

        let recent = history.recent(limit: 10)
        #expect(recent.count == 2)
        #expect(recent[0].query == "daft punk")
        #expect(recent[1].query == "Radiohead")
        #expect(recent[0].searchedAt > recent[1].searchedAt)

        #expect(history.recent(limit: 1).count == 1)

        history.remove(query: "RADIOHEAD")
        #expect(history.recent().map(\.query) == ["daft punk"])

        history.clear()
        #expect(history.recent().isEmpty)
    }

    @Test("SearchHistoryStore autocomplete combines past searches, artists, and track titles with prefix priority")
    func searchHistorySuggestions() throws {
        let clock = ManualClock(date(year: 2026, month: 12, day: 18, hour: 10))
        let store = try DataStore(url: nil, clock: clock)
        let history = SearchHistoryStore(db: store.db, clock: clock)

        history.record(query: "chill daft mixes")
        clock.advance(10)
        history.record(query: "Daft Punk live")

        let library: [Track] = [
            Track(videoId: "v1", title: "Digital Love", artist: "Daft Punk"),
            Track(videoId: "v2", title: "Da Funk", artist: "Daft Punk"),
            Track(videoId: "v3", title: "Daftendirekt", artist: "Daft Punk"),
            Track(videoId: "v4", title: "Around the World", artist: "Daft Punk, Pharrell Williams"),
            Track(videoId: "v5", title: "Something About Daft", artist: "Other Artist"),
        ]

        let suggestions = history.suggestions(for: "daft", libraryTracks: library, limit: 6)
        // Prefix past search ("Daft Punk live") -> prefix artist ("Daft Punk") -> prefix title ("Daftendirekt")
        // -> contains past search ("chill daft mixes") -> contains title ("Something About Daft")
        #expect(suggestions.count == 5)
        #expect(suggestions[0] == "Daft Punk live")
        #expect(suggestions[1] == "Daft Punk")
        #expect(suggestions[2] == "Daftendirekt")
        #expect(suggestions[3] == "chill daft mixes")
        #expect(suggestions[4] == "Something About Daft")

        // Empty prefix returns nothing
        #expect(history.suggestions(for: "  ", libraryTracks: library).isEmpty)

        // Limit is respected
        #expect(history.suggestions(for: "daft", libraryTracks: library, limit: 2).count == 2)
    }

    // MARK: - ListeningStatsService Tests

    @Test("ListeningStatsService computes period filtering, duration fallback, streak, peak hour, and top rankings")
    func listeningStatsComputation() throws {
        let cal = utcCalendar()
        let now = date(year: 2026, month: 12, day: 18, hour: 21, minute: 30)
        let clock = ManualClock(now)
        let store = try DataStore(url: nil, clock: clock)
        let svc = ListeningStatsService(db: store.db, settings: store.settings, clock: clock)

        let t1 = Track(videoId: "v1", title: "Starboy", artist: "The Weeknd", duration: 230, thumbnail: "https://img/t1")
        let t2 = Track(videoId: "v2", title: "Blinding Lights", artist: "The Weeknd", duration: 200, thumbnail: "https://img/t2")
        let t3 = Track(videoId: "v3", title: "Instant Crush", artist: "Daft Punk, Julian Casablancas", duration: nil, thumbnail: "https://img/t3") // nil duration -> 210s fallback
        let t4 = Track(videoId: "v4", title: "Old Track", artist: "Legacy Band", duration: 180)

        // Day 0 (Dec 18, today) at 21:00 and 21:15 -> peak hour 21
        try insertHistory(store.db, track: t1, playedAt: Int(date(year: 2026, month: 12, day: 18, hour: 21, minute: 0).timeIntervalSince1970))
        try insertHistory(store.db, track: t1, playedAt: Int(date(year: 2026, month: 12, day: 18, hour: 21, minute: 15).timeIntervalSince1970))
        // Day -1 (Dec 17) at 14:00
        try insertHistory(store.db, track: t2, playedAt: Int(date(year: 2026, month: 12, day: 17, hour: 14, minute: 0).timeIntervalSince1970))
        // Day -2 (Dec 16) at 21:05
        try insertHistory(store.db, track: t3, playedAt: Int(date(year: 2026, month: 12, day: 16, hour: 21, minute: 5).timeIntervalSince1970))
        // 20 days ago (Nov 28) -> outside .week, inside .month
        try insertHistory(store.db, track: t4, playedAt: Int(date(year: 2026, month: 11, day: 28, hour: 10, minute: 0).timeIntervalSince1970))
        // Fresh profile play should be excluded from main profile stats
        try insertHistory(store.db, track: t4, playedAt: Int(now.timeIntervalSince1970), profile: .fresh)

        let week = svc.stats(for: .week, calendar: cal)
        #expect(week.period == .week)
        #expect(week.totalPlays == 4)
        #expect(week.totalSeconds == 230 + 230 + 200 + 210) // 870s
        #expect(week.totalMinutes == 870 / 60)
        #expect(week.uniqueTracks == 3)
        #expect(week.uniqueArtists == 2) // The Weeknd, Daft Punk
        #expect(week.streakDays == 3) // Dec 16, 17, 18
        #expect(week.peakHour == 21)
        #expect(week.daily.map(\.dayKey) == ["2026-12-16", "2026-12-17", "2026-12-18"])
        #expect(week.daily.last?.plays == 2)

        #expect(week.topTracks.count == 3)
        #expect(week.topTracks[0].track.videoId == "v1")
        #expect(week.topTracks[0].plays == 2)
        #expect(week.topTracks[0].totalSeconds == 460)

        #expect(week.topArtists.count == 2)
        #expect(week.topArtists[0].artist == "The Weeknd")
        #expect(week.topArtists[0].plays == 3)
        #expect(week.topArtists[0].topTrackTitle == "Starboy")
        #expect(week.topArtists[0].thumbnail == "https://img/t1")

        let month = svc.stats(for: .month, calendar: cal)
        #expect(month.totalPlays == 5)
        #expect(month.uniqueArtists == 3)
        #expect(month.streakDays == 3)

        let allProfiles = svc.stats(for: .allTime, allProfiles: true, calendar: cal)
        #expect(allProfiles.totalPlays == 6)
    }

    @Test("ListeningStatsService streak handles yesterday-only active streak and broken streak")
    func listeningStreakEdgeCases() throws {
        let cal = utcCalendar()
        let now = date(year: 2026, month: 12, day: 18, hour: 9)
        let clock = ManualClock(now)
        let store = try DataStore(url: nil, clock: clock)
        let svc = ListeningStatsService(db: store.db, settings: store.settings, clock: clock)
        let t = T("v1", "Song", "Artist")

        // Played Dec 17 and Dec 16 (not yet today Dec 18) -> active streak is 2
        try insertHistory(store.db, track: t, playedAt: Int(date(year: 2026, month: 12, day: 17, hour: 15).timeIntervalSince1970))
        try insertHistory(store.db, track: t, playedAt: Int(date(year: 2026, month: 12, day: 16, hour: 15).timeIntervalSince1970))
        #expect(svc.stats(for: .week, calendar: cal).streakDays == 2)

        // Advance clock by 2 days (Dec 20) -> streak broken -> 0
        clock.set(date(year: 2026, month: 12, day: 20, hour: 9))
        #expect(svc.stats(for: .week, calendar: cal).streakDays == 0)
    }

    @Test("ListeningStatsService searches history and groups entries by day")
    func historySearchAndDayGrouping() throws {
        let cal = utcCalendar()
        let now = date(year: 2026, month: 12, day: 18, hour: 18)
        let clock = ManualClock(now)
        let store = try DataStore(url: nil, clock: clock)
        let svc = ListeningStatsService(db: store.db, settings: store.settings, clock: clock)

        let a = Track(videoId: "a", title: "Midnight City", artist: "M83", album: "Hurry Up")
        let b = Track(videoId: "b", title: "Nightcall", artist: "Kavinsky", album: "OutRun")
        let c = Track(videoId: "c", title: "Daydreaming", artist: "Radiohead", album: "A Moon Shaped Pool")

        try insertHistory(store.db, track: a, playedAt: Int(date(year: 2026, month: 12, day: 18, hour: 16).timeIntervalSince1970), source: "plex", scrobbled: true)
        try insertHistory(store.db, track: b, playedAt: Int(date(year: 2026, month: 12, day: 17, hour: 22).timeIntervalSince1970), source: "cache")
        try insertHistory(store.db, track: c, playedAt: Int(date(year: 2026, month: 12, day: 10, hour: 11).timeIntervalSince1970), source: "youtube")

        let all = svc.searchHistory(query: nil, limit: 50)
        #expect(all.count == 3)
        #expect(all[0].source == "plex")
        #expect(all[0].scrobbled == true)

        let filtered = svc.searchHistory(query: "outrun", limit: 50)
        #expect(filtered.count == 1)
        #expect(filtered[0].track.videoId == "b")

        let groups = ListeningStatsService.groupByDay(all, now: now, calendar: cal)
        #expect(groups.count == 3)
        #expect(groups[0].title == "Today")
        #expect(groups[0].dayKey == "2026-12-18")
        #expect(groups[1].title == "Yesterday")
        #expect(groups[1].dayKey == "2026-12-17")
        #expect(groups[2].title == "Dec 10")
        #expect(groups[2].dayKey == "2026-12-10")
    }

    // MARK: - ContentFilterStore & Recommender Tests

    @Test("ContentFilterStore hides tracks, dislikes tracks, blocks artists, and batch-filters")
    func contentFilterStoreCRUD() throws {
        let clock = ManualClock()
        let store = try DataStore(url: nil, clock: clock)
        let filters = ContentFilterStore(db: store.db, clock: clock)

        let hidden = T("v_hide", "Skip Me", "Good Artist")
        let disliked = T("v_dis", "No Thanks", "Another Artist")
        let blockedSolo = T("v_blk1", "Hit Song", "Blocked Artist")
        let blockedCollab = T("v_blk2", "Collab Track", "Friendly Artist, Blocked Artist")
        let ok = T("v_ok", "Keep Me", "Good Artist")

        filters.hideTrack(hidden)
        filters.dislikeTrack(disliked)
        filters.blockArtist("Blocked Artist")

        #expect(filters.allRules().count == 3)
        #expect(filters.isHiddenOrDisliked(videoId: "v_hide"))
        #expect(filters.isHiddenOrDisliked(videoId: "v_dis"))
        #expect(!filters.isHiddenOrDisliked(videoId: "v_ok"))

        #expect(filters.isArtistBlocked("blocked artist"))
        #expect(filters.isArtistBlocked("Friendly Artist, Blocked Artist"))
        #expect(!filters.isArtistBlocked("Good Artist"))

        #expect(filters.shouldExclude(hidden))
        #expect(filters.shouldExclude(disliked))
        #expect(filters.shouldExclude(blockedSolo))
        #expect(filters.shouldExclude(blockedCollab))
        #expect(!filters.shouldExclude(ok))

        let kept = filters.filter([hidden, disliked, blockedSolo, blockedCollab, ok])
        #expect(kept.map(\.videoId) == ["v_ok"])

        // Unblock artist and restore track
        filters.remove(kind: .blockedArtist, key: "Blocked Artist")
        #expect(!filters.isArtistBlocked("Blocked Artist"))
        filters.remove(kind: .hiddenTrack, key: "v_hide")
        #expect(!filters.isHiddenOrDisliked(videoId: "v_hide"))
        #expect(filters.allRules().count == 1)

        filters.clearAll()
        #expect(filters.allRules().isEmpty)
    }

    @Test("Recommender excludes hidden tracks, disliked tracks, and blocked artists from radio and Discover")
    func recommenderHonorsContentFilters() async throws {
        let h = try Harness()
        let filters = ContentFilterStore(db: h.services.store.db, clock: h.clock)

        let seed = T("seed1", "Seed Song", "Seed Artist")
        let hidden = T("r1", "Hidden Song", "Cool Artist")
        let disliked = T("r2", "Disliked Song", "Cool Artist")
        let blocked = T("r3", "Blocked Track", "Bad Artist")
        let allowed = T("r4", "Great Track", "Great Artist")

        filters.hideTrack(hidden)
        filters.dislikeTrack(disliked)
        filters.blockArtist("Bad Artist")

        h.youtube.radio["seed1"] = [hidden, disliked, blocked, allowed]

        let recommender = Recommender(
            youtube: h.youtube,
            lastfm: h.services.lastfm,
            scrobble: h.services.scrobble,
            deferred: h.services.deferred,
            tracks: h.services.store.tracks,
            settings: h.kv,
            random: SeededRandom(seed: 1),
            libraries: h.services.hub,
            contentFilters: filters
        )

        let recs = try await recommender.forTrack(seed, limit: 10, exclude: [])
        #expect(recs.map(\.videoId) == ["r4"])

        // Also verify Discover shelves filter through Recommender
        try insertHistory(h.services.store.db, track: seed, playedAt: h.clock.unixNow())
        let catalog = MusicCatalog(
            youtube: h.youtube,
            tracks: h.services.store.tracks,
            settings: h.kv,
            recommender: recommender,
            history: h.services.history,
            hub: h.services.hub,
            audioCache: FakeAudioCache(),
            db: h.services.store.db,
            lastfm: h.services.lastfm,
            scrobble: h.services.scrobble,
            cache: h.services.store.responseCache,
            clock: h.clock
        )

        let shelves = try await catalog.discover()
        let discoverIds = shelves.flatMap { $0.items.compactMap(\.videoId) }
        #expect(discoverIds == ["r4"])
    }

    // MARK: - FollowedArtistsStore Tests

    @Test("FollowedArtistsStore follows, unfollows, auto-follows library artists, and tracks new releases")
    func followedArtistsAndReleases() async throws {
        let clock = ManualClock(date(year: 2026, month: 12, day: 18, hour: 12))
        let store = try DataStore(url: nil, clock: clock)
        let followed = FollowedArtistsStore(db: store.db, clock: clock)

        followed.follow(name: "Daft Punk", artistId: "UC_DAFT", thumbnail: "https://img/daft")
        #expect(followed.isFollowing(name: "daft punk"))
        #expect(followed.followedArtists().count == 1)

        // Seed history & liked for autoFollowLibraryArtists
        let t1 = Track(videoId: "h1", title: "Song A", artist: "Radiohead", thumbnail: "https://img/rh")
        let t2 = Track(videoId: "h2", title: "Song B", artist: "Radiohead", thumbnail: "https://img/rh")
        let t3 = Track(videoId: "h3", title: "Song C", artist: "Daft Punk")
        try insertHistory(store.db, track: t1, playedAt: clock.unixNow())
        try insertHistory(store.db, track: t2, playedAt: clock.unixNow())
        try insertHistory(store.db, track: t3, playedAt: clock.unixNow())

        let seeded = followed.autoFollowLibraryArtists(limit: 10)
        #expect(seeded == 1) // Only Radiohead is new; Daft Punk already followed
        #expect(followed.isFollowing(name: "Radiohead"))

        // Refresh releases with a fake MusicService
        let fakeMusic = FakeDiscoveryMusicService(
            artistIDs: ["Radiohead": "UC_RH"],
            pages: [
                "UC_DAFT": ArtistPage(
                    id: "UC_DAFT",
                    name: "Daft Punk",
                    thumbnail: "https://img/daft-new",
                    shelves: [
                        ArtistShelf(title: "Albums", items: [
                            HomeItem(kind: .album, title: "Random Access Memories", subtitle: "Album · 2026", thumbnail: "https://img/ram", browseId: "MPREb_ram")
                        ]),
                        ArtistShelf(title: "Singles & EPs", items: [
                            HomeItem(kind: .album, title: "Horizon", subtitle: "Single · 2026", thumbnail: "https://img/hor", browseId: "MPREb_hor")
                        ]),
                    ]
                ),
                "UC_RH": ArtistPage(
                    id: "UC_RH",
                    name: "Radiohead",
                    thumbnail: "https://img/rh-new",
                    shelves: [
                        ArtistShelf(title: "Albums", items: [
                            HomeItem(kind: .album, title: "In Rainbows", subtitle: "2007", thumbnail: "https://img/ir", browseId: "MPREb_ir")
                        ])
                    ]
                )
            ]
        )

        let discoveredFirst = await followed.refreshReleases(using: fakeMusic)
        #expect(discoveredFirst == 3)
        #expect(followed.unseenCount() == 3)

        let items = followed.releases(limit: 10)
        #expect(items.count == 3)
        let single = items.first(where: { $0.id == "MPREb_hor" })
        #expect(single?.kind == "single")
        #expect(single?.year == "2026")
        #expect(single?.seen == false)

        // Second refresh does not duplicate already-discovered releases
        let discoveredSecond = await followed.refreshReleases(using: fakeMusic)
        #expect(discoveredSecond == 0)

        // Mark single seen, then mark all seen
        followed.markSeen(id: "MPREb_hor")
        #expect(followed.unseenCount() == 2)
        followed.markAllSeen()
        #expect(followed.unseenCount() == 0)

        // Unfollow
        followed.unfollow(name: "Daft Punk")
        #expect(!followed.isFollowing(name: "Daft Punk"))
        #expect(followed.followedArtists().count == 1)
    }
}

// MARK: - Fake MusicService for FollowedArtistsStore tests

private final class FakeDiscoveryMusicService: MusicService, @unchecked Sendable {
    let artistIDs: [String: String]
    let pages: [String: ArtistPage]

    init(artistIDs: [String: String], pages: [String: ArtistPage]) {
        self.artistIDs = artistIDs
        self.pages = pages
    }

    func home(refresh: Bool) async throws -> HomeFeed { HomeFeed() }
    func homeMore(token: String) async throws -> HomeFeed { HomeFeed() }
    func discover() async throws -> [Shelf] { [] }
    func searchSongs(_ query: String, limit: Int) async throws -> [Track] { [] }
    func searchVideos(_ query: String, limit: Int) async throws -> [Track] { [] }
    func searchAll(_ query: String, filter: SearchFilter?) async throws -> SearchResults { .empty }
    func artist(id: String) async throws -> ArtistPage {
        guard let page = pages[id] else { throw YTPError.notFound("no artist \(id)") }
        return page
    }
    func artistLookup(name: String) async throws -> String? { artistIDs[name] }
    func browseGrid(id: String, params: String?) async throws -> GridPage { GridPage() }
    func radio(videoId: String) async throws -> [Track] { [] }
    func playlist(id: String) async throws -> [Track] { [] }
    func playlistInfo(id: String) async throws -> HeaderInfo { HeaderInfo() }
    func podcast(id: String) async throws -> TrackPage { TrackPage() }
    func podcastMore(id: String, token: String) async throws -> TrackPage { TrackPage() }
    func track(videoId: String) async throws -> Track { throw YTPError.notFound("not found") }
    func recommendations(for track: Track, limit: Int, exclude: Set<String>) async throws -> [Track] { [] }
}
