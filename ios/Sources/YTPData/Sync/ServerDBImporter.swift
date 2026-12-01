import Foundation
import YTPCore

public struct ServerDBInspection: Sendable {
    /// Rows per synced table that exist in the file.
    public var counts: [String: Int]
    public var hasWAL: Bool
    public var missingTables: [String]
    /// Subset of "plex", "lastfm", "jellyfin" that the file holds a sign-in for.
    public var signInsAvailable: [String]
    public var serverId: String?
    /// Shown on the inspection screen when `hasWAL` is false.
    public static let walNote = "Changes from the last few minutes may be missing if the server was running. Stop the server or also pick ytp.sqlite3-wal to include them."
    public static let secretsNote = "This file contains your sign-ins; delete it from Files when done."

    let workDir: URL
    let db: SQLiteDatabase
}

public struct ServerDBImportOptions: Sendable {
    public enum Mode: Sendable { case merge, replace }
    public var mode: Mode
    public var importSignIns: Bool
    public init(mode: Mode = .merge, importSignIns: Bool = false) { self.mode = mode; self.importSignIns = importSignIns }
}

public struct ServerDBImportSummary: Sendable, Equatable {
    /// Rows applied per entity (liked, playlist, linked, spotify, history, setting, tracks, ...).
    public var counts: [String: Int] = [:]
    public var warnings: [String] = []
}

/// Imports the server's `ytp.sqlite3` into the phone's schema (docs/SYNC.md §5). It works on a copy in a temp dir that is
/// deleted when the import ends (or `discard` is called), because the file holds secrets. The YouTube cookie
/// (`ytmusic.*`) is never read.
public final class ServerDBImporter: Sendable {
    let store: DataStore
    let kv: any KeyValueStore
    let secrets: any SecretStore
    let changes: ChangeBroadcaster
    let clock: any Clock
    let sync: SyncService?

    public init(store: DataStore, settings: any KeyValueStore, secrets: any SecretStore, changes: ChangeBroadcaster,
                clock: any Clock = SystemClock(), sync: SyncService? = nil) {
        self.store = store; self.kv = settings; self.secrets = secrets; self.changes = changes; self.clock = clock; self.sync = sync
    }

    static let signInKeys = ["plex.url", "plex.token", "plex.account_token", "jellyfin.url", "jellyfin.token", "jellyfin.user_id",
                             "jellyfin.user", "jellyfin.server_name", "jellyfin.device_id", "lastfm.session_key", "lastfm.api_key",
                             "lastfm.api_secret", "lastfm.username"]

    // MARK: Inspect

