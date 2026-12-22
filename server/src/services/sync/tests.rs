use std::{path::PathBuf, sync::Arc};

use axum::{
    body::{to_bytes, Body},
    http::{header, Request, StatusCode},
};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use tower::ServiceExt;

use super::*;
use crate::routes::sync::MAX_UPLOAD_BYTES;
use crate::{config::Config, db::Db, state::AppState};

const SEP: char = '\u{1f}';

fn tmp_dir() -> PathBuf {
    let d = std::env::temp_dir().join(format!("ytp-sync-test-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

/// A migrated database (through `Db::open`) and a second connection to poke at it.
fn conn() -> (Connection, PathBuf) {
    let dir = tmp_dir();
    let path = dir.join("t.sqlite3");
    drop(Db::open(&path).unwrap());
    let c = Connection::open(&path).unwrap();
    c.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
    (c, dir)
}

fn q1<T: rusqlite::types::FromSql>(c: &Connection, sql: &str) -> T {
    c.query_row(sql, [], |r| r.get(0)).unwrap()
}

fn seq(c: &Connection) -> i64 {
    q1(c, "SELECT seq FROM sync_counter WHERE id=1")
}

/// (seq, changed_at, deleted) of an index row.
fn idx(c: &Connection, entity: &str, key: &str) -> Option<(i64, i64, i64)> {
    c.query_row("SELECT seq,changed_at,deleted FROM sync_index WHERE entity=?1 AND key=?2", params![entity, key], |r| {
        Ok((r.get(0)?, r.get(1)?, r.get(2)?))
    })
    .ok()
}

fn is_uid(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

// ---- migrations ----------------------------------------------------------------------------

#[test]
fn migration_on_a_fresh_database() {
    let (c, _d) = conn();
    let n: i64 = q1(&c, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'");
    assert_eq!(n, triggers::trigger_count() as i64, "all sync triggers + helper triggers");
    assert_eq!(q1::<String>(&c, "SELECT value FROM settings WHERE key='sync.triggers_version'"), triggers::VERSION);
    assert!(is_uid(&q1::<String>(&c, "SELECT value FROM settings WHERE key='sync.server_id'")));
    assert_eq!(seq(&c), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM sync_index"), 0);
    for name in ["playlists_uid", "playlist_folders_uid", "followed_artists_key", "history_key", "sync_index_seq"] {
        assert_eq!(q1::<i64>(&c, &format!("SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='{name}'")), 1, "{name}");
    }
}

#[test]
fn migration_on_a_database_made_by_the_old_migrations() {
    let dir = tmp_dir();
    let path = dir.join("old.sqlite3");
    {
        // The oldest shape: the SCHEMA alone (no history.profile, plex_matches.manual, playlists.uid).
        let c = Connection::open(&path).unwrap();
        c.execute_batch(crate::db::SCHEMA).unwrap();
        c.execute_batch(
            "INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','a','A','x','matched',1000),('local','b','B','y','matched',2000),('plex','p1','P','z','unmatched',3000);
             INSERT INTO playlists(name,created_at,updated_at) VALUES('One',10,20),('Two',11,21);
             INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(1,0,'v1'),(1,1,'v2'),(2,0,'v3');
             INSERT INTO linked_playlists(id,title,added_at) VALUES('PLx','L',500);
             INSERT INTO spotify_playlists(id,name,count,data,synced_at,added_at) VALUES('sp1','S',0,'{}',700,600);
             INSERT INTO history(video_id,played_at,source) VALUES('v1',100,'youtube'),('v1',100,'plex'),('v2',200,'youtube'),('v3',300,'youtube');
             INSERT INTO settings(key,value) VALUES('prefs.scrobble','0'),('plex.token','SECRET'),('prefs.sources','[]');",
        )
        .unwrap();
    }
    let counts = |c: &Connection| -> Vec<i64> {
        ["liked", "playlists", "playlist_items", "linked_playlists", "spotify_playlists", "history"]
            .iter()
            .map(|t| q1(c, &format!("SELECT COUNT(*) FROM {t}")))
            .collect()
    };
    let before = counts(&Connection::open(&path).unwrap());
    drop(Db::open(&path).unwrap());
    let c = Connection::open(&path).unwrap();
    assert_eq!(counts(&c), before, "no data row was added or lost");

    let uids: Vec<String> = c.prepare("SELECT uid FROM playlists ORDER BY id").unwrap().query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
    assert_eq!(uids.len(), 2);
    assert!(uids.iter().all(|u| is_uid(u)) && uids[0] != uids[1]);

    // liked 3 + playlists 2 + linked 1 + spotify 1 + history 3 distinct keys + settings 2 allowlisted
    let n: i64 = q1(&c, "SELECT COUNT(*) FROM sync_index");
    assert_eq!(n, 3 + 2 + 1 + 1 + 3 + 2);
    assert_eq!(seq(&c), n);
    let seqs: Vec<i64> = c.prepare("SELECT seq FROM sync_index ORDER BY seq").unwrap().query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
    assert_eq!(seqs, (1..=n).collect::<Vec<_>>());
    assert_eq!(idx(&c, "liked", &format!("local{SEP}b")).unwrap().1, 2_000_000);
    assert_eq!(idx(&c, "playlist", &uids[0]).unwrap().1, 20_000);
    assert_eq!(idx(&c, "spotify", "sp1").unwrap().1, 700_000);
    assert_eq!(idx(&c, "history", &format!("main{SEP}v1{SEP}100")).unwrap().1, 100_000);
    assert_eq!(idx(&c, "setting", "prefs.scrobble").unwrap().1, 1);
    assert!(idx(&c, "setting", "plex.token").is_none(), "secrets are never indexed");

    // A second start changes nothing.
    let snapshot = |c: &Connection| -> Vec<(String, String, i64, i64)> {
        c.prepare("SELECT entity,key,seq,changed_at FROM sync_index ORDER BY entity,key")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
    };
    let (snap, server_id, uid_snap) = (
        snapshot(&c),
        q1::<String>(&c, "SELECT value FROM settings WHERE key='sync.server_id'"),
        q1::<String>(&c, "SELECT group_concat(uid) FROM playlists"),
    );
    // ...even after a write the triggers tracked (no second backfill).
    c.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','c','C','x','matched',4000)", []).unwrap();
    let snap2 = snapshot(&c);
    assert_eq!(snap2.len(), snap.len() + 1);
    drop(Db::open(&path).unwrap());
    assert_eq!(snapshot(&c), snap2);
    assert_eq!(q1::<String>(&c, "SELECT value FROM settings WHERE key='sync.server_id'"), server_id);
    assert_eq!(q1::<String>(&c, "SELECT group_concat(uid) FROM playlists"), uid_snap);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'"), triggers::trigger_count() as i64);
}

#[test]
fn a_failed_sync_migration_leaves_the_database_as_it_was_and_the_server_starts() {
    let dir = tmp_dir();
    let path = dir.join("dup.sqlite3");
    {
        // Two playlists sharing a uid: the unique index can't be created, so the migration fails part-way.
        let c = Connection::open(&path).unwrap();
        c.execute_batch(crate::db::SCHEMA).unwrap();
        c.execute_batch(
            "ALTER TABLE playlists ADD COLUMN uid TEXT;
             INSERT INTO playlists(name,created_at,updated_at,uid) VALUES('A',1,1,'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),('B',2,2,'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
             INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','a','A','x','matched',1000);",
        )
        .unwrap();
    }
    let db = Db::open(&path).expect("the web app still starts");
    drop(db);
    let c = Connection::open(&path).unwrap();
    for t in ["sync_index", "sync_counter"] {
        assert_eq!(q1::<i64>(&c, &format!("SELECT COUNT(*) FROM sqlite_master WHERE name='{t}'")), 0, "{t} rolled back");
    }
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'"), 0, "no trigger left behind");
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM settings WHERE key LIKE 'sync.%'"), 0);
    // Writes from the web keep working without the sync tables.
    c.execute("INSERT INTO liked(provider,provider_id,title,artist,status,added_at) VALUES('local','b','B','y','matched',2000)", []).unwrap();
    c.execute("INSERT INTO playlists(name,created_at,updated_at) VALUES('C',3,3)", []).unwrap();
    c.execute("DELETE FROM playlists WHERE name='C'", []).unwrap();
}

#[test]
fn backfill_of_a_large_history_is_fast() {
    let dir = tmp_dir();
    let path = dir.join("big.sqlite3");
    {
        let c = Connection::open(&path).unwrap();
        c.execute_batch(crate::db::SCHEMA).unwrap();
        let tx = c.unchecked_transaction().unwrap();
        {
            let mut ins = tx.prepare("INSERT INTO history(video_id,played_at,source) VALUES(?1,?2,'youtube')").unwrap();
            for i in 0..100_000i64 {
                ins.execute(params![format!("v{:010}", i % 5000), 1_700_000_000 + i]).unwrap();
            }
        }
        tx.commit().unwrap();
    }
    let started = std::time::Instant::now();
    drop(Db::open(&path).unwrap());
    let took = started.elapsed();
    let c = Connection::open(&path).unwrap();
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM sync_index WHERE entity='history'"), 100_000);
    assert!(took < std::time::Duration::from_secs(20), "migration of 100k history rows took {took:?}");
    eprintln!("migration of 100k history rows: {took:?}");
}

#[test]
fn bumping_the_trigger_version_recreates_triggers() {
    let (c, _d) = conn();
    c.execute("UPDATE settings SET value='0' WHERE key='sync.triggers_version'", []).unwrap();
    c.execute_batch("DROP TRIGGER sync_liked_ai;").unwrap();
    migrate(&c).unwrap();
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'"), triggers::trigger_count() as i64);
    assert_eq!(q1::<String>(&c, "SELECT value FROM settings WHERE key='sync.triggers_version'"), triggers::VERSION);
}

// ---- triggers (the SQL of the web handlers) --------------------------------------------------

fn like(c: &Connection, id: &str) {
    c.execute(
        "INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES('local',?1,'T','A',NULL,NULL,?1,'matched',1700000000)
         ON CONFLICT(provider,provider_id) DO UPDATE SET title=excluded.title, artist=excluded.artist, album=excluded.album, duration=excluded.duration, video_id=excluded.video_id, status=excluded.status",
        [id],
    )
    .unwrap();
}

#[test]
fn liked_writes_are_tracked() {
    let (c, _d) = conn();
    let key = format!("local{SEP}abc");
    like(&c, "abc");
    let (s1, at1, d1) = idx(&c, "liked", &key).unwrap();
    assert_eq!((s1, d1), (1, 0));
    assert!((at1 - now_ms()).abs() < 5000);
    // an upsert that changes nothing: not tracked
    like(&c, "abc");
    assert_eq!(seq(&c), 1);
    // a change
    c.execute("UPDATE liked SET video_id='zzz', status='manual' WHERE provider='local' AND provider_id='abc'", []).unwrap();
    let (s2, at2, d2) = idx(&c, "liked", &key).unwrap();
    assert_eq!((s2, d2), (2, 0));
    assert!(at2 > at1 - 1);
    c.execute("DELETE FROM liked WHERE video_id='zzz'", []).unwrap();
    let (s3, _, d3) = idx(&c, "liked", &key).unwrap();
    assert_eq!((s3, d3), (3, 1));
    // liking it again turns the tombstone back into a row, and changed_at only moves forward
    let before = idx(&c, "liked", &key).unwrap().1;
    like(&c, "abc");
    let (s4, at4, d4) = idx(&c, "liked", &key).unwrap();
    assert_eq!((s4, d4), (4, 0));
    assert!(at4 > before);
}

#[test]
fn changed_at_is_monotonic_per_key() {
    let (c, _d) = conn();
    like(&c, "abc");
    let future = now_ms() + 3_600_000;
    c.execute("UPDATE sync_index SET changed_at=?1", [future]).unwrap();
    c.execute("UPDATE liked SET status='error'", []).unwrap();
    assert_eq!(idx(&c, "liked", &format!("local{SEP}abc")).unwrap().1, future + 1);
}

#[test]
fn playlist_writes_are_tracked() {
    let (c, _d) = conn();
    // POST /playlists
    c.execute("INSERT INTO playlists(name, created_at, updated_at) VALUES('Mix',1,1)", []).unwrap();
    let id = c.last_insert_rowid();
    let uid: String = c.query_row("SELECT uid FROM playlists WHERE id=?1", [id], |r| r.get(0)).unwrap();
    assert!(is_uid(&uid));
    assert_eq!(idx(&c, "playlist", &uid).unwrap().2, 0);
    let s0 = seq(&c);
    for (i, v) in ["a", "b"].iter().enumerate() {
        c.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)", params![id, i as i64, v]).unwrap();
    }
    assert_eq!(seq(&c), s0 + 2, "each item write is recorded for its playlist");
    // PUT /playlists/{id}: rename, replace tracks, touch updated_at
    c.execute("UPDATE playlists SET name='Mix 2' WHERE id=?1", [id]).unwrap();
    c.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [id]).unwrap();
    c.execute("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,0,'b')", [id]).unwrap();
    c.execute("UPDATE playlists SET updated_at=99 WHERE id=?1", [id]).unwrap();
    let (s1, _, d1) = idx(&c, "playlist", &uid).unwrap();
    assert_eq!(d1, 0);
    assert_eq!(s1, seq(&c));
    // an update that changes nothing is not tracked
    let s = seq(&c);
    c.execute("UPDATE playlists SET name='Mix 2' WHERE id=?1", [id]).unwrap();
    assert_eq!(seq(&c), s);
    // DELETE /playlists/{id}: the cascade removes the items; the end state is a tombstone
    c.execute("DELETE FROM playlists WHERE id=?1", [id]).unwrap();
    let (_, _, d) = idx(&c, "playlist", &uid).unwrap();
    assert_eq!(d, 1);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM playlist_items"), 0);
}

#[test]
fn linked_spotify_history_and_settings_are_tracked() {
    let (c, _d) = conn();
    c.execute("INSERT INTO linked_playlists(id,title,subtitle,thumbnail,added_at) VALUES('PL1','T',NULL,NULL,5) ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail", []).unwrap();
    assert_eq!(idx(&c, "linked", "PL1").unwrap().2, 0);
    let s = seq(&c);
    c.execute("INSERT INTO linked_playlists(id,title,subtitle,thumbnail,added_at) VALUES('PL1','T',NULL,NULL,9) ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail", []).unwrap();
    assert_eq!(seq(&c), s, "re-linking with the same details is not a change");
    c.execute("DELETE FROM linked_playlists WHERE id='PL1'", []).unwrap();
    assert_eq!(idx(&c, "linked", "PL1").unwrap().2, 1);

    let upsert = "INSERT INTO spotify_playlists(id,name,owner,thumbnail,count,data,synced_at,added_at) VALUES('sp','N',NULL,NULL,1,?1,7,7)
                  ON CONFLICT(id) DO UPDATE SET name=excluded.name, owner=excluded.owner, thumbnail=excluded.thumbnail, count=excluded.count, data=excluded.data, synced_at=excluded.synced_at";
    c.execute(upsert, ["{}"]).unwrap();
    let s = seq(&c);
    c.execute(upsert, ["{}"]).unwrap();
    assert_eq!(seq(&c), s);
    c.execute(upsert, ["{\"a\":1}"]).unwrap();
    assert_eq!(seq(&c), s + 1);
    c.execute("DELETE FROM spotify_playlists WHERE id='sp'", []).unwrap();
    assert_eq!(idx(&c, "spotify", "sp").unwrap().2, 1);

    // history: insert tracked, delivery-state updates not, profile reset = tombstones
    c.execute("INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) VALUES('vid',1234,'youtube',0,0,'fresh')", []).unwrap();
    let hk = format!("fresh{SEP}vid{SEP}1234");
    assert_eq!(idx(&c, "history", &hk).unwrap().2, 0);
    let s = seq(&c);
    c.execute("UPDATE history SET scrobbled=1, yt_reported=1", []).unwrap();
    assert_eq!(seq(&c), s);
    c.execute("DELETE FROM history WHERE profile='fresh'", []).unwrap();
    assert_eq!(idx(&c, "history", &hk).unwrap().2, 1);

    // settings: only the allowlist, only real changes
    let set = |k: &str, v: &str| c.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [k, v]).unwrap();
    let s = seq(&c);
    set("prefs.scrobble", "0");
    assert_eq!(seq(&c), s + 1);
    set("prefs.scrobble", "0");
    assert_eq!(seq(&c), s + 1, "unchanged value");
    set("plex.token", "secret");
    set("prefs.audio_cache_hours", "5");
    set("queue.main", "{}");
    assert_eq!(seq(&c), s + 1, "not allowlisted");
    set("prefs.scrobble", "1");
    assert_eq!(seq(&c), s + 2);
    c.execute("DELETE FROM settings WHERE key LIKE 'prefs.scrobble%'", []).unwrap();
    assert_eq!(idx(&c, "setting", "prefs.scrobble").unwrap().2, 1);
    assert!(idx(&c, "setting", "plex.token").is_none());
}

#[test]
fn muted_writes_leave_no_trace() {
    let (c, _d) = conn();
    c.execute("UPDATE sync_counter SET muted=1", []).unwrap();
    like(&c, "abc");
    assert_eq!(seq(&c), 0);
    c.execute("UPDATE sync_counter SET muted=0", []).unwrap();
}

// ---- changes -------------------------------------------------------------------------------

#[test]
fn changes_page_in_order_and_coalesce() {
    let (c, _d) = conn();
    for id in ["a", "b", "c", "d", "e"] {
        like(&c, id);
    }
    for st in ["error", "deferred", "manual"] {
        c.execute("UPDATE liked SET status=?1 WHERE provider_id='a'", [st]).unwrap();
    }
    let mut got = Vec::new();
    let mut since = 0;
    let mut pages = 0;
    loop {
        let p = changes(&c, since, 2).unwrap();
        pages += 1;
        assert_eq!(p.since, since);
        got.extend(p.changes.iter().map(|ch| (ch.seq, ch.key.clone())));
        since = p.next;
        if !p.has_more {
            break;
        }
    }
    assert_eq!(pages, 3);
    assert_eq!(got.len(), 5, "a key edited several times appears once");
    assert!(got.windows(2).all(|w| w[0].0 < w[1].0));
    assert_eq!(got.last().unwrap().1, format!("local{SEP}a"), "the latest edit is last");
    let p = changes(&c, since, 2).unwrap();
    assert!(p.changes.is_empty() && !p.has_more && p.next == since);
}

#[test]
fn changes_tombstones_and_vanished_rows() {
    let (c, _d) = conn();
    like(&c, "a");
    like(&c, "b");
    c.execute("DELETE FROM liked WHERE provider_id='a'", []).unwrap();
    // a row whose data is gone without the triggers noticing
    c.execute("UPDATE sync_counter SET muted=1", []).unwrap();
    c.execute("DELETE FROM liked WHERE provider_id='b'", []).unwrap();
    c.execute("UPDATE sync_counter SET muted=0", []).unwrap();
    let p = changes(&c, 0, 100).unwrap();
    assert_eq!(p.changes.len(), 2);
    for ch in &p.changes {
        assert!(ch.deleted && ch.data.is_none(), "{ch:?}");
    }
}

#[test]
fn pruned_tombstones_expire_old_cursors() {
    let (c0, _d) = conn();
    let mut c = c0;
    like(&c, "a");
    like(&c, "b");
    c.execute("DELETE FROM liked WHERE provider_id='a'", []).unwrap();
    let old = now_ms() - 181 * 86_400_000;
    c.execute("UPDATE sync_index SET changed_at=?1 WHERE deleted=1", [old]).unwrap();
    let tomb_seq: i64 = q1(&c, "SELECT seq FROM sync_index WHERE deleted=1");
    assert_eq!(prune(&mut c, now_ms()).unwrap(), 1);
    assert_eq!(q1::<i64>(&c, "SELECT min_seq FROM sync_counter"), tomb_seq);
    assert!(matches!(changes(&c, 1, 10), Err(SyncError::CursorExpired)));
    assert!(changes(&c, 0, 10).is_ok(), "a full pull is always allowed");
    assert!(changes(&c, tomb_seq, 10).is_ok());
}

// ---- push ----------------------------------------------------------------------------------

fn liked_change(id: &str, at: i64, title: &str) -> PushChange {
    PushChange {
        entity: "liked".into(),
        key: format!("local{SEP}{id}"),
        deleted: false,
        changed_at: at,
        data: Some(json!({"provider":"local","providerId":id,"title":title,"artist":"A","album":null,"duration":10,"videoId":id,"status":"matched","addedAt":1700000000,
            "track":{"videoId":id,"title":title,"artist":"A","duration":10}})),
    }
}

fn status_of(r: &[PushResult]) -> Vec<&'static str> {
    r.iter().map(|x| x.status).collect()
}

#[test]
fn push_applies_newer_and_rejects_older() {
    let (mut c, _d) = conn();
    let at = now_ms() + 10_000;
    let r = push(&mut c, "dev1", &[liked_change("abc", at, "New")]).unwrap();
    assert_eq!(status_of(&r), ["applied"]);
    assert!(r[0].seq.is_some());
    assert_eq!(q1::<String>(&c, "SELECT title FROM liked WHERE provider_id='abc'"), "New");
    assert_eq!(q1::<String>(&c, "SELECT title FROM tracks WHERE video_id='abc'"), "New");
    let (s, a, d) = idx(&c, "liked", &format!("local{SEP}abc")).unwrap();
    assert_eq!((s, a, d), (r[0].seq.unwrap(), at, 0));
    assert_eq!(q1::<String>(&c, "SELECT origin FROM sync_index"), "dev1");

    // older: stale, nothing written
    let r = push(&mut c, "dev1", &[liked_change("abc", at - 1, "Old")]).unwrap();
    assert_eq!(status_of(&r), ["stale"]);
    assert_eq!(q1::<String>(&c, "SELECT title FROM liked WHERE provider_id='abc'"), "New");
    // tie, same origin: an idempotent retry
    let seq_before = seq(&c);
    let r = push(&mut c, "dev1", &[liked_change("abc", at, "New")]).unwrap();
    assert_eq!(status_of(&r), ["applied"]);
    assert_eq!(r[0].seq, Some(seq_before));
    assert_eq!(seq(&c), seq_before);
    // tie, another origin: the server wins
    let r = push(&mut c, "dev2", &[liked_change("abc", at, "Other")]).unwrap();
    assert_eq!(status_of(&r), ["stale"]);
    // newer wins again
    let r = push(&mut c, "dev2", &[liked_change("abc", at + 1, "Other")]).unwrap();
    assert_eq!(status_of(&r), ["applied"]);
    assert_eq!(q1::<String>(&c, "SELECT origin FROM sync_index"), "dev2");
}

#[test]
fn push_loses_to_a_web_edit_made_later() {
    let (mut c, _d) = conn();
    like(&c, "abc");
    let web_at = idx(&c, "liked", &format!("local{SEP}abc")).unwrap().1;
    let r = push(&mut c, "dev1", &[liked_change("abc", web_at - 5, "Phone")]).unwrap();
    assert_eq!(status_of(&r), ["stale"]);
    let r = push(&mut c, "dev1", &[liked_change("abc", web_at + 5, "Phone")]).unwrap();
    assert_eq!(status_of(&r), ["applied"]);
}

#[test]
fn push_tombstones() {
    let (mut c, _d) = conn();
    like(&c, "abc");
    let key = format!("local{SEP}abc");
    let at = idx(&c, "liked", &key).unwrap().1;
    // an older delete loses
    let del = |at| PushChange { entity: "liked".into(), key: key.clone(), deleted: true, changed_at: at, data: None };
    assert_eq!(status_of(&push(&mut c, "d", &[del(at - 1)]).unwrap()), ["stale"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM liked"), 1);
    assert_eq!(status_of(&push(&mut c, "d", &[del(at + 100)]).unwrap()), ["applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM liked"), 0);
    let (_, a, d) = idx(&c, "liked", &key).unwrap();
    assert_eq!((a, d), (at + 100, 1));
    // deleting something the server never had still records the tombstone
    let missing = PushChange { entity: "liked".into(), key: format!("local{SEP}nope"), deleted: true, changed_at: 5, data: None };
    assert_eq!(status_of(&push(&mut c, "d", &[missing]).unwrap()), ["applied"]);
    assert_eq!(idx(&c, "liked", &format!("local{SEP}nope")).unwrap().2, 1);
    // and a pull shows tombstones with no data
    let p = changes(&c, 0, 10).unwrap();
    assert!(p.changes.iter().all(|c| c.deleted && c.data.is_none()));
}

#[test]
fn push_playlist_creates_by_uid_and_replaces_items_in_order() {
    let (mut c, _d) = conn();
    let uid = "3f2a9c0d1e2b4a5c6d7e8f90a1b2c3d4";
    let pl = |at: i64, items: Value, name: &str| PushChange {
        entity: "playlist".into(),
        key: uid.into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"uid":uid,"name":name,"createdAt":1764000000,"updatedAt":1764590001,"items":items,
            "tracks":[{"videoId":"dQw4w9WgXcQ","title":"Never","artist":"Rick","duration":213}]})),
    };
    let at = now_ms() + 1000;
    let r = push(&mut c, "d", &[pl(at, json!(["dQw4w9WgXcQ", "plex_12345", "song_0123456789abcdef"]), "  Road trip ")]).unwrap();
    assert_eq!(status_of(&r), ["applied"]);
    assert_eq!(q1::<String>(&c, "SELECT name FROM playlists WHERE uid='3f2a9c0d1e2b4a5c6d7e8f90a1b2c3d4'"), "Road trip");
    let items = |c: &Connection| -> Vec<String> {
        c.prepare("SELECT video_id FROM playlist_items ORDER BY pos").unwrap().query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect()
    };
    assert_eq!(items(&c), ["dQw4w9WgXcQ", "plex_12345", "song_0123456789abcdef"]);
    let r = push(&mut c, "d", &[pl(at + 1, json!(["song_0123456789abcdef", "dQw4w9WgXcQ"]), "Renamed")]).unwrap();
    assert_eq!(status_of(&r), ["applied"]);
    assert_eq!(items(&c), ["song_0123456789abcdef", "dQw4w9WgXcQ"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM playlists"), 1);
    // the pull shows exactly that
    let p = changes(&c, 0, 10).unwrap();
    let data = p.changes.iter().find(|c| c.entity == "playlist").unwrap().data.clone().unwrap();
    assert_eq!(data["name"], "Renamed");
    assert_eq!(data["items"], json!(["song_0123456789abcdef", "dQw4w9WgXcQ"]));
    assert_eq!(data["tracks"].as_array().unwrap().len(), 1, "only items that have a track row");
    // delete
    let del = PushChange { entity: "playlist".into(), key: uid.into(), deleted: true, changed_at: at + 2, data: None };
    assert_eq!(status_of(&push(&mut c, "d", &[del]).unwrap()), ["applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM playlists"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM playlist_items"), 0);
}

#[test]
fn push_history_arrives_as_delivered() {
    let (mut c, _d) = conn();
    let ch = PushChange {
        entity: "history".into(),
        key: format!("main{SEP}dQw4w9WgXcQ{SEP}1764590000"),
        deleted: false,
        changed_at: 1_764_590_000_000,
        data: Some(json!({"profile":"main","videoId":"dQw4w9WgXcQ","playedAt":1764590000,"source":"youtube"})),
    };
    assert_eq!(status_of(&push(&mut c, "d", &[ch]).unwrap()), ["applied"]);
    let (s, y, p): (i64, i64, String) = c
        .query_row("SELECT scrobbled, yt_reported, profile FROM history", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap();
    assert_eq!((s, y, p.as_str()), (2, 2, "main"));
}

#[test]
fn push_invalid_changes_do_not_stop_the_batch() {
    let (mut c, _d) = conn();
    let at = now_ms() + 1000;
    let bad_setting = PushChange { entity: "setting".into(), key: "prefs.import_pace".into(), deleted: false, changed_at: at, data: Some(json!({"value":"warp"})) };
    let secret = PushChange { entity: "setting".into(), key: "plex.token".into(), deleted: false, changed_at: at, data: Some(json!({"value":"x"})) };
    let bad_status = {
        let mut ch = liked_change("bad", at, "T");
        ch.data.as_mut().unwrap()["status"] = json!("weird");
        ch
    };
    let bad_id = liked_change("a/../b", at, "T");
    let mismatch = {
        let mut ch = liked_change("m", at, "T");
        ch.key = format!("local{SEP}other");
        ch
    };
    let unknown = PushChange { entity: "queue".into(), key: "x".into(), deleted: false, changed_at: at, data: None };
    let zero = liked_change("zero", 0, "T");
    let good = liked_change("good", at, "Fine");
    let good_setting = PushChange { entity: "setting".into(), key: "prefs.import_pace".into(), deleted: false, changed_at: at, data: Some(json!({"value":"very_slow"})) };
    let r = push(&mut c, "d", &[bad_setting, secret, bad_status, bad_id, mismatch, unknown, zero, good, good_setting]).unwrap();
    assert_eq!(status_of(&r), ["invalid", "invalid", "invalid", "invalid", "invalid", "invalid", "invalid", "applied", "applied"]);
    assert!(r[0].error.as_deref().unwrap().contains("prefs.import_pace"));
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM liked"), 1);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM settings WHERE key='plex.token'"), 0);
    assert_eq!(q1::<String>(&c, "SELECT value FROM settings WHERE key='prefs.import_pace'"), "very_slow");
}

#[test]
fn push_limits_and_setting_validation() {
    let (mut c, _d) = conn();
    let many: Vec<PushChange> = (0..501).map(|i| liked_change(&format!("id{i}"), 5, "T")).collect();
    assert!(matches!(push(&mut c, "d", &many), Err(SyncError::Invalid(_))));
    assert!(matches!(push(&mut c, "bad id!", &[]), Err(SyncError::Invalid(_))));
    let s = |k: &str, v: &str| entities::validate("setting", k, false, Some(&json!({ "value": v }))).is_ok();
    assert!(s("prefs.scrobble", "1") && !s("prefs.scrobble", "true"));
    assert!(s("prefs.lastfm_sync_mode", "both") && !s("prefs.lastfm_sync_mode", "x"));
    assert!(s("prefs.import_pace", "normal") && !s("prefs.import_pace", ""));
    assert!(s("prefs.sources", r#"[{"id":"plex","on":true},{"id":"youtube","on":true},{"id":"jellyfin","on":false},{"id":"local","on":true}]"#));
    assert!(!s("prefs.sources", r#"[{"id":"plex","on":true}]"#));
    assert!(!s("prefs.sources", "nope"));
    assert!(s("deezer.user_id", "123") && !s("deezer.user_id", &"9".repeat(65)));
    assert!(!s("ytmusic.cookie", "x"));
}

#[test]
fn push_spotify_and_linked() {
    let (mut c, _d) = conn();
    let at = now_ms() + 1000;
    let sp = PushChange {
        entity: "spotify".into(),
        key: "37i9dQZF1DX".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"id":"37i9dQZF1DX","name":"Mix","owner":"me","thumbnail":null,"count":1,"syncedAt":5,"addedAt":4,
            "playlist":{"id":"37i9dQZF1DX","name":"Mix","owner":"me","thumbnail":null,"source":"embed","syncedAt":5,
                "tracks":[{"videoId":"spotify_abc","title":"S","artist":"X"}]}})),
    };
    let linked = PushChange {
        entity: "linked".into(),
        key: "PLabc_-".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"id":"PLabc_-","title":"  ","addedAt":9})),
    };
    let wrong_pl = {
        let mut ch = sp_clone(&sp);
        ch.data.as_mut().unwrap()["playlist"]["id"] = json!("other");
        ch
    };
    let r = push(&mut c, "d", &[sp_clone(&sp), linked, wrong_pl]).unwrap();
    assert_eq!(status_of(&r), ["applied", "applied", "stale"].map(|s| if s == "stale" { "invalid" } else { s }));
    assert_eq!(q1::<String>(&c, "SELECT title FROM linked_playlists"), "Playlist");
    let p = changes(&c, 0, 10).unwrap();
    let d = p.changes.iter().find(|c| c.entity == "spotify").unwrap().data.clone().unwrap();
    assert!(d["playlist"].is_object(), "the playlist is an object, not a string");
    assert_eq!(d["playlist"]["tracks"][0]["videoId"], "spotify_abc");
    assert_eq!(q1::<String>(&c, "SELECT title FROM tracks WHERE video_id='spotify_abc'"), "S");
}

fn sp_clone(ch: &PushChange) -> PushChange {
    PushChange { entity: ch.entity.clone(), key: ch.key.clone(), deleted: ch.deleted, changed_at: ch.changed_at, data: ch.data.clone() }
}

// ---- golden JSON ---------------------------------------------------------------------------

#[test]
fn golden_wire_format() {
    let (c, _d) = conn();
    c.execute_batch(
        "INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES('dQw4w9WgXcQ','Never Gonna Give You Up','Rick Astley','Whenever You Need Somebody',213,'https://lh3.googleusercontent.com/abc=w544-h544-l90-rj',1);
         INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES('local','dQw4w9WgXcQ','Never Gonna Give You Up','Rick Astley','Whenever You Need Somebody',213,'dQw4w9WgXcQ','matched',1764590000);",
    )
    .unwrap();
    let p = changes(&c, 0, 500).unwrap();
    let v = serde_json::to_value(&p).unwrap();
    for k in ["since", "next", "hasMore", "minSeq", "serverTimeMs", "changes"] {
        assert!(v.get(k).is_some(), "{k}");
    }
    let ch = &v["changes"][0];
    assert_eq!(ch["key"], "local\u{1f}dQw4w9WgXcQ");
    assert_eq!(ch["origin"], "");
    assert_eq!(ch["deleted"], false);
    assert!(ch["changedAt"].is_i64() && ch["seq"].is_i64());
    assert_eq!(
        ch["data"],
        json!({"provider":"local","providerId":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","artist":"Rick Astley","album":"Whenever You Need Somebody",
            "duration":213,"videoId":"dQw4w9WgXcQ","status":"matched","addedAt":1764590000,
            "track":{"videoId":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","artist":"Rick Astley","album":"Whenever You Need Somebody","duration":213,
                "thumbnail":"https://lh3.googleusercontent.com/abc=w544-h544-l90-rj"}})
    );
    // the exact push body of SYNC.md §3.4 parses
    let body = r#"{ "deviceId": "8c1d0e6f3b2a4d9e8f7a6b5c4d3e2f10",
      "changes": [
        { "entity": "playlist", "key": "3f2a9c0d1e2b4a5c6d7e8f90a1b2c3d4", "deleted": false, "changedAt": 1764590001000,
          "data": { "uid": "3f2a9c0d1e2b4a5c6d7e8f90a1b2c3d4", "name": "Road trip", "createdAt": 1764000000, "updatedAt": 1764590001,
                    "items": ["dQw4w9WgXcQ", "plex_12345", "song_0123456789abcdef"],
                    "tracks": [ { "videoId": "dQw4w9WgXcQ", "title": "Never Gonna Give You Up", "artist": "Rick Astley", "duration": 213 } ] } },
        { "entity": "liked", "key": "local\u001fabcdefghijk", "deleted": true, "changedAt": 1764590002000, "data": null } ] }"#;
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct B {
        device_id: String,
        changes: Vec<PushChange>,
    }
    let b: B = serde_json::from_str(body).unwrap();
    let mut c = c;
    let r = push(&mut c, &b.device_id, &b.changes).unwrap();
    assert_eq!(status_of(&r), ["applied", "applied"]);
    let rj = serde_json::to_value(&r[1]).unwrap();
    assert_eq!(rj["key"], "local\u{1f}abcdefghijk");
    assert_eq!(rj["status"], "applied");
    assert!(rj["seq"].is_i64() && rj["error"].is_null());
}

// ---- HTTP: auth, credentials, cache ----------------------------------------------------------

const TOKEN: &str = "test-token-123";

struct Harness {
    st: Arc<AppState>,
    app: axum::Router,
    dir: PathBuf,
}

async fn harness(token: Option<&str>, tweak: impl FnOnce(&mut Config)) -> Harness {
    let dir = tmp_dir();
    let mut cfg = Config {
        bind: "127.0.0.1:0".parse().unwrap(),
        data_dir: dir.clone(),
        web_dir: dir.join("nope"),
        public_url: None,
        access_token: token.map(String::from),
        lastfm_api_key: None,
        lastfm_api_secret: None,
        ytdlp_path: None,
        bin_dir: dir.join("bin"),
        signin_browser_url: None,
        tailscale: crate::config::TailscaleConfig { embedded: false, hostname: "t".into(), authkey: None, state_dir: dir.join("ts") },
        sync_uploads: true,
        sync_cache_max_bytes: 50 << 30,
    };
    tweak(&mut cfg);
    let db = Db::open(&dir.join("ytp.sqlite3")).unwrap();
    let http = reqwest::Client::new();
    let (events, _) = tokio::sync::broadcast::channel(8);
    let st = Arc::new(AppState {
        yt: crate::services::ytmusic::YtMusic::new(http.clone(), db.clone()),
        ytdlp: crate::services::ytdlp::YtDlp::new(http.clone(), None, dir.clone(), dir.join("bin")),
        audio_cache: Arc::new(crate::services::audiocache::AudioCache::new(&dir, db.clone(), http.clone())),
        plex: crate::services::plex::Plex::new(http.clone(), db.clone()),
        jellyfin: crate::services::jellyfin::Jellyfin::new(http.clone(), db.clone()),
        lastfm: crate::services::lastfm::LastFm::new(http.clone(), db.clone(), cfg.lastfm_api_key.clone(), cfg.lastfm_api_secret.clone()),
        queue: tokio::sync::Mutex::new(crate::services::queue::Queue::load(&db).await),
        sessions: Default::default(),
        player: Default::default(),
        tailscale: Default::default(),
        connect: Default::default(),
        social: Default::default(),
        events,
        http,
        db,
        cfg,
    });
    st.audio_cache.load().await;
    let app = crate::routes::router(st.clone());
    Harness { st, app, dir }
}

impl Harness {
    async fn send(&self, req: Request<Body>) -> (StatusCode, axum::http::HeaderMap, Vec<u8>) {
        let resp = self.app.clone().oneshot(req).await.unwrap();
        let (status, headers) = (resp.status(), resp.headers().clone());
        (status, headers, to_bytes(resp.into_body(), usize::MAX).await.unwrap().to_vec())
    }
    fn req(method: &str, uri: &str, token: bool) -> axum::http::request::Builder {
        let mut b = Request::builder().method(method).uri(uri);
        if token {
            b = b.header(header::AUTHORIZATION, format!("Bearer {TOKEN}"));
        }
        b
    }
    async fn json(&self, method: &str, uri: &str, token: bool, body: Option<Value>) -> (StatusCode, Value) {
        let b = Self::req(method, uri, token).header(header::CONTENT_TYPE, "application/json");
        let req = b.body(body.map(|v| Body::from(v.to_string())).unwrap_or_else(Body::empty)).unwrap();
        let (s, _, bytes) = self.send(req).await;
        (s, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }
}

#[tokio::test]
async fn routes_need_the_token_when_one_is_set() {
    let h = harness(Some(TOKEN), |_| {}).await;
    for (m, uri) in [("GET", "/api/sync/info"), ("GET", "/api/sync/changes"), ("POST", "/api/sync/push"), ("GET", "/api/sync/credentials"), ("GET", "/api/sync/cache"), ("GET", "/api/sync/cache/abcdefghijk"), ("PUT", "/api/sync/cache/abcdefghijk")] {
        let (s, _) = h.json(m, uri, false, None).await;
        assert_eq!(s, StatusCode::UNAUTHORIZED, "{m} {uri}");
    }
    let (s, _) = h.json("GET", "/api/auth/check", false, None).await;
    assert_eq!(s, StatusCode::OK, "the probe stays open");
    let (s, v) = h.json("GET", "/api/sync/info", true, None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["protocol"], 1);
    assert_eq!(v["accessTokenConfigured"], true);
    assert!(is_uid(v["serverId"].as_str().unwrap()));
    assert_eq!(v["settingsKeys"].as_array().unwrap().len(), 26);
    assert_eq!(v["cache"]["maxUploadBytes"], 209_715_200);
}

#[tokio::test]
async fn info_headers_and_pull_over_http() {
    let h = harness(None, |_| {}).await;
    let req = Harness::req("GET", "/api/sync/info", false).body(Body::empty()).unwrap();
    let (s, headers, _) = h.send(req).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(headers.get(header::CACHE_CONTROL).unwrap(), "no-store");
    // the unchanged web write path feeds the pull
    let (s, _) = h.json("POST", "/api/playlists", false, Some(json!({"name":"Web","tracks":[{"videoId":"abc","title":"T","artist":"A"}]}))).await;
    assert_eq!(s, StatusCode::OK);
    let (s, v) = h.json("GET", "/api/sync/changes?since=0&limit=10", false, None).await;
    assert_eq!(s, StatusCode::OK);
    let ch = v["changes"].as_array().unwrap().iter().find(|c| c["entity"] == "playlist").unwrap();
    assert_eq!(ch["data"]["name"], "Web");
    assert_eq!(ch["data"]["items"], json!(["abc"]));
    // existing web write paths keep working (like, unlike, rename, reorder, delete, prefs)
    let (s, _) = h.json("PUT", "/api/tracks/abc/liked", false, Some(json!({"liked":true,"track":{"videoId":"abc","title":"T","artist":"A"}}))).await;
    assert!(s.is_success(), "{s}");
    let (s, _) = h.json("PUT", "/api/tracks/abc/liked", false, Some(json!({"liked":false,"track":{"videoId":"abc","title":"T","artist":"A"}}))).await;
    assert!(s.is_success(), "{s}");
    let (s, pls) = h.json("GET", "/api/playlists", false, None).await;
    assert_eq!(s, StatusCode::OK);
    let id = pls[0]["id"].as_i64().unwrap();
    let t = json!([{"videoId":"b","title":"B","artist":"A"},{"videoId":"abc","title":"T","artist":"A"}]);
    let (s, _) = h.json("PUT", &format!("/api/playlists/{id}"), false, Some(json!({"name":"Renamed","tracks":t}))).await;
    assert_eq!(s, StatusCode::OK);
    let (s, _) = h.json("PUT", "/api/prefs", false, Some(json!({"scrobble":false,"reportYoutube":true,"loveOnLastfm":true,"lastfmSync":"off","logYoutube":false,"importPace":"slow","deezer":false,"audioCacheHours":3}))).await;
    assert!(s.is_success(), "prefs: {s}");
    let (_, v) = h.json("GET", "/api/sync/changes?since=0", false, None).await;
    let keys: Vec<(String, bool)> = v["changes"].as_array().unwrap().iter().map(|c| (c["entity"].as_str().unwrap().into(), c["deleted"].as_bool().unwrap())).collect();
    assert!(keys.contains(&("liked".into(), true)), "{keys:?}");
    assert!(keys.contains(&("setting".into(), false)), "{keys:?}");
    let pl = v["changes"].as_array().unwrap().iter().find(|c| c["entity"] == "playlist").unwrap();
    assert_eq!(pl["data"]["name"], "Renamed");
    assert_eq!(pl["data"]["items"], json!(["b", "abc"]));
    let (s, _) = h.json("DELETE", &format!("/api/playlists/{id}"), false, None).await;
    assert_eq!(s, StatusCode::OK);
    let (_, v) = h.json("GET", "/api/sync/changes?since=0", false, None).await;
    let pl = v["changes"].as_array().unwrap().iter().find(|c| c["entity"] == "playlist").unwrap();
    assert_eq!(pl["deleted"], true);
    // a 410 for an expired cursor and 400 for a bad one
    h.st.db.call(|c| c.execute("UPDATE sync_counter SET min_seq=5", []).map(|_| ())).await.unwrap();
    let (s, v) = h.json("GET", "/api/sync/changes?since=2", false, None).await;
    assert_eq!((s, v["code"].as_str()), (StatusCode::GONE, Some("cursor_expired")));
    let (s, _) = h.json("GET", "/api/sync/changes?since=-1", false, None).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn push_over_http_and_import_pace() {
    let h = harness(Some(TOKEN), |_| {}).await;
    let body = json!({"deviceId":"dev1","changes":[
        {"entity":"setting","key":"prefs.import_pace","deleted":false,"changedAt":now_ms()+1000,"data":{"value":"very_slow"}},
        {"entity":"liked","key":"local\u{1f}abc","deleted":false,"changedAt":now_ms()+1000,"data":{"provider":"local","providerId":"abc","title":"T","artist":"A","status":"matched","addedAt":5}},
    ]});
    let (s, v) = h.json("POST", "/api/sync/push", true, Some(body)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["results"][0]["status"], "applied");
    assert_eq!(v["results"][1]["status"], "applied");
    assert!(v["serverTimeMs"].is_i64());
    assert!(!h.st.yt.original_pace());
    let (_, st) = h.json("GET", "/api/status", true, None).await;
    assert_eq!(st["prefs"]["importPace"], "very_slow");
    let (s, v) = h.json("POST", "/api/sync/push", true, Some(json!({"deviceId":"bad id","changes":[]}))).await;
    assert_eq!((s, v["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")));
    let (s, _) = h.json("POST", "/api/sync/push", true, Some(json!({"nonsense":1}))).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn credentials_refuse_without_an_access_token() {
    let h = harness(None, |_| {}).await;
    for m in ["GET", "PUT"] {
        let (s, v) = h.json(m, "/api/sync/credentials", false, Some(json!({}))).await;
        assert_eq!(s, StatusCode::PRECONDITION_FAILED);
        assert_eq!(v["code"], "no_access_token");
        assert!(v["error"].as_str().unwrap().contains("YTP_ACCESS_TOKEN"));
    }
    // uploads too
    let (s, v) = h.json("PUT", "/api/sync/cache/abcdefghijk", false, None).await;
    assert_eq!((s, v["code"].as_str()), (StatusCode::PRECONDITION_FAILED, Some("no_access_token")));
    // but the info reports it
    let (_, v) = h.json("GET", "/api/sync/info", false, None).await;
    assert_eq!(v["accessTokenConfigured"], false);
    assert_eq!(v["cache"]["uploads"], false);
}

#[tokio::test]
async fn credentials_round_trip_and_rules() {
    let h = harness(Some(TOKEN), |_| {}).await;
    let (s, v) = h.json("GET", "/api/sync/credentials", true, None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v, json!({"plex":null,"lastfm":null,"jellyfin":null,"listenbrainz":null,"librefm":null,"customScrobble":null}));
    let put = json!({
        "plex": {"url":"http://127.0.0.1:9","token":"t"},
        "lastfm": {"apiKey":"k","apiSecret":"s","keysFromEnv":false,"sessionKey":"sk","username":"al"},
        "jellyfin": {"url":"http://127.0.0.1:8096","token":"jt","userId":"u","deviceId":"d"},
    });
    let (s, v) = h.json("PUT", "/api/sync/credentials", true, Some(put.clone())).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v, json!({"plex":"stored","lastfm":"stored","jellyfin":"stored","listenbrainz":null,"librefm":null,"customScrobble":null}));
    let (_, v) = h.json("PUT", "/api/sync/credentials", true, Some(put)).await;
    assert_eq!(v, json!({"plex":"exists","lastfm":"exists","jellyfin":"exists","listenbrainz":null,"librefm":null,"customScrobble":null}));
    let (_, v) = h.json("GET", "/api/sync/credentials", true, None).await;
    assert_eq!(v["plex"], json!({"url":"http://127.0.0.1:9","token":"t","accountToken":null}));
    assert_eq!(v["lastfm"]["apiKey"], "k");
    assert_eq!(v["lastfm"]["sessionKey"], "sk");
    assert_eq!(v["lastfm"]["username"], "al");
    assert_eq!(v["lastfm"]["keysFromEnv"], false);
    assert_eq!(v["jellyfin"]["userId"], "u");
    // validation: nothing is stored from a bad request
    let (s, v) = h.json("PUT", "/api/sync/credentials", true, Some(json!({"plex":{"url":"ftp://x","token":"t"}}))).await;
    assert_eq!((s, v["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid")));
    // the sign-ins are not part of the synced settings
    let (_, v) = h.json("GET", "/api/sync/changes?since=0", true, None).await;
    assert!(!v.to_string().contains("plex.token"));
}

#[tokio::test]
async fn credentials_with_env_lastfm_keys() {
    let h = harness(Some(TOKEN), |c| {
        c.lastfm_api_key = Some("envkey".into());
        c.lastfm_api_secret = Some("envsecret".into());
    })
    .await;
    // the harness's LastFm was built before tweak applied env keys? rebuild it with them
    let st = {
        let cfg = h.st.cfg.clone();
        let http = h.st.http.clone();
        let db = h.st.db.clone();
        (cfg, http, db)
    };
    let lf = crate::services::lastfm::LastFm::new(st.1, st.2, st.0.lastfm_api_key.clone(), st.0.lastfm_api_secret.clone());
    assert_eq!(lf.keys().await, Some(("envkey".into(), "envsecret".into())));
    // gather reports the env keys (no session yet)
    let state = AppState {
        yt: crate::services::ytmusic::YtMusic::new(h.st.http.clone(), h.st.db.clone()),
        ytdlp: crate::services::ytdlp::YtDlp::new(h.st.http.clone(), None, h.dir.clone(), h.dir.join("bin")),
        audio_cache: h.st.audio_cache.clone(),
        plex: crate::services::plex::Plex::new(h.st.http.clone(), h.st.db.clone()),
        jellyfin: crate::services::jellyfin::Jellyfin::new(h.st.http.clone(), h.st.db.clone()),
        lastfm: lf,
        queue: tokio::sync::Mutex::new(crate::services::queue::Queue::load(&h.st.db).await),
        sessions: Default::default(),
        player: Default::default(),
        tailscale: Default::default(),
        connect: Default::default(),
        social: Default::default(),
        events: tokio::sync::broadcast::channel(2).0,
        http: h.st.http.clone(),
        db: h.st.db.clone(),
        cfg: h.st.cfg.clone(),
    };
    let g = credentials::gather(&state).await.unwrap();
    let l = g.lastfm.unwrap();
    assert_eq!((l.api_key.as_deref(), l.api_secret.as_deref(), l.keys_from_env), (Some("envkey"), Some("envsecret"), true));
    assert!(l.session_key.is_none() && l.username.is_none());
    assert!(g.plex.is_none() && g.jellyfin.is_none());
    let put = |key: &str| credentials::Credentials {
        lastfm: Some(credentials::Lastfm { api_key: Some(key.into()), api_secret: Some("whatever".into()), keys_from_env: true, session_key: Some("sk".into()), username: Some("u".into()) }),
        ..Default::default()
    };
    assert_eq!(credentials::store(&state, put("other")).await.unwrap().unwrap().lastfm, Some("key_mismatch"));
    assert!(credentials::gather(&state).await.unwrap().lastfm.unwrap().session_key.is_none());
    assert_eq!(credentials::store(&state, put("envkey")).await.unwrap().unwrap().lastfm, Some("stored"));
    let l = credentials::gather(&state).await.unwrap().lastfm.unwrap();
    assert_eq!((l.session_key.as_deref(), l.username.as_deref()), (Some("sk"), Some("u")));
    assert_eq!(h.st.db.get_setting("lastfm.api_key").await.unwrap(), None, "env keys are not copied into the database");
    assert_eq!(credentials::store(&state, put("envkey")).await.unwrap().unwrap().lastfm, Some("exists"));
}

fn ffmpeg() -> Option<PathBuf> {
    let p = std::env::var_os("PATH")?;
    std::env::split_paths(&p).map(|d| d.join("ffmpeg")).find(|p| p.is_file())
}

fn make_m4a(dir: &std::path::Path) -> Option<Vec<u8>> {
    let ff = ffmpeg()?;
    let out = dir.join("tone.m4a");
    let ok = std::process::Command::new(ff)
        .args(["-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-c:a", "aac"])
        .arg(&out)
        .status()
        .ok()?
        .success();
    ok.then(|| std::fs::read(out).unwrap())
}

fn sha(b: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(b))
}

fn upload_req(id: &str, data: &[u8], sha_hex: &str, extra: Option<(&str, String)>) -> Request<Body> {
    let mut b = Harness::req("PUT", &format!("/api/sync/cache/{id}"), true)
        .header(header::CONTENT_TYPE, "audio/mp4")
        .header(header::CONTENT_LENGTH, data.len())
        .header("x-ytp-sha256", sha_hex);
    if let Some((k, v)) = extra {
        b = b.header(k, v);
    }
    b.body(Body::from(data.to_vec())).unwrap()
}

fn b64url(b: &[u8]) -> String {
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for ch in b.chunks(3) {
        let n = ch.iter().enumerate().fold(0u32, |a, (i, &x)| a | (x as u32) << (16 - 8 * i));
        for i in 0..=ch.len() {
            out.push(A[((n >> (18 - 6 * i)) & 63) as usize] as char);
        }
    }
    out
}

#[tokio::test]
async fn cache_upload_list_download_and_range() {
    let h = harness(Some(TOKEN), |_| {}).await;
    let Some(m4a) = make_m4a(&h.dir) else {
        eprintln!("ffmpeg missing: skipping");
        return;
    };
    let (_, v) = h.json("GET", "/api/sync/cache", true, None).await;
    assert_eq!(v["files"], json!([]));
    assert_eq!(v["uploads"], true);
    let track = b64url(json!({"videoId":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","artist":"Rick Astley","album":"Whenever"}).to_string().as_bytes());
    let (s, _, body) = h.send(upload_req("dQw4w9WgXcQ", &m4a, &sha(&m4a), Some(("x-ytp-track", track)))).await;
    let v: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(s, StatusCode::CREATED, "{v}");
    assert_eq!(v["status"], "stored");
    assert_eq!(v["name"], "Rick Astley - Never Gonna Give You Up [dQw4w9WgXcQ].mp3");
    assert!(v["bytes"].as_u64().unwrap() > 1000);
    // tags were written
    assert_eq!(h.st.db.get_track("dQw4w9WgXcQ").await.unwrap().unwrap().artist, "Rick Astley");
    // no part files are left behind
    let left: Vec<String> = std::fs::read_dir(h.dir.join("audio-cache")).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
    assert_eq!(left, ["Rick Astley - Never Gonna Give You Up [dQw4w9WgXcQ].mp3"], "{left:?}");
    // listed
    let (_, v) = h.json("GET", "/api/sync/cache", true, None).await;
    assert_eq!(v["files"][0]["videoId"], "dQw4w9WgXcQ");
    let bytes = v["files"][0]["bytes"].as_u64().unwrap();
    // second upload: exists (body not needed)
    let (s, _, body) = h.send(upload_req("dQw4w9WgXcQ", &m4a, &sha(&m4a), None)).await;
    assert_eq!((s, serde_json::from_slice::<Value>(&body).unwrap()["status"].clone()), (StatusCode::OK, json!("exists")));
    // download: whole, then a range
    let (s, hd, full) = h.send(Harness::req("GET", "/api/sync/cache/dQw4w9WgXcQ", true).body(Body::empty()).unwrap()).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(hd.get(header::CONTENT_TYPE).unwrap(), "audio/mpeg");
    assert_eq!(hd.get(header::CACHE_CONTROL).unwrap(), "no-store");
    assert_eq!(full.len() as u64, bytes);
    assert!(full.starts_with(b"ID3"), "tagged mp3");
    let (s, hd, part) = h.send(Harness::req("GET", "/api/sync/cache/dQw4w9WgXcQ", true).header(header::RANGE, "bytes=0-99").body(Body::empty()).unwrap()).await;
    assert_eq!(s, StatusCode::PARTIAL_CONTENT);
    assert_eq!(part.len(), 100);
    assert_eq!(part, full[..100]);
    assert_eq!(hd.get(header::CONTENT_RANGE).unwrap().to_str().unwrap(), format!("bytes 0-99/{bytes}"));
    // a stale If-Range gets the whole file
    let (s, _, all) = h
        .send(Harness::req("GET", "/api/sync/cache/dQw4w9WgXcQ", true).header(header::RANGE, "bytes=0-99").header(header::IF_RANGE, "Thu, 01 Jan 1970 00:00:00 GMT").body(Body::empty()).unwrap())
        .await;
    assert_eq!((s, all.len() as u64), (StatusCode::OK, bytes));
    // HEAD
    let (s, hd, hb) = h.send(Harness::req("HEAD", "/api/sync/cache/dQw4w9WgXcQ", true).body(Body::empty()).unwrap()).await;
    assert_eq!(s, StatusCode::OK);
    assert!(hb.is_empty());
    assert_eq!(hd.get(header::CONTENT_LENGTH).unwrap().to_str().unwrap(), bytes.to_string());
    // unknown id
    let (s, _, _) = h.send(Harness::req("GET", "/api/sync/cache/aaaaaaaaaaa", true).body(Body::empty()).unwrap()).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn cache_upload_rejections() {
    let h = harness(Some(TOKEN), |_| {}).await;
    let data = b"\0\0\0\x18ftypM4A \0\0\0\0M4A mp42isom".to_vec();
    let good = sha(&data);
    let code = |b: &[u8]| serde_json::from_slice::<Value>(b).ok().and_then(|v| v["code"].as_str().map(String::from)).unwrap_or_default();

    // ids: path traversal, separators, wrong length, bad characters
    for id in ["%2E%2E%2Fx", "a%2Fb", "%2E%2E", "abcdefghijkl", "abcdefghij", "abcdefghi.k", "abcdefghi%00k", "%E2%82%AC%E2%82%ACabcdefg"] {
        let (s, _, b) = h.send(upload_req(id, &data, &good, None)).await;
        assert_eq!(s, StatusCode::BAD_REQUEST, "PUT {id}");
        assert_eq!(code(&b), "invalid");
        let (s, _, _) = h.send(Harness::req("GET", &format!("/api/sync/cache/{id}"), true).body(Body::empty()).unwrap()).await;
        assert!(s == StatusCode::BAD_REQUEST || s == StatusCode::NOT_FOUND, "GET {id}: {s}");
    }
    let (s, _, _) = h.send(upload_req("", &data, &good, None)).await;
    assert_eq!(s, StatusCode::NOT_FOUND, "an empty id matches no route");

    if ffmpeg().is_none() {
        return;
    }
    // length required
    let req = Harness::req("PUT", "/api/sync/cache/abcdefghijk", true).header("x-ytp-sha256", &good).body(Body::from(data.clone())).unwrap();
    let (s, _, b) = h.send(req).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::LENGTH_REQUIRED, "length_required"));
    // oversize (declared)
    let req = Harness::req("PUT", "/api/sync/cache/abcdefghijk", true)
        .header(header::CONTENT_LENGTH, MAX_UPLOAD_BYTES + 1)
        .header("x-ytp-sha256", &good)
        .body(Body::from(data.clone()))
        .unwrap();
    let (s, _, b) = h.send(req).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::PAYLOAD_TOO_LARGE, "too_large"));
    // sha missing / malformed
    let (s, _, _) = h.send(upload_req("abcdefghijk", &data, "zz", None)).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    // wrong hash
    let (s, _, b) = h.send(upload_req("abcdefghijk", &data, &sha(b"other"), None)).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::BAD_REQUEST, "hash_mismatch"));
    // body shorter than declared
    let req = Harness::req("PUT", "/api/sync/cache/abcdefghijk", true)
        .header(header::CONTENT_LENGTH, data.len() + 10)
        .header("x-ytp-sha256", &good)
        .body(Body::from(data.clone()))
        .unwrap();
    let (s, _, b) = h.send(req).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::BAD_REQUEST, "hash_mismatch"));
    // not an mp4
    let junk = b"this is definitely not an mp4 file".to_vec();
    let (s, _, b) = h.send(upload_req("abcdefghijk", &junk, &sha(&junk), None)).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::BAD_REQUEST, "not_mp4"));
    // looks like mp4 but isn't decodable: a transcode failure, and nothing is left behind
    let (s, _, b) = h.send(upload_req("abcdefghijk", &data, &good, None)).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::INTERNAL_SERVER_ERROR, "transcode_failed"));
    let hidden = std::fs::read_dir(h.dir.join("audio-cache")).unwrap().count();
    assert_eq!(hidden, 0, "part and temp files are removed");
    // bad track header
    let (s, _, _) = h.send(upload_req("abcdefghijk", &data, &good, Some(("x-ytp-track", "!!!".into())))).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    let other = b64url(json!({"videoId":"zzzzzzzzzzz","title":"T","artist":"A"}).to_string().as_bytes());
    let (s, _, _) = h.send(upload_req("abcdefghijk", &data, &good, Some(("x-ytp-track", other)))).await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "the track must be for the same id");
    // busy: one upload at a time
    {
        let _slot = h.st.audio_cache.try_upload_slot().unwrap();
        let (s, hd, b) = h.send(upload_req("abcdefghijk", &data, &good, None)).await;
        assert_eq!((s, code(&b).as_str()), (StatusCode::TOO_MANY_REQUESTS, "busy"));
        assert_eq!(hd.get(header::RETRY_AFTER).unwrap(), "30");
    }
    // the daily limit
    while h.st.audio_cache.count_upload(500) {}
    let (s, _, b) = h.send(upload_req("abcdefghijk", &data, &good, None)).await;
    assert_eq!((s, code(&b).as_str()), (StatusCode::TOO_MANY_REQUESTS, "busy"));
}

