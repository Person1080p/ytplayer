//! Sync with the iPhone app (docs: ios/docs/SYNC.md).
//!
//! Every change to the synced tables is recorded in `sync_index` by SQLite triggers, so the web
//! app's handlers need no changes. The app pulls rows with `seq > cursor` and pushes its own
//! changes, which are applied last-writer-wins per entity key.

pub mod credentials;
pub mod entities;
pub mod triggers;

#[cfg(test)]
mod tests;

use std::time::Duration;

use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::db::Db;

pub const PROTOCOL: u32 = 1;

/// The settings that are shared between devices (SYNC.md §2.4).
pub const ALLOWED_SETTINGS: [&str; 26] = [
    "prefs.scrobble",
    "prefs.report_youtube",
    "prefs.love_on_lastfm",
    "prefs.lastfm_sync_mode",
    "prefs.import_pace",
    "prefs.sources",
    "prefs.deezer",
    "deezer.user_id",
    "prefs.artwork_sources",
    "scrobble.target.lastfm.playlists",
    "scrobble.target.lastfm.recommendations",
    "scrobble.target.listenbrainz.enabled",
    "scrobble.target.listenbrainz.love",
    "scrobble.target.listenbrainz.sync_mode",
    "scrobble.target.listenbrainz.playlists",
    "scrobble.target.listenbrainz.recommendations",
    "scrobble.target.librefm.enabled",
    "scrobble.target.librefm.love",
    "scrobble.target.librefm.sync_mode",
    "scrobble.target.librefm.playlists",
    "scrobble.target.librefm.recommendations",
    "scrobble.target.custom.enabled",
    "scrobble.target.custom.love",
    "scrobble.target.custom.sync_mode",
    "scrobble.target.custom.playlists",
    "scrobble.target.custom.recommendations",
];

pub const SERVER_ID_KEY: &str = "sync.server_id";
const MAX_PUSH_CHANGES: usize = 500;
/// Tombstones older than this are forgotten; phones behind them must reconcile.
const TOMBSTONE_DAYS: i64 = 180;

