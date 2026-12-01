import Foundation
import Testing
import YTPCore
@testable import YTPData

@Suite("ytp.sqlite3 importer", .serialized)
struct ServerDBImporterTests {
    /// A synthetic server database built from the server's own schema (never the real file).
    func makeServerDB(version: ServerSchemaFixture.Version = .current, wal: Bool = false) throws -> (main: URL, wal: URL?, cleanup: () -> Void) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("srvdb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("ytp.sqlite3").path
        let db = try ServerSchemaFixture.open(path: path, version: version)
        let cur = version == .current
        try db.execute("INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES('aaaaaaaaaaa','One','A','Alb',100,'/api/plex/art?path=%2Flib%2F1',50),('bbbbbbbbbbb','Two','B',NULL,NULL,NULL,50)")
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','aaaaaaaaaaa','One','A','aaaaaaaaaaa','matched',1000),('spotify','sp1','S','X',NULL,'unmatched',2000)")
        try db.execute("INSERT INTO playlists(name,created_at,updated_at) VALUES('Road',10,20)")
        try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,1,'bbbbbbbbbbb'),(1,0,'aaaaaaaaaaa')")
        if cur {
            try db.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES('aaaaaaaaaaa',3000,'youtube',1,1,'main'),('bbbbbbbbbbb',3100,'plex',1,1,'fresh')")
            try db.execute("INSERT INTO linked_playlists(id,title,added_at) VALUES('PLabc','Linked',7)")
            try db.execute("INSERT INTO spotify_playlists(id,name,count,data,synced_at,added_at) VALUES('SPID1','Sp',1,?1,9,8)",
                           ["{\"id\":\"SPID1\",\"name\":\"Sp\",\"tracks\":[{\"videoId\":\"spotify_0123456789012345678901\",\"title\":\"x\",\"artist\":\"y\"}],\"source\":\"embed\",\"syncedAt\":9}"])
            try db.execute("INSERT INTO spotify_playlists(id,name,count,data,synced_at,added_at) VALUES('BAD','Bad',0,'not json',1,1)")
            try db.execute("INSERT INTO plex_matches(video_id,matched,rating_key,checked_at,manual,version) VALUES('aaaaaaaaaaa',1,'99',5,1,1)")
            try db.execute("INSERT INTO video_overrides(video_id,target_id,at) VALUES('aaaaaaaaaaa','bbbbbbbbbbb',5)")
            try db.execute("INSERT INTO lookup_cache(key,video_id,created_at) VALUES('k1','aaaaaaaaaaa',1),('k2',NULL,1)")
            try db.execute("INSERT INTO lastfm_sync(key,lf_seen) VALUES('a|b',1)")
        } else {
            try db.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported) VALUES('aaaaaaaaaaa',3000,'youtube',1,1)")
        }
        try db.execute("INSERT INTO settings(key,value) VALUES('prefs.import_pace','fast'),('prefs.audio_cache_hours','99'),('queue.state','{}'),('ytmusic.cookie','SUPERSECRETCOOKIE'),('ytmusic.cookie_account','me'),('sync.server_id','abcd'),('plex.url','http://plex:32400'),('plex.token','PTOK'),('plex.account_token','PACCT'),('lastfm.session_key','LSK'),('lastfm.api_key','LKEY'),('lastfm.api_secret','LSEC'),('lastfm.username','bob'),('jellyfin.url','http://jf:8096'),('jellyfin.token','JTOK'),('jellyfin.user_id','uu')")
        var walURL: URL?
        if wal {
            // Uncheckpointed rows live only in the -wal file: keep the connection open while copying both files.
            _ = try db.query("PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute("PRAGMA wal_autocheckpoint = 0")
            try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','walwalwalwa','InWal','A','walwalwalwa','matched',4000)")
            let copyDir = dir.appendingPathComponent("copy", isDirectory: true)
            try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
            let m = copyDir.appendingPathComponent("ytp.sqlite3")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: m)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path + "-wal"), to: copyDir.appendingPathComponent("ytp.sqlite3-wal"))
            walURL = copyDir.appendingPathComponent("ytp.sqlite3-wal")
            return (m, walURL, { withExtendedLifetime(db) {}; try? FileManager.default.removeItem(at: dir) })
        }
        _ = try? db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        return (URL(fileURLWithPath: path), walURL, { withExtendedLifetime(db) {}; try? FileManager.default.removeItem(at: dir) })
    }

    func phone() throws -> (Harness, ServerDBImporter) {
        let h = try Harness()
        return (h, ServerDBImporter(store: h.services.store, settings: h.kv, secrets: h.secrets, changes: h.changes, clock: h.clock))
    }

    func count(_ h: Harness, _ sql: String, _ p: [any SQLBindable] = []) -> Int { Int((try? h.services.store.db.queryOne(sql, p))?[0].int ?? 0) }

    @Test func mergeImportsEverythingAndTwiceIsANoOp() async throws {
        let src = try makeServerDB()
        defer { src.cleanup() }
        let (h, imp) = try phone()
        let insp = try imp.inspect(files: [src.main])
        #expect(insp.counts["liked"] == 2 && insp.counts["playlists"] == 1 && insp.counts["history"] == 2 && insp.missingTables.isEmpty)
        #expect(!insp.hasWAL && insp.serverId == "abcd")
        #expect(Set(insp.signInsAvailable) == ["plex", "lastfm", "jellyfin"])
        let dir = insp.workDir
        let s1 = try await imp.run(insp, options: ServerDBImportOptions())
        #expect(!FileManager.default.fileExists(atPath: dir.path))   // the temp copy (with secrets) is gone
        #expect(count(h, "SELECT COUNT(*) FROM liked") == 2 && count(h, "SELECT COUNT(*) FROM history") == 2)
        #expect(count(h, "SELECT COUNT(*) FROM linked_playlists") == 1 && count(h, "SELECT COUNT(*) FROM spotify_playlists") == 1)
        #expect(s1.warnings.contains { $0.contains("Bad") })
        // Playlist order comes from pos, with a uid; tracks and mapped thumbnails arrive.
        let items = try h.services.store.db.query("SELECT video_id FROM playlist_items ORDER BY pos").compactMap { $0[0].text }
        #expect(items == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        #expect(try h.services.store.db.queryOne("SELECT uid FROM playlists")?[0].text?.count == 32)
        #expect(try h.services.store.db.queryOne("SELECT thumbnail FROM tracks WHERE video_id='aaaaaaaaaaa'")?[0].text == "ytp-plex:///lib/1")
        // History arrives as 2/2; settings: allowlist only, the rest skipped.
        #expect(count(h, "SELECT COUNT(*) FROM history WHERE scrobbled=2 AND yt_reported=2") == 2)
        #expect(h.kv.string("prefs.import_pace") == "fast" && h.kv.string("prefs.audio_cache_hours") == nil && h.kv.string("queue.state") == nil)
        // The cookie is never read, no sign-ins without the checkbox; nothing from the file hit the Keychain.
        #expect(h.kv.string("ytmusic.cookie") == nil && h.kv.string("ytmusic.cookie_account") == nil && h.kv.string("plex.url") == nil)
        #expect(SecretKey.all.allSatisfy { h.secrets.secret($0) == nil })
        #expect(count(h, "SELECT COUNT(*) FROM plex_matches") == 0)   // matches need a sign-in or the same url
        // Imported rows stay pending (the next pull clears the ones the server has).
        #expect(count(h, "SELECT COUNT(*) FROM sync_index WHERE pending=0") == 0)
        // Twice is a no-op.
        let before = count(h, "SELECT seq FROM sync_counter")
        let sum = try await imp.run(try imp.inspect(files: [src.main]), options: ServerDBImportOptions())
        #expect(count(h, "SELECT COUNT(*) FROM liked") == 2 && count(h, "SELECT COUNT(*) FROM playlists") == 1 && count(h, "SELECT COUNT(*) FROM history") == 2)
        #expect(count(h, "SELECT COUNT(*) FROM playlist_items") == 2)
        #expect(count(h, "SELECT seq FROM sync_counter") == before)
        _ = sum
    }

    @Test func mergeKeepsPhoneOnlyDataAndNewerLocalRows() async throws {
        let src = try makeServerDB()
        defer { src.cleanup() }
        let (h, imp) = try phone()
        _ = try await h.services.library.setLiked(T("zzzzzzzzzzz", "phone only"), liked: true)
        _ = try await h.services.library.setLiked(T("aaaaaaaaaaa", "phone newer"), liked: true)
        h.services.store.db.exec("UPDATE sync_index SET changed_at=?1 WHERE key=?2", [9_000_000_000_000, "local\u{1F}aaaaaaaaaaa"])
        h.kv.set("prefs.import_pace", "slow")
        _ = try await imp.run(try imp.inspect(files: [src.main]), options: ServerDBImportOptions())
        #expect(count(h, "SELECT COUNT(*) FROM liked WHERE provider_id='zzzzzzzzzzz'") == 1)
        #expect(try h.services.store.db.queryOne("SELECT title FROM liked WHERE provider_id='aaaaaaaaaaa'")?[0].text == "phone newer")   // the newer local row survived
        #expect(h.kv.string("prefs.import_pace") == "slow")   // merge: keys present locally are kept
    }

    @Test func replaceDeletesPhoneOnlyDataAndRecordsTombstones() async throws {
        let src = try makeServerDB()
        defer { src.cleanup() }
        let (h, imp) = try phone()
        _ = try await h.services.library.setLiked(T("zzzzzzzzzzz", "phone only"), liked: true)
        _ = try await h.services.playlists.create(name: "Gone", tracks: [T("zzzzzzzzzzz")])
        let uid = try h.services.store.db.queryOne("SELECT uid FROM playlists")?[0].text ?? ""
        h.kv.set("prefs.import_pace", "slow")
        _ = try await imp.run(try imp.inspect(files: [src.main]), options: ServerDBImportOptions(mode: .replace))
        #expect(count(h, "SELECT COUNT(*) FROM liked WHERE provider_id='zzzzzzzzzzz'") == 0)
        #expect(count(h, "SELECT COUNT(*) FROM playlists WHERE name='Gone'") == 0 && count(h, "SELECT COUNT(*) FROM liked") == 2)
        #expect(count(h, "SELECT deleted FROM sync_index WHERE entity='liked' AND key=?1", ["local\u{1F}zzzzzzzzzzz"]) == 1)
        #expect(count(h, "SELECT deleted FROM sync_index WHERE entity='playlist' AND key=?1", [uid]) == 1)
        #expect(count(h, "SELECT pending FROM sync_index WHERE entity='liked' AND key=?1", ["local\u{1F}zzzzzzzzzzz"]) == 1)
        #expect(h.kv.string("prefs.import_pace") == "fast")
    }

    @Test func signInsGoToTheKeychainOnly() async throws {
        let src = try makeServerDB()
        defer { src.cleanup() }
        let (h, imp) = try phone()
        h.services.store.db.exec("INSERT INTO plex_matches(video_id,matched,checked_at,manual) VALUES('bbbbbbbbbbb',1,1,0)")
        let s = try await imp.run(try imp.inspect(files: [src.main]), options: ServerDBImportOptions(importSignIns: true))
        #expect(h.secrets.secret(SecretKey.plexToken) == "PTOK" && h.secrets.secret(SecretKey.plexAccountToken) == "PACCT")
        #expect(h.secrets.secret(SecretKey.lastfmSessionKey) == "LSK" && h.secrets.secret(SecretKey.lastfmApiKey) == "LKEY" && h.secrets.secret(SecretKey.lastfmApiSecret) == "LSEC")
        #expect(h.secrets.secret(SecretKey.jellyfinToken) == "JTOK" && h.secrets.secret(SecretKey.ytmusicCookie) == nil)
        #expect(h.kv.string("plex.url") == "http://plex:32400" && h.kv.string("lastfm.username") == "bob" && h.kv.string("jellyfin.user_id") == "uu")
        #expect(h.kv.string("ytmusic.cookie") == nil)
        #expect(count(h, "SELECT COUNT(*) FROM plex_matches WHERE video_id='aaaaaaaaaaa' AND manual=1") == 1)
        #expect(h.kv.string("sync.cred.plex")?.count == 64)
        #expect(s.warnings.allSatisfy { !$0.contains("Last.fm") })
        // No secret value anywhere in the phone's SQLite.
        let db = h.services.store.db
        for secret in ["PTOK", "PACCT", "LSK", "LKEY", "LSEC", "JTOK", "SUPERSECRETCOOKIE"] {
            #expect(try db.queryOne("SELECT COUNT(*) FROM settings WHERE value LIKE ?1", ["%\(secret)%"])?[0].int == 0, "\(secret)")
        }
    }

    @Test func lastfmSessionNeedsKeys() async throws {
        let src = try makeServerDB()
        defer { src.cleanup() }
        let dbPath = src.main.path
        let raw = try SQLiteDatabase(path: dbPath)
        try raw.execute("DELETE FROM settings WHERE key IN ('lastfm.api_key','lastfm.api_secret')")
        _ = try? raw.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let (h, imp) = try phone()
        let s = try await imp.run(try imp.inspect(files: [src.main]), options: ServerDBImportOptions(importSignIns: true))
        #expect(h.secrets.secret(SecretKey.lastfmSessionKey) == nil)
        #expect(s.warnings.contains("The Last.fm sign-in needs the server's API key. Connect to the server to copy it."))
        #expect(h.secrets.secret(SecretKey.plexToken) == "PTOK")
    }

    @Test func olderServerSchema() async throws {
        let src = try makeServerDB(version: .old)
        defer { src.cleanup() }
        let (h, imp) = try phone()
        let insp = try imp.inspect(files: [src.main])
        #expect(insp.missingTables.contains("linked_playlists") && insp.missingTables.contains("source_matches"))
        let s1 = try await imp.run(insp, options: ServerDBImportOptions(importSignIns: true))
        #expect(count(h, "SELECT COUNT(*) FROM liked") == 2 && count(h, "SELECT COUNT(*) FROM history WHERE profile='main'") == 1)
        #expect(count(h, "SELECT COUNT(*) FROM playlists") == 1)
        #expect(s1.counts["playlist"] == 1)
        // Without uids in the file the derived uid is stable, so a second import doesn't duplicate.
        _ = try await imp.run(try imp.inspect(files: [src.main]), options: ServerDBImportOptions())
        #expect(count(h, "SELECT COUNT(*) FROM playlists") == 1)
    }

    @Test func walFileIsReplayedAndMissingWalIsFine() async throws {
        let src = try makeServerDB(wal: true)
        defer { src.cleanup() }
        let (h, imp) = try phone()
        let without = try imp.inspect(files: [src.main])
        #expect(!without.hasWAL)
        #expect(without.counts["liked"] == 2)                       // main file alone = last checkpoint
        imp.discard(without)
        let with = try imp.inspect(files: [src.main, try #require(src.wal)])
        #expect(with.hasWAL && with.counts["liked"] == 3)
        _ = try await imp.run(with, options: ServerDBImportOptions())
        #expect(count(h, "SELECT COUNT(*) FROM liked WHERE provider_id='walwalwalwa'") == 1)
    }

    @Test func rejectsBadFilesWithTheExactCopy() throws {
        let (_, imp) = try phone()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func tempDirs() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []).filter { $0.hasPrefix("ytp-import-") }.count }
        let before = tempDirs()
        let text = dir.appendingPathComponent("a.sqlite3")
        try Data("hello world, not a database".utf8).write(to: text)
        #expect(throws: YTPError.badRequest("That file isn't a SQLite database.")) { try imp.inspect(files: [text]) }
        // A valid SQLite file that isn't a YTP database.
        let other = dir.appendingPathComponent("other.db")
        let o = try SQLiteDatabase(path: other.path)
        try o.execute("CREATE TABLE x(a)")
        _ = try? o.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(throws: YTPError.badRequest("That isn't a YTP server database.")) { try imp.inspect(files: [other]) }
        // Damaged: valid header, garbage afterwards.
        let src = try makeServerDB()
        defer { src.cleanup() }
        var data = try Data(contentsOf: src.main)
        for i in stride(from: 4096, to: data.count, by: 7) { data[i] = 0xAB }
        let bad = dir.appendingPathComponent("bad.sqlite3")
        try data.write(to: bad)
        do { _ = try imp.inspect(files: [bad]); Issue.record("expected failure") } catch let e as YTPError {
            #expect(e.message.hasPrefix("The database file is damaged (") || e.message == "That isn't a YTP server database.")
        }
        #expect(tempDirs() == before)   // every failed inspection removed its copy
    }
}