    /// Copies the picked files into a fresh temp dir and checks them. The caller holds security-scoped access.
    public func inspect(files: [URL]) throws -> ServerDBInspection {
        let fm = FileManager.default
        let wals = files.filter { $0.lastPathComponent.hasSuffix("-wal") }
        let mains = files.filter { !$0.lastPathComponent.hasSuffix("-wal") && !$0.lastPathComponent.hasSuffix("-shm") }
        guard let main = mains.first else { throw YTPError.badRequest("That file isn't a SQLite database.") }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ytp-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var ok = false
        defer { if !ok { try? fm.removeItem(at: dir) } }

        let copy = dir.appendingPathComponent("import.sqlite3")
        do { try fm.copyItem(at: main, to: copy) } catch { throw YTPError.badRequest("That file couldn't be read.") }
        let head = (try? FileHandle(forReadingFrom: copy)).flatMap { h -> Data? in defer { try? h.close() }; return try? h.read(upToCount: 16) } ?? Data()
        guard head == Data("SQLite format 3\0".utf8) else { throw YTPError.badRequest("That file isn't a SQLite database.") }
        var hasWAL = false
        if let wal = wals.first(where: { $0.lastPathComponent == main.lastPathComponent + "-wal" }) ?? wals.first,
           (try? fm.copyItem(at: wal, to: dir.appendingPathComponent("import.sqlite3-wal"))) != nil { hasWAL = true }

        let db: SQLiteDatabase
        do { db = try SQLiteDatabase(path: copy.path) } catch { throw YTPError.badRequest("The database file is damaged (\(Self.detail(error))).") }
        // The file is untrusted input: its schema (views, triggers, defaults) must not run anything with side effects.
        _ = try? db.execute("PRAGMA trusted_schema = OFF")
        do {
            let rows = try db.query("PRAGMA quick_check")
            let first = rows.first?[0].text ?? "no result"
            if first != "ok" { throw YTPError.badRequest("The database file is damaged (\(first)).") }
        } catch let e as YTPError { throw e } catch { throw YTPError.badRequest("The database file is damaged (\(Self.detail(error))).") }

        let tables = Set(((try? db.query("SELECT name FROM sqlite_master WHERE type='table'")) ?? []).compactMap { $0[0].text })
        guard tables.contains("tracks"), tables.contains("settings"),
              tables.contains("liked") || tables.contains("playlists") || tables.contains("history") else {
            throw YTPError.badRequest("That isn't a YTP server database.")
        }
        var counts: [String: Int] = [:]
        for t in ["liked", "playlists", "linked_playlists", "spotify_playlists", "history", "tracks"] where tables.contains(t) {
            counts[t] = Int((try? db.queryOne("SELECT COUNT(*) FROM \(t)"))?[0].int ?? 0)
        }
        let all = ["liked", "playlists", "playlist_items", "linked_playlists", "spotify_playlists", "history", "tracks",
                   "plex_matches", "source_matches", "video_overrides", "lookup_cache", "spotify_art", "lastfm_sync"]
        let sv = Self.settingValues(db, keys: Self.signInKeys + ["sync.server_id"])
        func has(_ k: String) -> Bool { !(sv[k] ?? "").isEmpty }
        var signIns: [String] = []
        if (has("plex.url") && has("plex.token")) || has("plex.account_token") { signIns.append("plex") }
        if has("lastfm.session_key") { signIns.append("lastfm") }
        if has("jellyfin.url") && has("jellyfin.token") { signIns.append("jellyfin") }
        ok = true
        return ServerDBInspection(counts: counts, hasWAL: hasWAL, missingTables: all.filter { !tables.contains($0) }, signInsAvailable: signIns,
                                  serverId: sv["sync.server_id"], workDir: dir, db: db)
    }

    /// Deletes the temp copy without importing.
    public func discard(_ inspection: ServerDBInspection) { try? FileManager.default.removeItem(at: inspection.workDir) }

    static func detail(_ e: Error) -> String { (e as? SQLiteError)?.message ?? "\(e)" }

    static func settingValues(_ db: SQLiteDatabase, keys: [String]) -> [String: String] {
        let marks = keys.indices.map { "?\($0 + 1)" }.joined(separator: ",")
        var out: [String: String] = [:]
        for r in (try? db.query("SELECT key, value FROM settings WHERE key IN (\(marks))", keys)) ?? [] {
            if let k = r[0].text, let v = r[1].text { out[k] = v }
        }
        return out
    }

    // MARK: Run

    public func run(_ inspection: ServerDBInspection, options: ServerDBImportOptions, progress: (@Sendable (String) -> Void)? = nil) async throws -> ServerDBImportSummary {
        defer { try? FileManager.default.removeItem(at: inspection.workDir) }
        await sync?.pause()
        let summary: ServerDBImportSummary
        do { summary = try runLocked(inspection, options, progress) } catch {
            await sync?.resume()
            throw error
        }
        publish(options)
        await sync?.resume()
        return summary
    }

    private func publish(_ options: ServerDBImportOptions) {
        changes.publish(.liked); changes.publish(.playlists); changes.publish(.linkedPlaylists)
        changes.publish(.spotifyPlaylists); changes.publish(.history)
        changes.publish(.prefs(SettingsManager(settings: kv, changes: changes).prefs()))
        if options.importSignIns { changes.publish(.plex); changes.publish(.lastfm); changes.publish(.jellyfin) }
    }

    private struct Ctx {
        let src: SQLiteDatabase
        let tables: Set<String>
        let columns: [String: Set<String>]
        let replace: Bool
        let now: Int
    }

