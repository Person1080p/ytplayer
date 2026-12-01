import Foundation
import Testing
import YTPCore
@testable import YTPData

/// End to end against the REAL server, started by `ios/scripts/sync-e2e.sh` (docs/SYNC.md §10.3). Skipped unless
/// `YTP_SYNC_E2E=1`; the script exports YTP_SYNC_URL, YTP_SYNC_TOKEN, YTP_SYNC_E2E_M4A and YTP_SYNC_E2E_SEEDED.
private let e2eEnv = ProcessInfo.processInfo.environment

final class E2ECache: AudioCacheSyncing, @unchecked Sendable {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("e2e-cache-\(UUID().uuidString)", isDirectory: true)
    private let lock = NSLock()
    private var files: [String: LocalCacheFile] = [:]
    init() { try? FileManager.default.createDirectory(at: dir.appendingPathComponent("pinned"), withIntermediateDirectories: true) }
    func addPlayCopy(_ id: String, from src: URL) throws {
        let url = dir.appendingPathComponent("A - T [\(id)].m4a")
        try FileManager.default.copyItem(at: src, to: url)
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        lock.withLock { files[id] = LocalCacheFile(videoId: id, url: url, bytes: size, modified: Int(Date().timeIntervalSince1970), pinned: false) }
    }
    func syncInventory() async -> [LocalCacheFile] { lock.withLock { Array(files.values) } }
    func adoptPinned(videoId: String, from file: URL, fileName: String) async throws -> URL {
        let dest = dir.appendingPathComponent("pinned/\(fileName)")
        try FileManager.default.moveItem(at: file, to: dest)
        let size = (try FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
        lock.withLock { files[videoId] = LocalCacheFile(videoId: videoId, url: dest, bytes: size, modified: Int(Date().timeIntervalSince1970), pinned: true) }
        return dest
    }
    func removePinned(_ videoIds: Set<String>?) async {}
    func pinnedStats() async -> (files: Int, bytes: Int64) {
        lock.withLock { let p = files.values.filter(\.pinned); return (p.count, p.reduce(0) { $0 + $1.bytes }) }
    }
    var pinned: [LocalCacheFile] { lock.withLock { files.values.filter(\.pinned) } }
}

struct Web {
    let base: String, token: String, http = URLSessionTransport()
    func call(_ method: HTTPRequest.Method, _ path: String, _ body: JSONValue? = nil, auth: Bool = true) async throws -> (Int, JSONValue) {
        var h: [String: String] = auth ? ["Authorization": "Bearer \(token)"] : [:]
        var data: Data?
        if let body { data = body.encoded(); h["Content-Type"] = "application/json" }
        let r = try await http.send(HTTPRequest(method: method, url: URL(string: base + "/api" + path)!, headers: h, body: data, timeout: 30))
        return (r.status, (try? JSONValue.parse(r.body)) ?? .null)
    }
    func json(_ method: HTTPRequest.Method, _ path: String, _ body: JSONValue? = nil) async throws -> JSONValue {
        let (s, v) = try await call(method, path, body)
        #expect((200..<300).contains(s), "\(method) \(path) -> \(s)")
        return v
    }
}

@Suite("SyncServerE2E", .serialized, .enabled(if: e2eEnv["YTP_SYNC_E2E"] == "1"))
struct SyncServerE2E {
    let base = e2eEnv["YTP_SYNC_URL"] ?? "http://127.0.0.1:18080"
    let token = e2eEnv["YTP_SYNC_TOKEN"] ?? ""

