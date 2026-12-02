import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite struct SettingsTests {
    @Test func defaultsAndLegacyKeys() throws {
        let h = try Harness()
        let p = h.services.settings.prefs()
        #expect(p == Prefs(sources: SourcePref.defaults, scrobble: true, reportYoutube: true, loveOnLastfm: true, lastfmSync: .off, logYoutube: false,
                           importPace: .slow, audioCacheHours: 3, deezer: false))
        h.kv.set("prefs.lastfm_sync_loves", "1")
        #expect(h.services.settings.prefs().lastfmSync == .pull)
        h.kv.set(SettingsKey.lastfmSyncMode, "both")
        #expect(h.services.settings.prefs().lastfmSync == .both)
        h.kv.set(SettingsKey.deezerUserId, "123")
        #expect(h.services.settings.prefs().deezer == true)
        #expect(h.services.settings.deezerUserId() == "123")
    }

    @Test func preferPlexMigration() {
        func ids(_ l: [SourcePref]) -> [String] { l.map { "\($0.id.rawValue):\($0.on)" } }
        #expect(ids(SourceList.parse(stored: nil, preferPlex: nil)) == ["plex:true", "jellyfin:true", "local:true", "youtube:true"])
        #expect(ids(SourceList.parse(stored: nil, preferPlex: "0")) == ["youtube:true", "plex:true", "jellyfin:true", "local:true"])
        let stored = #"[{"id":"local","on":true},{"id":"youtube","on":false},{"id":"plex","on":true},{"id":"jellyfin","on":false}]"#
        #expect(ids(SourceList.parse(stored: stored, preferPlex: "0")) == ["local:true", "youtube:false", "plex:true", "jellyfin:false"])
    }

    @Test func storedListsAreCompleted() {
        func ids(_ l: [SourcePref]) -> [String] { l.map { "\($0.id.rawValue):\($0.on)" } }
        let stored = #"[{"id":"youtube","on":false},{"id":"tidal","on":true},{"id":"youtube","on":true},{"id":"local","on":true}]"#
        #expect(ids(SourceList.parse(stored: stored, preferPlex: nil)) == ["youtube:false", "local:true", "plex:true", "jellyfin:true"])
        #expect(ids(SourceList.parse(stored: "not json", preferPlex: nil)) == ids(SourceList.parse(stored: nil, preferPlex: nil)))
    }

    @Test func validationMessages() throws {
        let h = try Harness()
        var p = h.services.settings.prefs()
        p.audioCacheHours = 721
        #expect(throws: YTPError.badRequest("audioCacheHours must be 0 to 720, or -1 to keep copies forever")) { _ = try h.services.settings.update(p) }
        p.audioCacheHours = -1
        #expect((try h.services.settings.update(p)).audioCacheHours == -1)
        p.sources = [SourcePref(id: .youtube), SourcePref(id: .youtube), SourcePref(id: .local), SourcePref(id: .plex)]
        #expect(throws: YTPError.badRequest("sources lists youtube twice")) { _ = try h.services.settings.update(p) }
        p.sources = [SourcePref(id: .youtube), SourcePref(id: .local), SourcePref(id: .plex)]
        #expect(throws: YTPError.badRequest("sources must list every source (jellyfin is missing)")) { _ = try h.services.settings.update(p) }
    }

    @Test func roundTripAndPublish() throws {
        let h = try Harness()
        var p = h.services.settings.prefs()
        p.importPace = .verySlow; p.scrobble = false; p.lastfmSync = .pull; p.deezer = true
        p.sources = [SourcePref(id: .youtube, on: false), SourcePref(id: .local), SourcePref(id: .plex), SourcePref(id: .jellyfin, on: false)]
        let saved = try h.services.settings.update(p)
        #expect(saved == p && h.services.settings.prefs() == p)
        #expect(!saved.youtubeEnabled && h.kv.string(SettingsKey.importPace) == "very_slow")
        let d = h.services.settings.update(DevicePrefs(quality: .low, crossfadeSeconds: 99, allowHEAAC: true))
        #expect(d == DevicePrefs(quality: .low, crossfadeSeconds: 12, allowHEAAC: true))
        #expect(h.services.settings.devicePrefs() == d)
    }

    @Test func sourcePlanPlayOrder() {
        typealias S = SourceId
        let all: Set<S> = [.plex, .jellyfin, .local]
        #expect(SourcePlanner.plan(own: nil, order: [.plex, .jellyfin, .local, .youtube], ready: all) == [.plex, .jellyfin, .local, .youtube])
        #expect(SourcePlanner.plan(own: nil, order: [.youtube, .local], ready: all) == [.youtube, .local])
        #expect(SourcePlanner.plan(own: nil, order: [.plex, .jellyfin, .local, .youtube], ready: [.local]) == [.local, .youtube])
        #expect(SourcePlanner.plan(own: nil, order: [.plex, .jellyfin], ready: []).isEmpty)
        #expect(SourcePlanner.plan(own: .jellyfin, order: [.youtube, .plex, .local], ready: all) == [.jellyfin, .plex, .local])
        #expect(SourcePlanner.plan(own: .local, order: [.local, .youtube], ready: []) == [.local])
    }

    @Test func notFoundMessages() {
        #expect(SourcePlanner.message(tried: [.plex]) == "Not found in Plex")
        #expect(SourcePlanner.message(tried: [.plex, .youtube]) == "Not found in Plex or YouTube")
        #expect(SourcePlanner.message(tried: [.plex, .local, .youtube]) == "Not found in Plex, the music folder or YouTube")
        #expect(SourcePlanner.message(tried: []).contains("No audio source is on"))
    }

    @Test func plannerUsesReadiness() async throws {
        let h = try Harness()
        #expect(await h.services.planner.plan(for: "dQw4w9WgXcQ") == [.youtube])
        // Plex-only song: its own library first even though nothing is connected; never YouTube.
        #expect(await h.services.planner.plan(for: "plex_123") == [.plex])
        h.kv.set(SettingsKey.plexURL, "http://plex:32400"); h.secrets.setSecret(SecretKey.plexToken, "t")
        #expect(await h.services.planner.plan(for: "dQw4w9WgXcQ") == [.plex, .youtube])
    }
}

