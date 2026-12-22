import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("Sync schema v2 and triggers")
struct SyncSchemaTests {
    /// A database as the shipped v1 app left it: v1 script, user_version 1, real-looking rows, no sync tables.
    func v1Database(path: String? = nil) throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: path)
        try db.executeScript(Schema.v1)
        try db.execute("INSERT INTO settings(key,value) VALUES('resolver.version','2'),('prefs.scrobble','0'),('device.quality','high'),('plex.url','http://x')")
        try db.execute("INSERT INTO tracks(video_id,title,artist,updated_at) VALUES('aaaaaaaaaaa','T','A',100)")
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','aaaaaaaaaaa','T','A','aaaaaaaaaaa','matched',1000),('spotify','sp1','S','B',NULL,'unmatched',2000)")
        try db.execute("INSERT INTO playlists(name,created_at,updated_at) VALUES('One',10,20),('Two',11,21)")
        try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,'aaaaaaaaaaa')")
        try db.execute("INSERT INTO linked_playlists(id,title,added_at) VALUES('PLx','L',5)")
        try db.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES('aaaaaaaaaaa',3000,'youtube',1,1,'main')")
        try db.executeScript("PRAGMA user_version = 1")
        return db
    }

    @Test func upgradesAV1DatabaseSafelyAndIdempotently() throws {
        let db = try v1Database()
        try Schema.migrate(db)
        #expect(try db.queryOne("PRAGMA user_version")?[0].int == 2)
        // Existing data is untouched.
        #expect(try db.queryOne("SELECT COUNT(*) FROM liked")?[0].int == 2)
        #expect(try db.queryOne("SELECT COUNT(*) FROM history")?[0].int == 1)
        #expect(try db.queryOne("SELECT value FROM settings WHERE key='prefs.scrobble'")?[0].text == "0")
        // Every playlist got a unique 32-hex uid.
        let uids = try db.query("SELECT uid FROM playlists").compactMap { $0[0].text }
        #expect(uids.count == 2 && Set(uids).count == 2 && uids.allSatisfy { $0.count == 32 && EntityCodec.validUID($0) })
        // Backfill: one index row per key (2 liked, 2 playlists, 1 linked, 1 history, 1 setting), seq 1...n, pending.
        #expect(try db.queryOne("SELECT COUNT(*) FROM sync_index")?[0].int == 7)
        let seqs = try db.query("SELECT seq FROM sync_index ORDER BY seq").compactMap { $0[0].int }
        #expect(seqs == Array(1...7).map(Int64.init))
        #expect(try db.queryOne("SELECT seq FROM sync_counter WHERE id=1")?[0].int == 7)
        #expect(try db.queryOne("SELECT COUNT(*) FROM sync_index WHERE pending=1")?[0].int == 7)
        #expect(try db.queryOne("SELECT changed_at FROM sync_index WHERE entity='liked' AND key=?1", ["local\u{1F}aaaaaaaaaaa"])?[0].int == 1_000_000)
        #expect(try db.queryOne("SELECT changed_at FROM sync_index WHERE entity='setting'")?[0].int == 1)
        // All v2 sync triggers + the two uid triggers (playlists_uid, playlist_folders_uid).
        #expect(try db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'")?[0].int == Int64(SyncSchema.specs().count + 2))
        // Second open changes nothing.
        try Schema.migrate(db)
        #expect(try db.queryOne("SELECT COUNT(*) FROM sync_index")?[0].int == 7)
        #expect(try db.queryOne("SELECT seq FROM sync_counter WHERE id=1")?[0].int == 7)
        #expect(try db.query("SELECT uid FROM playlists").compactMap { $0[0].text } == uids)
    }

    @Test func aFailedMigrationLeavesTheV1DatabaseUntouched() throws {
        let db = try v1Database()
        // A conflicting object makes step "create sync tables" fail half way through the script.
        try db.executeScript("CREATE VIEW sync_counter AS SELECT 1 AS id")
        #expect(throws: Error.self) { try Schema.migrate(db) }
        #expect(try db.queryOne("PRAGMA user_version")?[0].int == 1)
        #expect(try db.queryOne("SELECT COUNT(*) FROM pragma_table_info('playlists') WHERE name='uid'")?[0].int == 0)
        #expect(try db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE name='sync_index'")?[0].int == 0)
        #expect(try db.queryOne("SELECT COUNT(*) FROM liked")?[0].int == 2)
        // After the conflict is removed the migration succeeds.
        try db.executeScript("DROP VIEW sync_counter")
        try Schema.migrate(db)
        #expect(try db.queryOne("PRAGMA user_version")?[0].int == 2)
    }

    @Test func upgradesAnOnDiskDatabase() throws {
        let path = NSTemporaryDirectory() + "ytp-v1-\(UUID().uuidString).sqlite3"
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + s) } }
        do { _ = try v1Database(path: path) }
        let store = try DataStore(url: URL(fileURLWithPath: path))
        #expect(try store.db.queryOne("PRAGMA user_version")?[0].int == 2)
        #expect(try store.db.queryOne("SELECT COUNT(*) FROM sync_index")?[0].int == 7)
    }

    @Test func triggerVersionChangeRecreatesTriggers() throws {
        let store = try DataStore(url: nil)
        try store.db.execute("DROP TRIGGER sync_liked_ai")
        try store.db.execute("UPDATE settings SET value='0' WHERE key='sync.triggers_version'")
        try SyncSchema.ensureTriggers(store.db)
        #expect(try store.db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE name='sync_liked_ai'")?[0].int == 1)
        #expect(try store.db.queryOne("SELECT value FROM settings WHERE key='sync.triggers_version'")?[0].text == SyncSchema.triggersVersion)
    }

    // MARK: Triggers

    @Test func managerWritesCreatePendingRows() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        try await d.like("aaaaaaaaaaa")
        let pl = try await d.h.services.playlists.create(name: "Mix", tracks: [T("aaaaaaaaaaa"), T("bbbbbbbbbbb")])
        _ = try await d.h.services.playlists.link(LinkedPlaylist(id: "PLabc", title: "Linked", addedAt: 5))
        d.db.exec("INSERT INTO history(video_id,played_at,source,profile) VALUES('aaaaaaaaaaa',5000,'youtube','main')")
        var prefs = d.h.services.settings.prefs()
        prefs.scrobble = false
        _ = try d.h.services.settings.update(prefs)
        let rows = try d.db.query("SELECT entity,key,deleted,pending FROM sync_index ORDER BY entity,key")
        let entities = Set(rows.compactMap { $0[0].text })
        #expect(entities == ["liked", "playlist", "linked", "history", "setting"])
        #expect(rows.allSatisfy { $0[3].int == 1 })
        let uid = try d.db.queryOne("SELECT uid FROM playlists WHERE id=?1", [pl.id])?[0].text
        #expect(uid != nil && d.count("SELECT COUNT(*) FROM sync_index WHERE entity='playlist' AND key=?1", [uid!]) == 1)
    }

    @Test func savingPrefsTracksOnlyWhatChanged() async throws {
        // Untouched defaults must not become fresh edits: they would win over the server's values on the next sync.
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        var prefs = d.h.services.settings.prefs()
        prefs.scrobble = !prefs.scrobble
        _ = try d.h.services.settings.update(prefs)
        let keys = try d.db.query("SELECT key FROM sync_index WHERE entity='setting' AND pending=1").compactMap { $0[0].text }
        #expect(keys == ["prefs.scrobble"])
        #expect(d.kv.string("prefs.sources") == nil && d.kv.string("prefs.import_pace") == nil)
        #expect(d.h.services.settings.prefs() == prefs)
    }

    @Test func deletesBecomeTombstonesAndPlaylistDeleteEndsDeleted() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        try await d.like("aaaaaaaaaaa")
        try await d.unlike("aaaaaaaaaaa")
        #expect(d.count("SELECT deleted FROM sync_index WHERE entity='liked'") == 1)
        let pl = try await d.h.services.playlists.create(name: "Mix", tracks: [T("aaaaaaaaaaa")])
        let uid = try d.db.queryOne("SELECT uid FROM playlists WHERE id=?1", [pl.id])?[0].text ?? ""
        try await d.h.services.playlists.delete(id: pl.id)
        #expect(d.count("SELECT deleted FROM sync_index WHERE entity='playlist' AND key=?1", [uid]) == 1)
    }

    @Test func untrackedWritesMakeNoRows() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        d.db.exec("INSERT INTO history(video_id,played_at,source,profile) VALUES('aaaaaaaaaaa',5000,'youtube','main')")
        let before = d.count("SELECT seq FROM sync_counter")
        d.db.exec("UPDATE history SET scrobbled=1, yt_reported=1")
        d.kv.set("device.quality", "low")
        d.kv.set("queue.state", "{}")
        d.kv.set("ytmusic.cookie_account", "x")
        d.kv.set("prefs.scrobble", "0")
        let mid = d.count("SELECT seq FROM sync_counter")
        d.kv.set("prefs.scrobble", "0")   // identical value
        #expect(mid == before + 1)        // only the first prefs.scrobble write
        #expect(d.count("SELECT seq FROM sync_counter") == mid)
        #expect(d.count("SELECT COUNT(*) FROM sync_index WHERE entity='setting' AND key<>'prefs.scrobble'") == 0)
    }

    @Test func mutedWritesAreInvisibleAndApplyCreatesNoPending() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        let store = SyncStore(db: d.db)
        try store.muted {
            try d.db.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','zzzzzzzzzzz','t','a','matched',1)")
        }
        #expect(d.count("SELECT COUNT(*) FROM sync_index") == 0)
        // Applying a pull page of remote rows leaves nothing pending.
        server.exec("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','yyyyyyyyyyy','t','a','yyyyyyyyyyy','matched',1)")
        await d.syncNow()
        #expect(d.likedIDs().contains("yyyyyyyyyyy"))
        #expect(d.pending() == 0)
    }

    @Test func changedAtIsMonotonicPerKey() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        try await d.like("aaaaaaaaaaa")
        let key = "local\u{1F}aaaaaaaaaaa"
        let future = Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000
        d.db.exec("UPDATE sync_index SET changed_at=?1 WHERE entity='liked' AND key=?2", [future, key])
        d.db.exec("UPDATE liked SET title='renamed' WHERE provider_id='aaaaaaaaaaa'")
        #expect(try d.db.queryOne("SELECT changed_at FROM sync_index WHERE entity='liked' AND key=?1", [key])?[0].int == future + 1)
    }

    @Test func clockOffsetShiftsTriggerTimestamps() async throws {
        let server = try FakeSyncServer()
        let d = try Device(server: server)
        d.kv.set("sync.clock_offset_ms", "600000")
        try await d.like("aaaaaaaaaaa")
        let at = try d.db.queryOne("SELECT changed_at FROM sync_index WHERE entity='liked'")?[0].int ?? 0
        let real = Int64(Date().timeIntervalSince1970 * 1000)
        #expect(abs(at - (real + 600_000)) < 5000)
    }
}