    func makePhone(token: String?) throws -> (DataStore, SyncService, InMemorySecretStore, E2ECache) {
        let store = try DataStore(url: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("e2e-\(UUID().uuidString)/ytp.sqlite3"))
        let secrets = InMemorySecretStore()
        let s = ServerSettings(settings: store.settings, secrets: secrets)
        s.urls = [base]
        s.token = token
        let cache = E2ECache()
        let http = URLSessionTransport()
        let svc = SyncService(store: store, settings: store.settings, secrets: secrets, http: http, clock: SystemClock(), random: SystemRandom(),
                              changes: ChangeBroadcaster(), cache: cache, transfer: HTTPCacheTransfer(http: http), network: AlwaysUnmetered())
        return (store, svc, secrets, cache)
    }

    func n(_ db: SQLiteDatabase, _ sql: String, _ p: [any SQLBindable] = []) -> Int { Int((try? db.queryOne(sql, p))?[0].int ?? 0) }

    @Test func wrongTokenIsUnauthorizedAndRightTokenConnects() async throws {
        let (_, bad, _, _) = try makePhone(token: "definitely-wrong")
        #expect(await bad.syncNow().reachability == .unauthorized)
        let (_, good, _, _) = try makePhone(token: token)
        let st = await good.syncNow()
        #expect(st.reachability == .reachable)
        #expect(SyncStatusText.headline(st.reachability, activeURL: st.activeURL, hasToken: true).hasPrefix("Connected via 127.0.0.1"))
        #expect(await good.lastProbe()?.hasSuffix("auth/check HTTP 200, sync/info HTTP 200") == true)
        let info = try await SyncClient(http: URLSessionTransport(), deviceId: "e2edevice", token: token).info(base: base)
        #expect(info.protocolVersion == 1 && info.accessTokenConfigured)
    }