@Suite struct LibraryTests {
    @Test func heartAddsAndRemovesAllRows() async throws {
        let h = try Harness()
        let t = T("dQw4w9WgXcQ", "Song", "Band", duration: 200)
        let s = try await h.services.library.setLiked(t, liked: true)
        #expect(s.inLibrary && s.liked && s.lastfmLoved == nil)
        #expect(await h.services.library.likedIDs() == ["dQw4w9WgXcQ"])
        // an imported row for the same video is removed too
        try h.services.store.db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('ytmusic','x','Song','Band','dQw4w9WgXcQ','matched',1)")
        #expect((try await h.services.library.liked(LikedFilter())).count == 2)
        _ = try await h.services.library.setLiked(t, liked: false)
        #expect(await h.services.library.likedIDs().isEmpty)
        _ = try await h.services.library.setLiked(t, liked: true)
        _ = try await h.services.library.setLiked(t, liked: true)   // ON CONFLICT DO NOTHING
        #expect((try await h.services.library.liked(LikedFilter())).count == 1)
    }

    @Test func filters() async throws {
        let h = try Harness()
        let db = h.services.store.db
        h.services.store.tracks.upsert([T("aaaaaaaaaaa", "Alpha", "One")])
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('file','1','Alpha','One','aaaaaaaaaaa','matched',3)")
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('file','2','Beta','Two',NULL,'unmatched',2)")
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('lastfm','3','Gamma','Two',NULL,'error',1)")
        let lib = h.services.library
        #expect(try await lib.liked(LikedFilter()).map(\.title) == ["Alpha", "Beta", "Gamma"])
        #expect(try await lib.liked(LikedFilter(status: .unmatched)).map(\.title) == ["Beta", "Gamma"])
        #expect(try await lib.liked(LikedFilter(provider: "lastfm")).map(\.title) == ["Gamma"])
        #expect(try await lib.liked(LikedFilter(query: " alp ")).map(\.title) == ["Alpha"])
        #expect(try await lib.liked(LikedFilter()).first?.track?.videoId == "aaaaaaaaaaa")
    }

