//! Entity data of the sync protocol: reading rows for the pull (SYNC.md §3.5), and validating and
//! applying pushed changes (§4.4/§4.5).

use rusqlite::{params, Connection, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Value};

use super::ALLOWED_SETTINGS;
use crate::{
    models::{now, Track},
    services::{audiocache::is_video_id, sources, spotify::SpotifyPlaylist, ytmusic::pace_base_ms},
};

/// Separates the parts of composite keys (`char(31)` in SQL).
pub const SEP: char = '\u{1f}';

const MAX_ITEMS: usize = 10_000;
const MAX_SPOTIFY_BYTES: usize = 4 * 1024 * 1024;
const STATUSES: [&str; 5] = ["matched", "unmatched", "error", "deferred", "manual"];
const BOOL_KEYS: [&str; 4] = ["prefs.scrobble", "prefs.report_youtube", "prefs.love_on_lastfm", "prefs.deezer"];

// ---- materialize (pull) ------------------------------------------------------------------

fn track_of(c: &Connection, video_id: &str) -> rusqlite::Result<Option<Value>> {
    let t = c
        .query_row(
            "SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE video_id=?1",
            [video_id],
            crate::db::row_to_track,
        )
        .optional()?;
    Ok(t.map(|t| serde_json::to_value(t).unwrap_or(Value::Null)))
}

/// The current data of an entity row; None when the row doesn't exist.
pub fn materialize(c: &Connection, entity: &str, key: &str) -> rusqlite::Result<Option<Value>> {
    match entity {
        "liked" => {
            let Some((provider, pid)) = key.split_once(SEP) else { return Ok(None) };
            let row = c
                .query_row(
                    "SELECT title,artist,album,duration,video_id,status,added_at FROM liked WHERE provider=?1 AND provider_id=?2",
                    params![provider, pid],
                    |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, Option<String>>(2)?,
                            r.get::<_, Option<i64>>(3)?,
                            r.get::<_, Option<String>>(4)?,
                            r.get::<_, String>(5)?,
                            r.get::<_, i64>(6)?,
                        ))
                    },
                )
                .optional()?;
            let Some((title, artist, album, duration, video_id, status, added_at)) = row else { return Ok(None) };
            let track = match &video_id {
                Some(v) => track_of(c, v)?,
                None => None,
            };
            Ok(Some(json!({
                "provider": provider, "providerId": pid, "title": title, "artist": artist, "album": album,
                "duration": duration, "videoId": video_id, "status": status, "addedAt": added_at, "track": track,
            })))
        }
        "playlist" => {
            let row = c
                .query_row("SELECT id,name,created_at,updated_at FROM playlists WHERE uid=?1", [key], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, r.get::<_, i64>(3)?))
                })
                .optional()?;
            let Some((id, name, created_at, updated_at)) = row else { return Ok(None) };
            let items: Vec<String> = c
                .prepare("SELECT video_id FROM playlist_items WHERE playlist_id=?1 ORDER BY pos")?
                .query_map([id], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            let tracks: Vec<Track> = c
                .prepare(
                    "SELECT video_id,title,artist,album,duration,thumbnail FROM tracks
                     WHERE video_id IN (SELECT video_id FROM playlist_items WHERE playlist_id=?1) ORDER BY video_id",
                )?
                .query_map([id], crate::db::row_to_track)?
                .collect::<rusqlite::Result<_>>()?;
            Ok(Some(json!({
                "uid": key, "name": name, "createdAt": created_at, "updatedAt": updated_at, "items": items, "tracks": tracks,
            })))
        }
        "linked" => c
            .query_row("SELECT title,subtitle,thumbnail,added_at FROM linked_playlists WHERE id=?1", [key], |r| {
                Ok(json!({
                    "id": key, "title": r.get::<_, String>(0)?, "subtitle": r.get::<_, Option<String>>(1)?,
                    "thumbnail": r.get::<_, Option<String>>(2)?, "addedAt": r.get::<_, i64>(3)?,
                }))
            })
            .optional(),
        "spotify" => c
            .query_row("SELECT name,owner,thumbnail,count,data,synced_at,added_at FROM spotify_playlists WHERE id=?1", [key], |r| {
                let data: String = r.get(4)?;
                Ok(json!({
                    "id": key, "name": r.get::<_, String>(0)?, "owner": r.get::<_, Option<String>>(1)?,
                    "thumbnail": r.get::<_, Option<String>>(2)?, "count": r.get::<_, i64>(3)?,
                    "syncedAt": r.get::<_, i64>(5)?, "addedAt": r.get::<_, i64>(6)?,
                    "playlist": serde_json::from_str::<Value>(&data).unwrap_or(Value::Null),
                }))
            })
            .optional(),
        "history" => {
            let mut parts = key.split(SEP);
            let (Some(profile), Some(video_id), Some(at), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
                return Ok(None);
            };
            let Ok(at) = at.parse::<i64>() else { return Ok(None) };
            let source: Option<String> = c
                .query_row(
                    "SELECT source FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3 LIMIT 1",
                    params![profile, video_id, at],
                    |r| r.get(0),
                )
                .optional()?;
            let Some(source) = source else { return Ok(None) };
            let track = track_of(c, video_id)?;
            Ok(Some(json!({ "profile": profile, "videoId": video_id, "playedAt": at, "source": source, "track": track })))
        }
        "setting" => Ok(c
            .query_row("SELECT value FROM settings WHERE key=?1", [key], |r| r.get::<_, String>(0))
            .optional()?
            .map(|v| json!({ "value": v }))),
        _ => Ok(None),
    }
}