    @Test func fullRoundTrip() async throws {
        let web = Web(base: base, token: token)
        let (store, svc, secrets, cache) = try makePhone(token: token)
        let db = store.db
        let seeded = e2eEnv["YTP_SYNC_E2E_SEEDED"] == "1"
        let t = Int(Date().timeIntervalSince1970)

        // Phone: a like, a playlist with 3 items in a set order, a play, a pref.
        try db.execute("INSERT INTO tracks(video_id,title,artist,updated_at) VALUES('phoneLike01','Phone Song','Phone Artist',?1),('phoneTrk002','Two','X',?1),('phoneTrk003','Three','X',?1)", [t])
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','phoneLike01','Phone Song','Phone Artist','phoneLike01','matched',?1)", [t])
        try db.execute("INSERT INTO playlists(name,created_at,updated_at) VALUES('Phone list',?1,?1)", [t])
        let pid = db.lastInsertRowID
        for (i, v) in ["phoneTrk003", "phoneLike01", "phoneTrk002"].enumerated() {
            try db.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", [pid, i, v])
        }
        try db.execute("INSERT INTO history(video_id,played_at,source,profile) VALUES('phoneLike01',?1,'youtube','main')", [t])
        store.settings.set("prefs.import_pace", "very_slow")
        var st = await svc.syncNow()
        #expect(st.reachability == .reachable && st.pending == 0)

        // 2. The server's existing endpoints show them, in order.
        #expect(try await web.json(.get, "/library/liked").encoded().count > 0)
        #expect(String(decoding: try await web.json(.get, "/library/liked").encoded(), as: UTF8.self).contains("phoneLike01"))
        let lists = try await web.json(.get, "/playlists")
        let phoneList = try #require(lists.arrayValue?.first { $0["name"]?.stringValue == "Phone list" })
        let detail = try await web.json(.get, "/playlists/\(phoneList["id"]?.intValue ?? 0)")
        let order = detail["tracks"]?.arrayValue?.compactMap { $0["videoId"]?.stringValue }
        #expect(order == ["phoneTrk003", "phoneLike01", "phoneTrk002"])
        #expect(String(decoding: try await web.json(.get, "/history").encoded(), as: UTF8.self).contains("phoneLike01"))
        #expect(try await web.json(.get, "/status")["prefs"]?["importPace"]?.stringValue == "very_slow")
        if seeded {
            #expect(n(db, "SELECT COUNT(*) FROM liked WHERE provider_id='seedLike01'") == 1)
            #expect(n(db, "SELECT COUNT(*) FROM playlists WHERE name='Seed list'") == 1)
            #expect(n(db, "SELECT COUNT(*) FROM linked_playlists WHERE id='PLseed0001'") == 1)
        }

        // 3. Web-side edits through the existing endpoints reach the phone, with nothing left pending.
        let pending0 = n(db, "SELECT COUNT(*) FROM sync_index WHERE pending=1")
        #expect(pending0 == 0)
        let phoneListId = phoneList["id"]?.intValue ?? 0
        let reversed = (detail["tracks"]?.arrayValue ?? []).reversed().map { $0 }
        _ = try await web.json(.put, "/playlists/\(phoneListId)", ["tracks": .array(reversed)])
        _ = try await web.json(.put, "/tracks/phoneLike01/liked", ["liked": false, "track": ["videoId": "phoneLike01", "title": "Phone Song", "artist": "Phone Artist"]])
        _ = try await web.json(.post, "/linked-playlists", ["id": "PLe2eweb001", "title": "Web linked"])
        _ = try await web.json(.put, "/prefs", ["scrobble": false, "reportYoutube": true, "loveOnLastfm": true, "lastfmSync": "off", "logYoutube": false,
                                                 "importPace": "original", "deezer": false, "audioCacheHours": -1])
        st = await svc.syncNow()
        #expect(st.pending == 0)
        #expect(n(db, "SELECT COUNT(*) FROM liked WHERE provider_id='phoneLike01'") == 0)
        #expect(try db.query("SELECT video_id FROM playlist_items WHERE playlist_id=(SELECT id FROM playlists WHERE name='Phone list') ORDER BY pos").compactMap { $0[0].text }.prefix(3) == ["phoneTrk002", "phoneLike01", "phoneTrk003"])
        #expect(n(db, "SELECT COUNT(*) FROM linked_playlists WHERE id='PLe2eweb001'") == 1)
        #expect(store.settings.string("prefs.import_pace") == "original" && store.settings.string("prefs.scrobble") == "0")

        // 4. Deletes both ways.
        try db.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [pid])
        try db.execute("DELETE FROM playlists WHERE id=?1", [pid])
        try db.execute("DELETE FROM linked_playlists WHERE id='PLe2eweb001'")
        _ = try await web.json(.post, "/playlists", ["name": "Web only", "tracks": []])
        st = await svc.syncNow()
        #expect(!String(decoding: try await web.json(.get, "/playlists").encoded(), as: UTF8.self).contains("Phone list"))
        #expect(!String(decoding: try await web.json(.get, "/linked-playlists").encoded(), as: UTF8.self).contains("PLe2eweb001"))
        let webOnly = try #require(try await web.json(.get, "/playlists").arrayValue?.first { $0["name"]?.stringValue == "Web only" })
        #expect(n(db, "SELECT COUNT(*) FROM playlists WHERE name='Web only'") == 1)
        _ = try await web.json(.delete, "/playlists/\(webOnly["id"]?.intValue ?? 0)")
        st = await svc.syncNow()
        #expect(n(db, "SELECT COUNT(*) FROM playlists WHERE name='Web only'") == 0 && st.pending == 0)