    @Test func manualMatchSurvivesReimport() async throws {
        let h = try Harness()
        let db = h.services.store.db
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('file','k','Get Lucky','Daft Punk',NULL,'unmatched',1)")
        let id = Int(db.lastInsertRowID)
        try await h.services.library.matchEntry(id: id, to: T("bbbbbbbbbbb", "Get Lucky", "Daft Punk"))
        #expect(h.services.deferred.remembered(artist: "Daft Punk", title: "Get Lucky") == .some("bbbbbbbbbbb"))
        let item = ImportItem(providerId: "k", title: "Get Lucky", artist: "Daft Punk", videoId: "ccccccccccc")
        let job = try await h.services.imports.importFile(Data("[{\"title\":\"Get Lucky\",\"artist\":\"Daft Punk\",\"videoId\":\"ccccccccccc\"}]".utf8), name: "a.json", provider: "file", lazy: false)
        await h.services.imports.waitForJobs()
        _ = (item, job)
        let rows = try await h.services.library.liked(LikedFilter())
        let manual = rows.first { $0.id == id }
        #expect(manual?.status == .manual && manual?.track?.videoId == "bbbbbbbbbbb")
    }

    @Test func lastfmLoveOnHeart() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.http.handler = { _ in FakeHTTP.json("{}") }
        let s = try await h.services.library.setLiked(T("dQw4w9WgXcQ", "Song", "A, B"), liked: true)
        #expect(s.lastfmLoved == true && s.liked)
        let req = try #require(h.http.requests.last)
        #expect(req.method == .post)
        let body = String(decoding: req.body ?? Data(), as: UTF8.self)
        #expect(body.contains("method=track.love") && body.contains("artist=A") && !body.contains("artist=A%2C"))
        // fresh profile never loves
        _ = try await h.services.profiles.setActive(.fresh)
        let n = h.http.requests.count
        _ = try await h.services.library.setLiked(T("dQw4w9WgXcQ"), liked: false)
        #expect(h.http.requests.count == n)
    }

    @Test func likedStateQueriesLastfm() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.services.store.tracks.upsert([T("dQw4w9WgXcQ", "Song", "Band")])
        h.http.handler = { _ in FakeHTTP.json(#"{"track":{"userloved":"1"}}"#) }
        let s = await h.services.library.likedState(videoId: "dQw4w9WgXcQ")
        #expect(!s.inLibrary && s.lastfmLoved == true && s.liked)
        h.http.handler = { _ in FakeHTTP.json(#"{"error":6,"message":"Track not found"}"#) }
        #expect(await h.services.library.likedState(videoId: "dQw4w9WgXcQ").lastfmLoved == nil)
    }
}

@Suite struct PlaylistTests {
    @Test func createAppendOrderAndDelete() async throws {
        let h = try Harness()
        let pl = h.services.playlists
        await #expect(throws: YTPError.badRequest("name required")) { _ = try await pl.create(name: "  ", tracks: []) }
        let p = try await pl.create(name: " Mix ", tracks: [T("a"), T("b")])
        #expect(p.name == "Mix")
        let appended = try await pl.append(id: p.id, [T("c"), T("d")])
        #expect(appended.tracks.map(\.videoId) == ["a", "b", "c", "d"])
        let positions = try h.services.store.db.query("SELECT pos FROM playlist_items WHERE playlist_id=?1 ORDER BY pos", [p.id]).map { $0[0].int }
        #expect(positions == [0, 1, 2, 3])
        let re = try await pl.setTracks(id: p.id, [T("d"), T("a")])
        #expect(re.tracks.map(\.videoId) == ["d", "a"])
        let ren = try await pl.rename(id: p.id, to: "New")
        #expect(ren.name == "New")
        let list = try await pl.list()
        #expect(list.first?.count == 2 && list.first?.thumbnail == nil)
        try await pl.delete(id: p.id)
        await #expect(throws: YTPError.notFound("not found")) { _ = try await pl.playlist(id: p.id) }
        #expect(try await pl.list().isEmpty)
    }

    @Test func linkedPlaylists() async throws {
        let h = try Harness()
        let pl = h.services.playlists
        await #expect(throws: YTPError.badRequest("invalid playlist id")) { _ = try await pl.link(LinkedPlaylist(id: "bad id!", title: "x")) }
        let first = try await pl.link(LinkedPlaylist(id: "PLabc-_1", title: "  "))
        #expect(first.title == "Playlist")
        h.clock.advance(100)
        let second = try await pl.link(LinkedPlaylist(id: "PLabc-_1", title: "Real"))
        #expect(second.title == "Real" && second.addedAt == first.addedAt)
        #expect(await pl.isLinked(id: "PLabc-_1"))
        try await pl.unlink(id: "PLabc-_1")
        #expect(!(await pl.isLinked(id: "PLabc-_1")))
    }
}

@Suite struct HistoryAndReporterTests {
    func ev(_ kind: PlaybackEvent.Kind, _ pos: Double, id: String = "s1", track: Track? = nil, duration: Double? = nil) -> PlaybackEvent {
        PlaybackEvent(sessionId: id, track: track ?? T("dQw4w9WgXcQ", "Song", "Band", duration: 200), event: kind, position: pos, duration: duration, source: .youtube)
    }
    func rows(_ h: Harness) throws -> [SQLRow] { try h.services.store.db.query("SELECT video_id, scrobbled, yt_reported, profile, source FROM history ORDER BY id") }

    @Test func thresholdAndSeeksIgnored() async throws {
        let h = try Harness()
        let r = h.services.reporter
        await r.handle(ev(.start, 0))
        for p in stride(from: 10.0, through: 90.0, by: 10) { await r.handle(ev(.progress, p)) }
        #expect(try rows(h).isEmpty)            // 90 s of 200 s: below 100
        await r.handle(ev(.progress, 150))      // a seek jump (60 s) adds nothing
        #expect(try rows(h).isEmpty)
        await r.handle(ev(.progress, 160))      // 100 s listened
        #expect(try rows(h).count == 1)
        await r.handle(ev(.progress, 170)); await r.handle(ev(.end, 180))
        #expect(try rows(h).count == 1)         // recorded once
        await r.drain()
    }

    @Test func shortTracksNeverRecordAndLongOnesCapAtFourMinutes() async throws {
        let h = try Harness()
        let r = h.services.reporter
        let short = T("shortshorts", "Short", "A", duration: 29)
        await r.handle(ev(.start, 0, id: "a", track: short))
        for p in stride(from: 5.0, through: 29, by: 5) { await r.handle(ev(.progress, p, id: "a", track: short)) }
        await r.handle(ev(.end, 29, id: "a", track: short))
        #expect(try rows(h).isEmpty)
        let long = T("longlonglon", "Long", "A", duration: 1200)
        await r.handle(ev(.start, 0, id: "b", track: long))
        var pos = 0.0
        while pos < 235 { pos += 5; await r.handle(ev(.progress, pos, id: "b", track: long)); if pos < 240 { #expect(try rows(h).isEmpty) } }
        await r.handle(ev(.progress, 240, id: "b", track: long))
        #expect(try rows(h).count == 1)
        await r.drain()
    }

    @Test func eventDurationOverridesTrackDuration() async throws {
        let h = try Harness()
        let r = h.services.reporter
        let t = T("dQw4w9WgXcQ", "Song", "Band")   // no duration
        await r.handle(ev(.start, 0, track: t, duration: 40))
        for p in stride(from: 5.0, through: 20, by: 5) { await r.handle(ev(.progress, p, track: t, duration: 40)) }
        #expect(try rows(h).count == 1)
        await r.drain()
    }

    @Test func freshProfileAndLibraryIdsAreMarkedNever() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.http.handler = { _ in FakeHTTP.json("{}") }
        let r = h.services.reporter
        // library id: scrobbled yes, YouTube report never
        let plex = T("plex_77", "P", "A", duration: 60)
        await r.handle(ev(.start, 0, id: "p", track: plex))
        for p in stride(from: 10.0, through: 40, by: 10) { await r.handle(ev(.progress, p, id: "p", track: plex)) }
        await r.drain()
        var all = try rows(h)
        #expect(all.count == 1 && all[0][1].int == 1 && all[0][2].int == 2 && h.youtube.historyPings.isEmpty)
        // fresh: both never
        _ = try await h.services.profiles.setActive(.fresh)
        let t = T("dQw4w9WgXcQ", "Song", "Band", duration: 60)
        await r.handle(ev(.start, 0, id: "f", track: t))
        for p in stride(from: 10.0, through: 40, by: 10) { await r.handle(ev(.progress, p, id: "f", track: t)) }
        await r.drain()
        all = try rows(h)
        #expect(all.count == 2 && all[1][1].int == 2 && all[1][2].int == 2 && all[1][3].text == "fresh")
        #expect(h.youtube.historyPings.isEmpty)
        #expect(try await h.services.history.history().count == 1)    // active profile is fresh: its own list
    }

    @Test func mainProfileReportsToYouTubeAndLastfm() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.http.handler = { _ in FakeHTTP.json("{}") }
        let r = h.services.reporter
        await r.handle(ev(.start, 0))
        for p in stride(from: 10.0, through: 110, by: 10) { await r.handle(ev(.progress, p)) }
        await r.drain()
        let all = try rows(h)
        #expect(all.count == 1 && all[0][1].int == 1 && all[0][2].int == 1)
        #expect(h.youtube.historyPings == ["dQw4w9WgXcQ"])
        let methods = h.http.requests.map { String(decoding: $0.body ?? Data(), as: UTF8.self) }
        #expect(methods.contains { $0.contains("track.updateNowPlaying") } && methods.contains { $0.contains("track.scrobble") && $0.contains("timestamp%5B0%5D=") })
        let entry = try #require(try await h.services.history.history().first)
        #expect(entry.track.title == "Song" && entry.scrobbled && entry.source == "youtube")
    }

    @Test func retryWindowsAndFailureStops() async throws {
        let h = try Harness()
        h.connectLastfm()
        h.http.handler = { _ in throw YTPError.network("offline") }
        h.youtube.failHistory = true
        let r = h.services.reporter
        await r.handle(ev(.start, 0))
        for p in stride(from: 10.0, through: 110, by: 10) { await r.handle(ev(.progress, p)) }
        await r.drain()
        #expect(try rows(h)[0][1].int == 0 && rows(h)[0][2].int == 0)     // pending both
        // old plays outside the windows
        let db = h.services.store.db
        h.services.store.tracks.upsert([T("oldoldoldol", "Old", "A")])
        let now = h.clock.unixNow()
        try db.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES('oldoldoldol',?1,'youtube',0,0,'main')", [now - 14 * 86400])
        try db.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES('oldoldoldol',?1,'youtube',0,0,'main')", [now - 2 * 86400])
        h.youtube.failHistory = false
        h.http.handler = { _ in FakeHTTP.json("{}") }
        h.clock.advance(3600)                  // past the first failure's backoff
        await r.retryPending()
        let all = try db.query("SELECT played_at, scrobbled, yt_reported FROM history ORDER BY id")
        #expect(all[0][1].int == 1 && all[0][2].int == 1)               // recent one retried
        #expect(all[1][1].int == 0 && all[1][2].int == 0)               // 14 days old: left alone
        #expect(all[2][1].int == 1 && all[2][2].int == 0)               // 2 days: scrobble window yes, YouTube (24 h) no
    }

    @Test func recentIdsPerProfile() async throws {
        let h = try Harness()
        let db = h.services.store.db
        try db.execute("INSERT INTO history(video_id,played_at,source,profile) VALUES('a',1,'youtube','main'),('b',2,'youtube','fresh'),('c',3,'youtube','main')")
        #expect(await h.services.history.recentVideoIDs(limit: 5) == ["c", "a"])
        _ = try await h.services.profiles.setActive(.fresh)
        #expect(await h.services.history.recentVideoIDs(limit: 5) == ["b"])
        #expect(await h.services.profiles.info().freshPlays == 1)
    }

    @Test func missingSetPersistsAndPublishes() async throws {
        let h = try Harness()
        var it = h.changes.changes().makeAsyncIterator()
        h.services.missing.mark("x", reason: String(repeating: "r", count: 400))
        h.services.missing.mark("x", reason: "again")
        if case .missing(let s)? = await it.next() { #expect(s == ["x"]) } else { Issue.record("no change") }
        let stored = try h.services.store.db.queryOne("SELECT reason FROM missing_audio WHERE video_id='x'")?[0].text
        #expect(stored?.count == 300)
        let reloaded = MissingAudioRepository(db: h.services.store.db, clock: h.clock, changes: h.changes)
        #expect(reloaded.all() == ["x"])
        h.services.missing.clear("x")
        #expect(h.services.missing.all().isEmpty)
    }
}