// ---- push: validation --------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LikedData {
    provider: String,
    provider_id: String,
    title: String,
    artist: String,
    #[serde(default)]
    album: Option<String>,
    #[serde(default)]
    duration: Option<i64>,
    #[serde(default)]
    video_id: Option<String>,
    status: String,
    added_at: i64,
    #[serde(default)]
    track: Option<Track>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PlaylistData {
    uid: String,
    name: String,
    created_at: i64,
    updated_at: i64,
    items: Vec<String>,
    #[serde(default)]
    tracks: Vec<Track>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LinkedData {
    id: String,
    title: String,
    #[serde(default)]
    subtitle: Option<String>,
    #[serde(default)]
    thumbnail: Option<String>,
    added_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SpotifyData {
    id: String,
    name: String,
    #[serde(default)]
    owner: Option<String>,
    #[serde(default)]
    thumbnail: Option<String>,
    #[serde(default)]
    count: Option<i64>,
    synced_at: i64,
    added_at: i64,
    playlist: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HistoryData {
    profile: String,
    video_id: String,
    played_at: i64,
    source: String,
    #[serde(default)]
    track: Option<Track>,
}

#[derive(Deserialize)]
struct SettingData {
    value: String,
}

/// A validated change, ready to apply.
pub enum Op {
    LikedUpsert(Box<LikedOp>),
    LikedDelete { provider: String, provider_id: String },
    PlaylistUpsert(Box<PlaylistOp>),
    PlaylistDelete(String),
    LinkedUpsert(LinkedOp),
    LinkedDelete(String),
    SpotifyUpsert(Box<SpotifyOp>),
    SpotifyDelete(String),
    HistoryUpsert(HistoryOp),
    HistoryDelete { profile: String, video_id: String, played_at: i64 },
    SettingUpsert { key: String, value: String },
    SettingDelete(String),
}

pub struct LikedOp(LikedData);
pub struct PlaylistOp(PlaylistData);
pub struct LinkedOp(LinkedData);
pub struct SpotifyOp {
    d: SpotifyData,
    json: String,
    tracks: Vec<Track>,
}
pub struct HistoryOp(HistoryData);

fn text_ok(s: &str, max: usize) -> bool {
    s.chars().count() <= max
}

pub fn check_track(t: &Track) -> Result<(), String> {
    if !is_video_id(&t.video_id) {
        return Err("track has an invalid videoId".into());
    }
    if !text_ok(&t.title, 1000) || !text_ok(&t.artist, 1000) {
        return Err("track title or artist is too long".into());
    }
    if t.album.as_deref().is_some_and(|a| !text_ok(a, 1000)) {
        return Err("track album is too long".into());
    }
    if t.thumbnail.as_deref().is_some_and(|a| a.len() > 2048) {
        return Err("track thumbnail is too long".into());
    }
    Ok(())
}

fn valid_link_id(id: &str, max: usize) -> bool {
    !id.is_empty() && id.len() <= max && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn valid_uid(uid: &str) -> bool {
    uid.len() == 32 && uid.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn valid_profile(p: &str) -> bool {
    p == "main" || p == "fresh"
}

fn parse<T: for<'de> Deserialize<'de>>(data: &Value) -> Result<T, String> {
    serde_json::from_value(data.clone()).map_err(|e| format!("bad data: {e}"))
}

/// Check a pushed change and turn it into an [`Op`]. Errors are short messages for the client.
pub fn validate(entity: &str, key: &str, deleted: bool, data: Option<&Value>) -> Result<Op, String> {
    let need = |d: Option<&Value>| -> Result<Value, String> {
        match d {
            Some(v) if !v.is_null() => Ok(v.clone()),
            _ => Err("data is missing".into()),
        }
    };
    match entity {
        "liked" => {
            let (provider, pid) = key.split_once(SEP).ok_or("bad key")?;
            if !(1..=64).contains(&provider.chars().count()) || !(1..=512).contains(&pid.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::LikedDelete { provider: provider.into(), provider_id: pid.into() });
            }
            let d: LikedData = parse(&need(data)?)?;
            if d.provider != provider || d.provider_id != pid {
                return Err("key does not match data".into());
            }
            if !text_ok(&d.title, 1000) || !text_ok(&d.artist, 1000) || d.album.as_deref().is_some_and(|a| !text_ok(a, 1000)) {
                return Err("title, artist or album is too long".into());
            }
            if !STATUSES.contains(&d.status.as_str()) {
                return Err("bad status".into());
            }
            if d.video_id.as_deref().is_some_and(|v| !is_video_id(v)) {
                return Err("bad videoId".into());
            }
            if d.duration.is_some_and(|v| v < 0) {
                return Err("bad duration".into());
            }
            if let Some(t) = &d.track {
                check_track(t)?;
            }
            Ok(Op::LikedUpsert(Box::new(LikedOp(d))))
        }
        "playlist" => {
            if !valid_uid(key) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::PlaylistDelete(key.into()));
            }
            let mut d: PlaylistData = parse(&need(data)?)?;
            if d.uid != key {
                return Err("key does not match data".into());
            }
            d.name = d.name.trim().to_string();
            if d.name.is_empty() || !text_ok(&d.name, 200) {
                return Err("name must be 1 to 200 characters".into());
            }
            if d.items.len() > MAX_ITEMS || d.tracks.len() > MAX_ITEMS {
                return Err("too many items".into());
            }
            if d.items.iter().any(|v| !is_video_id(v)) {
                return Err("bad item id".into());
            }
            d.tracks.iter().try_for_each(check_track)?;
            Ok(Op::PlaylistUpsert(Box::new(PlaylistOp(d))))
        }
        "linked" => {
            if !valid_link_id(key, 128) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::LinkedDelete(key.into()));
            }
            let mut d: LinkedData = parse(&need(data)?)?;
            if d.id != key {
                return Err("key does not match data".into());
            }
            d.title = d.title.trim().to_string();
            if d.title.is_empty() {
                d.title = "Playlist".into();
            }
            if !text_ok(&d.title, 1000) || d.subtitle.as_deref().is_some_and(|s| !text_ok(s, 1000)) || d.thumbnail.as_deref().is_some_and(|s| s.len() > 2048) {
                return Err("a field is too long".into());
            }
            Ok(Op::LinkedUpsert(LinkedOp(d)))
        }
        "spotify" => {
            if !valid_link_id(key, 64) || !key.chars().all(|c| c.is_ascii_alphanumeric()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::SpotifyDelete(key.into()));
            }
            let d: SpotifyData = parse(&need(data)?)?;
            if d.id != key {
                return Err("key does not match data".into());
            }
            if !text_ok(&d.name, 1000) || d.owner.as_deref().is_some_and(|s| !text_ok(s, 1000)) || d.thumbnail.as_deref().is_some_and(|s| s.len() > 2048) {
                return Err("a field is too long".into());
            }
            let p: SpotifyPlaylist = serde_json::from_value(d.playlist.clone()).map_err(|e| format!("bad playlist: {e}"))?;
            if p.id != key {
                return Err("playlist id does not match".into());
            }
            p.tracks.iter().try_for_each(check_track)?;
            let json = serde_json::to_string(&p).map_err(|e| e.to_string())?;
            if json.len() > MAX_SPOTIFY_BYTES {
                return Err("playlist is too large".into());
            }
            Ok(Op::SpotifyUpsert(Box::new(SpotifyOp { json, tracks: p.tracks, d })))
        }
        "history" => {
            let mut parts = key.split(SEP);
            let (Some(profile), Some(video_id), Some(at), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
                return Err("bad key".into());
            };
            let at: i64 = at.parse::<i64>().ok().filter(|a| *a > 0 && at == a.to_string()).ok_or("bad key")?;
            if !valid_profile(profile) || !is_video_id(video_id) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::HistoryDelete { profile: profile.into(), video_id: video_id.into(), played_at: at });
            }
            let d: HistoryData = parse(&need(data)?)?;
            if d.profile != profile || d.video_id != video_id || d.played_at != at {
                return Err("key does not match data".into());
            }
            if !(1..=32).contains(&d.source.chars().count()) {
                return Err("bad source".into());
            }
            if let Some(t) = &d.track {
                check_track(t)?;
            }
            Ok(Op::HistoryUpsert(HistoryOp(d)))
        }
        "setting" => {
            if !ALLOWED_SETTINGS.contains(&key) {
                return Err("setting is not synced".into());
            }
            if deleted {
                return Ok(Op::SettingDelete(key.into()));
            }
            let d: SettingData = parse(&need(data)?)?;
            check_setting(key, &d.value)?;
            Ok(Op::SettingUpsert { key: key.into(), value: d.value })
        }
        _ => Err("unknown entity".into()),
    }
}

