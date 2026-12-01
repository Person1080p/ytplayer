import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("Sync service with a fake server", .serialized)
struct SyncServiceTests {
    let vid1 = "aaaaaaaaaaa", vid2 = "bbbbbbbbbbb", vid3 = "ccccccccccc", vid4 = "ddddddddddd"

    func serverLike(_ s: FakeSyncServer, _ id: String, title: String = "T", added: Int = 1000) {
        s.exec("INSERT INTO tracks(video_id,title,artist,updated_at) VALUES(?1,?2,'A',1) ON CONFLICT(video_id) DO NOTHING", [id, title])
        s.exec("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local',?1,?2,'A',?1,'matched',?3)", [id, title, added])
        // As the server's backfill would have stamped it.
        s.exec("UPDATE sync_index SET changed_at=?1 WHERE entity='liked' AND key=?2", [added * 1000, "local\u{1F}\(id)"])
    }

    @Test func connectsPullsAndPushes() async throws {
        let server = try FakeSyncServer()
        serverLike(server, vid1)
        let d = try Device(server: server)
        try await d.like(vid2)
        let st = await d.syncNow()
        #expect(st.reachability == .reachable)
        #expect(st.pending == 0 && st.lastSyncAt != nil)
        #expect(d.likedIDs() == [vid1, vid2])
        #expect(server.count("SELECT COUNT(*) FROM liked") == 2)
        #expect(d.kv.string("sync.server_id") == server.serverId)
        #expect(d.kv.string("sync.first_done") == "1")
        #expect(d.kv.int("sync.cursor") == server.seq())
    }

    @Test func firstSyncMergesBothSidesHoldingData() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        // Same liked key on both sides; the phone's copy is newer (later added_at), the server's other copy is newer.
        serverLike(server, vid1, title: "server old", added: 1000)
        serverLike(server, vid2, title: "server new", added: 9000)
        serverLike(server, vid3, title: "server only", added: 500)
        _ = try await d.h.services.library.setLiked(T(vid1, "phone new"), liked: true)
        d.db.exec("UPDATE liked SET added_at=5000 WHERE provider_id=?1", [vid1])
        d.db.exec("UPDATE sync_index SET changed_at=5000000 WHERE entity='liked' AND key=?1", ["local\u{1F}\(vid1)"])
        _ = try await d.h.services.library.setLiked(T(vid2, "phone old"), liked: true)
        d.db.exec("UPDATE liked SET added_at=2000 WHERE provider_id=?1", [vid2])
        d.db.exec("UPDATE sync_index SET changed_at=2000000 WHERE entity='liked' AND key=?1", ["local\u{1F}\(vid2)"])
        _ = try await d.h.services.library.setLiked(T(vid4, "phone only"), liked: true)
        // History: one shared play, one only on the phone (unscrobbled), one only on the server.
        server.exec("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES(?1,7000,'youtube',1,1,'main')", [vid1])
        server.exec("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES(?1,7100,'plex',1,1,'main')", [vid3])
        d.db.exec("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES(?1,7000,'youtube',1,1,'main')", [vid1])
        d.db.exec("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES(?1,7200,'youtube',0,0,'main')", [vid4])
        // Settings: the server's values win the first sync (changed_at 1 on both sides).
        server.exec("INSERT INTO settings(key,value) VALUES('prefs.import_pace','fast')")
        d.kv.set("prefs.import_pace", "slow")
        d.db.exec("UPDATE sync_index SET changed_at=1 WHERE entity='setting'")
        await d.syncNow()