    private func runLocked(_ insp: ServerDBInspection, _ options: ServerDBImportOptions, _ progress: (@Sendable (String) -> Void)?) throws -> ServerDBImportSummary {
        let src = insp.db, db = store.db
        let index = SyncStore(db: db), codec = EntityCodec(db: db)
        var summary = ServerDBImportSummary()
        let tables = Set(((try? src.query("SELECT name FROM sqlite_master WHERE type='table'")) ?? []).compactMap { $0[0].text })
        var columns: [String: Set<String>] = [:]
        for t in tables {
            columns[t] = Set(((try? src.query("SELECT name FROM pragma_table_info(?1)", [t])) ?? []).compactMap { $0[0].text })
        }
        let ctx = Ctx(src: src, tables: tables, columns: columns, replace: options.mode == .replace, now: clock.unixNow())

        if ctx.replace {
            // Triggers live: records tombstones (pending) for everything the phone has.
            progress?("Clearing this iPhone's library")
            try db.transaction {
                for sql in ["DELETE FROM liked", "DELETE FROM playlist_items", "DELETE FROM playlists", "DELETE FROM linked_playlists",
                            "DELETE FROM spotify_playlists", "DELETE FROM history"] { try db.execute(sql) }
                let allow = SyncSchema.allowTuple
                try db.execute("DELETE FROM settings WHERE key IN \(allow)")
            }
        }

        func col(_ table: String, _ name: String, _ dflt: String) -> String {
            (ctx.columns[table] ?? []).contains(name) ? "\"\(name)\"" : dflt
        }

        /// Applies one imported row as a sync change; imported rows stay pending (§5.3).
        func put(_ entity: String, _ key: String, _ data: JSONValue, _ changedAt: Int64) throws {
            let c = SyncChange(entity: entity, key: key, deleted: false, changedAt: changedAt, data: data)
            if let l = index.index(entity: entity, key: key), !ctx.replace {
                if l.changedAt > changedAt || (l.changedAt == changedAt && !l.pending) { return }
            }
            switch try codec.apply(c, now: ctx.now) {
            case .applied:
                try index.recordApplied(entity: entity, key: key, changedAt: changedAt, deleted: false, pending: true)
                summary.counts[entity, default: 0] += 1
            case .invalid(let why):
                if summary.warnings.count < 20 { summary.warnings.append("Skipped a \(entity) that didn't pass validation (\(why)).") }
            }
        }

        // tracks
        if tables.contains("tracks") {
            progress?("Songs")
            var last: Int64 = 0
            while true {
                let rows = try src.query("SELECT rowid, video_id, title, artist, album, duration, thumbnail, updated_at FROM tracks WHERE rowid > ?1 ORDER BY rowid LIMIT 500", [last])
                if rows.isEmpty { break }
                try index.muted {
                    for r in rows {
                        guard let id = r[1].text, EntityCodec.validId(id) else { continue }
                        try db.execute("""
                            INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES(?1,?2,?3,?4,?5,?6,?7)
                            ON CONFLICT(video_id) DO UPDATE SET title=excluded.title,
                              artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
                              album=COALESCE(excluded.album, tracks.album), duration=COALESCE(excluded.duration, tracks.duration),
                              thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail), updated_at=excluded.updated_at
                            WHERE excluded.updated_at >= tracks.updated_at
                            """, [id, r[2].text ?? "", r[3].text ?? "", r[4].text, r[5].int, ThumbnailMapping.toLocal(r[6].text), r[7].int ?? 0])
                        summary.counts["tracks", default: 0] += 1
                    }
                }
                last = rows.last?[0].int ?? last
            }
        }

        // liked
        if tables.contains("liked") {
            progress?("Library")
            var last: Int64 = 0
            while true {
                let rows = try src.query("SELECT rowid, provider, provider_id, title, artist, album, duration, video_id, status, added_at FROM liked WHERE rowid > ?1 ORDER BY rowid LIMIT 500", [last])
                if rows.isEmpty { break }
                try index.muted {
                    for r in rows {
                        let d = LikedData(provider: r[1].text ?? "", providerId: r[2].text ?? "", title: r[3].text ?? "", artist: r[4].text ?? "",
                                          album: r[5].text, duration: r[6].int.map { Int($0) }, videoId: r[7].text, status: r[8].text ?? "unmatched",
                                          addedAt: Int(r[9].int ?? 0), track: nil)
                        try put("liked", d.provider + EntityCodec.sep + d.providerId, EntityCodec.json(d), Int64(d.addedAt) * 1000)
                    }
                }
                last = rows.last?[0].int ?? last
            }
        }

        // playlists
        if tables.contains("playlists") {
            progress?("Playlists")
            let rows = try src.query("SELECT id, name, created_at, updated_at, \(col("playlists", "uid", "NULL")) AS uid FROM playlists ORDER BY id")
            for chunk in stride(from: 0, to: rows.count, by: 100).map({ Array(rows[$0..<min($0 + 100, rows.count)]) }) {
                try index.muted {
                    for r in chunk {
                        let pid = r[0].int ?? 0
                        let items = tables.contains("playlist_items")
                            ? try src.query("SELECT video_id FROM playlist_items WHERE playlist_id=?1 ORDER BY pos", [pid]).compactMap { $0[0].text } : []
                        let uid: String
                        if let u = r[4].text, EntityCodec.validUID(u) { uid = u } else {
                            // Old servers have no uid: derive a stable one so a second import is a no-op.
                            uid = String(Digest.sha256Hex("ytp-import|\(pid)|\(r[1].text ?? "")|\(r[2].int ?? 0)").prefix(32))
                        }
                        let d = PlaylistData(uid: uid, name: r[1].text ?? "", createdAt: Int(r[2].int ?? 0), updatedAt: Int(r[3].int ?? 0), items: items, tracks: [])
                        try put("playlist", uid, EntityCodec.json(d), Int64(d.updatedAt) * 1000)
                    }
                }
            }
        }

        // linked
        if tables.contains("linked_playlists") {
            let rows = try src.query("SELECT id, title, subtitle, thumbnail, added_at FROM linked_playlists")
            try index.muted {
                for r in rows {
                    let d = LinkedData(id: r[0].text ?? "", title: r[1].text ?? "", subtitle: r[2].text, thumbnail: r[3].text, addedAt: Int(r[4].int ?? 0))
                    try put("linked", d.id, EntityCodec.json(d), Int64(d.addedAt) * 1000)
                }
            }
        }

        // spotify
        if tables.contains("spotify_playlists") {
            let rows = try src.query("SELECT id, name, owner, thumbnail, count, data, synced_at, added_at FROM spotify_playlists")
            try index.muted {
                for r in rows {
                    guard let p = try? JSONDecoder().decode(SpotifyPlaylist.self, from: Data((r[5].text ?? "").utf8)) else {
                        summary.warnings.append("Skipped the Spotify playlist “\(r[1].text ?? "")”: its data couldn't be read.")
                        continue
                    }
                    let d = SpotifyData(id: r[0].text ?? "", name: r[1].text ?? "", owner: r[2].text, thumbnail: r[3].text, count: Int(r[4].int ?? 0),
                                        syncedAt: Int(r[6].int ?? 0), addedAt: Int(r[7].int ?? 0), playlist: p)
                    try put("spotify", d.id, EntityCodec.json(d), Int64(max(d.syncedAt, d.addedAt)) * 1000)
                }
            }
        }

        // history
        if tables.contains("history") {
            progress?("Listening history")
            var last: Int64 = 0
            let profile = col("history", "profile", "'main'")
            while true {
                let rows = try src.query("SELECT rowid, video_id, played_at, source, \(profile) AS profile FROM history WHERE rowid > ?1 ORDER BY rowid LIMIT 500", [last])
                if rows.isEmpty { break }
                try index.muted {
                    for r in rows {
                        let d = HistoryData(profile: r[4].text ?? "main", videoId: r[1].text ?? "", playedAt: Int(r[2].int ?? 0), source: r[3].text ?? "", track: nil)
                        try put("history", [d.profile, d.videoId, String(d.playedAt)].joined(separator: EntityCodec.sep), EntityCodec.json(d), Int64(d.playedAt) * 1000)
                    }
                }
                last = rows.last?[0].int ?? last
            }
        }

        // settings (allowlist only)
        progress?("Settings")
        let fileSettings = Self.settingValues(src, keys: SettingsKey.syncedSettingsKeys)
        try index.muted {
            for key in SettingsKey.syncedSettingsKeys {
                guard let v = fileSettings[key] else { continue }
                if !ctx.replace, kv.string(key) != nil { continue }
                try put("setting", key, EntityCodec.json(SettingData(value: v)), 1)
            }
        }

        // sign-ins and what depends on them
        var plexOK = false, jellyOK = false, lastfmOK = false
        let signIns = Self.settingValues(src, keys: Self.signInKeys)
        if options.importSignIns {
            progress?("Sign-ins")
            importSignIns(signIns, &summary, plexOK: &plexOK, jellyOK: &jellyOK, lastfmOK: &lastfmOK)
        }
        let samePlex = (kv.string(SettingsKey.plexURL) ?? "-") == (signIns["plex.url"] ?? "")
        let sameJelly = (kv.string(SettingsKey.jellyfinURL) ?? "-") == (signIns["jellyfin.url"] ?? "")
        let sameLastfm = !(kv.string(SettingsKey.lastfmUsername) ?? "").isEmpty && kv.string(SettingsKey.lastfmUsername) == signIns["lastfm.username"]

        try index.muted {
            if tables.contains("plex_matches"), plexOK || samePlex {
                let rows = try src.query("SELECT video_id, matched, rating_key, part_key, codec, title, artist, checked_at, \(col("plex_matches", "manual", "0")) AS manual, \(col("plex_matches", "version", "0")) AS version FROM plex_matches")
                for r in rows {
                    try db.execute("""
                        INSERT INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                        ON CONFLICT(video_id) DO UPDATE SET matched=excluded.matched, rating_key=excluded.rating_key, part_key=excluded.part_key,
                          codec=excluded.codec, title=excluded.title, artist=excluded.artist, checked_at=excluded.checked_at, manual=excluded.manual, version=excluded.version
                        WHERE excluded.manual = 1 OR plex_matches.manual = 0
                        """, r.values)
                }
            }
            if tables.contains("source_matches"), jellyOK || sameJelly {
                let rows = try src.query("SELECT source, video_id, matched, item_id, codec, title, artist, checked_at, manual, version FROM source_matches")
                for r in rows {
                    try db.execute("""
                        INSERT INTO source_matches(source,video_id,matched,item_id,codec,title,artist,checked_at,manual,version) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                        ON CONFLICT(source,video_id) DO UPDATE SET matched=excluded.matched, item_id=excluded.item_id, codec=excluded.codec, title=excluded.title,
                          artist=excluded.artist, checked_at=excluded.checked_at, manual=excluded.manual, version=excluded.version
                        WHERE excluded.manual = 1 OR source_matches.manual = 0
                        """, r.values)
                }
            }
            if tables.contains("video_overrides") {
                for r in try src.query("SELECT video_id, target_id, at FROM video_overrides") {
                    try db.execute("""
                        INSERT INTO video_overrides(video_id,target_id,at) VALUES(?1,?2,?3)
                        ON CONFLICT(video_id) DO UPDATE SET target_id=excluded.target_id, at=excluded.at WHERE excluded.at > video_overrides.at
                        """, r.values)
                }
            }
            if tables.contains("lookup_cache") {
                for r in try src.query("SELECT key, video_id, created_at FROM lookup_cache WHERE video_id IS NOT NULL") {
                    try db.execute("INSERT OR IGNORE INTO lookup_cache(key,video_id,created_at) VALUES(?1,?2,?3)", r.values)
                }
            }
            if tables.contains("spotify_art") {
                for r in try src.query("SELECT track_id, url FROM spotify_art") {
                    try db.execute("INSERT OR IGNORE INTO spotify_art(track_id,url) VALUES(?1,?2)", r.values)
                }
            }
            if tables.contains("lastfm_sync"), lastfmOK || sameLastfm {
                if ctx.replace { try db.execute("DELETE FROM lastfm_sync") }
                for r in try src.query("SELECT key, lf_seen FROM lastfm_sync") {
                    try db.execute("""
                        INSERT INTO lastfm_sync(key,lf_seen) VALUES(?1,?2)
                        ON CONFLICT(key) DO UPDATE SET lf_seen = MAX(lf_seen, excluded.lf_seen)
                        """, r.values)
                }
            }
        }
        return summary
    }