#[tokio::test]
async fn cache_upload_gates() {
    // cache full
    let h = harness(Some(TOKEN), |c| c.sync_cache_max_bytes = 10).await;
    let data = b"\0\0\0\x18ftypM4A \0\0\0\0M4A mp42isom".to_vec();
    if ffmpeg().is_some() {
        let (s, _, b) = h.send(upload_req("abcdefghijk", &data, &sha(&data), None)).await;
        assert_eq!(s, StatusCode::INSUFFICIENT_STORAGE, "{}", String::from_utf8_lossy(&b));
    }
    // uploads switched off by the operator
    let h = harness(Some(TOKEN), |c| c.sync_uploads = false).await;
    let (s, _, b) = h.send(upload_req("abcdefghijk", &data, &sha(&data), None)).await;
    assert_eq!(s, StatusCode::PRECONDITION_FAILED);
    assert!(String::from_utf8_lossy(&b).contains("uploads_disabled"));
    let (_, v) = h.json("GET", "/api/sync/info", true, None).await;
    assert_eq!(v["cache"]["uploads"], false);
    // cache off
    let h = harness(Some(TOKEN), |_| {}).await;
    h.st.audio_cache.set_hours(0).await.unwrap();
    if ffmpeg().is_some() {
        let (s, _, b) = h.send(upload_req("abcdefghijk", &data, &sha(&data), None)).await;
        assert_eq!(s, StatusCode::PRECONDITION_FAILED);
        assert!(String::from_utf8_lossy(&b).contains("cache_off"));
    }
}