        func title(_ db: SQLiteDatabase, _ id: String) -> String? { try? db.queryOne("SELECT title FROM liked WHERE provider_id=?1", [id])?[0].text }
        #expect(title(d.db, vid1) == "phone new" && title(server.db, vid1) == "phone new")
        #expect(title(d.db, vid2) == "server new" && title(server.db, vid2) == "server new")
        #expect(title(d.db, vid3) == "server only" && title(server.db, vid4) == "phone only")
        #expect(d.likedIDs().count == 4 && server.count("SELECT COUNT(*) FROM liked") == 4)
        #expect(d.kv.string("prefs.import_pace") == "fast")
        // History is a union with no duplicates.
        #expect(d.count("SELECT COUNT(*) FROM history") == 3 && server.count("SELECT COUNT(*) FROM history") == 3)
        // Received plays are 2/2 (never scrobbled again); the phone's own play is still due for delivery.
        #expect(d.count("SELECT COUNT(*) FROM history WHERE video_id=?1 AND played_at=7100 AND scrobbled=2 AND yt_reported=2", [vid3]) == 1)
        #expect(d.count("SELECT COUNT(*) FROM history WHERE video_id=?1 AND played_at=7200 AND scrobbled=0 AND yt_reported=0", [vid4]) == 1)
        #expect(server.count("SELECT COUNT(*) FROM history WHERE video_id=?1 AND played_at=7200 AND scrobbled=2 AND yt_reported=2", [vid4]) == 1)
        // The shared play kept the phone's own delivery state.
        #expect(d.count("SELECT scrobbled FROM history WHERE video_id=?1 AND played_at=7000", [vid1]) == 1)
        #expect(d.pending() == 0)
    }

    @Test func firstSyncMergesIdenticalPlaylistsByContent() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        server.exec("INSERT INTO playlists(name,created_at,updated_at) VALUES('Road Trip',1,2)")
        server.exec("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,?1),(1,1,?2)", [vid1, vid2])
        server.exec("INSERT INTO playlists(name,created_at,updated_at) VALUES('Gym',1,2)")
        server.exec("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(2,0,?1)", [vid1])
        _ = try await d.h.services.playlists.create(name: " road trip ", tracks: [T(vid1), T(vid2)])
        _ = try await d.h.services.playlists.create(name: "Gym", tracks: [T(vid3)])   // same name, different items
        await d.syncNow()
        #expect(d.count("SELECT COUNT(*) FROM playlists WHERE lower(trim(name))='road trip'") == 1)
        #expect(d.count("SELECT COUNT(*) FROM playlists WHERE name='Gym'") == 2)
        #expect(server.count("SELECT COUNT(*) FROM playlists") == 3)
        let uid = try server.db.queryOne("SELECT uid FROM playlists WHERE name='Road Trip'")?[0].text
        #expect(try d.db.queryOne("SELECT COUNT(*) FROM playlists WHERE uid=?1", [uid])?[0].int == 1)
        #expect(d.pending() == 0)
    }

    @Test func offlineEditsOnBothSidesConvergeAndDeletesPropagate() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        try await d.like(vid1); try await d.like(vid2); try await d.like(vid3)
        let pl = try await d.h.services.playlists.create(name: "Mix", tracks: [T(vid1), T(vid2)])
        await d.syncNow()
        #expect(server.count("SELECT COUNT(*) FROM liked") == 3)
        // Offline: the phone unlikes vid1 and renames the playlist; the web unlikes vid2 and reverses the playlist.
        try await d.unlike(vid1)
        _ = try await d.h.services.playlists.rename(id: pl.id, to: "Mix (phone)")
        let tPhone = try d.db.queryOne("SELECT MAX(changed_at) FROM sync_index")?[0].int ?? 0
        while server.nowMs <= tPhone + 5 { try await Task.sleep(nanoseconds: 2_000_000) }
        server.exec("DELETE FROM liked WHERE video_id=?1", [vid2])
        server.exec("UPDATE playlists SET name='Mix (web)' WHERE id=1")
        server.exec("DELETE FROM playlist_items WHERE playlist_id=1")
        server.exec("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,?1),(1,1,?2)", [vid2, vid1])
        await d.syncNow()
        #expect(d.likedIDs() == [vid3] && server.count("SELECT COUNT(*) FROM liked") == 1)
        // The web edit came later: the whole playlist document from the web wins.
        #expect(d.playlistNames() == ["Mix (web)"])
        let items = try d.db.query("SELECT video_id FROM playlist_items ORDER BY pos").compactMap { $0[0].text }
        #expect(items == [vid2, vid1])
        // Delete a playlist on the web, and another like on the phone: both propagate; tombstones are in the index.
        server.exec("DELETE FROM playlists WHERE id=1")
        try await d.unlike(vid3)
        await d.syncNow()
        #expect(d.playlistNames().isEmpty && d.likedIDs().isEmpty && server.count("SELECT COUNT(*) FROM liked") == 0)
        #expect(d.pending() == 0)
        #expect(d.count("SELECT COUNT(*) FROM sync_index WHERE deleted=1") >= 3)
    }

    @Test func remoteNewerOverwritesPendingLocalAndLocalNewerSurvives() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        serverLike(server, vid1, title: "server")
        serverLike(server, vid2, title: "server")
        await d.syncNow()
        // Edit both rows on the phone offline; one gets an artificially old timestamp, the other a future one.
        d.db.exec("UPDATE liked SET title='phone' WHERE provider_id IN (?1,?2)", [vid1, vid2])
        d.db.exec("UPDATE sync_index SET changed_at=1000 WHERE entity='liked' AND key=?1", ["local\u{1F}\(vid1)"])
        d.db.exec("UPDATE sync_index SET changed_at=changed_at+10000000 WHERE entity='liked' AND key=?1", ["local\u{1F}\(vid2)"])
        server.exec("UPDATE liked SET title='server edit' WHERE provider_id IN (?1,?2)", [vid1, vid2])
        await d.syncNow()
        #expect(try d.db.queryOne("SELECT title FROM liked WHERE provider_id=?1", [vid1])?[0].text == "server edit")
        #expect(try d.db.queryOne("SELECT title FROM liked WHERE provider_id=?1", [vid2])?[0].text == "phone")
        #expect(try server.db.queryOne("SELECT title FROM liked WHERE provider_id=?1", [vid2])?[0].text == "phone")
        #expect(d.pending() == 0)
    }

    @Test func skewedClocksStillConvergeToTheLaterEdit() async throws {
        let server = try FakeSyncServer()
        // A is 2 h fast, B 3 h slow; both correct themselves with the offset measured on contact.
        let a = try Device(server: server, skewHours: 2, seed: 1)
        let b = try Device(server: server, skewHours: -3, seed: 2)
        await a.syncNow(); await b.syncNow()   // each phone measures its offset on first contact
        try await a.like(vid1, title: "original")
        await a.syncNow(); await b.syncNow()
        #expect(b.likedIDs() == [vid1])
        // Both go offline and rename the song; B edits after A in real time.
        a.db.exec("UPDATE liked SET title='A edit' WHERE provider_id=?1", [vid1])
        // B's edit must happen later in real time: wait until the wall clock has passed A's stamp, no matter the scheduler.
        let tA = try a.db.queryOne("SELECT changed_at FROM sync_index WHERE entity='liked'")?[0].int ?? 0
        while server.nowMs <= tA + 5 { try await Task.sleep(nanoseconds: 2_000_000) }
        b.db.exec("UPDATE liked SET title='B edit' WHERE provider_id=?1", [vid1])
        await a.syncNow(); await b.syncNow(); await a.syncNow()
        #expect(try a.db.queryOne("SELECT title FROM liked")?[0].text == "B edit")
        #expect(try b.db.queryOne("SELECT title FROM liked")?[0].text == "B edit")
        #expect(server.count("SELECT COUNT(*) FROM liked WHERE title='B edit'") == 1)
        // The offset itself: A measured about -2 h, B about +3 h.
        let offA = Double(a.kv.string("sync.clock_offset_ms") ?? "0") ?? 0
        let offB = Double(b.kv.string("sync.clock_offset_ms") ?? "0") ?? 0
        #expect(abs(offA + 7_200_000) < 5000 && abs(offB - 10_800_000) < 5000)
    }

    @Test func editAfterSeeingBeatsTheSeenStateEvenWhenTheClockIsBehind() async throws {
        let server = try FakeSyncServer(skewMs: 3_600_000)   // the server clock is 1 h ahead
        let d = try Device(server: server)
        serverLike(server, vid1, title: "server")
        server.exec("UPDATE sync_index SET changed_at=?1", [server.nowMs])
        await d.syncNow()
        // Break the correction: pretend the phone never learned the offset, and goes behind the server by a lot.
        d.kv.set("sync.clock_offset_ms", "-86400000")
        d.db.exec("UPDATE liked SET title='phone later' WHERE provider_id=?1", [vid1])
        let seen = try server.db.queryOne("SELECT changed_at FROM sync_index WHERE entity='liked'")?[0].int ?? 0
        let mine = try d.db.queryOne("SELECT changed_at FROM sync_index WHERE entity='liked'")?[0].int ?? 0
        #expect(mine == seen + 1)
        server.reachable = true
        // Don't let the service re-measure the offset: push through the client directly.
        await d.syncNow()
        #expect(try server.db.queryOne("SELECT title FROM liked")?[0].text == "phone later")
    }

    @Test func pushIsIdempotent() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        try await d.like(vid1)
        _ = try await d.h.services.playlists.create(name: "P", tracks: [T(vid1), T(vid2)])
        await d.syncNow()
        let batch = try #require(server.pushBatches.last)
        let client = SyncClient(http: server, deviceId: d.settings.deviceId(random: SystemRandom()), token: nil)
        // Resend the same batch under the phone's own device id (a lost response): applied or stale, nothing duplicated.
        let id = d.kv.string("sync.device_id") ?? ""
        let resp = try await SyncClient(http: server, deviceId: id, token: nil).push(base: "http://x", PushRequest(deviceId: id, changes: batch))
        #expect(resp.results.allSatisfy { $0.status == "applied" || $0.status == "stale" })
        _ = client
        #expect(server.count("SELECT COUNT(*) FROM liked") == 1)
        #expect(server.count("SELECT COUNT(*) FROM playlists") == 1)
        #expect(server.count("SELECT COUNT(*) FROM playlist_items") == 2)
        await d.syncNow()
        #expect(d.pending() == 0)
    }

    @Test func historyUnionDoesNotRescrobble() async throws {
        let server = try FakeSyncServer()
        let a = try Device(server: server, seed: 1)
        let b = try Device(server: server, seed: 2)
        a.db.exec("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES(?1,9000,'youtube',0,0,'main')", [vid1])
        await a.syncNow(); await b.syncNow(); await a.syncNow()
        #expect(b.count("SELECT COUNT(*) FROM history WHERE scrobbled=2 AND yt_reported=2") == 1)
        #expect(b.count("SELECT COUNT(*) FROM history WHERE scrobbled=0") == 0)
        // A's own play is still queued for A's scrobble; a pull never changes that.
        #expect(a.count("SELECT COUNT(*) FROM history WHERE scrobbled=0") == 1)
    }

    @Test func playlistSurvivesRoundTripWithTrackMetadata() async throws {
        let server = try FakeSyncServer()
        let a = try Device(server: server, seed: 1), b = try Device(server: server, seed: 2)
        _ = try await a.h.services.playlists.create(name: "Trip", tracks: [T(vid1, "One", "X", duration: 100), T(vid2, "Two", "Y")])
        await a.syncNow(); await b.syncNow()
        #expect(b.playlistNames() == ["Trip"])
        #expect(try b.db.queryOne("SELECT title FROM tracks WHERE video_id=?1", [vid1])?[0].text == "One")
        #expect(try b.db.queryOne("SELECT duration FROM tracks WHERE video_id=?1", [vid1])?[0].int == 100)
        #expect(try b.db.query("SELECT video_id FROM playlist_items ORDER BY pos").compactMap { $0[0].text } == [vid1, vid2])
        #expect(b.pending() == 0)
    }

    @Test func thumbnailsAreMappedBetweenWireAndPhone() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        server.exec("INSERT INTO tracks(video_id,title,artist,thumbnail,updated_at) VALUES('plex_12','P','A','/api/plex/art?path=%2Flibrary%2Fmetadata%2F12%2Fthumb%2F5',1)")
        server.exec("INSERT INTO tracks(video_id,title,artist,thumbnail,updated_at) VALUES('jf_0123456789abcdef0123456789abcdef','J','A','/api/jellyfin/art?id=abc',1)")
        server.exec("INSERT INTO playlists(name,created_at,updated_at) VALUES('Libs',1,2)")
        server.exec("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,'plex_12'),(1,1,'jf_0123456789abcdef0123456789abcdef')")
        await d.syncNow()
        #expect(try d.db.queryOne("SELECT thumbnail FROM tracks WHERE video_id='plex_12'")?[0].text == "ytp-plex:///library/metadata/12/thumb/5")
        #expect(try d.db.queryOne("SELECT thumbnail FROM tracks WHERE video_id LIKE 'jf_%'")?[0].text == "ytp-jf://abc")
        // And back: an edit on the phone sends the native format.
        d.db.exec("UPDATE playlists SET name='Libs 2'")
        await d.syncNow()
        #expect(try server.db.queryOne("SELECT thumbnail FROM tracks WHERE video_id='plex_12'")?[0].text == "/api/plex/art?path=%2Flibrary%2Fmetadata%2F12%2Fthumb%2F5")
        #expect(ThumbnailMapping.toWire("ytp-folder://x") == nil)
    }

    @Test func reconcileAfterCursorExpiryDeletesUnseenKeepsPending() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        serverLike(server, vid1); serverLike(server, vid2)
        await d.syncNow()
        #expect(d.likedIDs() == [vid1, vid2])
        // The server deletes vid2 and prunes the tombstone; the phone has a new pending like meanwhile.
        server.exec("DELETE FROM liked WHERE provider_id=?1", [vid2])
        server.pruneAllTombstones()
        server.exec("UPDATE sync_counter SET seq = seq + 5 WHERE id=1")   // force newer seq so since < minSeq makes sense
        try await d.like(vid3)
        server.exec("UPDATE sync_index SET seq = seq + 0")
        // Make the phone's cursor older than minSeq.
        d.kv.set("sync.cursor", "1")
        server.minSeq = 3
        await d.syncNow()
        #expect(d.likedIDs() == [vid1, vid3])
        #expect(server.count("SELECT COUNT(*) FROM liked") == 2)
        #expect(d.pending() == 0)
    }

    @Test func aRestoredServerBackupTriggersReconcile() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        serverLike(server, vid1); serverLike(server, vid2)
        await d.syncNow()
        // Restore: the server is back at an older state with a lower seq.
        server.exec("DELETE FROM liked WHERE provider_id=?1", [vid2])
        server.exec("DELETE FROM sync_index WHERE key LIKE ?1", ["%\(vid2)"])
        server.exec("UPDATE sync_counter SET seq = 1 WHERE id=1")
        server.exec("UPDATE sync_index SET seq = 1 WHERE seq > 1")
        d.kv.set("sync.cursor", "99")
        await d.syncNow()
        #expect(d.likedIDs() == [vid1])
    }

    @Test func aDifferentServerResetsTheCursorAndRepushesEverything() async throws {
        let one = try FakeSyncServer()
        let d1 = try Device(server: one)
        try await d1.like(vid1)
        await d1.syncNow()
        let two = try FakeSyncServer()
        two.serverId = "00000000000000000000000000000002"
        let d2 = try Device(server: two)
        // Same phone data store, other server: reuse by pointing a second service at the same store.
        let svc = SyncService(store: d1.h.services.store, settings: d1.h.kv, secrets: d1.h.secrets, http: two, clock: d1.clock,
                              random: SystemRandom(), changes: d1.h.changes, cache: d1.cache, transfer: d1.transfer, network: d1.network)
        _ = d2
        await svc.syncNow()
        #expect(two.count("SELECT COUNT(*) FROM liked") == 1)
        #expect(d1.kv.string("sync.server_id") == two.serverId)
    }

    @Test func unreachableAndStateTransitionsAreReported() async throws {
        let server = try FakeSyncServer(token: "secret")
        let d = try Device(server: server)
        var st = await d.syncNow()
        #expect(st.reachability == .unauthorized)
        d.settings.token = "wrong"
        st = await d.syncNow()
        #expect(st.reachability == .unauthorized)
        d.settings.token = "secret"
        st = await d.syncNow()
        #expect(st.reachability == .reachable)
        server.reachable = false
        st = await d.syncNow()
        if case .unreachable = st.reachability {} else { Issue.record("expected unreachable, got \(st.reachability)") }
        server.reachable = true
        server.syncSupported = false
        st = await d.syncNow()
        #expect(st.reachability == .outdated)
        server.syncSupported = true; server.protocolVersion = 2
        st = await d.syncNow()
        #expect(st.reachability == .outdated)
        // The local data is untouched by all of it, and the app works standalone.
        try await d.like(vid1)
        #expect(d.likedIDs() == [vid1])
    }

    @Test func notConfiguredDoesNothing() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        d.settings.urls = []
        let st = await d.syncNow()
        #expect(st.reachability == .notConfigured)
        #expect(server.requests.isEmpty)
    }

    @Test func pullPagesAndAdvanceTheCursorPerPage() async throws {
        let server = try FakeSyncServer()
        for i in 0..<1200 { serverLike(server, String(format: "v%010d", i)) }
        let d = try Device(server: server)
        await d.syncNow()
        #expect(d.count("SELECT COUNT(*) FROM liked") == 1200)
        #expect(server.requests.filter { $0.path.hasSuffix("sync/changes") }.count >= 3)
        #expect(d.kv.int("sync.cursor") == server.seq())
    }

    @Test func settingsSyncOnlyTheAllowlist() async throws {
        let server = try FakeSyncServer()
        let a = try Device(server: server, seed: 1), b = try Device(server: server, seed: 2)
        a.kv.set("prefs.love_on_lastfm", "0")
        a.kv.set("prefs.audio_cache_hours", "99")
        a.kv.set("device.quality", "low")
        await a.syncNow(); await b.syncNow()
        #expect(b.kv.string("prefs.love_on_lastfm") == "0")
        #expect(b.kv.string("prefs.audio_cache_hours") == nil && b.kv.string("device.quality") == nil)
        #expect(server.count("SELECT COUNT(*) FROM settings WHERE key='prefs.audio_cache_hours'") == 0)
    }

    @Test func dataChangesAreBroadcastAfterApply() async throws {
        let server = try FakeSyncServer()
        serverLike(server, vid1)
        let d = try Device(server: server)
        let stream = d.h.changes.changes()
        await d.syncNow()
        var seen = Set<String>()
        for await c in stream {
            switch c {
            case .liked: seen.insert("liked")
            case .sync(let s) where s.lastSyncAt != nil: seen.insert("sync")
            default: break
            }
            if seen.count == 2 { break }
        }
        #expect(seen == ["liked", "sync"])
    }
}
