import Foundation
import YTPCore

/// Schema v2: change tracking for server sync (docs/SYNC.md §2). The same SQL runs on the server; `Flavor` selects the
/// three placeholders that differ (§2.3). The `.server` flavor exists so tests can run the real trigger SQL in a fake server.
public enum SyncSchema {
    public enum Flavor: Sendable { case ios, server }

    /// Bump when the trigger SQL changes; `ensureTriggers` recreates them on the next open.
    public static let triggersVersion = "2"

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
    CREATE UNIQUE INDEX IF NOT EXISTS playlist_folders_uid ON playlist_folders(uid);
    CREATE INDEX IF NOT EXISTS history_key ON history(profile, video_id, played_at);
    """

    static var backfillNewEntitiesSQL: String {
        """
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'playlist_folder', uid, 0, MAX(created_at * 1000, 1), 0 FROM playlist_folders WHERE uid IS NOT NULL;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'pin',
                 kind || char(31) || COALESCE((SELECT uid FROM playlists WHERE CAST(id AS TEXT) = pinned_items.item_id AND pinned_items.kind = 'playlist'), item_id),
                 0, MAX(pinned_at * 1000, 1), 0 FROM pinned_items;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'content_filter',
                 (CASE kind WHEN 'hidden_track' THEN 'hide' WHEN 'disliked_track' THEN 'dislike' WHEN 'blocked_artist' THEN 'block_artist' ELSE kind END) || char(31) || key,
                 0, MAX(created_at * 1000, 1), 0 FROM content_filters;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'followed_artist', artist_key, 0, MAX(followed_at * 1000, 1), 0 FROM followed_artists;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'new_release', id, 0, MAX(discovered_at * 1000, 1), 0 FROM new_releases;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'search_history', query, 0, MAX(searched_at * 1000, 1), 0 FROM search_history;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'artwork_override', video_id, 0, MAX(at * 1000, 1), 0 FROM artwork_overrides;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'scrobble_playlist', id, 0, MAX(MAX(synced_at, added_at) * 1000, 1), 0 FROM scrobble_playlists;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'video_override', video_id, 0, MAX(at * 1000, 1), 0 FROM video_overrides;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'plex_match', video_id, 0, MAX(checked_at * 1000, 1), 0 FROM plex_matches WHERE manual = 1;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'source_match', source || char(31) || video_id, 0, MAX(checked_at * 1000, 1), 0 FROM source_matches WHERE manual = 1;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'missing_audio', video_id, 0, MAX(at * 1000, 1), 0 FROM missing_audio;
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'setting', key, 0, 1, 0 FROM settings WHERE key IN \(allowTuple);
        """
    }

    static var backfillSQL: String {
        """
        INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
          SELECT 'playlist_folder', uid, 0, MAX(created_at * 1000, 1), 0 FROM playlist_folders WHERE uid IS NOT NULL;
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
        \(backfillNewEntitiesSQL)
        UPDATE sync_index SET seq = rowid;
        UPDATE sync_counter SET seq = (SELECT COALESCE(MAX(seq), 0) FROM sync_index) WHERE id = 1;
        """
    }

    static func ensurePlaylistFoldersUID(_ db: SQLiteDatabase) throws {
        let hasUID = try db.queryOne("SELECT 1 FROM pragma_table_info('playlist_folders') WHERE name='uid'") != nil
        if !hasUID { try db.executeScript("ALTER TABLE playlist_folders ADD COLUMN uid TEXT") }
        try db.executeScript("UPDATE playlist_folders SET uid = lower(hex(randomblob(16))) WHERE uid IS NULL")
        try db.executeScript("CREATE UNIQUE INDEX IF NOT EXISTS playlist_folders_uid ON playlist_folders(uid)")
    }

    /// Creates the tables, the playlist/folder uids, the indexes and (once) the backfill. Server flavor is used by tests only.
    public static func migrateV2(_ db: SQLiteDatabase, flavor: Flavor = .ios) throws {
        try db.executeScript(tablesSQL(flavor))
        let hasUID = try db.queryOne("SELECT 1 FROM pragma_table_info('playlists') WHERE name='uid'") != nil
        if !hasUID { try db.executeScript("ALTER TABLE playlists ADD COLUMN uid TEXT") }
        try db.executeScript("UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE uid IS NULL")
        try ensurePlaylistFoldersUID(db)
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
        func pk(_ r: String) -> String {
            "\(r).kind || char(31) || COALESCE((SELECT uid FROM playlists WHERE CAST(id AS TEXT) = \(r).item_id AND \(r).kind = 'playlist'), \(r).item_id)"
        }
        func cf(_ r: String) -> String {
            "(CASE \(r).kind WHEN 'hidden_track' THEN 'hide' WHEN 'disliked_track' THEN 'dislike' WHEN 'blocked_artist' THEN 'block_artist' ELSE \(r).kind END) || char(31) || \(r).key"
        }
        func sm(_ r: String) -> String { "\(r).source || char(31) || \(r).video_id" }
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
            Spec(name: "playlist_meta_ai", table: "playlist_meta", event: "INSERT", entity: "playlist", key: "p.uid", del: 0,
                 from: "FROM playlists p", cond: "p.id = NEW.playlist_id"),
            Spec(name: "playlist_meta_au", table: "playlist_meta", event: "UPDATE",
                 when: "OLD.description IS NOT NEW.description OR OLD.cover_path IS NOT NEW.cover_path OR OLD.folder_id IS NOT NEW.folder_id OR OLD.pinned IS NOT NEW.pinned OR OLD.pinned_at IS NOT NEW.pinned_at",
                 entity: "playlist", key: "p.uid", del: 0,
                 from: "FROM playlists p", cond: "p.id = NEW.playlist_id"),
            Spec(name: "playlist_meta_ad", table: "playlist_meta", event: "DELETE", entity: "playlist", key: "p.uid", del: 0,
                 from: "FROM playlists p", cond: "p.id = OLD.playlist_id"),
            Spec(name: "playlist_folders_ai", table: "playlist_folders", event: "INSERT", when: "NEW.uid IS NOT NULL", entity: "playlist_folder", key: "NEW.uid", del: 0),
            Spec(name: "playlist_folders_au", table: "playlist_folders", event: "UPDATE",
                 when: "NEW.uid IS NOT NULL AND (OLD.uid IS NOT NEW.uid OR OLD.name IS NOT NEW.name OR OLD.sort_order IS NOT NEW.sort_order OR OLD.created_at IS NOT NEW.created_at)",
                 entity: "playlist_folder", key: "NEW.uid", del: 0),
            Spec(name: "playlist_folders_ad", table: "playlist_folders", event: "DELETE", when: "OLD.uid IS NOT NULL", entity: "playlist_folder", key: "OLD.uid", del: 1),
            Spec(name: "pinned_items_ai", table: "pinned_items", event: "INSERT", entity: "pin", key: pk("NEW"), del: 0),
            Spec(name: "pinned_items_au", table: "pinned_items", event: "UPDATE",
                 when: "OLD.title IS NOT NEW.title OR OLD.subtitle IS NOT NEW.subtitle OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.pinned_at IS NOT NEW.pinned_at",
                 entity: "pin", key: pk("NEW"), del: 0),
            Spec(name: "pinned_items_ad", table: "pinned_items", event: "DELETE", entity: "pin", key: pk("OLD"), del: 1),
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
            Spec(name: "scrobble_playlists_ai", table: "scrobble_playlists", event: "INSERT", entity: "scrobble_playlist", key: "NEW.id", del: 0),
            Spec(name: "scrobble_playlists_au", table: "scrobble_playlists", event: "UPDATE",
                 when: "OLD.data IS NOT NEW.data OR OLD.name IS NOT NEW.name OR OLD.creator IS NOT NEW.creator OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.count IS NOT NEW.count OR OLD.synced_at IS NOT NEW.synced_at",
                 entity: "scrobble_playlist", key: "NEW.id", del: 0),
            Spec(name: "scrobble_playlists_ad", table: "scrobble_playlists", event: "DELETE", entity: "scrobble_playlist", key: "OLD.id", del: 1),
            Spec(name: "history_ai", table: "history", event: "INSERT", entity: "history", key: hk("NEW"), del: 0),
            Spec(name: "history_ad", table: "history", event: "DELETE", entity: "history", key: hk("OLD"), del: 1),
            Spec(name: "settings_ai", table: "settings", event: "INSERT", when: "NEW.key IN \(allow)", entity: "setting", key: "NEW.key", del: 0),
            Spec(name: "settings_au", table: "settings", event: "UPDATE", when: "NEW.key IN \(allow) AND OLD.value IS NOT NEW.value",
                 entity: "setting", key: "NEW.key", del: 0),
            Spec(name: "settings_ad", table: "settings", event: "DELETE", when: "OLD.key IN \(allow)", entity: "setting", key: "OLD.key", del: 1),
            Spec(name: "content_filters_ai", table: "content_filters", event: "INSERT", entity: "content_filter", key: cf("NEW"), del: 0),
            Spec(name: "content_filters_au", table: "content_filters", event: "UPDATE",
                 when: "OLD.label IS NOT NEW.label OR OLD.created_at IS NOT NEW.created_at",
                 entity: "content_filter", key: cf("NEW"), del: 0),
            Spec(name: "content_filters_ad", table: "content_filters", event: "DELETE", entity: "content_filter", key: cf("OLD"), del: 1),
            Spec(name: "followed_artists_ai", table: "followed_artists", event: "INSERT", entity: "followed_artist", key: "NEW.artist_key", del: 0),
            Spec(name: "followed_artists_au", table: "followed_artists", event: "UPDATE",
                 when: "OLD.artist_id IS NOT NEW.artist_id OR OLD.name IS NOT NEW.name OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.followed_at IS NOT NEW.followed_at OR OLD.last_checked_at IS NOT NEW.last_checked_at",
                 entity: "followed_artist", key: "NEW.artist_key", del: 0),
            Spec(name: "followed_artists_ad", table: "followed_artists", event: "DELETE", entity: "followed_artist", key: "OLD.artist_key", del: 1),
            Spec(name: "new_releases_ai", table: "new_releases", event: "INSERT", entity: "new_release", key: "NEW.id", del: 0),
            Spec(name: "new_releases_au", table: "new_releases", event: "UPDATE",
                 when: "OLD.title IS NOT NEW.title OR OLD.artist_name IS NOT NEW.artist_name OR OLD.artist_id IS NOT NEW.artist_id OR OLD.kind IS NOT NEW.kind OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.year IS NOT NEW.year OR OLD.discovered_at IS NOT NEW.discovered_at OR OLD.seen IS NOT NEW.seen",
                 entity: "new_release", key: "NEW.id", del: 0),
            Spec(name: "new_releases_ad", table: "new_releases", event: "DELETE", entity: "new_release", key: "OLD.id", del: 1),
            Spec(name: "search_history_ai", table: "search_history", event: "INSERT", entity: "search_history", key: "NEW.query", del: 0),
            Spec(name: "search_history_au", table: "search_history", event: "UPDATE",
                 when: "OLD.searched_at IS NOT NEW.searched_at",
                 entity: "search_history", key: "NEW.query", del: 0),
            Spec(name: "search_history_ad", table: "search_history", event: "DELETE", entity: "search_history", key: "OLD.query", del: 1),
            Spec(name: "artwork_overrides_ai", table: "artwork_overrides", event: "INSERT", entity: "artwork_override", key: "NEW.video_id", del: 0),
            Spec(name: "artwork_overrides_au", table: "artwork_overrides", event: "UPDATE",
                 when: "OLD.url IS NOT NEW.url OR OLD.source IS NOT NEW.source OR OLD.at IS NOT NEW.at",
                 entity: "artwork_override", key: "NEW.video_id", del: 0),
            Spec(name: "artwork_overrides_ad", table: "artwork_overrides", event: "DELETE", entity: "artwork_override", key: "OLD.video_id", del: 1),
            Spec(name: "video_overrides_ai", table: "video_overrides", event: "INSERT", entity: "video_override", key: "NEW.video_id", del: 0),
            Spec(name: "video_overrides_au", table: "video_overrides", event: "UPDATE",
                 when: "OLD.target_id IS NOT NEW.target_id OR OLD.at IS NOT NEW.at",
                 entity: "video_override", key: "NEW.video_id", del: 0),
            Spec(name: "video_overrides_ad", table: "video_overrides", event: "DELETE", entity: "video_override", key: "OLD.video_id", del: 1),
            Spec(name: "plex_matches_ai", table: "plex_matches", event: "INSERT", when: "NEW.manual = 1", entity: "plex_match", key: "NEW.video_id", del: 0),
            Spec(name: "plex_matches_au", table: "plex_matches", event: "UPDATE",
                 when: "NEW.manual = 1 AND (OLD.manual IS NOT NEW.manual OR OLD.matched IS NOT NEW.matched OR OLD.rating_key IS NOT NEW.rating_key OR OLD.part_key IS NOT NEW.part_key OR OLD.codec IS NOT NEW.codec OR OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.checked_at IS NOT NEW.checked_at OR OLD.version IS NOT NEW.version)",
                 entity: "plex_match", key: "NEW.video_id", del: 0),
            Spec(name: "plex_matches_au_demote", table: "plex_matches", event: "UPDATE",
                 when: "OLD.manual = 1 AND NEW.manual = 0", entity: "plex_match", key: "OLD.video_id", del: 1),
            Spec(name: "plex_matches_ad", table: "plex_matches", event: "DELETE", when: "OLD.manual = 1", entity: "plex_match", key: "OLD.video_id", del: 1),
            Spec(name: "source_matches_ai", table: "source_matches", event: "INSERT", when: "NEW.manual = 1", entity: "source_match", key: sm("NEW"), del: 0),
            Spec(name: "source_matches_au", table: "source_matches", event: "UPDATE",
                 when: "NEW.manual = 1 AND (OLD.manual IS NOT NEW.manual OR OLD.matched IS NOT NEW.matched OR OLD.item_id IS NOT NEW.item_id OR OLD.codec IS NOT NEW.codec OR OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.checked_at IS NOT NEW.checked_at OR OLD.version IS NOT NEW.version)",
                 entity: "source_match", key: sm("NEW"), del: 0),
            Spec(name: "source_matches_au_demote", table: "source_matches", event: "UPDATE",
                 when: "OLD.manual = 1 AND NEW.manual = 0", entity: "source_match", key: sm("OLD"), del: 1),
            Spec(name: "source_matches_ad", table: "source_matches", event: "DELETE", when: "OLD.manual = 1", entity: "source_match", key: sm("OLD"), del: 1),
            Spec(name: "missing_audio_ai", table: "missing_audio", event: "INSERT", entity: "missing_audio", key: "NEW.video_id", del: 0),
            Spec(name: "missing_audio_au", table: "missing_audio", event: "UPDATE",
                 when: "OLD.reason IS NOT NEW.reason OR OLD.at IS NOT NEW.at",
                 entity: "missing_audio", key: "NEW.video_id", del: 0),
            Spec(name: "missing_audio_ad", table: "missing_audio", event: "DELETE", entity: "missing_audio", key: "OLD.video_id", del: 1),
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
          \(s.from) WHERE (\(s.cond)) AND (\(s.key)) IS NOT NULL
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

    static let folderUIDTrigger = """
    CREATE TRIGGER IF NOT EXISTS playlist_folders_uid AFTER INSERT ON playlist_folders WHEN NEW.uid IS NULL
    BEGIN UPDATE playlist_folders SET uid = lower(hex(randomblob(16))) WHERE id = NEW.id; END;
    """

    /// Drops and recreates the triggers when `sync.triggers_version` differs from `triggersVersion`.
    /// `nowBaseSQL` replaces the clock expression (tests simulate a skewed device clock) and forces recreation.
    public static func ensureTriggers(_ db: SQLiteDatabase, flavor: Flavor = .ios, nowBaseSQL: String? = nil) throws {
        let stored = try db.queryOne("SELECT value FROM settings WHERE key = 'sync.triggers_version'")?[0].text
        let all = specs()
        let present = try db.queryOne("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND (name LIKE 'sync\\_%' ESCAPE '\\' OR name IN ('playlists_uid','playlist_folders_uid'))")?[0].int ?? 0
        if nowBaseSQL == nil, stored == triggersVersion, present == Int64(all.count + 2) { return }
        try db.transaction {
            try ensurePlaylistFoldersUID(db)
            let existing = try db.query("SELECT name FROM sqlite_master WHERE type='trigger' AND (name LIKE 'sync\\_%' ESCAPE '\\' OR name IN ('playlists_uid','playlist_folders_uid'))").compactMap { $0[0].text }
            for name in existing {
                let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
                try db.execute("DROP TRIGGER IF EXISTS \"\(escaped)\"")
            }
            for s in all { try db.executeScript(triggerSQL(s, flavor: flavor, nowBase: nowBaseSQL)) }
            try db.executeScript(uidTrigger)
            try db.executeScript(folderUIDTrigger)
            if stored != triggersVersion {
                try db.executeScript(backfillNewEntitiesSQL)
                if stored != nil {
                    // Existing playlists that already have playlist_meta rows need to push their metadata once.
                    let extra = flavor == .ios ? ", pending = 1" : ", origin = ''"
                    try db.execute("""
                        UPDATE sync_index
                        SET seq = 0, changed_at = MAX(changed_at + 1, \(nowMs(flavor, base: nowBaseSQL)))\(extra)
                        WHERE entity = 'playlist' AND deleted = 0 AND key IN (
                          SELECT p.uid FROM playlists p JOIN playlist_meta m ON m.playlist_id = p.id WHERE p.uid IS NOT NULL
                        )
                        """)
                }
                let zeroRows = try db.query("SELECT rowid FROM sync_index WHERE seq = 0 ORDER BY rowid")
                if !zeroRows.isEmpty {
                    var nextSeq = try db.queryOne("SELECT seq FROM sync_counter WHERE id = 1")?[0].int ?? 0
                    for r in zeroRows {
                        guard let rid = r[0].int else { continue }
                        nextSeq += 1
                        try db.execute("UPDATE sync_index SET seq = ?1 WHERE rowid = ?2", [nextSeq, rid])
                    }
                    try db.execute("UPDATE sync_counter SET seq = ?1 WHERE id = 1", [nextSeq])
                }
            }
            // Written with the triggers dropped-and-recreated; `sync.*` keys are not in the allowlist so nothing is tracked.
            try db.execute("INSERT INTO settings(key, value) VALUES('sync.triggers_version', ?1) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [triggersVersion])
        }
    }
}