        // 5. Push idempotency: resend a batch under the same device id.
        try db.execute("INSERT INTO liked(provider,provider_id,title,artist,video_id,status,added_at) VALUES('local','idemLike001','Idem','A','idemLike001','matched',?1)", [t])
        let change = (EntityCodec(db: db).read(entity: "liked", key: "local\u{1F}idemLike001"))
        guard case .data(let data) = change else { Issue.record("no data"); return }
        let at = try #require(try db.queryOne("SELECT changed_at FROM sync_index WHERE key=?1", ["local\u{1F}idemLike001"])?[0].int)
        let dev = store.settings.string("sync.device_id") ?? "e2edevice"
        let client = SyncClient(http: URLSessionTransport(), deviceId: dev, token: token)
        let req = PushRequest(deviceId: dev, changes: [SyncChange(entity: "liked", key: "local\u{1F}idemLike001", deleted: false, changedAt: at, data: data)])
        let r1 = try await client.push(base: base, req), r2 = try await client.push(base: base, req)
        #expect(r1.results.first?.status == "applied" && ["applied", "stale"].contains(r2.results.first?.status ?? ""))
        let pulled = try await client.changes(base: base, since: 0, limit: 1000)
        #expect(pulled.changes.filter { $0.key == "local\u{1F}idemLike001" }.count == 1)
        await svc.syncNow()
        #expect(n(db, "SELECT COUNT(*) FROM liked WHERE provider_id='idemLike001'") == 1)

        // 6. Credentials.
        #expect(try await client.credentials(base: base).plex == nil)
        let put1 = try await client.putCredentials(base: base, ["plex": ["url": "http://127.0.0.1:9", "token": "t"]])
        let put2 = try await client.putCredentials(base: base, ["plex": ["url": "http://127.0.0.1:9", "token": "t"]])
        #expect(put1["plex"] == "stored" && put2["plex"] == "exists")
        #expect(try await client.credentials(base: base).plex?["token"]?.stringValue == "t")
        // The phone's own sign-in server address is "secure" only over https/Tailscale; allow http for this loopback run.
        store.settings.set("sync.credentials_http", "1")
        st = await svc.syncNow()
        #expect(st.credentials == .ok)
        #expect(secrets.secret(SecretKey.plexToken) == "t")

        // 7. Cache.
        if let m4a = e2eEnv["YTP_SYNC_E2E_M4A"] {
            let id = "dQw4w9WgXcQ"
            #expect(try await client.cacheListing(base: base).files.isEmpty)
            let src = URL(fileURLWithPath: m4a)
            let sha = try StreamingSHA256.hexOfFile(src)
            let up = try client.cacheUploadRequest(base: base, videoId: id, sha256: sha, track: Track(videoId: id, title: "E2E Tone", artist: "Script"))
            let resp = try await HTTPCacheTransfer(http: URLSessionTransport()).upload(up, file: src)
            #expect(resp.status == 201, "upload: \(resp.text)")
            let listing = try await client.cacheListing(base: base)
            let file = try #require(listing.files.first { $0.videoId == id })
            #expect(file.name.hasSuffix("[\(id)].mp3"))
            // CacheSync downloads into pinned/ with the size matched.
            store.settings.set("sync.cache_download", "1")
            await svc.syncNow()
            let pinned = try #require(cache.pinned.first { $0.videoId == id })
            #expect(pinned.bytes == file.bytes && pinned.url.pathExtension == "mp3")
            // Range request, wrong SHA, traversal.
            let rr = try await URLSessionTransport().send(HTTPRequest(url: URL(string: base + "/api/sync/cache/\(id)")!, headers: ["Authorization": "Bearer \(token)", "Range": "bytes=0-99"]))
            #expect(rr.status == 206 && rr.body.count == 100)
            let bad = try client.cacheUploadRequest(base: base, videoId: "aaaaaaaaaaa", sha256: String(repeating: "0", count: 64), track: nil)
            #expect(try await HTTPCacheTransfer(http: URLSessionTransport()).upload(bad, file: src).status == 400)
            let trav = HTTPRequest(method: .put, url: URL(string: base + "/api/sync/cache/%2E%2E%2Fetc")!, headers: ["Authorization": "Bearer \(token)", "X-YTP-SHA256": sha], body: Data("x".utf8))
            #expect(try await URLSessionTransport().send(trav).status == 400)
        }
        try? cache.pinned.forEach { try FileManager.default.removeItem(at: $0.url) }
    }