#[derive(Debug, thiserror::Error)]
pub enum SyncError {
    #[error("cursor expired")]
    CursorExpired,
    #[error("{0}")]
    Invalid(String),
    #[error(transparent)]
    Db(#[from] rusqlite::Error),
}

pub fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

// ---- migration -----------------------------------------------------------------------------

const TABLES: &str = "
CREATE TABLE IF NOT EXISTS sync_index (
  entity     TEXT NOT NULL,
  key        TEXT NOT NULL,
  seq        INTEGER NOT NULL,
  changed_at INTEGER NOT NULL,
  deleted    INTEGER NOT NULL DEFAULT 0,
  origin     TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (entity, key)
);
CREATE INDEX IF NOT EXISTS sync_index_seq ON sync_index(seq);
CREATE TABLE IF NOT EXISTS sync_counter (
  id      INTEGER PRIMARY KEY CHECK (id = 1),
  seq     INTEGER NOT NULL DEFAULT 0,
  min_seq INTEGER NOT NULL DEFAULT 0,
  muted   INTEGER NOT NULL DEFAULT 0
);
INSERT OR IGNORE INTO sync_counter(id, seq, min_seq, muted) VALUES (1, 0, 0, 0);
";

fn backfill_sql() -> String {
    format!(
        "INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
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
           SELECT 'setting', key, 0, 1, 0 FROM settings WHERE key IN {allow};
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'playlist_folder', uid, 0, MAX(created_at * 1000, 1), 0 FROM playlist_folders WHERE uid IS NOT NULL;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'pin', kind || char(31) || COALESCE((SELECT uid FROM playlists WHERE CAST(id AS TEXT) = pinned_items.item_id AND pinned_items.kind = 'playlist'), item_id), 0, MAX(pinned_at * 1000, 1), 0 FROM pinned_items;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'content_filter', kind || char(31) || target, 0, MAX(created_at * 1000, 1), 0 FROM content_filters;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'followed_artist', COALESCE(NULLIF(artist_key, ''), lower(trim(name))), 0, MAX(followed_at * 1000, 1), 0 FROM followed_artists WHERE trim(name) <> '';
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'new_release', id, 0, MAX(discovered_at * 1000, 1), 0 FROM new_releases;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'search_history', query, 0, MAX(searched_at * 1000, 1), 0 FROM search_history;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'artwork_override', video_id, 0, MAX(updated_at * 1000, 1), 0 FROM artwork_overrides;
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
         UPDATE sync_index SET seq = rowid;
         UPDATE sync_counter SET seq = (SELECT COALESCE(MAX(seq), 0) FROM sync_index) WHERE id = 1;",
        allow = triggers::allow_list()
    )
}

/// Incremental idempotent backfill when upgrading from trigger version < 2:
/// inserts newly synced entities & newly allowlisted settings with freshly incremented `seq`
/// and `changed_at = now_ms()`, and bumps existing playlists that carry `playlist_meta`.
fn backfill_v2(tx: &Connection, ts_ms: i64) -> rusqlite::Result<()> {
    let ts_ms = ts_ms.max(1);
    let allow = triggers::allow_list();
    let sql = format!(
        "INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'setting', key, 0, {ts_ms}, 0 FROM settings WHERE key IN {allow};
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'playlist_folder', uid, 0, {ts_ms}, 0 FROM playlist_folders WHERE uid IS NOT NULL;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'pin', kind || char(31) || COALESCE((SELECT uid FROM playlists WHERE CAST(id AS TEXT) = pinned_items.item_id AND pinned_items.kind = 'playlist'), item_id), 0, {ts_ms}, 0 FROM pinned_items;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'content_filter', kind || char(31) || target, 0, {ts_ms}, 0 FROM content_filters;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'followed_artist', COALESCE(NULLIF(artist_key, ''), lower(trim(name))), 0, {ts_ms}, 0 FROM followed_artists WHERE trim(name) <> '';
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'new_release', id, 0, {ts_ms}, 0 FROM new_releases;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'search_history', query, 0, {ts_ms}, 0 FROM search_history;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'artwork_override', video_id, 0, {ts_ms}, 0 FROM artwork_overrides;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'scrobble_playlist', id, 0, {ts_ms}, 0 FROM scrobble_playlists;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'video_override', video_id, 0, {ts_ms}, 0 FROM video_overrides;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'plex_match', video_id, 0, {ts_ms}, 0 FROM plex_matches WHERE manual = 1;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'source_match', source || char(31) || video_id, 0, {ts_ms}, 0 FROM source_matches WHERE manual = 1;
         INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
           SELECT 'missing_audio', video_id, 0, {ts_ms}, 0 FROM missing_audio;"
    );
    tx.execute_batch(&sql)?;

    let base: i64 = tx.query_row("SELECT seq FROM sync_counter WHERE id=1", [], |r| r.get(0))?;
    let mut next_seq = base;

    let added_rowids: Vec<i64> = {
        let mut stmt = tx.prepare("SELECT rowid FROM sync_index WHERE seq = 0 ORDER BY rowid")?;
        let rows = stmt.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    if !added_rowids.is_empty() {
        let mut upd = tx.prepare("UPDATE sync_index SET seq = ?1 WHERE rowid = ?2")?;
        for rid in added_rowids {
            next_seq += 1;
            upd.execute(params![next_seq, rid])?;
        }
    }

    // Re-emit playlists that already carry playlist_meta so iOS receives their folder/description/cover/pin.
    let meta_uids: Vec<String> = {
        let mut stmt = tx.prepare(
            "SELECT p.uid FROM playlists p JOIN playlist_meta m ON m.playlist_id = p.id WHERE p.uid IS NOT NULL ORDER BY p.id",
        )?;
        let rows = stmt.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    if !meta_uids.is_empty() {
        let mut upd = tx.prepare(
            "INSERT INTO sync_index(entity, key, seq, changed_at, deleted, origin)
             VALUES('playlist', ?1, ?2, ?3, 0, '')
             ON CONFLICT(entity, key) DO UPDATE SET
               seq = excluded.seq,
               changed_at = MAX(excluded.changed_at, sync_index.changed_at + 1),
               deleted = 0,
               origin = ''",
        )?;
        for uid in meta_uids {
            next_seq += 1;
            upd.execute(params![uid, next_seq, ts_ms])?;
        }
    }

    if next_seq > base {
        tx.execute("UPDATE sync_counter SET seq = ?1 WHERE id = 1", [next_seq])?;
    }
    Ok(())
}

/// Create the change-tracking tables, the playlist ids, the triggers and the server id. Additive,
/// idempotent and one transaction: a failure leaves the database as it was.
pub fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    let tx = conn.unchecked_transaction()?;
    tx.execute_batch(TABLES)?;

    let has_uid = tx.prepare("SELECT 1 FROM pragma_table_info('playlists') WHERE name='uid'")?.exists([])?;
    if !has_uid {
        tx.execute_batch("ALTER TABLE playlists ADD COLUMN uid TEXT;")?;
    }
    tx.execute_batch(
        "UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE uid IS NULL;
         CREATE UNIQUE INDEX IF NOT EXISTS playlists_uid ON playlists(uid);
         CREATE INDEX IF NOT EXISTS history_key ON history(profile, video_id, played_at);",
    )?;

    // playlist_folders.uid
    let has_folder_uid = tx.prepare("SELECT 1 FROM pragma_table_info('playlist_folders') WHERE name='uid'")?.exists([])?;
    if !has_folder_uid {
        tx.execute_batch("ALTER TABLE playlist_folders ADD COLUMN uid TEXT;")?;
    }
    tx.execute_batch(
        "UPDATE playlist_folders SET uid = lower(hex(randomblob(16))) WHERE uid IS NULL;
         CREATE UNIQUE INDEX IF NOT EXISTS playlist_folders_uid ON playlist_folders(uid);",
    )?;

    // playlist_meta.pinned & pinned_at
    let has_meta_pinned = tx.prepare("SELECT 1 FROM pragma_table_info('playlist_meta') WHERE name='pinned'")?.exists([])?;
    if !has_meta_pinned {
        tx.execute_batch("ALTER TABLE playlist_meta ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;")?;
    }
    let has_meta_pinned_at = tx.prepare("SELECT 1 FROM pragma_table_info('playlist_meta') WHERE name='pinned_at'")?.exists([])?;
    if !has_meta_pinned_at {
        tx.execute_batch("ALTER TABLE playlist_meta ADD COLUMN pinned_at INTEGER NOT NULL DEFAULT 0;")?;
    }

    // followed_artists.artist_key
    let has_artist_key = tx.prepare("SELECT 1 FROM pragma_table_info('followed_artists') WHERE name='artist_key'")?.exists([])?;
    if !has_artist_key {
        tx.execute_batch("ALTER TABLE followed_artists ADD COLUMN artist_key TEXT;")?;
    }
    tx.execute_batch(
        "UPDATE followed_artists SET artist_key = lower(trim(name)) WHERE artist_key IS NULL OR artist_key = '';
         CREATE INDEX IF NOT EXISTS followed_artists_key ON followed_artists(artist_key);",
    )?;

    // First run: record what is already there (before the triggers exist, so no noise).
    let (seq, rows): (i64, i64) = tx.query_row(
        "SELECT (SELECT seq FROM sync_counter WHERE id=1), (SELECT COUNT(*) FROM sync_index)",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let fresh = seq == 0 && rows == 0;
    if fresh {
        tx.execute_batch(&backfill_sql())?;
    }

    let have: Option<String> =
        tx.query_row("SELECT value FROM settings WHERE key=?1", [triggers::VERSION_KEY], |r| r.get(0)).optional()?;
    let have_ver: u32 = have.as_deref().and_then(|s| s.parse().ok()).unwrap_or(0);
    if !fresh && have_ver < 2 {
        backfill_v2(&tx, now_ms())?;
    }
    if have.as_deref() != Some(triggers::VERSION) {
        tx.execute_batch(&triggers::drop_sql())?;
        tx.execute_batch(&triggers::create_sql())?;
        tx.execute(
            "INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            params![triggers::VERSION_KEY, triggers::VERSION],
        )?;
    }
    tx.execute("INSERT OR IGNORE INTO settings(key,value) VALUES(?1, lower(hex(randomblob(16))))", [SERVER_ID_KEY])?;
    tx.commit()
}

// ---- info ----------------------------------------------------------------------------------

pub struct Counters {
    pub server_id: String,
    pub seq: i64,
    pub min_seq: i64,
}

pub fn counters(c: &Connection) -> rusqlite::Result<Counters> {
    let (seq, min_seq) = c.query_row("SELECT seq, min_seq FROM sync_counter WHERE id=1", [], |r| Ok((r.get(0)?, r.get(1)?)))?;
    let server_id = c.query_row("SELECT value FROM settings WHERE key=?1", [SERVER_ID_KEY], |r| r.get(0))?;
    Ok(Counters { server_id, seq, min_seq })
}

// ---- changes (pull) ------------------------------------------------------------------------

#[derive(Serialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct ChangeOut {
    pub seq: i64,
    pub entity: String,
    pub key: String,
    pub deleted: bool,
    pub changed_at: i64,
    pub origin: String,
    pub data: Option<Value>,
}

#[derive(Serialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct ChangesPage {
    pub since: i64,
    pub next: i64,
    pub has_more: bool,
    pub min_seq: i64,
    pub server_time_ms: i64,
    pub changes: Vec<ChangeOut>,
}

pub fn changes(conn: &Connection, since: i64, limit: i64) -> Result<ChangesPage, SyncError> {
    let since = since.max(0);
    let limit = limit.clamp(1, 1000);
    let tx = conn.unchecked_transaction()?;
    let min_seq: i64 = tx.query_row("SELECT min_seq FROM sync_counter WHERE id=1", [], |r| r.get(0))?;
    if since > 0 && since < min_seq {
        return Err(SyncError::CursorExpired);
    }
    let rows: Vec<(i64, String, String, i64, bool, String)> = tx
        .prepare("SELECT seq,entity,key,changed_at,deleted,origin FROM sync_index WHERE seq > ?1 ORDER BY seq LIMIT ?2")?
        .query_map(params![since, limit + 1], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get::<_, i64>(4)? != 0, r.get(5)?))
        })?
        .collect::<rusqlite::Result<_>>()?;
    let has_more = rows.len() as i64 > limit;
    let mut out = Vec::new();
    for (seq, entity, key, changed_at, deleted, origin) in rows.into_iter().take(limit as usize) {
        let mut deleted = deleted;
        let data = if deleted { None } else { entities::materialize(&tx, &entity, &key)? };
        if !deleted && data.is_none() {
            deleted = true;
        }
        out.push(ChangeOut { seq, entity, key, deleted, changed_at, origin, data });
    }
    let next = out.last().map(|c| c.seq).unwrap_or(since);
    Ok(ChangesPage { since, next, has_more, min_seq, server_time_ms: now_ms(), changes: out })
}