// ---- v2 sync entities, migrations, bridges & extended credentials ----------------------------

#[test]
fn playlist_meta_and_folder_round_trip() {
    let (mut c, _d) = conn();
    let at = now_ms() + 1000;
    let folder_uid = "11112222333344445555666677778888";
    let pl_uid = "aaaabbbbccccddddeeeeffff00001111";

    // Web insert into playlist_folders gets auto-uid & triggers sync_index
    c.execute("INSERT INTO playlist_folders(name, position, created_at) VALUES('Web Folder', 0, 100)", []).unwrap();
    let web_fuid: String = q1(&c, "SELECT uid FROM playlist_folders WHERE name='Web Folder'");
    assert!(is_uid(&web_fuid));
    assert_eq!(idx(&c, "playlist_folder", &web_fuid).unwrap().2, 0);

    // Push a playlist_folder and a playlist referencing it (with description, coverData, pinned)
    let folder_ch = PushChange {
        entity: "playlist_folder".into(),
        key: folder_uid.into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({ "uid": folder_uid, "name": "Chill", "position": 2, "createdAt": 1700000000 })),
    };
    let pl_ch = PushChange {
        entity: "playlist".into(),
        key: pl_uid.into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({
            "uid": pl_uid,
            "name": "Late Night",
            "createdAt": 1700000000,
            "updatedAt": 1700000050,
            "items": ["dQw4w9WgXcQ"],
            "tracks": [{"videoId": "dQw4w9WgXcQ", "title": "Never", "artist": "Rick"}],
            "folderUid": folder_uid,
            "description": "Ambient mix",
            "coverData": "data:image/png;base64,iVBORw0KGgo=",
            "pinned": true,
            "pinnedAt": 1700000100
        })),
    };
    let r = push(&mut c, "dev1", &[folder_ch, pl_ch]).unwrap();
    assert_eq!(status_of(&r), ["applied", "applied"]);

    // Pull verifies exact wire shape
    let page = changes(&c, 0, 50).unwrap();
    let pf = page.changes.iter().find(|x| x.entity == "playlist_folder" && x.key == folder_uid).unwrap();
    assert_eq!(pf.data.as_ref().unwrap()["name"], "Chill");
    assert_eq!(pf.data.as_ref().unwrap()["position"], 2);

    let pl = page.changes.iter().find(|x| x.entity == "playlist" && x.key == pl_uid).unwrap();
    let pd = pl.data.as_ref().unwrap();
    assert_eq!(pd["folderUid"], folder_uid);
    assert_eq!(pd["description"], "Ambient mix");
    assert_eq!(pd["coverData"], "data:image/png;base64,iVBORw0KGgo=");
    assert_eq!(pd["pinned"], true);
    assert_eq!(pd["pinnedAt"], 1700000100);

    // Updating playlist_meta directly (Web path) emits a playlist change
    let s_before = seq(&c);
    c.execute("UPDATE playlist_meta SET description='Updated desc' WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [pl_uid]).unwrap();
    assert!(seq(&c) > s_before);
    let page2 = changes(&c, s_before, 10).unwrap();
    let pl2 = page2.changes.iter().find(|x| x.entity == "playlist" && x.key == pl_uid).unwrap();
    assert_eq!(pl2.data.as_ref().unwrap()["description"], "Updated desc");

    // Oversized coverData (> 512KB) is omitted on materialize
    let big_cover = format!("data:image/png;base64,{}", "A".repeat(600 * 1024));
    c.execute("UPDATE playlist_meta SET cover_data=?1 WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?2)", params![big_cover, pl_uid]).unwrap();
    let mat = entities::materialize(&c, "playlist", pl_uid).unwrap().unwrap();
    assert!(mat["coverData"].is_null());

    // Unknown folderUid on push leaves folder_id NULL gracefully
    let pl_missing_folder = PushChange {
        entity: "playlist".into(),
        key: pl_uid.into(),
        deleted: false,
        changed_at: at + 100_000,
        data: Some(json!({
            "uid": pl_uid,
            "name": "Late Night",
            "createdAt": 1700000000,
            "updatedAt": 1700000099,
            "items": [],
            "tracks": [],
            "folderUid": "99999999999999999999999999999999",
            "pinned": false,
            "pinnedAt": 0
        })),
    };
    assert_eq!(status_of(&push(&mut c, "dev1", &[pl_missing_folder]).unwrap()), ["applied"]);
    let mat2 = entities::materialize(&c, "playlist", pl_uid).unwrap().unwrap();
    assert!(mat2["folderUid"].is_null());
    assert_eq!(mat2["pinned"], false);

    // Delete folder
    let del_f = PushChange { entity: "playlist_folder".into(), key: folder_uid.into(), deleted: true, changed_at: at + 100_001, data: None };
    assert_eq!(status_of(&push(&mut c, "dev1", &[del_f]).unwrap()), ["applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM playlist_folders WHERE uid='11112222333344445555666677778888'"), 0);
}

