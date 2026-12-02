import Foundation
import Testing
import YTPCore
@testable import YTPData

/// Not real crypto: reversible and password-checked, so the tests exercise the plumbing (the iOS side uses PBKDF2 + AES-GCM).
struct FakeBackupCrypto: BackupCrypto {
    func seal(_ plaintext: Data, password: String) throws -> Data {
        Data("FAKE:\(password):".utf8) + plaintext.reversed()
    }
    func open(_ sealed: Data, password: String) throws -> Data {
        let head = Data("FAKE:\(password):".utf8)
        guard sealed.starts(with: head) else { throw BackupError.wrongPassword }
        return Data(sealed.dropFirst(head.count).reversed())
    }
}

final class MemPrefs: BackupPrefsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: JSONValue]
    init(_ v: [String: JSONValue] = [:]) { values = v }
    var all: [String: JSONValue] { lock.withLock { values } }
    func exportPrefs() -> [String: JSONValue] { all }
    func importPrefs(_ v: [String: JSONValue], overwrite: Bool) {
        lock.withLock { for (k, x) in v where overwrite || values[k] == nil { values[k] = x } }
    }
}

/// One phone: a file-backed data store plus the backup service around it.
final class BackupRig: @unchecked Sendable {
    let dir: URL
    let store: DataStore
    let secrets = InMemorySecretStore()
    let prefs: MemPrefs
    let changes = ChangeBroadcaster()
    let clock: ManualClock
    let service: BackupService
    var db: SQLiteDatabase { store.db }

