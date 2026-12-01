import Foundation
import Testing
import YTPCore
@testable import YTPYouTube

@Suite struct ResponseCacheTests {
    struct Boom: Error {}

    @Test func freshStaleRefreshFallback() async throws {
        let store = MemoryCache()
        let clock = ManualClock()
        let cache = ResponseCache(store: store, clock: clock)
        let calls = LockedBox(0)
        let fetch: @Sendable () async throws -> [String] = { calls.value += 1; return ["v\(calls.value)"] }

        #expect(try await cache.cached("k", ttl: 60, refresh: false, fetch) == ["v1"])
        #expect(try await cache.cached("k", ttl: 60, refresh: false, fetch) == ["v1"]) // fresh hit
        #expect(calls.value == 1)
        #expect(try await cache.cached("k", ttl: 60, refresh: true, fetch) == ["v2"]) // refresh bypasses
        clock.advance(61)
        #expect(try await cache.cached("k", ttl: 60, refresh: false, fetch) == ["v3"]) // stale → refetch
        clock.advance(61)
        let failing: @Sendable () async throws -> [String] = { throw Boom() }
        #expect(try await cache.cached("k", ttl: 60, refresh: false, failing) == ["v3"]) // stale on error
        await #expect(throws: YTPError.self) { try await cache.cached("other", ttl: 60, refresh: false, failing) }
        // A refresh that fails also falls back to the (fresh) entry.
        _ = try await cache.cached("k", ttl: 60, refresh: false, fetch)
        #expect(try await cache.cached("k", ttl: 60, refresh: true, failing) == ["v4"])
        #expect(store.entry("k")?.expiresAt == clock.unixNow() + 60)
    }

    @Test func inFlightDedupe() async throws {
        let store = MemoryCache()
        let cache = ResponseCache(store: store, clock: ManualClock())
        let calls = LockedBox(0)
        let fetch: @Sendable () async throws -> Int = {
            calls.value += 1
            try await Task.sleep(nanoseconds: 50_000_000)
            return 42
        }
        async let a = cache.cached("k", ttl: 60, refresh: false, fetch)
        async let b = cache.cached("k", ttl: 60, refresh: true, fetch) // waited → refresh downgraded
        let (x, y) = try await (a, b)
        #expect(x == 42 && y == 42)
        #expect(calls.value == 1)
    }
}

@Suite struct MusicClientTests {
    @Test func watchBodies() throws {
        let radio = try YouTubeMusicClient.watchBody(videoId: "abcdefghijk", playlistId: nil)
        #expect(radio["playlistId"] == "RDAMVMabcdefghijk")
        #expect(radio.at("watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig", "musicVideoType") == "MUSIC_VIDEO_TYPE_ATV")
        #expect(radio["tunerSettingValue"] == "AUTOMIX_SETTING_NORMAL")
        let both = try YouTubeMusicClient.watchBody(videoId: "v", playlistId: "PL1")
        #expect(both["playlistId"] == "PL1" && both["watchEndpointMusicSupportedConfigs"] == nil)
        #expect(throws: YTPError.self) { try YouTubeMusicClient.watchBody(videoId: nil, playlistId: nil) }
    }