#[test]
fn pins_content_filters_followed_artists_and_new_releases_round_trip() {
    let (mut c, _d) = conn();
    let at = now_ms() + 1000;

    // Create a playlist so we can test numeric id <-> uid translation for playlist pins
    c.execute("INSERT INTO playlists(name, created_at, updated_at) VALUES('Pinned Mix', 10, 10)", []).unwrap();
    let pl_id = c.last_insert_rowid();
    let pl_uid: String = c.query_row("SELECT uid FROM playlists WHERE id=?1", [pl_id], |r| r.get(0)).unwrap();

    // Web pins playlist using numeric id -> trigger translates to playlist uid!
    c.execute(
        "INSERT INTO pinned_items(kind, item_id, title, subtitle, thumbnail, pinned_at) VALUES('playlist', ?1, 'Pinned Mix', '3 tracks', NULL, 500)",
        [pl_id.to_string()],
    )
    .unwrap();
    let pin_key = format!("playlist{SEP}{pl_uid}");
    assert_eq!(idx(&c, "pin", &pin_key).unwrap().2, 0);
    let mat_pin = entities::materialize(&c, "pin", &pin_key).unwrap().unwrap();
    assert_eq!(mat_pin["itemId"], pl_uid);
    assert_eq!(mat_pin["title"], "Pinned Mix");

    // Push updates that playlist pin by uid and adds an artist pin
    let pin_upd = PushChange {
        entity: "pin".into(),
        key: pin_key.clone(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"kind":"playlist","itemId":pl_uid,"title":"Pinned Mix Edited","subtitle":"5 tracks","thumbnail":null,"pinnedAt":600})),
    };
    let artist_pin_key = format!("artist{SEP}UC123");
    let artist_pin = PushChange {
        entity: "pin".into(),
        key: artist_pin_key.clone(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"kind":"artist","itemId":"UC123","title":"Daft Punk","subtitle":null,"thumbnail":"https://img/dp.jpg","pinnedAt":700})),
    };
    // Content filter (valid + invalid kind)
    let cf_key = format!("block_artist{SEP}bad artist");
    let cf = PushChange {
        entity: "content_filter".into(),
        key: cf_key.clone(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"kind":"block_artist","target":"bad artist","label":"Bad Artist","createdAt":800})),
    };
    let bad_cf = PushChange {
        entity: "content_filter".into(),
        key: format!("mute{SEP}x"),
        deleted: false,
        changed_at: at,
        data: Some(json!({"kind":"mute","target":"x","label":"X","createdAt":800})),
    };
    // Followed artist (synthetic name key, then upgraded with channelId without duplicate)
    let fa1 = PushChange {
        entity: "followed_artist".into(),
        key: "daft punk".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"artistKey":"daft punk","channelId":null,"name":"Daft Punk","thumbnail":null,"followedAt":900,"lastChecked":0})),
    };
    // New release
    let nr = PushChange {
        entity: "new_release".into(),
        key: "MPREb_abc".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"id":"MPREb_abc","artistId":"UC123","artistName":"Daft Punk","title":"RAM 10th","kind":"album","year":"2023","thumbnail":null,"browseId":"MPREb_abc","discoveredAt":1000,"seen":false})),
    };

    let r = push(&mut c, "dev1", &[pin_upd, artist_pin, cf, bad_cf, fa1, nr]).unwrap();
    assert_eq!(status_of(&r), ["applied", "applied", "applied", "invalid", "applied", "applied"]);

    // Verify playlist pin was updated in-place under numeric id (no duplicate row)
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM pinned_items WHERE kind='playlist'"), 1);
    assert_eq!(q1::<String>(&c, "SELECT title FROM pinned_items WHERE kind='playlist'"), "Pinned Mix Edited");

    // Upgrade followed_artist with real channelId -> still 1 row, channelId materialized
    let fa2 = PushChange {
        entity: "followed_artist".into(),
        key: "daft punk".into(),
        deleted: false,
        changed_at: at + 1,
        data: Some(json!({"artistKey":"daft punk","channelId":"UC123","name":"Daft Punk","thumbnail":"https://img/dp.jpg","followedAt":900,"lastChecked":950})),
    };
    assert_eq!(status_of(&push(&mut c, "dev1", &[fa2]).unwrap()), ["applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM followed_artists"), 1);
    let mat_fa = entities::materialize(&c, "followed_artist", "daft punk").unwrap().unwrap();
    assert_eq!(mat_fa["channelId"], "UC123");
    assert_eq!(mat_fa["lastChecked"], 950);

    // Web insert into followed_artists auto-populates artist_key
    c.execute("INSERT INTO followed_artists(channel_id, name, thumbnail, followed_at, last_checked) VALUES('name:air', '  Air ', NULL, 1000, 0)", []).unwrap();
    assert_eq!(q1::<String>(&c, "SELECT artist_key FROM followed_artists WHERE channel_id='name:air'"), "air");
    let mat_air = entities::materialize(&c, "followed_artist", "air").unwrap().unwrap();
    assert!(mat_air["channelId"].is_null(), "synthetic name: prefix omitted from channelId");

    // Mark new_release seen
    let nr_seen = PushChange {
        entity: "new_release".into(),
        key: "MPREb_abc".into(),
        deleted: false,
        changed_at: at + 2,
        data: Some(json!({"id":"MPREb_abc","artistId":"UC123","artistName":"Daft Punk","title":"RAM 10th","kind":"album","year":"2023","thumbnail":null,"browseId":"MPREb_abc","discoveredAt":1000,"seen":true})),
    };
    assert_eq!(status_of(&push(&mut c, "dev1", &[nr_seen]).unwrap()), ["applied"]);
    assert_eq!(entities::materialize(&c, "new_release", "MPREb_abc").unwrap().unwrap()["seen"], true);

    // Deletes
    let dels = [
        PushChange { entity: "pin".into(), key: pin_key, deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "pin".into(), key: artist_pin_key, deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "content_filter".into(), key: cf_key, deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "followed_artist".into(), key: "daft punk".into(), deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "new_release".into(), key: "MPREb_abc".into(), deleted: true, changed_at: at + 10, data: None },
    ];
    assert_eq!(status_of(&push(&mut c, "dev1", &dels).unwrap()), ["applied", "applied", "applied", "applied", "applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM pinned_items"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM content_filters"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM followed_artists WHERE artist_key='daft punk'"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM new_releases"), 0);
}

#[test]
fn search_history_artwork_override_and_scrobble_playlist_round_trip() {
    let (mut c, _d) = conn();
    let at = now_ms() + 1000;

    let sh = PushChange {
        entity: "search_history".into(),
        key: "boards of canada".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"query":"boards of canada","searchedAt":1700000100})),
    };
    let art_custom = PushChange {
        entity: "artwork_override".into(),
        key: "dQw4w9WgXcQ".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"dQw4w9WgXcQ","mode":"custom","url":"data:image/jpeg;base64,/9j/4AAQ","source":"upload","updatedAt":1700000200})),
    };
    let art_orig = PushChange {
        entity: "artwork_override".into(),
        key: "abcdefghijk".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"abcdefghijk","mode":"original","url":null,"source":"youtube","updatedAt":1700000201})),
    };
    let art_bad = PushChange {
        entity: "artwork_override".into(),
        key: "zzzzzzzzzzz".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"zzzzzzzzzzz","mode":"custom","url":"ftp://bad","source":"x","updatedAt":1700000202})),
    };
    let sc_pl = PushChange {
        entity: "scrobble_playlist".into(),
        key: "listenbrainz:jspf:1234".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({
            "id": "listenbrainz:jspf:1234",
            "service": "listenbrainz",
            "remoteId": "jspf:1234",
            "name": "Weekly Jams",
            "creator": "by troi",
            "thumbnail": "https://img/thumb.jpg",
            "count": 1,
            "tracks": [{"videoId":"song_0123456789abcdef","title":"Roygbiv","artist":"Boards of Canada","thumbnail":"https://img/thumb.jpg"}],
            "syncedAt": 1700000300,
            "addedAt": 1700000250
        })),
    };

    let r = push(&mut c, "dev1", &[sh, art_custom, art_orig, art_bad, sc_pl]).unwrap();
    assert_eq!(status_of(&r), ["applied", "applied", "applied", "invalid", "applied"]);

    // Verify pull materialization
    let page = changes(&c, 0, 50).unwrap();
    let sh_out = page.changes.iter().find(|x| x.entity == "search_history").unwrap().data.as_ref().unwrap();
    assert_eq!(sh_out["query"], "boards of canada");
    assert_eq!(sh_out["searchedAt"], 1700000100);

    let ao_out = page.changes.iter().find(|x| x.entity == "artwork_override" && x.key == "dQw4w9WgXcQ").unwrap().data.as_ref().unwrap();
    assert_eq!(ao_out["mode"], "custom");
    assert_eq!(ao_out["source"], "upload");

    let sp_out = page.changes.iter().find(|x| x.entity == "scrobble_playlist").unwrap().data.as_ref().unwrap();
    assert_eq!(sp_out["service"], "listenbrainz");
    assert_eq!(sp_out["remoteId"], "jspf:1234");
    assert_eq!(sp_out["name"], "Weekly Jams");
    assert_eq!(sp_out["creator"], "by troi");
    assert_eq!(sp_out["thumbnail"], "https://img/thumb.jpg");
    assert_eq!(sp_out["count"], 1);
    assert_eq!(q1::<String>(&c, "SELECT title FROM tracks WHERE video_id='song_0123456789abcdef'"), "Roygbiv");

    // Deletes
    let dels = [
        PushChange { entity: "search_history".into(), key: "boards of canada".into(), deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "artwork_override".into(), key: "dQw4w9WgXcQ".into(), deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "scrobble_playlist".into(), key: "listenbrainz:jspf:1234".into(), deleted: true, changed_at: at + 10, data: None },
    ];
    assert_eq!(status_of(&push(&mut c, "dev1", &dels).unwrap()), ["applied", "applied", "applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM search_history"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM artwork_overrides WHERE video_id='dQw4w9WgXcQ'"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM scrobble_playlists"), 0);
}