// ---- push ----------------------------------------------------------------------------------

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct PushChange {
    pub entity: String,
    pub key: String,
    #[serde(default)]
    pub deleted: bool,
    pub changed_at: i64,
    #[serde(default)]
    pub data: Option<Value>,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PushResult {
    pub entity: String,
    pub key: String,
    pub status: &'static str,
    pub seq: Option<i64>,
    pub error: Option<String>,
}

pub fn valid_device_id(id: &str) -> bool {
    (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Apply a batch of pushed changes in one transaction (SYNC.md §4.5).
pub fn push(conn: &mut Connection, device_id: &str, changes: &[PushChange]) -> Result<Vec<PushResult>, SyncError> {
    if !valid_device_id(device_id) {
        return Err(SyncError::Invalid("bad deviceId".into()));
    }
    if changes.len() > MAX_PUSH_CHANGES {
        return Err(SyncError::Invalid(format!("at most {MAX_PUSH_CHANGES} changes per push")));
    }
    let mut tx = conn.transaction()?;
    let mut results = Vec::with_capacity(changes.len());
    for ch in changes {
        let mk = |status: &'static str, seq: Option<i64>, error: Option<String>| PushResult {
            entity: ch.entity.clone(),
            key: ch.key.clone(),
            status,
            seq,
            error,
        };
        let op = match entities::validate(&ch.entity, &ch.key, ch.deleted, ch.data.as_ref()) {
            Ok(op) => op,
            Err(e) => {
                results.push(mk("invalid", None, Some(e)));
                continue;
            }
        };
        if ch.changed_at <= 0 {
            results.push(mk("invalid", None, Some("bad changedAt".into())));
            continue;
        }
        let s: Option<(i64, i64, String)> = tx
            .query_row("SELECT changed_at, seq, origin FROM sync_index WHERE entity=?1 AND key=?2", params![ch.entity, ch.key], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .optional()?;
        if let Some((s_at, s_seq, s_origin)) = s {
            if ch.changed_at < s_at {
                results.push(mk("stale", None, None));
                continue;
            }
            if ch.changed_at == s_at {
                // A retried batch (same device, same time) is a no-op; any other tie goes to the server.
                if s_origin == device_id {
                    results.push(mk("applied", Some(s_seq), None));
                } else {
                    results.push(mk("stale", None, None));
                }
                continue;
            }
        }
        let sp = tx.savepoint()?;
        let applied = entities::apply(&sp, &op).and_then(|_| {
            sp.execute("UPDATE sync_counter SET seq = seq + 1 WHERE id = 1", [])?;
            sp.execute(
                "INSERT INTO sync_index(entity,key,seq,changed_at,deleted,origin)
                 VALUES(?1, ?2, (SELECT seq FROM sync_counter WHERE id=1), ?3, ?4, ?5)
                 ON CONFLICT(entity,key) DO UPDATE SET seq=excluded.seq, changed_at=excluded.changed_at,
                   deleted=excluded.deleted, origin=excluded.origin",
                params![ch.entity, ch.key, ch.changed_at, ch.deleted as i64, device_id],
            )?;
            sp.query_row("SELECT seq FROM sync_counter WHERE id=1", [], |r| r.get::<_, i64>(0))
        });
        match applied {
            Ok(seq) => {
                sp.commit()?;
                results.push(mk("applied", Some(seq), None));
            }
            Err(e) => {
                // Dropping the savepoint rolls it back; nothing of this change is left behind.
                drop(sp);
                tracing::warn!("sync push: applying a {} change failed: {e}", ch.entity);
                results.push(mk("invalid", None, Some("could not apply".into())));
            }
        }
    }
    tx.commit()?;
    Ok(results)
}

// ---- tombstone pruning ---------------------------------------------------------------------

/// Forget tombstones older than 180 days and move the cursor floor past them.
pub fn prune(conn: &mut Connection, now_ms: i64) -> rusqlite::Result<usize> {
    let cutoff = now_ms - TOMBSTONE_DAYS * 86_400_000;
    let tx = conn.transaction()?;
    tx.execute(
        "UPDATE sync_counter SET min_seq = MAX(min_seq, (SELECT COALESCE(MAX(seq),0) FROM sync_index WHERE deleted=1 AND changed_at < ?1)) WHERE id=1",
        [cutoff],
    )?;
    let n = tx.execute("DELETE FROM sync_index WHERE deleted=1 AND changed_at < ?1", [cutoff])?;
    tx.commit()?;
    Ok(n)
}

/// Daily; the first run 10 minutes after start.
pub fn spawn_prune_loop(db: Db) {
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(10 * 60)).await;
        loop {
            match db.call(|c| prune(c, now_ms())).await {
                Ok(0) => {}
                Ok(n) => tracing::info!("sync: pruned {n} old tombstones"),
                Err(e) => tracing::warn!("sync: pruning failed: {e:#}"),
            }
            tokio::time::sleep(Duration::from_secs(24 * 3600)).await;
        }
    });
}
