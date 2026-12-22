import Foundation
import YTPCore
@testable import YTPData

/// In-memory implementation of endpoints E0–E8 with the server rules of docs/SYNC.md §4.5. It keeps its own SQLite
/// database created from the server's real schema plus the shared trigger SQL (`.server` flavor), so the triggers under
/// test are the ones the server runs.
final class FakeSyncServer: HTTPTransport, @unchecked Sendable {
    let db: SQLiteDatabase
    let codec: EntityCodec
    let lock = NSRecursiveLock()
    var token: String?
    var serverId = "9f1c2b7e0d4a4c55a1e3f0b2c6d7e8f9"
    var reachable = true
    var protocolVersion = 1
    var syncSupported = true
    var credentialsStore: [String: JSONValue] = [:]
    var cacheHours = 3
    var uploadsEnabled = true
    var cacheFiles: [String: (name: String, data: Data, mtime: Int)] = [:]
    private(set) var requests: [(method: String, path: String)] = []
    private(set) var pushBatches: [[SyncChange]] = []
    private(set) var downloads: [String] = []
    var failNextCredentialCalls = 0

    init(token: String? = nil, skewMs: Int64 = 0) throws {
        db = try SQLiteDatabase(path: nil)
        try db.executeScript(Schema.v1)
        self.token = token
        self.skewMs = skewMs
        codec = EntityCodec(db: db, mapThumbnails: false)
        try SyncSchema.migrateV2(db, flavor: .server)
        let base = "CAST((julianday('now') - 2440587.5) * 86400000.0 AS INTEGER) + \(skewMs)"
        try SyncSchema.ensureTriggers(db, flavor: .server, nowBaseSQL: base)
    }