#[test]
fn video_override_plex_match_source_match_and_missing_audio_round_trip() {
    let (mut c, _d) = conn();
    let at = now_ms() + 1000;

    // Automatic (manual=0) matches must NOT be tracked
    c.execute(
        "INSERT INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version)
         VALUES('auto_vid',1,'rk1','/p','flac','T','A',100,0,1)",
        [],
    )
    .unwrap();
    c.execute(
        "INSERT INTO source_matches(source,video_id,matched,item_id,codec,title,artist,checked_at,manual,version)
         VALUES('jellyfin','auto_vid',1,'jf1','flac','T','A',100,0,1)",
        [],
    )
    .unwrap();
    assert_eq!(seq(&c), 0, "automatic matches are never tracked");

    // Manual (manual=1) matches ARE tracked, and reverting manual 1 -> 0 emits a tombstone!
    c.execute(
        "INSERT INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version)
         VALUES('man_vid',1,'rk2','/p2','mp3','T2','A2',200,1,2)",
        [],
    )
    .unwrap();
    assert_eq!(idx(&c, "plex_match", "man_vid").unwrap().2, 0);
    c.execute("UPDATE plex_matches SET manual=0 WHERE video_id='man_vid'", []).unwrap();
    assert_eq!(idx(&c, "plex_match", "man_vid").unwrap().2, 1, "reverting to automatic emits delete");

    c.execute(
        "INSERT INTO source_matches(source,video_id,matched,item_id,codec,title,artist,checked_at,manual,version)
         VALUES('jellyfin','man_vid',1,'jf2','aac','T2','A2',200,1,1)",
        [],
    )
    .unwrap();
    let sm_man_key = format!("jellyfin{SEP}man_vid");
    assert_eq!(idx(&c, "source_match", &sm_man_key).unwrap().2, 0);
    c.execute("UPDATE source_matches SET manual=0 WHERE source='jellyfin' AND video_id='man_vid'", []).unwrap();
    assert_eq!(idx(&c, "source_match", &sm_man_key).unwrap().2, 1);

    // Push video_override, plex_match (valid + manual=false invalid), source_match, missing_audio
    let vo = PushChange {
        entity: "video_override".into(),
        key: "dQw4w9WgXcQ".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"dQw4w9WgXcQ","targetId":"abcdefghijk","at":1700000100})),
    };
    let pm = PushChange {
        entity: "plex_match".into(),
        key: "dQw4w9WgXcQ".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"dQw4w9WgXcQ","matched":true,"ratingKey":"555","partKey":"/library/parts/1","codec":"flac","title":"Never","artist":"Rick","checkedAt":1700000200,"manual":true,"version":3})),
    };
    let pm_auto = PushChange {
        entity: "plex_match".into(),
        key: "zzzzzzzzzzz".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"zzzzzzzzzzz","matched":true,"checkedAt":1700000200,"manual":false,"version":1})),
    };
    let sm_key = format!("jellyfin{SEP}dQw4w9WgXcQ");
    let sm = PushChange {
        entity: "source_match".into(),
        key: sm_key.clone(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"source":"jellyfin","videoId":"dQw4w9WgXcQ","matched":true,"itemId":"item99","codec":"opus","title":"Never","artist":"Rick","checkedAt":1700000250,"manual":true,"version":1})),
    };
    let ma = PushChange {
        entity: "missing_audio".into(),
        key: "deadbeef123".into(),
        deleted: false,
        changed_at: at,
        data: Some(json!({"videoId":"deadbeef123","reason":"Video unavailable","at":1700000300})),
    };

    let r = push(&mut c, "dev1", &[vo, pm, pm_auto, sm, ma]).unwrap();
    assert_eq!(status_of(&r), ["applied", "applied", "invalid", "applied", "applied"]);

    // Verify pull materialization
    assert_eq!(entities::materialize(&c, "video_override", "dQw4w9WgXcQ").unwrap().unwrap()["targetId"], "abcdefghijk");
    let pm_m = entities::materialize(&c, "plex_match", "dQw4w9WgXcQ").unwrap().unwrap();
    assert_eq!((pm_m["matched"].as_bool(), pm_m["ratingKey"].as_str(), pm_m["manual"].as_bool()), (Some(true), Some("555"), Some(true)));
    let sm_m = entities::materialize(&c, "source_match", &sm_key).unwrap().unwrap();
    assert_eq!((sm_m["source"].as_str(), sm_m["itemId"].as_str(), sm_m["manual"].as_bool()), (Some("jellyfin"), Some("item99"), Some(true)));
    let ma_m = entities::materialize(&c, "missing_audio", "deadbeef123").unwrap().unwrap();
    assert_eq!(ma_m["reason"], "Video unavailable");

    // Deletes
    let dels = [
        PushChange { entity: "video_override".into(), key: "dQw4w9WgXcQ".into(), deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "plex_match".into(), key: "dQw4w9WgXcQ".into(), deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "source_match".into(), key: sm_key, deleted: true, changed_at: at + 10, data: None },
        PushChange { entity: "missing_audio".into(), key: "deadbeef123".into(), deleted: true, changed_at: at + 10, data: None },
    ];
    assert_eq!(status_of(&push(&mut c, "dev1", &dels).unwrap()), ["applied", "applied", "applied", "applied"]);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM video_overrides"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM plex_matches WHERE manual=1"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM source_matches WHERE manual=1"), 0);
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM missing_audio"), 0);
}

