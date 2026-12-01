import Foundation
import YTPCore

/// Schema v2: change tracking for server sync (docs/SYNC.md §2). The same SQL runs on the server; `Flavor` selects the
/// three placeholders that differ (§2.3). The `.server` flavor exists so tests can run the real trigger SQL in a fake server.
public enum SyncSchema {
    public enum Flavor: Sendable { case ios, server }

    /// Bump when the trigger SQL changes; `ensureTriggers` recreates them on the next open.
    public static let triggersVersion = "1"

    static var allowTuple: String {
        "(" + SettingsKey.syncedSettingsKeys.map { "'\($0)'" }.joined(separator: ",") + ")"
    }

    // MARK: Tables

    public static func tablesSQL(_ flavor: Flavor) -> String {
        let extra = flavor == .ios ? "pending INTEGER NOT NULL DEFAULT 1" : "origin TEXT NOT NULL DEFAULT ''"
        var sql = """
        CREATE TABLE IF NOT EXISTS sync_index (
          entity TEXT NOT NULL, key TEXT NOT NULL, seq INTEGER NOT NULL, changed_at INTEGER NOT NULL,
          deleted INTEGER NOT NULL DEFAULT 0, \(extra), PRIMARY KEY (entity, key));
        CREATE INDEX IF NOT EXISTS sync_index_seq ON sync_index(seq);
        CREATE TABLE IF NOT EXISTS sync_counter (
          id INTEGER PRIMARY KEY CHECK (id = 1), seq INTEGER NOT NULL DEFAULT 0,
          min_seq INTEGER NOT NULL DEFAULT 0, muted INTEGER NOT NULL DEFAULT 0);
        INSERT OR IGNORE INTO sync_counter(id, seq, min_seq, muted) VALUES (1, 0, 0, 0);
        """
        if flavor == .ios {
            sql += """

            CREATE INDEX IF NOT EXISTS sync_index_pending ON sync_index(pending, seq);
            CREATE TABLE IF NOT EXISTS sync_cache_uploads (
              video_id TEXT PRIMARY KEY, status TEXT NOT NULL,
              attempts INTEGER NOT NULL DEFAULT 0, bytes INTEGER, at INTEGER NOT NULL, error TEXT);
            """
        }
        return sql
    }

    static let indexesSQL = """
    CREATE UNIQUE INDEX IF NOT EXISTS playlists_uid ON playlists(uid);
    CREATE INDEX IF NOT EXISTS history_key ON history(profile, video_id, played_at);
    """

    static var backfillSQL: String {
        """
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'liked', provider || char(31) || provider_id, 0, added_at * 1000, 0 FROM liked;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'playlist', uid, 0, updated_at * 1000, 0 FROM playlists WHERE uid IS NOT NULL;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'linked', id, 0, added_at * 1000, 0 FROM linked_playlists;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'spotify', id, 0, MAX(synced_at, added_at) * 1000, 0 FROM spotify_playlists;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'history', profile || char(31) || video_id || char(31) || played_at, 0, played_at * 1000, 0 FROM history;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'setting', key, 0, 1, 0 FROM settings WHERE key IN \(allowTuple);
        UPDATE sync_index SET seq = rowid;
        UPDATE sync_counter SET seq = (SELECT COALESCE(MAX(seq), 0) FROM sync_index) WHERE id = 1;
        """
    }

    /// Creates the tables, the playlist uids, the indexes and (once) the backfill. Server flavor is used by tests only.
    public static func migrateV2(_ db: SQLiteDatabase, flavor: Flavor = .ios) throws {
        try db.executeScript(tablesSQL(flavor))
        let hasUID = try db.queryOne("SELECT 1 FROM pragma_table_info('playlists') WHERE name='uid'") != nil
        if !hasUID { try db.executeScript("ALTER TABLE playlists ADD COLUMN uid TEXT") }
        try db.executeScript("UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE uid IS NULL")
        try db.executeScript(indexesSQL)
        let empty = (try db.queryOne("SELECT (SELECT seq FROM sync_counter WHERE id=1) = 0 AND NOT EXISTS (SELECT 1 FROM sync_index)")?[0].int ?? 0) == 1
        if empty { try db.executeScript(backfillSQL) }
    }

    // MARK: Triggers

    struct Spec {
        var name: String, table: String, event: String
        var when: String = "1"
        var entity: String
        var key: String
        var del: Int
        var from: String = ""
        var cond: String = "1"
    }

