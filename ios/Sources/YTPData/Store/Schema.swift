import Foundation

/// The full schema at its final shape (spec-server 4.1 with the Rust migrations inlined, plus device tables).
/// Executed on every open (all `IF NOT EXISTS`). Add future changes as numbered steps in `Schema.migrations`
/// keyed by `PRAGMA user_version`.
public enum Schema {
    public static let version = 2

    public static let v1 = """
    CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);

    CREATE TABLE IF NOT EXISTS tracks (
      video_id TEXT PRIMARY KEY, title TEXT NOT NULL, artist TEXT NOT NULL,
      album TEXT, duration INTEGER, thumbnail TEXT, updated_at INTEGER NOT NULL);

    CREATE TABLE IF NOT EXISTS plex_matches (
      video_id TEXT PRIMARY KEY, matched INTEGER NOT NULL, rating_key TEXT, part_key TEXT,
      codec TEXT, title TEXT, artist TEXT, checked_at INTEGER NOT NULL,
      manual INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 0);

    CREATE TABLE IF NOT EXISTS source_matches (
      source TEXT NOT NULL, video_id TEXT NOT NULL, matched INTEGER NOT NULL, item_id TEXT,
      codec TEXT, title TEXT, artist TEXT, checked_at INTEGER NOT NULL,
      manual INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1,
      PRIMARY KEY (source, video_id));

    CREATE TABLE IF NOT EXISTS history (
      id INTEGER PRIMARY KEY AUTOINCREMENT, video_id TEXT NOT NULL, played_at INTEGER NOT NULL,
      source TEXT NOT NULL, scrobbled INTEGER NOT NULL DEFAULT 0, yt_reported INTEGER NOT NULL DEFAULT 0,
      profile TEXT NOT NULL DEFAULT 'main');
    CREATE INDEX IF NOT EXISTS history_played_at ON history(played_at DESC);
    CREATE INDEX IF NOT EXISTS history_profile ON history(profile, played_at DESC);

    CREATE TABLE IF NOT EXISTS playlists (
      id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
      created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);

    CREATE TABLE IF NOT EXISTS playlist_items (
      playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
      pos INTEGER NOT NULL, video_id TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS playlist_items_pl ON playlist_items(playlist_id, pos);

    CREATE TABLE IF NOT EXISTS linked_playlists (
      id TEXT PRIMARY KEY, title TEXT NOT NULL, subtitle TEXT, thumbnail TEXT, added_at INTEGER NOT NULL);

    CREATE TABLE IF NOT EXISTS spotify_playlists (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, owner TEXT, thumbnail TEXT, count INTEGER NOT NULL,
      data TEXT NOT NULL, synced_at INTEGER NOT NULL, added_at INTEGER NOT NULL);

    CREATE TABLE IF NOT EXISTS missing_audio (video_id TEXT PRIMARY KEY, reason TEXT NOT NULL, at INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS video_overrides (video_id TEXT PRIMARY KEY, target_id TEXT NOT NULL, at INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS spotify_art (track_id TEXT PRIMARY KEY, url TEXT NOT NULL);

    CREATE TABLE IF NOT EXISTS liked (
      id INTEGER PRIMARY KEY AUTOINCREMENT, provider TEXT NOT NULL, provider_id TEXT NOT NULL,
      title TEXT NOT NULL, artist TEXT NOT NULL, album TEXT, duration INTEGER, video_id TEXT,
      status TEXT NOT NULL, added_at INTEGER NOT NULL, UNIQUE(provider, provider_id));
    CREATE INDEX IF NOT EXISTS liked_video ON liked(video_id);

    CREATE TABLE IF NOT EXISTS import_jobs (
      id INTEGER PRIMARY KEY AUTOINCREMENT, provider TEXT NOT NULL, status TEXT NOT NULL,
      total INTEGER NOT NULL DEFAULT 0, done INTEGER NOT NULL DEFAULT 0, matched INTEGER NOT NULL DEFAULT 0,
      error TEXT, started_at INTEGER NOT NULL, finished_at INTEGER, note TEXT);

    CREATE TABLE IF NOT EXISTS import_pending (
      job_id INTEGER NOT NULL, idx INTEGER NOT NULL, json TEXT NOT NULL, PRIMARY KEY (job_id, idx));

    CREATE TABLE IF NOT EXISTS lastfm_sync (key TEXT PRIMARY KEY, lf_seen INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS api_cache (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires_at INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS lookup_cache (key TEXT PRIMARY KEY, video_id TEXT, created_at INTEGER NOT NULL);

    CREATE TABLE IF NOT EXISTS folder_files (
      path TEXT PRIMARY KEY, id TEXT NOT NULL, title TEXT NOT NULL, artist TEXT NOT NULL, album_artist TEXT,
      album TEXT, duration INTEGER, codec TEXT, size INTEGER NOT NULL, mtime INTEGER NOT NULL,
      norm_title TEXT NOT NULL, norm_artist TEXT NOT NULL, cover TEXT, playable INTEGER NOT NULL DEFAULT 1);
    CREATE INDEX IF NOT EXISTS folder_files_id ON folder_files(id);
    CREATE TABLE IF NOT EXISTS folder_picks (video_id TEXT PRIMARY KEY, mode TEXT NOT NULL, id TEXT);
    -- Per-target scrobble retry queue (additive; created on every open like the rest of v1). created_at = play start (unix s).
    CREATE TABLE IF NOT EXISTS scrobble_queue (
      id INTEGER PRIMARY KEY AUTOINCREMENT, target TEXT NOT NULL, payload TEXT NOT NULL, created_at INTEGER NOT NULL,
      attempts INTEGER NOT NULL DEFAULT 0, next_at INTEGER NOT NULL DEFAULT 0, history_id INTEGER);
    CREATE INDEX IF NOT EXISTS scrobble_queue_target ON scrobble_queue(target, next_at);
    -- Per-track manual artwork overrides (never expire, survive artwork cache clears and provider reordering).
    CREATE TABLE IF NOT EXISTS artwork_overrides (
      video_id TEXT PRIMARY KEY, url TEXT, source TEXT NOT NULL, at INTEGER NOT NULL);
    -- Two-way loves sync state for non-Last.fm scrobbling services (Last.fm keeps lastfm_sync for server sync parity).
    CREATE TABLE IF NOT EXISTS scrobble_sync (
      target TEXT NOT NULL, key TEXT NOT NULL, remote_seen INTEGER NOT NULL,
      PRIMARY KEY (target, key));
    -- Imported playlists from scrobbling services (ListenBrainz, Libre.fm, Last.fm, custom servers).
    CREATE TABLE IF NOT EXISTS scrobble_playlists (
      id TEXT PRIMARY KEY, service TEXT NOT NULL, remote_id TEXT NOT NULL, name TEXT NOT NULL,
      creator TEXT, thumbnail TEXT, count INTEGER NOT NULL, data TEXT NOT NULL,
      synced_at INTEGER NOT NULL, added_at INTEGER NOT NULL);
    -- Playlist folders, custom metadata (description, cover, pinning) and pinned library items.
    CREATE TABLE IF NOT EXISTS playlist_folders (
      id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
      sort_order INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS playlist_meta (
      playlist_id INTEGER PRIMARY KEY REFERENCES playlists(id) ON DELETE CASCADE,
      description TEXT, cover_path TEXT,
      folder_id INTEGER REFERENCES playlist_folders(id) ON DELETE SET NULL,
      pinned INTEGER NOT NULL DEFAULT 0, pinned_at INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE IF NOT EXISTS pinned_items (
      kind TEXT NOT NULL, item_id TEXT NOT NULL, title TEXT NOT NULL, subtitle TEXT,
      thumbnail TEXT, pinned_at INTEGER NOT NULL, PRIMARY KEY (kind, item_id));
    -- Recent search queries for instant history + autocomplete.
    CREATE TABLE IF NOT EXISTS search_history (
      query TEXT PRIMARY KEY, searched_at INTEGER NOT NULL);
    -- Disliked/hidden songs and blocked artists used to steer recommendations and radio.
    CREATE TABLE IF NOT EXISTS content_filters (
      kind TEXT NOT NULL, key TEXT NOT NULL, label TEXT NOT NULL, created_at INTEGER NOT NULL,
      PRIMARY KEY (kind, key));
    -- Followed artists and discovered new releases ("What's New" feed).
    CREATE TABLE IF NOT EXISTS followed_artists (
      artist_key TEXT PRIMARY KEY, artist_id TEXT, name TEXT NOT NULL, thumbnail TEXT,
      followed_at INTEGER NOT NULL, last_checked_at INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE IF NOT EXISTS new_releases (
      id TEXT PRIMARY KEY, title TEXT NOT NULL, artist_name TEXT NOT NULL, artist_id TEXT,
      kind TEXT NOT NULL, thumbnail TEXT, year TEXT, discovered_at INTEGER NOT NULL,
      seen INTEGER NOT NULL DEFAULT 0);
    -- Tracks explicitly downloaded by the user so cache purge keeps them offline.
    CREATE TABLE IF NOT EXISTS pinned_downloads (
      video_id TEXT PRIMARY KEY, collection_id TEXT, added_at INTEGER NOT NULL);
    """

    /// Creates/updates the schema. v1 is the script above; v2 (server sync, `SyncSchema`) is additive and runs in one
    /// transaction together with the `user_version` bump, so a failure leaves the v1 database untouched.
    public static func migrate(_ db: SQLiteDatabase) throws {
        try db.executeScript(v1)
        var current = try db.queryOne("PRAGMA user_version")?[0].int ?? 0
        if current < 1 {
            try db.execute("INSERT OR IGNORE INTO settings(key, value) VALUES('resolver.version', '2')")
            try db.executeScript("PRAGMA user_version = 1")
            current = 1
        }
        if current < 2 {
            try db.transaction {
                try SyncSchema.migrateV2(db)
                try db.executeScript("PRAGMA user_version = 2")
            }
        }
        try SyncSchema.ensureTriggers(db)
    }
}