    @Test func homeIsOnePageAndPagesLazily() async throws {
        let env = Env()
        let home = try fixture("home.json")
        let more = try fixture("home_more.json")
        let t = RecordingTransport { r, _ in json(bodyJSON(r)["continuation"] == nil ? home : more) }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock)
        let feed = try await api.home(refresh: false)
        #expect(t.count == 1) // no page-2 prefetch
        #expect(feed.shelves.count == InnerTubeParsers.parseShelves(home).count)
        let token = try #require(feed.continuation)
        #expect(token.hasPrefix("VISITOR_REDACTED|"))
        _ = try await api.home(refresh: false)
        #expect(t.count == 1)
        #expect(env.cache.entry("yt:main:0:home-page:") != nil)
        // Scrolling to the end: the continuation carries the first page's visitor (body + header), and is cached.
        let page2 = try await api.homeMore(token: token)
        #expect(t.count == 2)
        #expect(bodyJSON(t.requests[1]).at("context", "client", "visitorData") == "VISITOR_REDACTED")
        #expect(t.requests[1].headers["x-goog-visitor-id"] == "VISITOR_REDACTED")
        #expect(page2.shelves.count == InnerTubeParsers.parseShelves(more).count)
        _ = try await api.homeMore(token: token)
        #expect(t.count == 2)
        // Expired: shown stale at once, one background request refreshes it.
        env.clock.advance(31 * 60)
        _ = try await api.home(refresh: false)
        await api.responses.drain()
        #expect(t.count == 3)
        #expect(env.cache.entry("yt:main:0:home-page:")!.expiresAt > env.clock.unixNow())
    }

    @Test func playlistPagingAndHeaderFill() async throws {
        let env = Env()
        let p1 = try fixture("playlist_paged.json")
        let p2 = try fixture("playlist_paged_more.json")
        let t = RecordingTransport { r, _ in
            let b = bodyJSON(r)
            if b["browseId"] != nil { return json(p1) }
            return json(p2)
        }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock)
        let tracks = try await api.playlistTracks(id: "PLQCXKl33aBijHlP4kjmQNP1TTeBlnKPoc", limit: 150)
        #expect(tracks.count == 150)
        #expect(bodyJSON(t.requests[0])["browseId"] == "VLPLQCXKl33aBijHlP4kjmQNP1TTeBlnKPoc")
        #expect(t.count == 2)
        #expect(env.cache.entry("yt:main:0:playlist:PLQCXKl33aBijHlP4kjmQNP1TTeBlnKPoc:150") != nil)

        // Album: rows inherit the header's artist and album title.
        let album = try fixture("album.json")
        let t2 = RecordingTransport { _, _ in json(album) }
        let api2 = YouTubeMusicClient(client: env.client(t2), cache: MemoryCache(), settings: env.settings, clock: env.clock)
        let a = try await api2.playlistTracks(id: "MPREb_7ltM34kr0mH", limit: 500)
        #expect(!a.isEmpty)
        #expect(a.allSatisfy { !$0.artist.isEmpty && $0.album == InnerTubeParsers.headerInfo(album).title })
        #expect(bodyJSON(t2.requests[0])["browseId"] == "MPREb_7ltM34kr0mH")
    }

    @Test func radioViaRDAndSearchKeys() async throws {
        let env = Env()
        let radio = try fixture("next_radio.json")
        let t = RecordingTransport { r, _ in r.url.path.hasSuffix("/next") ? json(radio) : json(try! fixture("search_songs.json")) }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock)
        let tracks = try await api.playlistTracks(id: "RDAMVMFGBhQbmPwH8", limit: 20)
        #expect(tracks.count == 20)
        #expect(bodyJSON(t.requests[0])["playlistId"] == "RDAMVMFGBhQbmPwH8")
        let songs = try await api.searchSongs("  Daft Punk One More Time ", limit: 5)
        #expect(songs.count == 5)
        #expect(env.cache.entry("yt:main:0:search:5:daft punk one more time") != nil)
        #expect(bodyJSON(t.requests.last!)["params"] == "EgWKAQIIAWoKEAkQBRAKEAMQBA==")
    }

    @Test func artistIdForName() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json(try! fixture("search_artists.json")) }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock)
        let id = try await api.artistID(forName: "daft punk")
        #expect(id == "UCRr1xG_2WIDs18a6cIiCxeA")
        #expect(bodyJSON(t.requests[0])["params"] == "EgWKAQIgAWoSEAUQCRAKEAMQEBAEEBUQDhAR")
        #expect(NameNormalizer.normalize("Daft Punk - Topic") == "daft punk")
        #expect(NameNormalizer.normalize("Blinding Lights (Official Video)") == "blinding lights")
        #expect(NameNormalizer.normalize("Rock & Roll") == "rock and roll")
    }

    @Test func songInfoFallsBackToNext() async throws {
        let env = Env()
        let t = RecordingTransport { r, _ in
            if r.url.path.hasSuffix("/player") { return json(["playabilityStatus": ["status": "ERROR"]]) }
            if r.url.host == "music.youtube.com" && r.method == .get { return HTTPResponse(status: 500) }
            return json(["contents": [["playlistPanelVideoRenderer": ["videoId": "abcdefghijk", "title": ["runs": [["text": "T"]]]]]]])
        }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock)
        let s = try await api.songInfo(videoId: "abcdefghijk")
        #expect(s.title == "T")
        #expect(env.cache.entry("yt:song:abcdefghijk") != nil)
    }

    @Test func signedInOnlyCalls() async throws {
        let env = Env()
        let t = RecordingTransport { _, _ in json([:]) }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock)
        await #expect(throws: YTPError.self) { try await api.likedSongs(limit: 10) }
        await #expect(throws: YTPError.self) { try await api.addToHistory(videoId: "abcdefghijk") }
        #expect(t.count == 0)
    }

    @Test func historyPing() async throws {
        let env = Env()
        env.secrets.setSecret(SecretKey.ytmusicCookie, "SAPISID=FAKESAPISID")
        let t = RecordingTransport { r, _ in
            if r.url.path.hasSuffix("/player") {
                return json(["playbackTracking": ["videostatsPlaybackUrl": ["baseUrl": "https://s.youtube.com/api/stats/playback?docid=x"]]])
            }
            if r.url.host == "music.youtube.com" { return HTTPResponse(status: 404) } // sts fetch fails → 0
            return HTTPResponse(status: 204)
        }
        let api = YouTubeMusicClient(client: env.client(t), cache: env.cache, settings: env.settings, clock: env.clock,
                                     random: SeededRandom(seed: 3))
        try await api.addToHistory(videoId: "abcdefghijk")
        let ping = try #require(t.requests.last)
        let q = URLComponents(url: ping.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(q.first { $0.name == "ver" }?.value == "2")
        #expect(q.first { $0.name == "c" }?.value == "WEB_REMIX")
        #expect(q.first { $0.name == "cpn" }?.value?.count == 16)
        // Computed when the governor granted the slot (the clock moved on while the earlier calls were spaced).
        #expect(ping.headers["authorization"]?.hasPrefix("SAPISIDHASH \(env.clock.unixNow())_") == true)
        #expect(ping.headers["cookie"] == "SAPISID=FAKESAPISID")
    }
}