    let skewMs: Int64
    var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) + skewMs }

    // Server-side "web" writes: plain SQL, tracked by the triggers.
    func exec(_ sql: String, _ p: [any SQLBindable] = []) { _ = try? db.execute(sql, p) }

    func seq() -> Int { Int((try? db.queryOne("SELECT seq FROM sync_counter WHERE id=1"))?[0].int ?? 0) }
    func count(_ sql: String, _ p: [any SQLBindable] = []) -> Int { Int((try? db.queryOne(sql, p))?[0].int ?? 0) }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try lock.withLock { try handle(request) }
    }

    private func json(_ v: JSONValue, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: v.encoded(), url: nil)
    }
    private func error(_ status: Int, _ code: String, _ msg: String = "error") -> HTTPResponse {
        json(["error": .string(msg), "code": .string(code)], status: status)
    }

    private func handle(_ r: HTTPRequest) throws -> HTTPResponse {
        if !reachable { throw YTPError.network("offline") }
        let comps = URLComponents(url: r.url, resolvingAgainstBaseURL: false)!
        let path = comps.path
        requests.append((r.method.rawValue, path))
        var query: [String: String] = [:]
        for q in comps.queryItems ?? [] { query[q.name] = q.value ?? "" }
        if path.hasSuffix("/api/auth/check") {
            let ok = token == nil || r.headers["Authorization"] == "Bearer \(token!)"
            return json(["authenticated": .bool(ok), "required": .bool(token != nil)])
        }
        if let t = token, r.headers["Authorization"] != "Bearer \(t)" { return error(401, "unauthorized", "unauthorized") }
        guard let apiRange = path.range(of: "/api/") else { return error(404, "not_found") }
        let route = String(path[apiRange.upperBound...])
        guard syncSupported else { return error(404, "not_found") }

        switch (r.method, route) {
        case (.get, "sync/info"):
            return json(infoJSON())
        case (.get, "sync/changes"):
            return changes(since: Int(query["since"] ?? "") ?? 0, limit: Int(query["limit"] ?? "") ?? 500)
        case (.post, "sync/push"):
            return try push(r)
        case (.get, "sync/credentials"), (.put, "sync/credentials"):
            guard token != nil else { return error(412, "no_access_token") }
            if failNextCredentialCalls > 0 { failNextCredentialCalls -= 1; return error(500, "boom") }
            return r.method == .get ? credentialsGet() : try credentialsPut(r)
        case (.get, "sync/cache"):
            return cacheList()
        default:
            if route.hasPrefix("sync/cache/") {
                let id = String(route.dropFirst("sync/cache/".count))
                guard EntityCodec.validId(id) else { return error(400, "invalid") }
                if r.method == .get { return cacheGet(id, r) }
                if r.method == .put { return cachePut(id, r) }
            }
            return error(404, "not_found")
        }
    }

    // MARK: info / changes

    func infoJSON() -> JSONValue {
        let files = cacheFiles.values
        return [
            "protocol": .number(Double(protocolVersion)), "serverId": .string(serverId), "seq": .number(Double(seq())),
            "minSeq": .number(Double(minSeq)), "serverTimeMs": .number(Double(nowMs)),
            "accessTokenConfigured": .bool(token != nil),
            "settingsKeys": .array(SettingsKey.syncedSettingsKeys.map { .string($0) }),
            "cache": ["available": true, "hours": .number(Double(cacheHours)), "files": .number(Double(files.count)),
                      "bytes": .number(Double(files.reduce(0) { $0 + $1.data.count })),
                      "uploads": .bool(uploadsEnabled && token != nil && cacheHours != 0), "maxUploadBytes": 209_715_200],
        ]
    }

    var minSeq = 0

    private func changes(since: Int, limit: Int) -> HTTPResponse {
        if since > 0 && since < minSeq { return error(410, "cursor_expired", "cursor expired") }
        let limit = max(1, min(1000, limit))
        let rows = (try? db.query("SELECT entity,key,seq,changed_at,deleted,origin FROM sync_index WHERE seq > ?1 ORDER BY seq LIMIT ?2", [since, limit + 1])) ?? []
        let page = rows.prefix(limit)
        var out: [JSONValue] = []
        for r in page {
            let entity = r[0].text ?? "", key = r[1].text ?? ""
            var deleted = (r[4].int ?? 0) != 0
            var data: JSONValue = .null
            if !deleted {
                switch codec.read(entity: entity, key: key) {
                case .data(let d): data = d
                default: deleted = true
                }
            }
            out.append(["seq": .number(Double(r[2].int ?? 0)), "entity": .string(entity), "key": .string(key), "deleted": .bool(deleted),
                        "changedAt": .number(Double(r[3].int ?? 0)), "origin": .string(r[5].text ?? ""), "data": data])
        }
        let next = page.last.flatMap { $0[2].int }.map { Int($0) } ?? since
        return json(["since": .number(Double(since)), "next": .number(Double(next)), "hasMore": .bool(rows.count > limit),
                     "minSeq": .number(Double(minSeq)), "serverTimeMs": .number(Double(nowMs)), "changes": .array(out)])
    }

    // MARK: push (§4.5)

    private func push(_ r: HTTPRequest) throws -> HTTPResponse {
        guard let req = try? JSONDecoder().decode(PushRequest.self, from: r.body ?? Data()) else { return error(400, "invalid") }
        if req.changes.count > 500 { return error(400, "invalid") }
        pushBatches.append(req.changes)
        var results: [JSONValue] = []
        for c in req.changes {
            let st = applyPush(c, device: req.deviceId)
            results.append(["entity": .string(c.entity), "key": .string(c.key), "status": .string(st.status),
                            "seq": st.seq.map { .number(Double($0)) } ?? .null, "error": st.error.map { .string($0) } ?? .null])
        }
        return json(["serverTimeMs": .number(Double(nowMs)), "results": .array(results)])
    }

    private func applyPush(_ c: SyncChange, device: String) -> (status: String, seq: Int?, error: String?) {
        if let err = EntityCodec.validate(c) { return ("invalid", nil, err) }
        let s = try? db.queryOne("SELECT changed_at, origin FROM sync_index WHERE entity=?1 AND key=?2", [c.entity, c.key])
        if let s {
            let at = s[0].int ?? 0
            if c.changedAt < at { return ("stale", nil, nil) }
            if c.changedAt == at {
                if s[1].text == device { return ("applied", seq(), nil) }
                return ("stale", nil, nil)
            }
        }
        do {
            try db.transaction {
                try db.execute("UPDATE sync_counter SET muted = 1 WHERE id = 1")
                _ = try codec.apply(c, now: Int(nowMs / 1000))
                try db.execute("UPDATE sync_counter SET muted = 0, seq = seq + 1 WHERE id = 1")
                try db.execute("""
                    INSERT INTO sync_index(entity,key,seq,changed_at,deleted,origin)
                    VALUES(?1,?2,(SELECT seq FROM sync_counter WHERE id=1),?3,?4,?5)
                    ON CONFLICT(entity,key) DO UPDATE SET seq=excluded.seq, changed_at=excluded.changed_at, deleted=excluded.deleted, origin=excluded.origin
                    """, [c.entity, c.key, c.changedAt, c.deleted ? 1 : 0, device])
            }
        } catch { return ("invalid", nil, "\(error)") }
        return ("applied", seq(), nil)
    }

    /// Daily prune of old tombstones (§4.8), with a cutoff of "everything".
    func pruneAllTombstones() {
        exec("UPDATE sync_counter SET min_seq = MAX(min_seq, (SELECT COALESCE(MAX(seq),0) FROM sync_index WHERE deleted=1)) WHERE id=1")
        minSeq = count("SELECT min_seq FROM sync_counter WHERE id=1")
        exec("DELETE FROM sync_index WHERE deleted=1")
    }

    // MARK: credentials

    /// Like the server: Last.fm counts as connected only with a session key (keys alone are not a sign-in).
    private func has(_ k: String) -> Bool {
        guard let b = credentialsStore[k] else { return false }
        if k == "lastfm" { return !(b["sessionKey"]?.stringValue ?? "").isEmpty }
        return true
    }

    private func credentialsGet() -> HTTPResponse {
        var out: [String: JSONValue] = [:]
        for s in CredentialSync.services { out[s] = credentialsStore[s] ?? .null }
        return json(.object(out))
    }

    var lastfmEnvKey: String?

    private func credentialsPut(_ r: HTTPRequest) throws -> HTTPResponse {
        guard let body = try? JSONValue.parse(r.body ?? Data()) else { return error(400, "invalid") }
        var out: [String: JSONValue] = [:]
        for s in CredentialSync.services {
            guard let block = body[s], !block.isNull else { out[s] = .null; continue }
            if has(s) { out[s] = "exists"; continue }
            if s == "lastfm", let env = lastfmEnvKey, block["apiKey"]?.stringValue != env { out[s] = "key_mismatch"; continue }
            credentialsStore[s] = block
            out[s] = "stored"
        }
        return json(.object(out))
    }

    // MARK: cache

    private func cacheList() -> HTTPResponse {
        let files = cacheFiles.sorted { $0.value.mtime > $1.value.mtime }.map { (id, f) -> JSONValue in
            ["videoId": .string(id), "name": .string(f.name), "bytes": .number(Double(f.data.count)), "mtime": .number(Double(f.mtime))]
        }
        return json(["available": true, "hours": .number(Double(cacheHours)), "uploads": .bool(uploadsEnabled && token != nil && cacheHours != 0),
                     "maxUploadBytes": 209_715_200, "files": .array(files)])
    }

    private func cacheGet(_ id: String, _ r: HTTPRequest) -> HTTPResponse {
        guard let f = cacheFiles[id] else { return error(404, "not_found") }
        downloads.append(id)
        let h = ["Content-Type": "audio/mpeg", "Last-Modified": "Tue, 01 Dec 2026 10:00:00 GMT", "Accept-Ranges": "bytes"]
        if let range = r.headers["Range"], range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            if parts.count == 2, parts[0] < f.data.count {
                let end = min(parts[1], f.data.count - 1)
                var hh = h; hh["Content-Range"] = "bytes \(parts[0])-\(end)/\(f.data.count)"
                return HTTPResponse(status: 206, headers: hh, body: f.data.subdata(in: parts[0]..<(end + 1)))
            }
        }
        return HTTPResponse(status: 200, headers: h, body: f.data)
    }

    var uploadedTracks: [String: String] = [:]

    private func cachePut(_ id: String, _ r: HTTPRequest) -> HTTPResponse {
        guard token != nil else { return error(412, "no_access_token") }
        guard uploadsEnabled else { return error(412, "uploads_disabled") }
        guard MediaID.isYouTubeId(id) else { return error(400, "invalid") }
        if cacheFiles[id] != nil { return json(["status": "exists"]) }
        let body = r.body ?? Data()
        guard StreamingSHA256Probe.hex(body) == r.headers["X-YTP-SHA256"] else { return error(400, "hash_mismatch") }
        guard body.count > 8, body.subdata(in: 4..<8) == Data("ftyp".utf8) else { return error(400, "not_mp4") }
        uploadedTracks[id] = r.headers["X-YTP-Track"]
        // "Transcode": the stored copy is an MP3-looking blob.
        let mp3 = Data([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 0]) + body
        let name = "Up Artist - Up Title [\(id)].mp3"
        cacheFiles[id] = (name, mp3, Int(Date().timeIntervalSince1970))
        return json(["status": "stored", "name": .string(name), "bytes": .number(Double(mp3.count))], status: 201)
    }
}

enum StreamingSHA256Probe {
    static func hex(_ d: Data) -> String { Digest.hex(Digest.sha256(d)) }
}
