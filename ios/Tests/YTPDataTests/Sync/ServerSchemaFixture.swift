import Foundation
@testable import YTPData

/// The server's schema, copied from `server/src/db.rs` (`SCHEMA` plus its `Db::open` migrations). Never built from the
/// user's real database file.
enum ServerSchemaFixture {
    /// `SCHEMA` verbatim: before the in-code migrations (history has no `profile`, plex_matches no `manual`).
    static let base = #"""

PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS settings (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS tracks (
    video_id   TEXT PRIMARY KEY,
    title      TEXT NOT NULL,
    artist     TEXT NOT NULL,
    album      TEXT,
    duration   INTEGER,
    thumbnail  TEXT,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS plex_matches (
    video_id   TEXT PRIMARY KEY,
    matched    INTEGER NOT NULL,
    rating_key TEXT,
    part_key   TEXT,
    codec      TEXT,
    title      TEXT,
    artist     TEXT,
    checked_at INTEGER NOT NULL
);

-- What a song plays from in a library other than Plex (like plex_matches; `source` is
-- 'jellyfin' for now). `item_id`: the Jellyfin item id.
CREATE TABLE IF NOT EXISTS source_matches (
    source     TEXT NOT NULL,
    video_id   TEXT NOT NULL,
    matched    INTEGER NOT NULL,
    item_id    TEXT,
    codec      TEXT,
    title      TEXT,
    artist     TEXT,
    checked_at INTEGER NOT NULL,
    manual     INTEGER NOT NULL DEFAULT 0,
    version    INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (source, video_id)
);


CREATE TABLE IF NOT EXISTS history (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    video_id    TEXT NOT NULL,
    played_at   INTEGER NOT NULL,
    source      TEXT NOT NULL,
    scrobbled   INTEGER NOT NULL DEFAULT 0,
    yt_reported INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS history_played_at ON history(played_at DESC);

CREATE TABLE IF NOT EXISTS playlists (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS playlist_items (
    playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
    pos         INTEGER NOT NULL,
    video_id    TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS playlist_items_pl ON playlist_items(playlist_id, pos);

-- YouTube Music playlists and albums linked from the Playlists page (opened live, not copied).
CREATE TABLE IF NOT EXISTS linked_playlists (
    id         TEXT PRIMARY KEY,
    title      TEXT NOT NULL,
    subtitle   TEXT,
    thumbnail  TEXT,
    added_at   INTEGER NOT NULL
);

-- Spotify playlists imported from a link: the list as last synced from Spotify (JSON).
CREATE TABLE IF NOT EXISTS spotify_playlists (
    id         TEXT PRIMARY KEY,
    name       TEXT NOT NULL,
    owner      TEXT,
    thumbnail  TEXT,
    count      INTEGER NOT NULL,
    data       TEXT NOT NULL,
    synced_at  INTEGER NOT NULL,
    added_at   INTEGER NOT NULL
);

-- Songs with no audio anywhere (no Plex copy, no YouTube match, or the video is gone).
CREATE TABLE IF NOT EXISTS missing_audio (
    video_id TEXT PRIMARY KEY,
    reason   TEXT NOT NULL,
    at       INTEGER NOT NULL
);

-- A YouTube song played from another video you picked (the automatic one was wrong).
CREATE TABLE IF NOT EXISTS video_overrides (
    video_id  TEXT PRIMARY KEY,
    target_id TEXT NOT NULL,
    at        INTEGER NOT NULL
);

-- Album art of Spotify songs, looked up when each first plays (the embed page has none).
CREATE TABLE IF NOT EXISTS spotify_art (
    track_id TEXT PRIMARY KEY,
    url      TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS liked (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    provider    TEXT NOT NULL,
    provider_id TEXT NOT NULL,
    title       TEXT NOT NULL,
    artist      TEXT NOT NULL,
    album       TEXT,
    duration    INTEGER,
    video_id    TEXT,
    status      TEXT NOT NULL,
    added_at    INTEGER NOT NULL,
    UNIQUE(provider, provider_id)
);

CREATE TABLE IF NOT EXISTS import_jobs (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    provider    TEXT NOT NULL,
    status      TEXT NOT NULL,
    total       INTEGER NOT NULL DEFAULT 0,
    done        INTEGER NOT NULL DEFAULT 0,
    matched     INTEGER NOT NULL DEFAULT 0,
    error       TEXT,
    started_at  INTEGER NOT NULL,
    finished_at INTEGER
);

-- Two-way Last.fm loves sync: songs that were on both sides after the last sync.
-- lf_seen = 0 for songs we loved on Last.fm but haven't yet seen in its loved list.
CREATE TABLE IF NOT EXISTS lastfm_sync (
    key     TEXT PRIMARY KEY,
    lf_seen INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS api_cache (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS lookup_cache (
    key        TEXT PRIMARY KEY,
    video_id   TEXT,
    created_at INTEGER NOT NULL
);

"""#

    /// The migrations `Db::open` runs after `SCHEMA`.
    static let migrations = """
    ALTER TABLE history ADD COLUMN profile TEXT NOT NULL DEFAULT 'main';
    CREATE INDEX IF NOT EXISTS history_profile ON history(profile, played_at DESC);
    ALTER TABLE import_jobs ADD COLUMN note TEXT;
    ALTER TABLE plex_matches ADD COLUMN manual INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE plex_matches ADD COLUMN version INTEGER NOT NULL DEFAULT 0;
    """

    /// An older server: no linked/spotify/overrides/lastfm tables, no history.profile, no plex manual/version, no source_matches.
    static let oldDrops = """
    DROP TABLE linked_playlists; DROP TABLE spotify_playlists; DROP TABLE spotify_art; DROP TABLE video_overrides;
    DROP TABLE lastfm_sync; DROP TABLE source_matches;
    """

    static func open(path: String?, version: Version = .current, sync: Bool = false) throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: path)
        try db.executeScript(base)
        switch version {
        case .current: try db.executeScript(migrations)
        case .old: try db.executeScript(oldDrops)
        }
        if sync {
            try SyncSchema.migrateV2(db, flavor: .server)
            try SyncSchema.ensureTriggers(db, flavor: .server)
        }
        return db
    }

    enum Version { case current, old }
}