    static func specs() -> [Spec] {
        func lk(_ r: String) -> String { "\(r).provider || char(31) || \(r).provider_id" }
        func hk(_ r: String) -> String { "\(r).profile || char(31) || \(r).video_id || char(31) || \(r).played_at" }
        let allow = allowTuple
        return [
            Spec(name: "liked_ai", table: "liked", event: "INSERT", entity: "liked", key: lk("NEW"), del: 0),
            Spec(name: "liked_au", table: "liked", event: "UPDATE",
                 when: "OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.album IS NOT NEW.album OR OLD.duration IS NOT NEW.duration OR OLD.video_id IS NOT NEW.video_id OR OLD.status IS NOT NEW.status OR OLD.added_at IS NOT NEW.added_at",
                 entity: "liked", key: lk("NEW"), del: 0),
            Spec(name: "liked_ad", table: "liked", event: "DELETE", entity: "liked", key: lk("OLD"), del: 1),
            Spec(name: "playlists_ai", table: "playlists", event: "INSERT", when: "NEW.uid IS NOT NULL", entity: "playlist", key: "NEW.uid", del: 0),
            Spec(name: "playlists_au", table: "playlists", event: "UPDATE",
                 when: "NEW.uid IS NOT NULL AND (OLD.uid IS NOT NEW.uid OR OLD.name IS NOT NEW.name OR OLD.updated_at IS NOT NEW.updated_at OR OLD.created_at IS NOT NEW.created_at)",
                 entity: "playlist", key: "NEW.uid", del: 0),
            Spec(name: "playlists_ad", table: "playlists", event: "DELETE", when: "OLD.uid IS NOT NULL", entity: "playlist", key: "OLD.uid", del: 1),
            Spec(name: "items_ai", table: "playlist_items", event: "INSERT", entity: "playlist", key: "p.uid", del: 0,
                 from: "FROM playlists p", cond: "p.id = NEW.playlist_id"),
            Spec(name: "items_ad", table: "playlist_items", event: "DELETE", entity: "playlist", key: "p.uid", del: 0,
                 from: "FROM playlists p", cond: "p.id = OLD.playlist_id"),
            Spec(name: "linked_ai", table: "linked_playlists", event: "INSERT", entity: "linked", key: "NEW.id", del: 0),
            Spec(name: "linked_au", table: "linked_playlists", event: "UPDATE",
                 when: "OLD.title IS NOT NEW.title OR OLD.subtitle IS NOT NEW.subtitle OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.added_at IS NOT NEW.added_at",
                 entity: "linked", key: "NEW.id", del: 0),
            Spec(name: "linked_ad", table: "linked_playlists", event: "DELETE", entity: "linked", key: "OLD.id", del: 1),
            Spec(name: "spotify_ai", table: "spotify_playlists", event: "INSERT", entity: "spotify", key: "NEW.id", del: 0),
            Spec(name: "spotify_au", table: "spotify_playlists", event: "UPDATE",
                 when: "OLD.data IS NOT NEW.data OR OLD.name IS NOT NEW.name OR OLD.owner IS NOT NEW.owner OR OLD.thumbnail IS NOT NEW.thumbnail",
                 entity: "spotify", key: "NEW.id", del: 0),
            Spec(name: "spotify_ad", table: "spotify_playlists", event: "DELETE", entity: "spotify", key: "OLD.id", del: 1),
            Spec(name: "history_ai", table: "history", event: "INSERT", entity: "history", key: hk("NEW"), del: 0),
            Spec(name: "history_ad", table: "history", event: "DELETE", entity: "history", key: hk("OLD"), del: 1),
            Spec(name: "settings_ai", table: "settings", event: "INSERT", when: "NEW.key IN \(allow)", entity: "setting", key: "NEW.key", del: 0),
            Spec(name: "settings_au", table: "settings", event: "UPDATE", when: "NEW.key IN \(allow) AND OLD.value IS NOT NEW.value",
                 entity: "setting", key: "NEW.key", del: 0),
            Spec(name: "settings_ad", table: "settings", event: "DELETE", when: "OLD.key IN \(allow)", entity: "setting", key: "OLD.key", del: 1),
        ]
    }

    static func nowMs(_ flavor: Flavor, base: String? = nil) -> String {
        let base = base ?? "CAST((julianday('now') - 2440587.5) * 86400000.0 AS INTEGER)"
        switch flavor {
        case .server: return base
        case .ios: return base + " + COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key = 'sync.clock_offset_ms'), 0)"
        }
    }

    static func triggerSQL(_ s: Spec, flavor: Flavor, nowBase: String? = nil) -> String {
        let extra = flavor == .ios ? ", pending = 1" : ", origin = ''"
        return """
        CREATE TRIGGER IF NOT EXISTS sync_\(s.name) AFTER \(s.event) ON \(s.table)
        WHEN (SELECT muted FROM sync_counter WHERE id = 1) = 0 AND (\(s.when))
        BEGIN
          UPDATE sync_counter SET seq = seq + 1 WHERE id = 1;
          INSERT INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT '\(s.entity)', \(s.key), (SELECT seq FROM sync_counter WHERE id = 1), \(nowMs(flavor, base: nowBase)), \(s.del)
          \(s.from) WHERE (\(s.cond)) AND \(s.key) IS NOT NULL
          ON CONFLICT(entity, key) DO UPDATE SET
            seq        = excluded.seq,
            changed_at = MAX(excluded.changed_at, sync_index.changed_at + 1),
            deleted    = excluded.deleted
            \(extra);
        END;
        """
    }

    static let uidTrigger = """
    CREATE TRIGGER IF NOT EXISTS playlists_uid AFTER INSERT ON playlists WHEN NEW.uid IS NULL
    BEGIN UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE id = NEW.id; END;
    """

    /// Drops and recreates the triggers when `sync.triggers_version` differs from `triggersVersion`.
    /// `nowBaseSQL` replaces the clock expression (tests simulate a skewed device clock) and forces recreation.
    public static func ensureTriggers(_ db: SQLiteDatabase, flavor: Flavor = .ios, nowBaseSQL: String? = nil) throws {
        let stored = try db.queryOne("SELECT value FROM settings WHERE key = 'sync.triggers_version'")?[0].text
        let all = specs()
        let present = try db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND (name LIKE 'sync\\_%' ESCAPE '\\' OR name='playlists_uid')")?[0].int ?? 0
        if nowBaseSQL == nil, stored == triggersVersion, present == Int64(all.count + 1) { return }
        try db.transaction {
            for s in all { try db.execute("DROP TRIGGER IF EXISTS sync_\(s.name)") }
            try db.execute("DROP TRIGGER IF EXISTS playlists_uid")
            for s in all { try db.executeScript(triggerSQL(s, flavor: flavor, nowBase: nowBaseSQL)) }
            try db.executeScript(uidTrigger)
            // Written with the triggers dropped-and-recreated; `sync.*` keys are not in the allowlist so nothing is tracked.
            try db.execute("INSERT INTO settings(key, value) VALUES('sync.triggers_version', ?1) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [triggersVersion])
        }
    }
}