#[tokio::test]
async fn new_settings_validation_and_bridges() {
    // Setting validation for all 18 new keys
    let ok = |k: &str, v: &str| entities::validate("setting", k, false, Some(&json!({ "value": v }))).is_ok();
    assert!(ok("prefs.artwork_sources", r#"[{"id":"itunes","on":true},{"id":"coverart","on":true},{"id":"youtube","on":true}]"#));
    assert!(!ok("prefs.artwork_sources", "not json"));
    assert!(!ok("prefs.artwork_sources", &format!(r#"[{{"id":"{}","on":true}}]"#, "a".repeat(5000))));
    for k in [
        "scrobble.target.lastfm.playlists",
        "scrobble.target.lastfm.recommendations",
        "scrobble.target.listenbrainz.enabled",
        "scrobble.target.listenbrainz.love",
        "scrobble.target.listenbrainz.playlists",
        "scrobble.target.listenbrainz.recommendations",
        "scrobble.target.librefm.enabled",
        "scrobble.target.librefm.love",
        "scrobble.target.librefm.playlists",
        "scrobble.target.librefm.recommendations",
        "scrobble.target.custom.enabled",
        "scrobble.target.custom.love",
        "scrobble.target.custom.playlists",
        "scrobble.target.custom.recommendations",
    ] {
        assert!(ok(k, "0") && ok(k, "1") && ok(k, "true") && ok(k, "false") && !ok(k, "yes"), "{k}");
    }
    for k in [
        "scrobble.target.listenbrainz.sync_mode",
        "scrobble.target.librefm.sync_mode",
        "scrobble.target.custom.sync_mode",
    ] {
        assert!(ok(k, "off") && ok(k, "pull") && ok(k, "both") && !ok(k, "push"), "{k}");
    }

    // Bridge: Web PUT /api/prefs -> writes both prefs.artworkSources & prefs.artwork_sources
    let h = harness(None, |_| {}).await;
    let (s, _) = h
        .json(
            "PUT",
            "/api/prefs",
            false,
            Some(json!({
                "scrobble": true,
                "reportYoutube": true,
                "loveOnLastfm": true,
                "lastfmSync": "off",
                "logYoutube": false,
                "importPace": "normal",
                "deezer": false,
                "audioCacheHours": 24,
                "artworkSources": ["itunes", "musicbrainz"]
            })),
        )
        .await;
    assert_eq!(s, StatusCode::OK);
    let canonical_raw = h.st.db.get_setting("prefs.artwork_sources").await.unwrap().unwrap();
    let canonical: Value = serde_json::from_str(&canonical_raw).unwrap();
    let arr = canonical.as_array().unwrap();
    assert_eq!(arr[0], json!({"id":"itunes","on":true}));
    assert_eq!(arr[1], json!({"id":"coverart","on":true}));
    assert_eq!(arr.last().unwrap(), &json!({"id":"youtube","on":true}));
    assert_eq!(crate::routes::art::enabled_sources(&h.st.db).await, vec!["itunes", "musicbrainz"]);

    // Bridge: iOS pushes prefs.artwork_sources stopping at youtube -> Web art::enabled_sources reflects it
    let push_body = json!({
        "deviceId": "dev1",
        "changes": [
            {
                "entity": "setting",
                "key": "prefs.artwork_sources",
                "deleted": false,
                "changedAt": now_ms() + 10_000,
                "data": { "value": r#"[{"id":"deezer","on":true},{"id":"coverart","on":true},{"id":"youtube","on":true},{"id":"itunes","on":true}]"# }
            },
            {
                "entity": "setting",
                "key": "scrobble.target.listenbrainz.enabled",
                "deleted": false,
                "changedAt": now_ms() + 10_000,
                "data": { "value": "false" }
            },
            {
                "entity": "setting",
                "key": "scrobble.target.listenbrainz.sync_mode",
                "deleted": false,
                "changedAt": now_ms() + 10_000,
                "data": { "value": "both" }
            }
        ]
    });
    let (s, v) = h.json("POST", "/api/sync/push", false, Some(push_body)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["results"][0]["status"], "applied");
    assert_eq!(v["results"][1]["status"], "applied");
    assert_eq!(v["results"][2]["status"], "applied");
    assert_eq!(crate::routes::art::enabled_sources(&h.st.db).await, vec!["deezer", "musicbrainz"]);

    // Bridge: scrobble::load_configs overlays synced toggles, and save_configs emits scrobble.target.* keys
    let cfgs = crate::services::scrobble::load_configs(&h.st.db).await;
    let lb = cfgs.get("listenbrainz").unwrap();
    assert!(!lb.features.scrobble);
    assert!(lb.features.loves_sync);

    let mut updated = cfgs.clone();
    updated.entry("librefm".into()).or_default().features.recommendations = true;
    updated.entry("librefm".into()).or_default().features.scrobble = false;
    crate::services::scrobble::save_configs(&h.st.db, &updated).await.unwrap();
    assert_eq!(h.st.db.get_setting("scrobble.target.librefm.recommendations").await.unwrap().as_deref(), Some("1"));
    assert_eq!(h.st.db.get_setting("scrobble.target.librefm.enabled").await.unwrap().as_deref(), Some("0"));
}

#[test]
fn trigger_version_upgrade_v1_to_v2_backfills_existing_rows() {
    let dir = tmp_dir();
    let path = dir.join("v1.sqlite3");
    {
        // Construct a realistic v1 database state before v2 migration runs.
        let c = Connection::open(&path).unwrap();
        c.execute_batch(crate::db::SCHEMA).unwrap();
        c.execute_batch(
            "ALTER TABLE history ADD COLUMN profile TEXT NOT NULL DEFAULT 'main';
             ALTER TABLE plex_matches ADD COLUMN manual INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE plex_matches ADD COLUMN version INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE playlists ADD COLUMN uid TEXT;
             CREATE TABLE sync_index (
               entity TEXT NOT NULL, key TEXT NOT NULL, seq INTEGER NOT NULL,
               changed_at INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, origin TEXT NOT NULL DEFAULT '',
               PRIMARY KEY (entity, key)
             );
             CREATE INDEX sync_index_seq ON sync_index(seq);
             CREATE TABLE sync_counter (id INTEGER PRIMARY KEY CHECK (id = 1), seq INTEGER NOT NULL DEFAULT 0, min_seq INTEGER NOT NULL DEFAULT 0, muted INTEGER NOT NULL DEFAULT 0);
             INSERT INTO sync_counter(id, seq, min_seq, muted) VALUES (1, 2, 0, 0);
             INSERT INTO settings(key, value) VALUES
               ('sync.triggers_version', '1'),
               ('sync.server_id', '0123456789abcdef0123456789abcdef'),
               ('prefs.scrobble', '1'),
               ('prefs.artwork_sources', '[{\"id\":\"itunes\",\"on\":true}]'),
               ('scrobble.target.listenbrainz.enabled', '1');
             INSERT INTO playlists(id, name, created_at, updated_at, uid) VALUES(1, 'Existing', 100, 100, 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
             INSERT INTO sync_index(entity, key, seq, changed_at, deleted) VALUES
               ('playlist', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 1, 100000, 0),
               ('setting', 'prefs.scrobble', 2, 1, 0);
             INSERT INTO playlist_folders(id, name, position, created_at) VALUES(1, 'Favs', 0, 50);
             INSERT INTO playlist_meta(playlist_id, folder_id, description, cover_data) VALUES(1, 1, 'My desc', NULL);
             INSERT INTO pinned_items(kind, item_id, title, pinned_at) VALUES('playlist', '1', 'Existing', 200);
             INSERT INTO content_filters(kind, target, label, created_at) VALUES('hide', 'vid1', 'Track 1', 200);
             INSERT INTO followed_artists(channel_id, name, followed_at, last_checked) VALUES('UC999', 'Boards of Canada', 200, 0);
             INSERT INTO new_releases(id, artist_id, artist_name, title, kind, discovered_at, seen) VALUES('rel1', 'UC999', 'Boards of Canada', 'Geogaddi', 'album', 200, 0);
             INSERT INTO search_history(query, searched_at) VALUES('ambient', 200);
             INSERT INTO artwork_overrides(video_id, mode, url, source, updated_at) VALUES('dQw4w9WgXcQ', 'custom', 'https://img/a.jpg', 'itunes', 200);
             INSERT INTO scrobble_playlists(id, target_id, source_id, title, tracks_json, synced_at, added_at) VALUES('lb:1', 'listenbrainz', 'smart:loved', 'Loved', '[]', 200, 200);
             INSERT INTO video_overrides(video_id, target_id, at) VALUES('dQw4w9WgXcQ', 'abcdefghijk', 200);
             INSERT INTO plex_matches(video_id, matched, rating_key, checked_at, manual, version) VALUES('dQw4w9WgXcQ', 1, 'rk1', 200, 1, 1), ('auto1111111', 1, 'rk2', 200, 0, 1);
             INSERT INTO source_matches(source, video_id, matched, item_id, checked_at, manual, version) VALUES('jellyfin', 'dQw4w9WgXcQ', 1, 'jf1', 200, 1, 1), ('jellyfin', 'auto1111111', 1, 'jf2', 200, 0, 1);
             INSERT INTO missing_audio(video_id, reason, at) VALUES('missing1234', 'gone', 200);",
        )
        .unwrap();
    }

    // Run v2 migration via Db::open
    drop(Db::open(&path).unwrap());
    let c = Connection::open(&path).unwrap();
    assert_eq!(q1::<String>(&c, "SELECT value FROM settings WHERE key='sync.triggers_version'"), "2");
    assert_eq!(q1::<i64>(&c, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'"), triggers::trigger_count() as i64);

    // Client previously synced through cursor 2 pulls everything added in v2!
    let page = changes(&c, 2, 100).unwrap();
    let entities_seen: std::collections::HashSet<&str> = page.changes.iter().map(|ch| ch.entity.as_str()).collect();
    for expected in [
        "playlist",
        "playlist_folder",
        "pin",
        "content_filter",
        "followed_artist",
        "new_release",
        "search_history",
        "artwork_override",
        "scrobble_playlist",
        "video_override",
        "plex_match",
        "source_match",
        "missing_audio",
        "setting",
    ] {
        assert!(entities_seen.contains(expected), "missing backfilled entity {expected}: {entities_seen:?}");
    }
    // Automatic matches were NOT backfilled
    assert!(idx(&c, "plex_match", "auto1111111").is_none());
    assert!(idx(&c, "source_match", &format!("jellyfin{SEP}auto1111111")).is_none());
    // Playlist pin key was translated to playlist uid
    assert!(idx(&c, "pin", &format!("playlist{SEP}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")).is_some());
    // New settings backfilled, old setting untouched at seq=2
    assert_eq!(idx(&c, "setting", "prefs.scrobble").unwrap().0, 2);
    assert!(idx(&c, "setting", "prefs.artwork_sources").unwrap().0 > 2);
    assert!(idx(&c, "setting", "scrobble.target.listenbrainz.enabled").unwrap().0 > 2);

    // Second migration is a complete no-op
    let seq_after = seq(&c);
    migrate(&c).unwrap();
    assert_eq!(seq(&c), seq_after);
}

#[tokio::test]
async fn extended_credentials_sync_listenbrainz_librefm_custom() {
    let h = harness(Some(TOKEN), |_| {}).await;
    let put = json!({
        "listenbrainz": { "token": "lb-secret-tok", "username": "lbuser" },
        "librefm": { "sessionKey": "lf-secret-sk", "username": "lfuser" },
        "customScrobble": { "url": "https://maloja.example.com/", "token": "cs-secret-tok", "username": "csuser" }
    });
    let (s, v) = h.json("PUT", "/api/sync/credentials", true, Some(put.clone())).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["listenbrainz"], "stored");
    assert_eq!(v["librefm"], "stored");
    assert_eq!(v["customScrobble"], "stored");

    // Second PUT returns "exists" and does not overwrite
    let (s, v) = h.json("PUT", "/api/sync/credentials", true, Some(put)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["listenbrainz"], "exists");
    assert_eq!(v["librefm"], "exists");
    assert_eq!(v["customScrobble"], "exists");

    // GET returns the stored blocks in exact camelCase wire format
    let (s, v) = h.json("GET", "/api/sync/credentials", true, None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["listenbrainz"], json!({ "token": "lb-secret-tok", "username": "lbuser" }));
    assert_eq!(v["librefm"], json!({ "sessionKey": "lf-secret-sk", "username": "lfuser" }));
    assert_eq!(v["customScrobble"], json!({ "url": "https://maloja.example.com", "token": "cs-secret-tok", "username": "csuser" }));

    // Validation failures reject cleanly
    let (s, _) = h.json("PUT", "/api/sync/credentials", true, Some(json!({"listenbrainz":{"username":"onlyuser"}}))).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    let (s, _) = h.json("PUT", "/api/sync/credentials", true, Some(json!({"librefm":{"username":"onlyuser"}}))).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    let (s, _) = h.json("PUT", "/api/sync/credentials", true, Some(json!({"customScrobble":{"url":"ftp://bad","token":"t"}}))).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);

    // Secrets never leak into /api/sync/changes
    let (_, ch) = h.json("GET", "/api/sync/changes?since=0", true, None).await;
    let dump = ch.to_string();
    assert!(!dump.contains("lb-secret-tok") && !dump.contains("lf-secret-sk") && !dump.contains("cs-secret-tok"));
}