    init(prefs: [String: JSONValue] = [:], cached: [String] = [], at date: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        clock = ManualClock(date)
        store = try DataStore(url: dir.appendingPathComponent("ytp.sqlite3"), clock: clock)
        self.prefs = MemPrefs(prefs)
        service = BackupService(store: store, secrets: secrets, prefs: self.prefs, crypto: FakeBackupCrypto(), changes: changes, clock: clock,
                                version: BuildVersion(version: "1.2.3", build: "45"), cachedVideoIds: { cached },
                                timeZone: TimeZone(identifier: "UTC")!)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func populate() throws {
        try db.execute("INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES('aaaaaaaaaaa','One','A','Alb',100,NULL,50),('bbbbbbbbbbb','Two','B',NULL,NULL,NULL,50)")
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','aaaaaaaaaaa','One','A','aaaaaaaaaaa','matched',1000),('spotify','sp1','S','X',NULL,'unmatched',2000)")
        try db.execute("INSERT INTO playlists(name,created_at,updated_at) VALUES('Road',10,20)")
        try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,'aaaaaaaaaaa'),(1,1,'bbbbbbbbbbb')")
        try db.execute("INSERT INTO history(video_id,played_at,source,profile) VALUES('aaaaaaaaaaa',3000,'youtube','main'),('bbbbbbbbbbb',3100,'plex','fresh')")
        try db.execute("INSERT INTO linked_playlists(id,title,added_at) VALUES('PLabc','Linked',7)")
        try db.execute("INSERT INTO spotify_playlists(id,name,count,data,synced_at,added_at) VALUES('SP1','Sp',0,'{}',9,8)")
        try db.execute("INSERT INTO api_cache(key,value,expires_at) VALUES('k','v',9999999999)")
        let kv = store.settings
        kv.set("queue.state", #"{"items":["aaaaaaaaaaa","bbbbbbbbbbb"],"index":1,"position":42.5}"#)
        kv.set("queue.state.fresh", #"{"items":[],"index":0}"#)
        kv.set(SettingsKey.profileActive, "fresh")
        kv.set(SettingsKey.importPace, "fast")
        kv.set(SettingsKey.deviceCrossfade, "5")
        kv.set(SettingsKey.syncCursor, "77")
        kv.set(SettingsKey.syncServerId, "srv-1")
        kv.set(SettingsKey.syncFirstDone, "1")
        kv.set("plex.token", "LEAKED")   // must never reach the snapshot
        _ = try? db.execute("UPDATE sync_index SET pending = 0")
    }

    func count(_ table: String) -> Int { Int((try? db.queryOne("SELECT COUNT(*) FROM \(table)"))??[0].int ?? -1) }

    func archive(_ options: BackupOptions = BackupOptions()) throws -> URL {
        let url = dir.appendingPathComponent("out-\(UUID().uuidString).ytpbackup")
        try service.makeArchive(at: url, options: options)
        return url
    }
}

@Suite("Backup and restore", .serialized)
struct BackupTests {
    @Test func roundTripReplace() async throws {
        let a = try BackupRig(prefs: ["ytp.lastRefresh": .number(5), "ytp.flag": .bool(true)], cached: ["bbbbbbbbbbb", "aaaaaaaaaaa"])
        try a.populate()
        let file = try a.archive()

        let b = try BackupRig()
        try b.db.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','zzzzzzzzzzz','Old','O','unmatched',1)")
        let insp = try b.service.inspect(archive: file)
        #expect(insp.manifest.counts["liked"] == 2)
        #expect(insp.manifest.counts["playlist_items"] == 2)
        #expect(insp.manifest.cachedVideoIds == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        #expect(insp.manifest.profiles == ["fresh", "main"])
        #expect(insp.manifest.appVersion == "1.2.3" && insp.manifest.appBuild == "45")
        #expect(insp.manifest.schemaVersion == Schema.version && insp.manifest.format == BackupFormat.version)
        #expect(!insp.hasSecrets)

        let summary = try await b.service.restore(insp, options: BackupRestoreOptions(mode: .replace))
        #expect(summary.needsRestart)
        for t in ["tracks", "liked", "playlists", "playlist_items", "history", "linked_playlists", "spotify_playlists"] {
            #expect(b.count(t) == a.count(t), "\(t)")
        }
        #expect(b.count("liked") == 2)
        #expect(b.store.settings.string("queue.state") == a.store.settings.string("queue.state"))
        #expect(b.store.settings.string("queue.state.fresh") != nil)
        #expect(b.store.settings.string(SettingsKey.profileActive) == "fresh")
        #expect(b.store.settings.string(SettingsKey.deviceCrossfade) == "5")
        #expect(b.prefs.all == a.prefs.all)
        // Caches and secrets stayed out of the snapshot.
        #expect(b.count("api_cache") == 0)
        #expect(b.store.settings.string("plex.token") == nil)
        // The restored connection is still WAL and writable, and the triggers survived.
        #expect(try b.db.queryOne("PRAGMA journal_mode")?[0].text == "wal")
        try b.db.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','new','N','N','unmatched',5)")
        #expect(b.count("sync_index") > 0)
        #expect(try b.db.queryOne("PRAGMA quick_check")?[0].text == "ok")
    }

    @Test func replaceResetsSyncBinding() async throws {
        let a = try BackupRig()
        try a.populate()
        let b = try BackupRig()
        b.store.settings.set(SettingsKey.syncDeviceId, "this-device")
        let insp = try b.service.inspect(archive: try a.archive())
        _ = try await b.service.restore(insp, options: BackupRestoreOptions())
        let kv = b.store.settings
        #expect(kv.string(SettingsKey.syncCursor) == nil)
        #expect(kv.string(SettingsKey.syncServerId) == nil)
        #expect(kv.string(SettingsKey.syncFirstDone) == nil)
        #expect(kv.string(SettingsKey.syncDeviceId) == "this-device")
        let rows = Int(try b.db.queryOne("SELECT COUNT(*) FROM sync_index")?[0].int ?? 0)
        let pending = Int(try b.db.queryOne("SELECT COUNT(*) FROM sync_index WHERE pending = 1")?[0].int ?? 0)
        #expect(rows > 0 && pending == rows)
        // No tombstone was invented by the swap: nothing is marked deleted.
        #expect(try b.db.queryOne("SELECT COUNT(*) FROM sync_index WHERE deleted = 1")?[0].int == 0)
    }

    @Test func snapshotIsConsistentWhileWriting() async throws {
        let a = try BackupRig()
        let stop = ManagedFlag()
        let writer = Thread {
            var i = 0
            while !stop.value {
                i += 1
                // Two tables change together in one transaction: any consistent snapshot has equal counts.
                try? a.db.transaction {
                    try a.db.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local',?1,'T','A','unmatched',?2)", ["id\(i)", i])
                    try a.db.execute("INSERT INTO history(video_id,played_at,source,profile) VALUES(?1,?2,'youtube','main')", ["id\(i)", i])
                }
            }
        }
        writer.start()
        defer { stop.value = true }
        for n in 0..<8 {
            let file = a.dir.appendingPathComponent("snap\(n).ytpbackup")
            try a.service.makeArchive(at: file)
            let insp = try a.service.inspect(archive: file)
            let snap = try SQLiteDatabase(path: insp.databaseURL.path, wal: false)
            #expect(try snap.queryOne("PRAGMA integrity_check")?[0].text == "ok")
            let l = try snap.queryOne("SELECT COUNT(*) FROM liked")?[0].int
            let h = try snap.queryOne("SELECT COUNT(*) FROM history")?[0].int
            #expect(l == h)
            #expect(insp.manifest.counts["liked"] == insp.manifest.counts["history"])
            a.service.discard(insp)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test func olderSchemaBackupMigrates() async throws {
        // A v1 database (no sync tables, no playlist uids) packed the way the first release would have.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("v1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("ytp.sqlite3")
        do {
            let old = try SQLiteDatabase(path: dbURL.path, wal: false)
            try old.executeScript(Schema.v1)
            try old.executeScript("PRAGMA user_version = 1")
            try old.execute("INSERT INTO playlists(name,created_at,updated_at) VALUES('Old list',1,2),('Other',1,2)")
            try old.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,'aaaaaaaaaaa')")
            try old.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','x','X','Y','unmatched',100)")
            try old.execute("INSERT INTO settings(key,value) VALUES('queue.state','{\"position\":9}')")
        }
        let manifest = BackupManifest(appVersion: "0.9", appBuild: "1", schemaVersion: 1, createdAt: 1, profiles: ["main"], counts: [:], cachedVideoIds: [], hasSecrets: false)
        let file = dir.appendingPathComponent("old.ytpbackup")
        try ZipWriter.write([(BackupFormat.manifestName, try JSONEncoder().encode(manifest)), (BackupFormat.databaseName, try Data(contentsOf: dbURL))], to: file)

        let b = try BackupRig()
        let insp = try b.service.inspect(archive: file)
        #expect(insp.schemaIsOlder)
        _ = try await b.service.restore(insp, options: BackupRestoreOptions())
        #expect(try b.db.queryOne("PRAGMA user_version")?[0].int == Int64(Schema.version))
        #expect(b.count("playlists") == 2)
        #expect(try b.db.queryOne("SELECT COUNT(*) FROM playlists WHERE uid IS NOT NULL AND length(uid) = 32")?[0].int == 2)
        #expect(b.count("sync_index") >= 3)
        #expect(b.store.settings.string("queue.state") == #"{"position":9}"#)
    }

    @Test func pruneKeepsNewestSevenOfOurFilesOnly() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("prune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var ours: [String] = []
        for d in 1...10 {
            let n = "YTP Backup 2026-11-\(String(format: "%02d", d)) 0300.ytpbackup"
            ours.append(n)
            try Data("x".utf8).write(to: dir.appendingPathComponent(n))
        }
        let others = ["notes.txt", "Vacation.ytpbackup", "YTP Backup copy.ytpbackup", "YTP Backup 2026-11-01 0300.zip", "photo.jpg"]
        for o in others { try Data("x".utf8).write(to: dir.appendingPathComponent(o)) }
        let deleted = BackupService.prune(directory: dir)
        #expect(deleted == Array(ours.prefix(3)))
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(left == Set(ours.suffix(7)).union(others))
        #expect(BackupService.prune(directory: dir).isEmpty)
    }

    @Test func createWritesNamedFileAndPrunesOnlyAfter() throws {
        let a = try BackupRig()
        try a.populate()
        let out = a.dir.appendingPathComponent("dest")
        let r = try a.service.create(in: out)
        #expect(r.name == BackupFormat.fileName(for: a.clock.now(), timeZone: TimeZone(identifier: "UTC")!))
        #expect(r.name == "YTP Backup 2027-01-15 0800.ytpbackup")
        #expect(r.size > 0 && FileManager.default.fileExists(atPath: r.url.path))
        #expect(BackupFormat.isOurs(r.name))
        // Name format
        #expect(BackupFormat.fileName(for: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "UTC")!) == "YTP Backup 1970-01-01 0000.ytpbackup")
    }

    @Test func manifestValidationErrors() throws {
        let a = try BackupRig()
        try a.populate()
        let tmp = a.dir
        func zip(_ entries: [(String, Data)]) throws -> URL {
            let u = tmp.appendingPathComponent("v-\(UUID().uuidString).ytpbackup")
            try ZipWriter.write(entries.map { (name: $0.0, data: $0.1) }, to: u)
            return u
        }
        func manifest(format: Int = 1, schema: Int = Schema.version) -> Data {
            let m = BackupManifest(format: format, appVersion: "1", appBuild: "1", schemaVersion: schema, createdAt: 1, profiles: [], counts: [:], cachedVideoIds: [], hasSecrets: false)
            return (try? JSONEncoder().encode(m)) ?? Data()
        }
        let junk = tmp.appendingPathComponent("junk.ytpbackup")
        try Data("hello".utf8).write(to: junk)
        #expect(throws: BackupError.notABackup) { try a.service.inspect(archive: junk) }
        #expect(throws: BackupError.notABackup) { try a.service.inspect(archive: tmp.appendingPathComponent("missing.ytpbackup")) }
        #expect(throws: BackupError.notABackup) { try a.service.inspect(archive: try zip([("other.txt", Data("x".utf8))])) }
        #expect(throws: BackupError.manifestInvalid) { try a.service.inspect(archive: try zip([(BackupFormat.manifestName, Data("{nope".utf8))])) }
        #expect(throws: BackupError.unsupportedFormat(9)) { try a.service.inspect(archive: try zip([(BackupFormat.manifestName, manifest(format: 9))])) }
        #expect(throws: BackupError.newerSchema(Schema.version + 1)) {
            try a.service.inspect(archive: try zip([(BackupFormat.manifestName, manifest(schema: Schema.version + 1))]))
        }
        #expect(throws: BackupError.missingDatabase) { try a.service.inspect(archive: try zip([(BackupFormat.manifestName, manifest())])) }
        #expect(throws: BackupError.damagedDatabase("not a database")) {
            try a.service.inspect(archive: try zip([(BackupFormat.manifestName, manifest()), (BackupFormat.databaseName, Data("not sqlite at all, really".utf8))]))
        }
        #expect(BackupError.wrongPassword.userMessage.contains("password"))
    }

    @Test func secretsAreOptInAndPasswordProtected() async throws {
        let a = try BackupRig()
        try a.populate()
        a.secrets.setSecret(SecretKey.plexToken, "PLEXTOK")
        a.secrets.setSecret(SecretKey.ytmusicCookie, "COOKIE")
        a.secrets.setSecret(SecretKey.syncServerToken, "SRV")
        a.store.settings.set(SettingsKey.plexURL, "http://plex:32400")

        // Default: no secrets anywhere in the file.
        let plain = try a.archive()
        #expect(!(try Data(contentsOf: plain)).contains(Data("PLEXTOK".utf8)))
        #expect(try a.service.inspect(archive: plain).hasSecrets == false)

        #expect(throws: BackupError.passwordRequired) { try a.archive(BackupOptions(includeSecrets: true, password: "")) }
        let sealed = try a.archive(BackupOptions(includeSecrets: true, password: "hunter2"))
        #expect(!(try Data(contentsOf: sealed)).contains(Data("PLEXTOK".utf8)))

        let b = try BackupRig()
        var insp = try b.service.inspect(archive: sealed)
        #expect(insp.hasSecrets && insp.manifest.hasSecrets)
        await #expect(throws: BackupError.passwordRequired) { try await b.service.restore(insp, options: BackupRestoreOptions(restoreSecrets: true)) }
        insp = try b.service.inspect(archive: sealed)
        await #expect(throws: BackupError.wrongPassword) { try await b.service.restore(insp, options: BackupRestoreOptions(restoreSecrets: true, password: "wrong")) }
        // A wrong password changed nothing.
        #expect(b.count("liked") == 0 && b.secrets.secret(SecretKey.plexToken) == nil)
        insp = try b.service.inspect(archive: sealed)
        let s = try await b.service.restore(insp, options: BackupRestoreOptions(restoreSecrets: true, password: "hunter2"))
        #expect(s.secretsRestored == 3)
        #expect(b.secrets.secret(SecretKey.plexToken) == "PLEXTOK")
        #expect(b.secrets.secret(SecretKey.ytmusicCookie) == "COOKIE")
        #expect(b.secrets.secret(SecretKey.syncServerToken) == "SRV")
        #expect(b.store.settings.string(SettingsKey.plexURL) == "http://plex:32400")

        // Not opting in to the sign-ins leaves no ghost sign-in fields behind.
        let c = try BackupRig()
        let insp2 = try c.service.inspect(archive: sealed)
        _ = try await c.service.restore(insp2, options: BackupRestoreOptions(restoreSecrets: false))
        #expect(c.secrets.secret(SecretKey.plexToken) == nil)
        #expect(c.store.settings.string(SettingsKey.plexURL) == nil)
    }

    @Test func mergeKeepsBothAndReplaceDropsLocal() async throws {
        let a = try BackupRig(prefs: ["ytp.x": .string("from-backup"), "ytp.y": .string("backup-only")])
        try a.populate()
        let file = try a.archive()

        func local() throws -> BackupRig {
            let b = try BackupRig(prefs: ["ytp.x": .string("local")])
            try b.db.execute("INSERT INTO tracks(video_id,title,artist,updated_at) VALUES('ccccccccccc','Three','C',1)")
            try b.db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','ccccccccccc','Three','C','ccccccccccc','matched',500)")
            b.store.settings.set("queue.state", #"{"mine":true}"#)
            b.store.settings.set(SettingsKey.syncServerId, "keep-me")
            return b
        }

        let merged = try local()
        let m = try await merged.service.restore(try merged.service.inspect(archive: file), options: BackupRestoreOptions(mode: .merge))
        #expect(!m.needsRestart)
        #expect(merged.count("liked") == 3)               // 2 from the backup + 1 local
        #expect(merged.count("playlists") == 1)
        #expect(merged.count("history") == 2)
        #expect(merged.store.settings.string("queue.state") == #"{"mine":true}"#)   // merge keeps the live queue
        #expect(merged.store.settings.string(SettingsKey.syncServerId) == "keep-me")
        #expect(merged.prefs.all["ytp.x"] == .string("local") && merged.prefs.all["ytp.y"] == .string("backup-only"))
        // Merging twice adds nothing.
        _ = try await merged.service.restore(try merged.service.inspect(archive: file), options: BackupRestoreOptions(mode: .merge))
        #expect(merged.count("liked") == 3 && merged.count("playlists") == 1 && merged.count("history") == 2)
        // Imported rows are pending, so the next sync pushes them.
        #expect(try merged.db.queryOne("SELECT COUNT(*) FROM sync_index WHERE pending = 1")?[0].int ?? 0 > 0)

        let replaced = try local()
        let r = try await replaced.service.restore(try replaced.service.inspect(archive: file), options: BackupRestoreOptions(mode: .replace))
        #expect(r.needsRestart)
        #expect(replaced.count("liked") == 2)
        #expect(try replaced.db.queryOne("SELECT COUNT(*) FROM liked WHERE provider_id = 'ccccccccccc'")?[0].int == 0)
        #expect(replaced.prefs.all["ytp.x"] == .string("from-backup"))
        #expect(replaced.store.settings.string(SettingsKey.syncServerId) == nil)
    }

    @Test func freshInstallDetectionAndSchedule() throws {
        let a = try BackupRig()
        #expect(a.service.isLibraryEmpty())
        try a.db.execute("INSERT INTO history(video_id,played_at,source,profile) VALUES('aaaaaaaaaaa',1,'youtube','main')")
        #expect(!a.service.isLibraryEmpty())
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(BackupSchedule.isDue(last: nil, now: now))
        #expect(!BackupSchedule.isDue(last: now.addingTimeInterval(-3600), now: now))
        #expect(BackupSchedule.isDue(last: now.addingTimeInterval(-25 * 3600), now: now))
    }

    @Test func zipWriterRoundTripsThroughReader() throws {
        let u = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("z-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: u) }
        let big = Data((0..<100_000).map { UInt8($0 % 251) })
        try ZipWriter.write([("a.txt", Data("héllo".utf8)), ("dir/b.bin", big), ("empty", Data())], to: u)
        let entries = try Zip.entries(Array(try Data(contentsOf: u)))
        #expect(entries.map(\.name) == ["a.txt", "dir/b.bin", "empty"])
        #expect(Data(entries[0].data) == Data("héllo".utf8) && Data(entries[1].data) == big && entries[2].data.isEmpty)
        #expect(ZipWriter.crc32(Data("123456789".utf8)) == 0xCBF43926)
    }
}

final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

private extension Data {
    func contains(_ other: Data) -> Bool { range(of: other) != nil }
}