fn check_setting(key: &str, value: &str) -> Result<(), String> {
    let ok = match key {
        k if BOOL_KEYS.contains(&k) => value == "0" || value == "1",
        "prefs.import_pace" => pace_base_ms(value).is_some(),
        "prefs.lastfm_sync_mode" => ["off", "pull", "both"].contains(&value),
        "prefs.sources" => serde_json::from_str::<Vec<sources::SourcePref>>(value).is_ok_and(|l| sources::validate(&l).is_ok()),
        "deezer.user_id" => value.chars().count() <= 64,
        _ => false,
    };
    if ok { Ok(()) } else { Err(format!("bad value for {key}")) }
}

// ---- push: apply -------------------------------------------------------------------------

/// The existing tracks upsert (Db::upsert_tracks), inside the caller's transaction.
pub fn upsert_tracks_tx(c: &Connection, tracks: &[Track]) -> rusqlite::Result<()> {
    if tracks.is_empty() {
        return Ok(());
    }
    let mut stmt = c.prepare_cached(
        "INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at)
         VALUES(?1,?2,?3,?4,?5,?6,?7)
         ON CONFLICT(video_id) DO UPDATE SET
           title=excluded.title,
           artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
           album=COALESCE(excluded.album, tracks.album),
           duration=COALESCE(excluded.duration, tracks.duration),
           thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail),
           updated_at=excluded.updated_at",
    )?;
    let ts = now();
    for t in tracks {
        stmt.execute(params![t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail, ts])?;
    }
    Ok(())
}

