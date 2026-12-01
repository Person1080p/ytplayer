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
pub const ALLOWED_SETTINGS: [&str; 8] = [
    "prefs.scrobble",
    "prefs.report_youtube",
    "prefs.love_on_lastfm",
    "prefs.lastfm_sync_mode",
    "prefs.import_pace",
    "prefs.sources",
    "prefs.deezer",
    "deezer.user_id",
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
         UPDATE sync_index SET seq = rowid;
         UPDATE sync_counter SET seq = (SELECT COALESCE(MAX(seq), 0) FROM sync_index) WHERE id = 1;",
        allow = triggers::allow_list()
    )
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

    // First run: record what is already there (before the triggers exist, so no noise).
    let (seq, rows): (i64, i64) = tx.query_row(
        "SELECT (SELECT seq FROM sync_counter WHERE id=1), (SELECT COUNT(*) FROM sync_index)",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if seq == 0 && rows == 0 {
        tx.execute_batch(&backfill_sql())?;
    }

    let have: Option<String> =
        tx.query_row("SELECT value FROM settings WHERE key=?1", [triggers::VERSION_KEY], |r| r.get(0)).optional()?;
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