    private func importSignIns(_ v: [String: String], _ summary: inout ServerDBImportSummary, plexOK: inout Bool, jellyOK: inout Bool, lastfmOK: inout Bool) {
        func has(_ k: String) -> Bool { !(v[k] ?? "").isEmpty }
        let creds = CredentialSync(db: store.db, kv: kv, secrets: secrets, client: SyncClient(http: NoHTTP(), deviceId: "", token: nil), changes: changes)
        if (has("plex.url") && has("plex.token")) || has("plex.account_token") {
            if has("plex.url") && has("plex.token") {
                if kv.string(SettingsKey.plexURL) != v["plex.url"] { _ = try? store.db.execute("DELETE FROM plex_matches") }
                kv.set(SettingsKey.plexURL, v["plex.url"])
                secrets.setSecret(SecretKey.plexToken, v["plex.token"])
            }
            if has("plex.account_token") { secrets.setSecret(SecretKey.plexAccountToken, v["plex.account_token"]) }
            plexOK = true
            summary.counts["plexSignIn"] = 1
        }
        if has("jellyfin.url") && has("jellyfin.token") {
            kv.set(SettingsKey.jellyfinURL, v["jellyfin.url"])
            secrets.setSecret(SecretKey.jellyfinToken, v["jellyfin.token"])
            for (k, s) in [("jellyfin.user_id", SettingsKey.jellyfinUserId), ("jellyfin.user", SettingsKey.jellyfinUser),
                           ("jellyfin.server_name", SettingsKey.jellyfinServerName), ("jellyfin.device_id", SettingsKey.jellyfinDeviceId)] where has(k) {
                kv.set(s, v[k])
            }
            jellyOK = true
            summary.counts["jellyfinSignIn"] = 1
        }
        if has("lastfm.session_key") {
            let fileKeys = has("lastfm.api_key") && has("lastfm.api_secret")
            let phoneKeys = !(secrets.secret(SecretKey.lastfmApiKey) ?? "").isEmpty && !(secrets.secret(SecretKey.lastfmApiSecret) ?? "").isEmpty
            if fileKeys || phoneKeys {
                if fileKeys {
                    secrets.setSecret(SecretKey.lastfmApiKey, v["lastfm.api_key"])
                    secrets.setSecret(SecretKey.lastfmApiSecret, v["lastfm.api_secret"])
                }
                secrets.setSecret(SecretKey.lastfmSessionKey, v["lastfm.session_key"])
                if has("lastfm.username") { kv.set(SettingsKey.lastfmUsername, v["lastfm.username"]) }
                lastfmOK = true
                summary.counts["lastfmSignIn"] = 1
            } else {
                summary.warnings.append("The Last.fm sign-in needs the server's API key. Connect to the server to copy it.")
            }
        }
        // The server's fingerprints: what was imported is what the server holds, so the next sync doesn't re-adopt it.
        for (ok, service) in [(plexOK, "plex"), (lastfmOK, "lastfm"), (jellyOK, "jellyfin")] where ok {
            if let block = creds.localBlock(service) { kv.set(SettingsKey.syncCredFingerprint(service), CanonicalJSON.fingerprint(block)) }
        }
    }
}

/// Never called: `CredentialSync.localBlock` only reads local state.
private struct NoHTTP: HTTPTransport {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse { throw YTPError.unavailable("no network") }
}