pub fn apply(c: &Connection, op: &Op) -> rusqlite::Result<()> {
    match op {
        Op::LikedUpsert(o) => {
            let d = &o.0;
            if let Some(t) = &d.track {
                upsert_tracks_tx(c, std::slice::from_ref(t))?;
            }
            c.execute(
                "INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                 ON CONFLICT(provider,provider_id) DO UPDATE SET title=excluded.title, artist=excluded.artist,
                   album=excluded.album, duration=excluded.duration, video_id=excluded.video_id,
                   status=excluded.status, added_at=excluded.added_at",
                params![d.provider, d.provider_id, d.title, d.artist, d.album, d.duration, d.video_id, d.status, d.added_at],
            )?;
        }
        Op::LikedDelete { provider, provider_id } => {
            c.execute("DELETE FROM liked WHERE provider=?1 AND provider_id=?2", params![provider, provider_id])?;
        }
        Op::PlaylistUpsert(o) => {
            let d = &o.0;
            upsert_tracks_tx(c, &d.tracks)?;
            let id: Option<i64> = c.query_row("SELECT id FROM playlists WHERE uid=?1", [&d.uid], |r| r.get(0)).optional()?;
            let id = match id {
                None => {
                    c.execute(
                        "INSERT INTO playlists(name,created_at,updated_at,uid) VALUES(?1,?2,?3,?4)",
                        params![d.name, d.created_at, d.updated_at, d.uid],
                    )?;
                    c.last_insert_rowid()
                }
                Some(id) => {
                    c.execute("UPDATE playlists SET name=?1, created_at=?2, updated_at=?3 WHERE id=?4", params![d.name, d.created_at, d.updated_at, id])?;
                    id
                }
            };
            c.execute("DELETE FROM playlist_items WHERE playlist_id=?1", [id])?;
            let mut ins = c.prepare_cached("INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3)")?;
            for (i, v) in d.items.iter().enumerate() {
                ins.execute(params![id, i as i64, v])?;
            }
        }
        Op::PlaylistDelete(uid) => {
            c.execute("DELETE FROM playlist_items WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [uid])?;
            c.execute("DELETE FROM playlists WHERE uid=?1", [uid])?;
        }
        Op::LinkedUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO linked_playlists(id,title,subtitle,thumbnail,added_at) VALUES(?1,?2,?3,?4,?5)
                 ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle,
                   thumbnail=excluded.thumbnail, added_at=excluded.added_at",
                params![d.id, d.title, d.subtitle, d.thumbnail, d.added_at],
            )?;
        }
        Op::LinkedDelete(id) => {
            c.execute("DELETE FROM linked_playlists WHERE id=?1", [id])?;
        }
        Op::SpotifyUpsert(o) => {
            let d = &o.d;
            upsert_tracks_tx(c, &o.tracks)?;
            let count = d.count.unwrap_or(o.tracks.len() as i64);
            c.execute(
                "INSERT INTO spotify_playlists(id,name,owner,thumbnail,count,data,synced_at,added_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)
                 ON CONFLICT(id) DO UPDATE SET name=excluded.name, owner=excluded.owner, thumbnail=excluded.thumbnail,
                   count=excluded.count, data=excluded.data, synced_at=excluded.synced_at, added_at=excluded.added_at",
                params![d.id, d.name, d.owner, d.thumbnail, count, o.json, d.synced_at, d.added_at],
            )?;
        }
        Op::SpotifyDelete(id) => {
            c.execute("DELETE FROM spotify_playlists WHERE id=?1", [id])?;
        }
        Op::HistoryUpsert(o) => {
            let d = &o.0;
            if let Some(t) = &d.track {
                upsert_tracks_tx(c, std::slice::from_ref(t))?;
            }
            c.execute(
                "INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile)
                 SELECT ?1,?2,?3,2,2,?4 WHERE NOT EXISTS (SELECT 1 FROM history WHERE profile=?4 AND video_id=?1 AND played_at=?2)",
                params![d.video_id, d.played_at, d.source, d.profile],
            )?;
        }
        Op::HistoryDelete { profile, video_id, played_at } => {
            c.execute("DELETE FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3", params![profile, video_id, played_at])?;
        }
        Op::SettingUpsert { key, value } => {
            c.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", params![key, value])?;
        }
        Op::SettingDelete(key) => {
            c.execute("DELETE FROM settings WHERE key=?1", [key])?;
        }
    }
    Ok(())
}
