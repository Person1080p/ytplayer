import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct ScrobbleTests {
    func ev(_ kind: PlaybackEvent.Kind, _ pos: Double, id: String = "s1", track: Track) -> PlaybackEvent {
        PlaybackEvent(sessionId: id, track: track, event: kind, position: pos, duration: nil, source: .youtube)
    }

    func play(_ h: Harness, _ track: Track = T("dQw4w9WgXcQ", "Song", "Band", duration: 60), session: String = "s1") async {
        let r = h.services.reporter
        await r.handle(ev(.start, 0, id: session, track: track))
        for p in stride(from: 10.0, through: 40, by: 10) { await r.handle(ev(.progress, p, id: session, track: track)) }
        await r.drain()
    }

    func connectLB(_ h: Harness) { h.secrets.setSecret(SecretKey.listenbrainzToken, "tok") }
    func queued(_ h: Harness, _ target: String) -> Int { h.services.scrobble.queue.count(target: target) }
    func isLB(_ r: HTTPRequest) -> Bool { r.url.host == "api.listenbrainz.org" }
    func json(_ r: HTTPRequest) throws -> JSONValue { try JSONValue.parse(r.body ?? Data()) }

    @Test func listenBrainzPayloadMatchesDocumentedSchema() throws {
        let t = Track(videoId: "dQw4w9WgXcQ", title: "Never", artist: "Rick Astley", album: "Whenever", duration: 213)
        let body = ListenBrainzPayload.body(type: "single", listens: [ScrobbleListen(track: t, listenedAt: 1_700_000_000)], clientVersion: "1.2")
        let v = try JSONValue.parse(body)
        #expect(v["listen_type"]?.stringValue == "single")
        let l = try #require(v["payload"]?[0])
        #expect(l["listened_at"]?.intValue == 1_700_000_000)
        let m = try #require(l["track_metadata"])
        #expect(m["artist_name"]?.stringValue == "Rick Astley" && m["track_name"]?.stringValue == "Never" && m["release_name"]?.stringValue == "Whenever")
        let i = try #require(m["additional_info"])
        #expect(i["duration_ms"]?.intValue == 213_000)
        #expect(i["media_player"]?.stringValue == "YTP Music" && i["submission_client"]?.stringValue == "YTP Music")
        #expect(i["submission_client_version"]?.stringValue == "1.2" && i["music_service"]?.stringValue == "youtube.com")
        #expect(i["origin_url"]?.stringValue == "https://music.youtube.com/watch?v=dQw4w9WgXcQ" && i["youtube_id"]?.stringValue == "dQw4w9WgXcQ")
        #expect(i["duration"] == nil)        // only one of duration / duration_ms

        let now = try JSONValue.parse(ListenBrainzPayload.body(type: "playing_now", listens: [ScrobbleListen(track: t, listenedAt: 5)], clientVersion: "1"))
        #expect(now["listen_type"]?.stringValue == "playing_now" && now["payload"]?[0]?["listened_at"] == nil)

        let plex = Track(videoId: "plex_77", title: "P", artist: "A")
        let pm = try #require(try JSONValue.parse(ListenBrainzPayload.body(type: "single", listens: [ScrobbleListen(track: plex, listenedAt: 9)], clientVersion: "1"))["payload"]?[0]?["track_metadata"])
        #expect(pm["additional_info"]?["music_service_name"]?.stringValue == "Plex" && pm["additional_info"]?["origin_url"] == nil && pm["release_name"] == nil)
    }

    @Test func batchesGoOutAsImportAndSingleAsSingle() async throws {
        let h = try Harness()
        connectLB(h)
        h.http.handler = { _ in FakeHTTP.json("{\"status\":\"ok\"}") }
        let lb = h.services.scrobble.listenBrainz
        try await lb.scrobble([ScrobbleListen(track: T("a"), listenedAt: 100)])
        try await lb.scrobble((0..<3).map { ScrobbleListen(track: T("t\($0)"), listenedAt: 100 + $0) })
        let reqs = h.http.requests
        #expect(reqs.count == 2 && reqs.allSatisfy { $0.url.absoluteString == "https://api.listenbrainz.org/1/submit-listens" })
        #expect(reqs[0].headers["Authorization"] == "Token tok")
        #expect(try json(reqs[0])["listen_type"]?.stringValue == "single")
        let imp = try json(reqs[1])
        #expect(imp["listen_type"]?.stringValue == "import" && imp["payload"]?.arrayValue?.count == 3)
    }

    @Test func queueFlushesInBatchesAndEachTargetKeepsItsOwnQueue() async throws {
        let h = try Harness()
        h.connectLastfm(); connectLB(h)
        h.http.handler = { [self] r in isLB(r) ? HTTPResponse(status: 503) : FakeHTTP.json("{}") }
        await play(h)
        #expect(queued(h, "listenbrainz") == 1 && queued(h, "lastfm") == 0)        // LB failed, Last.fm unaffected
        #expect(try h.services.store.db.queryOne("SELECT scrobbled FROM history")?[0].int == 1)
        #expect(try h.services.store.db.queryOne("SELECT attempts FROM scrobble_queue")?[0].int == 1)
        // more plays while LB is down: queued, Last.fm keeps going
        await play(h, T("aaaaaaaaaaa", "Two", "Band", duration: 60), session: "s2")
        await play(h, T("bbbbbbbbbbb", "Three", "Band", duration: 60), session: "s3")
        #expect(queued(h, "listenbrainz") == 3 && queued(h, "lastfm") == 0)
        // LB recovers: the three go as ONE import request after the backoff
        h.http.handler = { _ in FakeHTTP.json("{}") }
        let before = h.http.requests.count
        await h.services.reporter.retryPending()
        #expect(h.http.requests.count == before)                                     // still backing off
        h.clock.advance(3600)
        await h.services.reporter.retryPending()
        let lbReqs = h.http.requests.dropFirst(before).filter(isLB)
        let sent = try lbReqs.first.map(json)
        #expect(lbReqs.count == 1 && sent?["payload"]?.arrayValue?.count == 3)
        #expect(queued(h, "listenbrainz") == 0)
    }

    @Test func rateLimitedResponsesBackOffForTheServersWindow() async throws {
        let h = try Harness()
        connectLB(h)
        h.http.handler = { _ in HTTPResponse(status: 429, headers: ["X-RateLimit-Reset-In": "120", "X-RateLimit-Remaining": "0"]) }
        await play(h)
        #expect(queued(h, "listenbrainz") == 1)
        let next = try #require(try h.services.store.db.queryOne("SELECT next_at FROM scrobble_queue")?[0].int)
        #expect(Int(next) == h.clock.unixNow() + 120)
        let n = h.http.requests.count
        h.http.handler = { _ in FakeHTTP.json("{}") }
        h.clock.advance(60)
        await h.services.reporter.retryPending()
        #expect(h.http.requests.count == n)              // not due
        h.clock.advance(61)
        await h.services.reporter.retryPending()
        #expect(h.http.requests.count == n + 1 && queued(h, "listenbrainz") == 0)
    }

    @Test func remainingZeroHeaderPausesFurtherCalls() async throws {
        let h = try Harness()
        connectLB(h)
        h.http.handler = { _ in HTTPResponse(status: 200, headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset-In": "10"], body: Data("{}".utf8)) }
        let lb = h.services.scrobble.listenBrainz
        try await lb.scrobble([ScrobbleListen(track: T("a"), listenedAt: 100)])
        await #expect(throws: ScrobbleError.self) { try await lb.scrobble([ScrobbleListen(track: T("a"), listenedAt: 100)]) }
        #expect(h.http.requests.count == 1)
        h.clock.advance(11)
        try await lb.scrobble([ScrobbleListen(track: T("a"), listenedAt: 100)])
        #expect(h.http.requests.count == 2)
    }

    @Test func rejectedBatchIsSplitSoOneBadListenDoesNotBlockTheRest() async throws {
        let h = try Harness()
        connectLB(h)
        h.http.handler = { _ in HTTPResponse(status: 503) }
        for (i, id) in ["aaaaaaaaaaa", "bbbbbbbbbbb", "ccccccccccc"].enumerated() {
            await play(h, T(id, id == "bbbbbbbbbbb" ? "BAD" : "ok", "Band", duration: 60), session: "s\(i)")
        }
        #expect(queued(h, "listenbrainz") == 3)
        h.http.handler = { r in
            let bad = String(decoding: r.body ?? Data(), as: UTF8.self).contains("\"BAD\"")
            return bad ? HTTPResponse(status: 400, body: Data("{\"code\":400,\"error\":\"nope\"}".utf8)) : FakeHTTP.json("{}")
        }
        h.clock.advance(3600)
        await h.services.reporter.retryPending()
        #expect(queued(h, "listenbrainz") == 0)
        let st = try h.services.store.db.query("SELECT video_id, scrobbled FROM history ORDER BY id")
        #expect(st.map { $0[1].int } == [1, 2, 1])
    }

    @Test func validateTokenParsing() async throws {
        let h = try Harness()
        let lb = h.services.scrobble.listenBrainz
        h.http.handler = { r in
            #expect(r.url.absoluteString == "https://api.listenbrainz.org/1/validate-token" && r.headers["Authorization"] == "Token good")
            return FakeHTTP.json("{\"code\":200,\"message\":\"Token valid.\",\"valid\":true,\"user_name\":\"mb_user\"}")
        }
        #expect(try await lb.connect(token: " good ") == "mb_user")
        #expect(lb.isConnected && lb.username == "mb_user")
        h.http.handler = { _ in FakeHTTP.json("{\"code\":200,\"message\":\"Token invalid.\",\"valid\":false}") }
        await #expect(throws: YTPError.self) { try await lb.connect(token: "bad") }
        #expect(!lb.isConnected && lb.token == nil)         // an invalid token is not kept
    }

    @Test func customServerUsesItsOwnBaseURLAndToken() async throws {
        let h = try Harness()
        let c = h.services.scrobble.custom
        #expect(!c.isConnected)
        h.kv.set(SettingsKey.customScrobbleURL, "https://maloja.example.com/apis/listenbrainz/1/submit-listens/")
        h.http.handler = { _ in FakeHTTP.json("{\"valid\":true}") }
        #expect(try await c.connect(token: "secret") == "")
        #expect(h.http.requests.last?.url.absoluteString == "https://maloja.example.com/apis/listenbrainz/1/validate-token")
        try await c.scrobble([ScrobbleListen(track: T("a"), listenedAt: 100)])
        #expect(h.http.requests.last?.url.absoluteString == "https://maloja.example.com/apis/listenbrainz/1/submit-listens")
        #expect(ListenBrainzTarget.normalizeBase("ftp://x") == nil && ListenBrainzTarget.normalizeBase("not a url") == nil)
    }

    @Test func libreFmReusesLastFmSigningAndNeverStoresThePassword() async throws {
        let h = try Harness()
        let fm = h.services.scrobble.libreFm
        h.http.handler = { _ in FakeHTTP.json("{\"session\":{\"name\":\"fmuser\",\"key\":\"SK1\",\"subscriber\":0}}") }
        #expect(try await fm.connect(username: "fmuser", password: "hunter2") == "fmuser")
        let req = try #require(h.http.requests.last)
        #expect(req.url.absoluteString == "https://libre.fm/2.0/" && req.method == .post)
        var fields: [String: String] = [:]
        for pair in String(decoding: req.body ?? Data(), as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            fields[kv[0]] = kv.count > 1 ? (kv[1].removingPercentEncoding ?? kv[1]) : ""
        }
        #expect(fields["method"] == "auth.getMobileSession" && fields["username"] == "fmuser" && fields["format"] == "json")
        var unsigned = fields; unsigned["api_sig"] = nil
        #expect(fields["api_sig"] == LastFmSigner.signature(unsigned, secret: LibreFmTarget.apiSecret))
        #expect(h.secrets.secret(SecretKey.librefmSessionKey) == "SK1" && fm.username == "fmuser")
        #expect(!h.secrets.secret(SecretKey.librefmSessionKey)!.contains("hunter2"))
        // scrobble: indexed batch fields + sk, signed
        try await fm.scrobble([ScrobbleListen(track: T("a", "One", "A"), listenedAt: 5), ScrobbleListen(track: T("b", "Two", "B"), listenedAt: 6)])
        let body = String(decoding: h.http.requests.last?.body ?? Data(), as: UTF8.self)
        #expect(body.contains("track.scrobble") && body.contains("artist%5B1%5D=B") && body.contains("timestamp%5B0%5D=5") && body.contains("sk=SK1") && body.contains("api_sig="))
        // XML answers parse too
        let xml = Data("<lfm status=\"ok\"><session><name>x</name><key>K</key></session></lfm>".utf8)
        let r = try LibreFmTarget.parse(xml, method: "m")
        #expect(r.session == "K" && r.name == "x")
        #expect(throws: ScrobbleError.self) { try LibreFmTarget.parse(Data("<lfm status=\"failed\"><error code=\"4\">Bad</error></lfm>".utf8), method: "m") }
    }

    @Test func fanOutReachesEveryEnabledTargetAndRespectsToggles() async throws {
        let h = try Harness()
        h.connectLastfm(); connectLB(h)
        h.http.handler = { _ in FakeHTTP.json("{}") }
        await play(h)
        let hosts = Set(h.http.requests.compactMap { $0.url.host })
        #expect(hosts == ["ws.audioscrobbler.com", "api.listenbrainz.org"])
        let nowPlaying = h.http.requests.filter { String(decoding: $0.body ?? Data(), as: UTF8.self).contains("playing_now") || String(decoding: $0.body ?? Data(), as: UTF8.self).contains("updateNowPlaying") }
        #expect(nowPlaying.count == 2)
        #expect(h.services.scrobble.summary() == "Last.fm, ListenBrainz")

        // one target switched off
        h.services.scrobble.setEnabled("listenbrainz", false)
        let n = h.http.requests.count
        await play(h, T("aaaaaaaaaaa", "Two", "Band", duration: 60), session: "s2")
        #expect(h.http.requests.dropFirst(n).allSatisfy { !isLB($0) } && h.http.requests.count > n)
        #expect(h.services.scrobble.summary() == "Last.fm")

        // global toggle off: nothing at all
        var p = h.services.settings.prefs(); p.scrobble = false; _ = try h.services.settings.update(p)
        let m = h.http.requests.count
        await play(h, T("bbbbbbbbbbb", "Three", "Band", duration: 60), session: "s3")
        #expect(h.http.requests.count == m)
        #expect(try h.services.store.db.queryOne("SELECT scrobbled FROM history ORDER BY id DESC LIMIT 1")?[0].int == 2)
        #expect(queued(h, "lastfm") + queued(h, "listenbrainz") == 0)
    }

    @Test func freshStartScrobblesNowhereAndRetriesNothing() async throws {
        let h = try Harness()
        h.connectLastfm(); connectLB(h)
        h.http.handler = { _ in HTTPResponse(status: 503) }
        await play(h)                                          // queued for both while the profile is main
        #expect(queued(h, "lastfm") == 1 && queued(h, "listenbrainz") == 1)
        _ = try await h.services.profiles.setActive(.fresh)
        h.http.handler = { _ in FakeHTTP.json("{}") }
        let n = h.http.requests.count
        await play(h, T("aaaaaaaaaaa", "Two", "Band", duration: 60), session: "s2")
        h.clock.advance(7200)
        await h.services.reporter.retryPending()
        #expect(h.http.requests.count == n)                     // no now-playing, no scrobble, no retry
        #expect(queued(h, "lastfm") == 1 && queued(h, "listenbrainz") == 1)
    }

    @Test func queueEntriesExpireAfterThirteenDays() async throws {
        let h = try Harness()
        connectLB(h)
        h.http.handler = { _ in HTTPResponse(status: 503) }
        await play(h)
        #expect(queued(h, "listenbrainz") == 1)
        h.http.handler = { _ in FakeHTTP.json("{}") }
        h.clock.advance(14 * 86400)
        let n = h.http.requests.count
        await h.services.reporter.retryPending()
        #expect(queued(h, "listenbrainz") == 0 && h.http.requests.count == n)
    }

    @Test func syncedPlaysAreNeverScrobbled() async throws {
        // Plays arriving through server sync are history rows written by the importer with scrobbled=2; nothing queues them.
        let h = try Harness()
        h.connectLastfm(); connectLB(h)
        h.http.handler = { _ in FakeHTTP.json("{}") }
        h.services.store.tracks.upsert([T("syncedsynced", "S", "A")])
        try h.services.store.db.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES('syncedsynced',?1,'youtube',2,2,'main')", [h.clock.unixNow() - 100])
        await h.services.reporter.retryPending()
        #expect(h.http.requests.isEmpty && queued(h, "lastfm") == 0 && queued(h, "listenbrainz") == 0)
    }

    @Test func secretKeysAreBackedUpOptIn() {
        for k in [SecretKey.listenbrainzToken, SecretKey.librefmSessionKey, SecretKey.customScrobbleToken] { #expect(SecretKey.all.contains(k)) }
        // Secret/credential/state keys never sync via the plain settings allowlist; only per-target preference toggles do.
        for k in [SecretKey.listenbrainzToken, SecretKey.librefmSessionKey, SecretKey.customScrobbleToken,
                  SettingsKey.listenbrainzUsername, SettingsKey.librefmUsername, SettingsKey.customScrobbleURL,
                  SettingsKey.customScrobbleUsername, SettingsKey.scrobbleSyncLastRun("listenbrainz")] {
            #expect(!SettingsKey.syncedSettingsKeys.contains(k))
        }
        #expect(SettingsKey.syncedSettingsKeys.contains(SettingsKey.scrobbleTargetEnabled("listenbrainz")))
    }

    @Test func perServiceTogglesControlLovesSyncPlaylistsAndRecommendations() throws {
        let h = try Harness()
        h.connectLastfm()
        connectLB(h); h.kv.set(SettingsKey.listenbrainzUsername, "lbuser")
        h.secrets.setSecret(SecretKey.librefmSessionKey, "lfsk"); h.kv.set(SettingsKey.librefmUsername, "libreuser")

        let hub = h.services.scrobble
        #expect(hub.loveTargets.map(\.id) == ["lastfm", "listenbrainz", "librefm"])
        #expect(hub.playlistTargets.map(\.id) == ["lastfm", "listenbrainz", "librefm"])
        #expect(hub.recommendationTargets.map(\.id) == ["lastfm", "listenbrainz", "librefm"])

        hub.setLoveEnabled(ScrobbleTargetID.listenbrainz, false)
        hub.setPlaylistsEnabled(ScrobbleTargetID.librefm, false)
        hub.setRecommendationsEnabled(ScrobbleTargetID.lastfm, false)
        hub.setSyncMode(ScrobbleTargetID.listenbrainz, .both)
        hub.setSyncMode(ScrobbleTargetID.lastfm, .pull)

        #expect(hub.loveTargets.map(\.id) == ["lastfm", "librefm"])
        #expect(hub.playlistTargets.map(\.id) == ["lastfm", "listenbrainz"])
        #expect(hub.recommendationTargets.map(\.id) == ["listenbrainz", "librefm"])
        #expect(hub.listenBrainz.syncMode(h.kv) == .both)
        // Last.fm toggles stay mapped to the existing synced prefs keys.
        #expect(h.services.settings.prefs().lastfmSync == .pull)
        hub.setLoveEnabled(ScrobbleTargetID.lastfm, false)
        #expect(h.services.settings.prefs().loveOnLastfm == false)
    }

    @Test func heartLovesAcrossListenBrainzAndLibreFmRespectingToggles() async throws {
        let h = try Harness()
        connectLB(h); h.kv.set(SettingsKey.listenbrainzUsername, "lbuser")
        h.secrets.setSecret(SecretKey.librefmSessionKey, "lfsk"); h.kv.set(SettingsKey.librefmUsername, "libreuser")

        h.http.handler = { req in
            if req.url.path.contains("/1/metadata/lookup") {
                return FakeHTTP.json(#"{"recording_mbid":"11111111-2222-3333-4444-555555555555"}"#)
            }
            if req.url.path.contains("/1/feedback/recording-feedback") {
                return FakeHTTP.json(#"{"status":"ok"}"#)
            }
            if req.url.host == "libre.fm" {
                return FakeHTTP.json(#"{}"#)
            }
            return FakeHTTP.json("{}")
        }

        let track = T("dQw4w9WgXcQ", "Oblivion", "Grimes", duration: 251)
        _ = try await h.services.library.setLiked(track, liked: true)

        let lbFeedback = h.http.requests.filter { $0.url.path.contains("/1/feedback/recording-feedback") }
        let libreLove = h.http.requests.filter { $0.url.host == "libre.fm" && String(decoding: $0.body ?? Data(), as: UTF8.self).contains("method=track.love") }
        #expect(lbFeedback.count == 1)
        #expect(try json(lbFeedback[0])["score"]?.intValue == 1)
        #expect(try json(lbFeedback[0])["recording_mbid"]?.stringValue == "11111111-2222-3333-4444-555555555555")
        #expect(libreLove.count == 1)

        // Turning ListenBrainz love toggle off skips ListenBrainz on unlove while still unloving Libre.fm.
        let beforeUnlove = h.http.requests.count
        h.services.scrobble.setLoveEnabled(ScrobbleTargetID.listenbrainz, false)
        _ = try await h.services.library.setLiked(track, liked: false)
        let afterUnlove = Array(h.http.requests.dropFirst(beforeUnlove))
        #expect(afterUnlove.filter { $0.url.path.contains("/1/feedback/recording-feedback") }.isEmpty)
        #expect(afterUnlove.filter { $0.url.host == "libre.fm" && String(decoding: $0.body ?? Data(), as: UTF8.self).contains("method=track.unlove") }.count == 1)
    }

    @Test func listenBrainzLovesImportAndTwoWaySyncAndDailySync() async throws {
        let h = try Harness()
        connectLB(h); h.kv.set(SettingsKey.listenbrainzUsername, "alice")
        h.youtube.songs["Grimes Oblivion"] = [T("vid11111111", "Oblivion", "Grimes", duration: 251)]

        h.http.handler = { req in
            if req.url.path.contains("/get-feedback") {
                return FakeHTTP.json(#"""
                {"count":1,"total_count":1,"offset":0,"feedback":[
                  {"recording_mbid":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","score":1,
                   "track_metadata":{"artist_name":"Grimes","track_name":"Oblivion","release_name":"Visions","additional_info":{"duration_ms":251000}}}
                ]}
                """#)
            }
            if req.url.path.contains("/1/metadata/lookup") {
                return FakeHTTP.json(#"{"recording_mbid":"99999999-8888-7777-6666-555555555555"}"#)
            }
            if req.url.path.contains("/1/feedback/recording-feedback") {
                return FakeHTTP.json(#"{"status":"ok"}"#)
            }
            return FakeHTTP.json("{}")
        }

        // One-way import of ListenBrainz loved tracks into Library.
        _ = try await h.services.imports.importScrobbleLoves(targetId: ScrobbleTargetID.listenbrainz)
        await h.services.imports.waitForJobs()
        let imported = try await h.services.library.liked(LikedFilter(provider: ImportProvider.listenbrainz))
        #expect(imported.count == 1)
        #expect(imported[0].title == "Oblivion" && imported[0].artist == "Grimes")

        // Add another local song, then run two-way sync: local song should be loved on ListenBrainz and recorded in scrobble_sync.
        h.services.scrobble.setLoveEnabled(ScrobbleTargetID.listenbrainz, false)
        _ = try await h.services.library.setLiked(T("vid22222222", "Genesis", "Grimes"), liked: true)
        _ = try await h.services.imports.syncScrobbleLoves(targetId: ScrobbleTargetID.listenbrainz)
        await h.services.imports.waitForJobs()
        let lovedPosts = h.http.requests.filter { $0.url.path.contains("/1/feedback/recording-feedback") }
        #expect(lovedPosts.count == 1)
        let syncRows = try h.services.store.db.query("SELECT key, remote_seen FROM scrobble_sync WHERE target='listenbrainz'")
        #expect(syncRows.count == 2)

        // Daily sync runs for ListenBrainz once 24 h have elapsed.
        h.services.scrobble.setSyncMode(ScrobbleTargetID.listenbrainz, .pull)
        h.clock.advance(86401)
        let started = await h.services.imports.runDailyScrobbleSyncsIfDue()
        await h.services.imports.waitForJobs()
        #expect(started.count == 1)
    }

    @Test func libreFmParsesXmlAndJsonAndImportsTopTracks() async throws {
        let xml = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <lfm status="ok"><lovedtracks user="bob" totalPages="1">
          <track><name>Dreams &amp; Echoes</name><artist><name>Daft Punk</name></artist></track>
        </lovedtracks></lfm>
        """.utf8)
        let (refs, pages) = LibreFmTarget.parseTrackPage(xml, container: "lovedtracks")
        #expect(pages == 1 && refs.count == 1)
        #expect(refs[0].artist == "Daft Punk" && refs[0].title == "Dreams & Echoes")

        let h = try Harness()
        h.secrets.setSecret(SecretKey.librefmSessionKey, "lfsk"); h.kv.set(SettingsKey.librefmUsername, "bob")
        h.youtube.songs["Daft Punk Around the World"] = [T("vid33333333", "Around the World", "Daft Punk", duration: 429)]
        h.http.handler = { req in
            if req.url.absoluteString.contains("user.getTopTracks") {
                return FakeHTTP.json(#"{"toptracks":{"track":[{"name":"Around the World","artist":{"name":"Daft Punk"}}],"@attr":{"totalPages":"1"}}}"#)
            }
            return FakeHTTP.json("{}")
        }
        _ = try await h.services.imports.importScrobbleTracks(targetId: ScrobbleTargetID.librefm, recent: false)
        await h.services.imports.waitForJobs()
        let entries = try await h.services.library.liked(LikedFilter(provider: ImportProvider.librefm))
        #expect(entries.count == 1 && entries[0].title == "Around the World")
    }

    @Test func listenBrainzPlaylistsBrowseImportSyncAndSaveLocally() async throws {
        let mbid = "12345678-1234-1234-1234-123456789abc"
        #expect(ListenBrainzTarget.playlistMBID(from: "https://listenbrainz.org/playlist/\(mbid)") == mbid)
        #expect(ListenBrainzTarget.playlistMBID(from: mbid.uppercased()) == mbid)
        #expect(ListenBrainzTarget.playlistMBID(from: "not-a-uuid") == nil)

        let h = try Harness()
        connectLB(h); h.kv.set(SettingsKey.listenbrainzUsername, "alice")
        final class Counter: @unchecked Sendable { var value = 1 }
        let trackCount = Counter()
        h.http.handler = { req in
            if req.url.path.contains("/playlists/createdfor") {
                return FakeHTTP.json(#"""
                {"playlists":[{"playlist":{"identifier":"https://listenbrainz.org/playlist/\#(mbid)","title":"Weekly Exploration","creator":"listenbrainz"}}]}
                """#)
            }
            if req.url.path.hasSuffix("/playlists") {
                return FakeHTTP.json(#"{"playlists":[]}"#)
            }
            if req.url.path.contains("/1/playlist/\(mbid)") {
                let extra = trackCount.value > 1 ? #",{"title":"Genesis","creator":"Grimes","album":"Visions","duration":255000}"# : ""
                return FakeHTTP.json(#"""
                {"playlist":{"identifier":"https://listenbrainz.org/playlist/\#(mbid)","title":"Weekly Exploration","creator":"listenbrainz",
                 "track":[{"title":"Oblivion","creator":"Grimes","album":"Visions","duration":251000,
                  "extension":{"https://musicbrainz.org/doc/jspf#track":{"additional_metadata":{"caa_release_mbid":"rel-1","caa_id":42}}}} \#(extra)]}}
                """#)
            }
            return FakeHTTP.json("{}")
        }

        let listed = try await h.services.playlists.browseScrobblePlaylists(serviceId: ScrobbleTargetID.listenbrainz)
        #expect(listed.contains { $0.id == mbid && $0.isCreatedForYou })
        #expect(listed.contains { $0.id == "virtual:loved" })

        let imported = try await h.services.playlists.importListenBrainzPlaylistURL("https://listenbrainz.org/playlist/\(mbid)", serviceId: ScrobbleTargetID.listenbrainz)
        #expect(imported.name == "Weekly Exploration" && imported.tracks.count == 1)
        #expect(imported.thumbnail == "https://coverartarchive.org/release/rel-1/42-500.jpg")
        #expect(try await h.services.playlists.scrobblePlaylists().count == 1)

        // Sync now picks up newly added track.
        trackCount.value = 2
        let refreshed = try await h.services.playlists.scrobblePlaylist(id: imported.id, refresh: true)
        #expect(refreshed.tracks.count == 2)

        // Save as editable local playlist & remove remote copy.
        let local = try await h.services.playlists.saveScrobblePlaylistLocally(id: imported.id)
        #expect(local.name == "Weekly Exploration" && local.tracks.count == 2)
        try await h.services.playlists.removeScrobblePlaylist(id: imported.id)
        #expect(try await h.services.playlists.scrobblePlaylists().isEmpty)
    }

    @Test func discoverShowsListenBrainzPicksWhenEnabledAndHidesWhenToggledOff() async throws {
        let h = try Harness()
        connectLB(h); h.kv.set(SettingsKey.listenbrainzUsername, "alice")
        h.youtube.songs["Grimes Oblivion"] = [T("vid99999999", "Oblivion", "Grimes", duration: 251)]
        let mbid = "12345678-1234-1234-1234-123456789abc"
        h.http.handler = { req in
            if req.url.path.contains("/playlists/createdfor") {
                return FakeHTTP.json(#"{"playlists":[{"playlist":{"identifier":"https://listenbrainz.org/playlist/\#(mbid)","title":"Weekly Exploration","creator":"listenbrainz"}}]}"#)
            }
            if req.url.path.contains("/1/playlist/\(mbid)") {
                return FakeHTTP.json(#"{"playlist":{"title":"Weekly Exploration","creator":"listenbrainz","track":[{"title":"Oblivion","creator":"Grimes"}]}}"#)
            }
            return FakeHTTP.json("{}")
        }

        let shelvesOn = try await h.services.music.discover()
        #expect(shelvesOn.contains { $0.title == "ListenBrainz picks for you" })

        h.services.scrobble.setRecommendationsEnabled(ScrobbleTargetID.listenbrainz, false)
        let shelvesOff = try await h.services.music.discover()
        #expect(!shelvesOff.contains { $0.title == "ListenBrainz picks for you" })
    }
}