    /// A server DB built by the server's own migrations in the script's temp data dir (and seeded through the web API,
    /// never the user's real file) goes through ServerDBImporter, then syncs with that same server twice: nothing doubles.
    @Test func importedServerDBThenTwoSyncsMakesNoDuplicates() async throws {
        guard let dataDir = e2eEnv["YTP_SYNC_E2E_DATA"] else { return }
        let web = Web(base: base, token: token)
        let t = Int(Date().timeIntervalSince1970)
        for (i, id) in ["impSong0001", "impSong0002"].enumerated() {
            _ = try await web.json(.put, "/tracks/\(id)/liked", ["liked": true, "track": ["videoId": .string(id), "title": .string("Imp \(i)"), "artist": "Imp Artist"]])
        }
        _ = try await web.json(.post, "/playlists", ["name": "Imp list", "tracks": [["videoId": "impSong0001", "title": "Imp 0", "artist": "Imp Artist"], ["videoId": "impSong0002", "title": "Imp 1", "artist": "Imp Artist"]]])
        // Snapshot the live temp DB (main + WAL) into a scratch dir, like the document picker would.
        let snap = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("e2e-srvdb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: snap, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: snap) }
        var files: [URL] = []
        for name in ["ytp.sqlite3", "ytp.sqlite3-wal"] {
            let src = URL(fileURLWithPath: dataDir).appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            let dst = snap.appendingPathComponent(name)
            try FileManager.default.copyItem(at: src, to: dst)
            files.append(dst)
        }
        let (store, svc, secrets, _) = try makePhone(token: token)
        let importer = ServerDBImporter(store: store, settings: store.settings, secrets: secrets, changes: ChangeBroadcaster(), sync: svc)
        let insp = try importer.inspect(files: files)
        #expect((insp.counts["liked"] ?? 0) >= 2)
        _ = try await importer.run(insp, options: ServerDBImportOptions(mode: .merge, importSignIns: false))
        let db = store.db
        func snapshot() -> [Int] {
            [n(db, "SELECT COUNT(*) FROM liked"), n(db, "SELECT COUNT(*) FROM playlists"), n(db, "SELECT COUNT(*) FROM playlist_items"),
             n(db, "SELECT COUNT(*) FROM history"), n(db, "SELECT COUNT(*) FROM linked_playlists")]
        }
        func dupes() -> Int {
            n(db, "SELECT COUNT(*) FROM (SELECT 1 FROM liked GROUP BY provider, provider_id HAVING COUNT(*)>1)")
            + n(db, "SELECT COUNT(*) FROM (SELECT 1 FROM playlists GROUP BY name HAVING COUNT(*)>1)")
            + n(db, "SELECT COUNT(*) FROM (SELECT 1 FROM playlist_items GROUP BY playlist_id, pos HAVING COUNT(*)>1)")
            + n(db, "SELECT COUNT(*) FROM (SELECT 1 FROM history GROUP BY video_id, played_at, profile HAVING COUNT(*)>1)")
        }
        let afterImport = snapshot()
        #expect(afterImport[0] >= 2 && afterImport[1] >= 1)
        let s1 = await svc.syncNow()
        #expect(s1.reachability == .reachable)
        let after1 = snapshot()
        let s2 = await svc.syncNow()
        #expect(s2.reachability == .reachable && s2.pending == 0)
        let after2 = snapshot()
        #expect(after1 == after2, "second sync changed counts: \(after1) -> \(after2)")
        #expect(after1 == afterImport, "sync after import changed counts: \(afterImport) -> \(after1)")
        #expect(dupes() == 0)
        #expect(n(db, "SELECT COUNT(*) FROM playlists WHERE name='Imp list'") == 1)
        // The server still has exactly one of each.
        let lists = try await web.json(.get, "/playlists")
        #expect(lists.arrayValue?.filter { $0["name"]?.stringValue == "Imp list" }.count == 1)
        _ = t
    }
}
