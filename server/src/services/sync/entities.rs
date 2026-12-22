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
const MAX_COVER_MATERIALIZE_BYTES: usize = 512 * 1024;
const MAX_ARTWORK_URL_BYTES: usize = 700_000;
const MAX_ARTWORK_SOURCES_BYTES: usize = 4096;
const STATUSES: [&str; 5] = ["matched", "unmatched", "error", "deferred", "manual"];
const BOOL_KEYS: [&str; 4] = ["prefs.scrobble", "prefs.report_youtube", "prefs.love_on_lastfm", "prefs.deezer"];
const FLEX_BOOL_KEYS: [&str; 14] = [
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
];
const SYNC_MODE_KEYS: [&str; 4] = [
    "prefs.lastfm_sync_mode",
    "scrobble.target.listenbrainz.sync_mode",
    "scrobble.target.librefm.sync_mode",
    "scrobble.target.custom.sync_mode",
];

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
                .query_row(
                    "SELECT p.id, p.name, p.created_at, p.updated_at,
                            f.uid, m.description, m.cover_data, COALESCE(m.pinned, 0), COALESCE(m.pinned_at, 0)
                     FROM playlists p
                     LEFT JOIN playlist_meta m ON m.playlist_id = p.id
                     LEFT JOIN playlist_folders f ON f.id = m.folder_id
                     WHERE p.uid=?1",
                    [key],
                    |r| {
                        Ok((
                            r.get::<_, i64>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, i64>(2)?,
                            r.get::<_, i64>(3)?,
                            r.get::<_, Option<String>>(4)?,
                            r.get::<_, Option<String>>(5)?,
                            r.get::<_, Option<String>>(6)?,
                            r.get::<_, i64>(7)? != 0,
                            r.get::<_, i64>(8)?,
                        ))
                    },
                )
                .optional()?;
            let Some((id, name, created_at, updated_at, folder_uid, description, cover_data, pinned, pinned_at)) = row else {
                return Ok(None);
            };
            let cover_data = cover_data.filter(|s| s.len() <= MAX_COVER_MATERIALIZE_BYTES);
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
                "uid": key,
                "name": name,
                "createdAt": created_at,
                "updatedAt": updated_at,
                "items": items,
                "tracks": tracks,
                "folderUid": folder_uid,
                "description": description,
                "coverData": cover_data,
                "pinned": pinned,
                "pinnedAt": pinned_at,
            })))
        }
        "playlist_folder" => c
            .query_row("SELECT name, position, created_at FROM playlist_folders WHERE uid=?1", [key], |r| {
                Ok(json!({
                    "uid": key,
                    "name": r.get::<_, String>(0)?,
                    "position": r.get::<_, i64>(1)?,
                    "createdAt": r.get::<_, i64>(2)?,
                }))
            })
            .optional(),
        "pin" => {
            let Some((kind, wire_item_id)) = key.split_once(SEP) else { return Ok(None) };
            let row = if kind == "playlist" {
                c.query_row(
                    "SELECT title, subtitle, thumbnail, pinned_at FROM pinned_items
                     WHERE kind = 'playlist'
                       AND (item_id = ?1 OR item_id = (SELECT CAST(id AS TEXT) FROM playlists WHERE uid = ?1))
                     LIMIT 1",
                    [wire_item_id],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?, r.get::<_, Option<String>>(2)?, r.get::<_, i64>(3)?)),
                )
                .optional()?
            } else {
                c.query_row(
                    "SELECT title, subtitle, thumbnail, pinned_at FROM pinned_items WHERE kind=?1 AND item_id=?2",
                    params![kind, wire_item_id],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?, r.get::<_, Option<String>>(2)?, r.get::<_, i64>(3)?)),
                )
                .optional()?
            };
            let Some((title, subtitle, thumbnail, pinned_at)) = row else { return Ok(None) };
            Ok(Some(json!({
                "kind": kind,
                "itemId": wire_item_id,
                "title": title,
                "subtitle": subtitle,
                "thumbnail": thumbnail,
                "pinnedAt": pinned_at,
            })))
        }
        "content_filter" => {
            let Some((kind, target)) = key.split_once(SEP) else { return Ok(None) };
            c.query_row(
                "SELECT label, created_at FROM content_filters WHERE kind=?1 AND target=?2",
                params![kind, target],
                |r| {
                    Ok(json!({
                        "kind": kind,
                        "target": target,
                        "label": r.get::<_, String>(0)?,
                        "createdAt": r.get::<_, i64>(1)?,
                    }))
                },
            )
            .optional()
        }
        "followed_artist" => c
            .query_row(
                "SELECT channel_id, name, thumbnail, followed_at, last_checked
                 FROM followed_artists
                 WHERE artist_key = ?1 OR lower(trim(name)) = ?1
                 LIMIT 1",
                [key],
                |r| {
                    let cid: String = r.get(0)?;
                    let channel_id = (!cid.is_empty() && !cid.starts_with("name:")).then_some(cid);
                    Ok(json!({
                        "artistKey": key,
                        "channelId": channel_id,
                        "name": r.get::<_, String>(1)?,
                        "thumbnail": r.get::<_, Option<String>>(2)?,
                        "followedAt": r.get::<_, i64>(3)?,
                        "lastChecked": r.get::<_, i64>(4)?,
                    }))
                },
            )
            .optional(),
        "new_release" => c
            .query_row(
                "SELECT artist_id, artist_name, title, kind, year, thumbnail, browse_id, discovered_at, seen
                 FROM new_releases WHERE id=?1",
                [key],
                |r| {
                    let aid: String = r.get(0)?;
                    let artist_id = (!aid.is_empty()).then_some(aid);
                    Ok(json!({
                        "id": key,
                        "artistId": artist_id,
                        "artistName": r.get::<_, String>(1)?,
                        "title": r.get::<_, String>(2)?,
                        "kind": r.get::<_, String>(3)?,
                        "year": r.get::<_, Option<String>>(4)?,
                        "thumbnail": r.get::<_, Option<String>>(5)?,
                        "browseId": r.get::<_, Option<String>>(6)?,
                        "discoveredAt": r.get::<_, i64>(7)?,
                        "seen": r.get::<_, i64>(8)? != 0,
                    }))
                },
            )
            .optional(),
        "search_history" => c
            .query_row("SELECT searched_at FROM search_history WHERE query=?1", [key], |r| {
                Ok(json!({
                    "query": key,
                    "searchedAt": r.get::<_, i64>(0)?,
                }))
            })
            .optional(),
        "artwork_override" => c
            .query_row(
                "SELECT mode, url, source, updated_at FROM artwork_overrides WHERE video_id=?1",
                [key],
                |r| {
                    Ok(json!({
                        "videoId": key,
                        "mode": r.get::<_, String>(0)?,
                        "url": r.get::<_, Option<String>>(1)?,
                        "source": r.get::<_, Option<String>>(2)?.unwrap_or_default(),
                        "updatedAt": r.get::<_, i64>(3)?,
                    }))
                },
            )
            .optional(),
        "scrobble_playlist" => c
            .query_row(
                "SELECT target_id, source_id, title, subtitle, tracks_json, synced_at, added_at
                 FROM scrobble_playlists WHERE id=?1",
                [key],
                |r| {
                    let raw: String = r.get(4)?;
                    let tracks: Vec<Track> = serde_json::from_str(&raw).unwrap_or_default();
                    let thumbnail = tracks.first().and_then(|t| t.thumbnail.clone());
                    let count = tracks.len() as i64;
                    Ok(json!({
                        "id": key,
                        "service": r.get::<_, String>(0)?,
                        "remoteId": r.get::<_, String>(1)?,
                        "name": r.get::<_, String>(2)?,
                        "creator": r.get::<_, Option<String>>(3)?,
                        "thumbnail": thumbnail,
                        "count": count,
                        "tracks": tracks,
                        "syncedAt": r.get::<_, i64>(5)?,
                        "addedAt": r.get::<_, i64>(6)?,
                    }))
                },
            )
            .optional(),
        "video_override" => c
            .query_row("SELECT target_id, at FROM video_overrides WHERE video_id=?1", [key], |r| {
                Ok(json!({
                    "videoId": key,
                    "targetId": r.get::<_, String>(0)?,
                    "at": r.get::<_, i64>(1)?,
                }))
            })
            .optional(),
        "plex_match" => c
            .query_row(
                "SELECT matched, rating_key, part_key, codec, title, artist, checked_at, manual, version
                 FROM plex_matches WHERE video_id=?1 AND manual=1",
                [key],
                |r| {
                    Ok(json!({
                        "videoId": key,
                        "matched": r.get::<_, i64>(0)? != 0,
                        "ratingKey": r.get::<_, Option<String>>(1)?,
                        "partKey": r.get::<_, Option<String>>(2)?,
                        "codec": r.get::<_, Option<String>>(3)?,
                        "title": r.get::<_, Option<String>>(4)?,
                        "artist": r.get::<_, Option<String>>(5)?,
                        "checkedAt": r.get::<_, i64>(6)?,
                        "manual": r.get::<_, i64>(7)? != 0,
                        "version": r.get::<_, i64>(8)?,
                    }))
                },
            )
            .optional(),
        "source_match" => {
            let Some((source, video_id)) = key.split_once(SEP) else { return Ok(None) };
            c.query_row(
                "SELECT matched, item_id, codec, title, artist, checked_at, manual, version
                 FROM source_matches WHERE source=?1 AND video_id=?2 AND manual=1",
                params![source, video_id],
                |r| {
                    Ok(json!({
                        "source": source,
                        "videoId": video_id,
                        "matched": r.get::<_, i64>(0)? != 0,
                        "itemId": r.get::<_, Option<String>>(1)?,
                        "codec": r.get::<_, Option<String>>(2)?,
                        "title": r.get::<_, Option<String>>(3)?,
                        "artist": r.get::<_, Option<String>>(4)?,
                        "checkedAt": r.get::<_, i64>(5)?,
                        "manual": r.get::<_, i64>(6)? != 0,
                        "version": r.get::<_, i64>(7)?,
                    }))
                },
            )
            .optional()
        }
        "missing_audio" => c
            .query_row("SELECT reason, at FROM missing_audio WHERE video_id=?1", [key], |r| {
                Ok(json!({
                    "videoId": key,
                    "reason": r.get::<_, String>(0)?,
                    "at": r.get::<_, i64>(1)?,
                }))
            })
            .optional(),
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
    #[serde(default)]
    folder_uid: Option<String>,
    #[serde(default)]
    description: Option<String>,
    #[serde(default)]
    cover_data: Option<String>,
    #[serde(default)]
    pinned: bool,
    #[serde(default)]
    pinned_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PlaylistFolderData {
    uid: String,
    name: String,
    #[serde(default)]
    position: i64,
    created_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PinData {
    kind: String,
    item_id: String,
    title: String,
    #[serde(default)]
    subtitle: Option<String>,
    #[serde(default)]
    thumbnail: Option<String>,
    pinned_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ContentFilterData {
    kind: String,
    target: String,
    label: String,
    created_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FollowedArtistData {
    artist_key: String,
    #[serde(default)]
    channel_id: Option<String>,
    name: String,
    #[serde(default)]
    thumbnail: Option<String>,
    followed_at: i64,
    #[serde(default)]
    last_checked: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NewReleaseData {
    id: String,
    #[serde(default)]
    artist_id: Option<String>,
    artist_name: String,
    title: String,
    kind: String,
    #[serde(default)]
    year: Option<String>,
    #[serde(default)]
    thumbnail: Option<String>,
    #[serde(default)]
    browse_id: Option<String>,
    discovered_at: i64,
    #[serde(default)]
    seen: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SearchHistoryData {
    query: String,
    searched_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArtworkOverrideData {
    video_id: String,
    mode: String,
    #[serde(default)]
    url: Option<String>,
    #[serde(default)]
    source: Option<String>,
    updated_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScrobblePlaylistData {
    id: String,
    service: String,
    remote_id: String,
    name: String,
    #[serde(default)]
    creator: Option<String>,
    #[serde(default)]
    thumbnail: Option<String>,
    #[serde(default)]
    tracks: Vec<Track>,
    synced_at: i64,
    added_at: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VideoOverrideData {
    video_id: String,
    target_id: String,
    at: i64,
}

fn yes() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PlexMatchData {
    video_id: String,
    matched: bool,
    #[serde(default)]
    rating_key: Option<String>,
    #[serde(default)]
    part_key: Option<String>,
    #[serde(default)]
    codec: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    artist: Option<String>,
    checked_at: i64,
    #[serde(default = "yes")]
    manual: bool,
    #[serde(default)]
    version: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SourceMatchData {
    source: String,
    video_id: String,
    matched: bool,
    #[serde(default)]
    item_id: Option<String>,
    #[serde(default)]
    codec: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    artist: Option<String>,
    checked_at: i64,
    #[serde(default = "yes")]
    manual: bool,
    #[serde(default)]
    version: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MissingAudioData {
    video_id: String,
    reason: String,
    at: i64,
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
    PlaylistFolderUpsert(PlaylistFolderOp),
    PlaylistFolderDelete(String),
    PinUpsert(Box<PinOp>),
    PinDelete { kind: String, item_id: String },
    ContentFilterUpsert(ContentFilterOp),
    ContentFilterDelete { kind: String, target: String },
    FollowedArtistUpsert(Box<FollowedArtistOp>),
    FollowedArtistDelete(String),
    NewReleaseUpsert(Box<NewReleaseOp>),
    NewReleaseDelete(String),
    SearchHistoryUpsert(SearchHistoryOp),
    SearchHistoryDelete(String),
    ArtworkOverrideUpsert(Box<ArtworkOverrideOp>),
    ArtworkOverrideDelete(String),
    ScrobblePlaylistUpsert(Box<ScrobblePlaylistOp>),
    ScrobblePlaylistDelete(String),
    VideoOverrideUpsert(VideoOverrideOp),
    VideoOverrideDelete(String),
    PlexMatchUpsert(Box<PlexMatchOp>),
    PlexMatchDelete(String),
    SourceMatchUpsert(Box<SourceMatchOp>),
    SourceMatchDelete { source: String, video_id: String },
    MissingAudioUpsert(MissingAudioOp),
    MissingAudioDelete(String),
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
pub struct PlaylistFolderOp(PlaylistFolderData);
pub struct PinOp(PinData);
pub struct ContentFilterOp(ContentFilterData);
pub struct FollowedArtistOp(FollowedArtistData);
pub struct NewReleaseOp(NewReleaseData);
pub struct SearchHistoryOp(SearchHistoryData);
pub struct ArtworkOverrideOp(ArtworkOverrideData);
pub struct ScrobblePlaylistOp {
    d: ScrobblePlaylistData,
    tracks_json: String,
}
pub struct VideoOverrideOp(VideoOverrideData);
pub struct PlexMatchOp(PlexMatchData);
pub struct SourceMatchOp(SourceMatchData);
pub struct MissingAudioOp(MissingAudioData);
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
            d.folder_uid = d.folder_uid.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            if d.folder_uid.as_deref().is_some_and(|u| !valid_uid(u)) {
                return Err("bad folderUid".into());
            }
            if d.description.as_deref().is_some_and(|s| !text_ok(s, 4000)) {
                return Err("description is too long".into());
            }
            d.cover_data = d.cover_data.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            if let Some(cover) = d.cover_data.as_deref() {
                if cover.len() > MAX_ARTWORK_URL_BYTES {
                    return Err("coverData is too large".into());
                }
                if !(cover.starts_with("data:image/")
                    || cover.starts_with("https://")
                    || cover.starts_with("http://")
                    || cover.starts_with("/api/"))
                {
                    return Err("bad coverData url".into());
                }
            }
            if d.pinned_at < 0 {
                return Err("bad pinnedAt".into());
            }
            Ok(Op::PlaylistUpsert(Box::new(PlaylistOp(d))))
        }
        "playlist_folder" => {
            if !valid_uid(key) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::PlaylistFolderDelete(key.into()));
            }
            let mut d: PlaylistFolderData = parse(&need(data)?)?;
            if d.uid != key {
                return Err("key does not match data".into());
            }
            d.name = d.name.trim().to_string();
            if d.name.is_empty() || !text_ok(&d.name, 200) {
                return Err("name must be 1 to 200 characters".into());
            }
            Ok(Op::PlaylistFolderUpsert(PlaylistFolderOp(d)))
        }
        "pin" => {
            let (kind, item_id) = key.split_once(SEP).ok_or("bad key")?;
            if !(1..=64).contains(&kind.chars().count()) || !(1..=512).contains(&item_id.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::PinDelete { kind: kind.into(), item_id: item_id.into() });
            }
            let mut d: PinData = parse(&need(data)?)?;
            if d.kind != kind || d.item_id != item_id {
                return Err("key does not match data".into());
            }
            d.title = d.title.trim().to_string();
            if d.title.is_empty() || !text_ok(&d.title, 1000) {
                return Err("bad title".into());
            }
            if d.subtitle.as_deref().is_some_and(|s| !text_ok(s, 1000)) || d.thumbnail.as_deref().is_some_and(|s| s.len() > 2048) {
                return Err("a field is too long".into());
            }
            Ok(Op::PinUpsert(Box::new(PinOp(d))))
        }
        "content_filter" => {
            let (kind, target) = key.split_once(SEP).ok_or("bad key")?;
            if !matches!(kind, "hide" | "dislike" | "block_artist") || !(1..=512).contains(&target.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::ContentFilterDelete { kind: kind.into(), target: target.into() });
            }
            let d: ContentFilterData = parse(&need(data)?)?;
            if d.kind != kind || d.target != target {
                return Err("key does not match data".into());
            }
            if !text_ok(&d.label, 1000) {
                return Err("label is too long".into());
            }
            Ok(Op::ContentFilterUpsert(ContentFilterOp(d)))
        }
        "followed_artist" => {
            if !(1..=256).contains(&key.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::FollowedArtistDelete(key.into()));
            }
            let mut d: FollowedArtistData = parse(&need(data)?)?;
            if d.artist_key != key {
                return Err("key does not match data".into());
            }
            d.name = d.name.trim().to_string();
            if d.name.is_empty() || !text_ok(&d.name, 500) {
                return Err("bad name".into());
            }
            if d.channel_id.as_deref().is_some_and(|s| s.len() > 256) || d.thumbnail.as_deref().is_some_and(|s| s.len() > 2048) {
                return Err("a field is too long".into());
            }
            Ok(Op::FollowedArtistUpsert(Box::new(FollowedArtistOp(d))))
        }
        "new_release" => {
            if !(1..=256).contains(&key.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::NewReleaseDelete(key.into()));
            }
            let d: NewReleaseData = parse(&need(data)?)?;
            if d.id != key {
                return Err("key does not match data".into());
            }
            if !text_ok(&d.artist_name, 500)
                || !text_ok(&d.title, 1000)
                || !text_ok(&d.kind, 64)
                || d.artist_id.as_deref().is_some_and(|s| s.len() > 256)
                || d.year.as_deref().is_some_and(|s| s.len() > 32)
                || d.thumbnail.as_deref().is_some_and(|s| s.len() > 2048)
                || d.browse_id.as_deref().is_some_and(|s| s.len() > 256)
            {
                return Err("a field is too long".into());
            }
            Ok(Op::NewReleaseUpsert(Box::new(NewReleaseOp(d))))
        }
        "search_history" => {
            if !(1..=500).contains(&key.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::SearchHistoryDelete(key.into()));
            }
            let d: SearchHistoryData = parse(&need(data)?)?;
            if d.query != key {
                return Err("key does not match data".into());
            }
            Ok(Op::SearchHistoryUpsert(SearchHistoryOp(d)))
        }
        "artwork_override" => {
            if !is_video_id(key) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::ArtworkOverrideDelete(key.into()));
            }
            let mut d: ArtworkOverrideData = parse(&need(data)?)?;
            if d.video_id != key {
                return Err("key does not match data".into());
            }
            if !matches!(d.mode.as_str(), "custom" | "original") {
                return Err("bad mode".into());
            }
            d.url = d.url.map(|u| u.trim().to_string()).filter(|u| !u.is_empty());
            if d.mode == "custom" {
                let Some(u) = d.url.as_deref() else {
                    return Err("url required for custom mode".into());
                };
                if u.len() > MAX_ARTWORK_URL_BYTES {
                    return Err("url is too large".into());
                }
                if !(u.starts_with("https://") || u.starts_with("http://") || u.starts_with("data:image/") || u.starts_with("/api/")) {
                    return Err("bad url".into());
                }
            } else if d.url.as_deref().is_some_and(|u| u.len() > MAX_ARTWORK_URL_BYTES) {
                return Err("url is too large".into());
            }
            if d.source.as_deref().is_some_and(|s| !text_ok(s, 128)) {
                return Err("source is too long".into());
            }
            Ok(Op::ArtworkOverrideUpsert(Box::new(ArtworkOverrideOp(d))))
        }
        "scrobble_playlist" => {
            if !(1..=256).contains(&key.chars().count()) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::ScrobblePlaylistDelete(key.into()));
            }
            let d: ScrobblePlaylistData = parse(&need(data)?)?;
            if d.id != key {
                return Err("key does not match data".into());
            }
            if d.service.is_empty()
                || !text_ok(&d.service, 64)
                || d.remote_id.is_empty()
                || !text_ok(&d.remote_id, 256)
                || !text_ok(&d.name, 1000)
                || d.creator.as_deref().is_some_and(|s| !text_ok(s, 1000))
                || d.thumbnail.as_deref().is_some_and(|s| s.len() > 2048)
            {
                return Err("a field is invalid or too long".into());
            }
            if d.tracks.len() > MAX_ITEMS {
                return Err("too many tracks".into());
            }
            d.tracks.iter().try_for_each(check_track)?;
            let tracks_json = serde_json::to_string(&d.tracks).map_err(|e| e.to_string())?;
            if tracks_json.len() > MAX_SPOTIFY_BYTES {
                return Err("playlist is too large".into());
            }
            Ok(Op::ScrobblePlaylistUpsert(Box::new(ScrobblePlaylistOp { d, tracks_json })))
        }
        "video_override" => {
            if !is_video_id(key) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::VideoOverrideDelete(key.into()));
            }
            let d: VideoOverrideData = parse(&need(data)?)?;
            if d.video_id != key || !is_video_id(&d.target_id) {
                return Err("bad video override".into());
            }
            Ok(Op::VideoOverrideUpsert(VideoOverrideOp(d)))
        }
        "plex_match" => {
            if !is_video_id(key) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::PlexMatchDelete(key.into()));
            }
            let d: PlexMatchData = parse(&need(data)?)?;
            if d.video_id != key {
                return Err("key does not match data".into());
            }
            if !d.manual {
                return Err("only manual matches are synced".into());
            }
            if d.rating_key.as_deref().is_some_and(|s| s.len() > 512)
                || d.part_key.as_deref().is_some_and(|s| s.len() > 512)
                || d.codec.as_deref().is_some_and(|s| s.len() > 128)
                || d.title.as_deref().is_some_and(|s| !text_ok(s, 1000))
                || d.artist.as_deref().is_some_and(|s| !text_ok(s, 1000))
            {
                return Err("a field is too long".into());
            }
            Ok(Op::PlexMatchUpsert(Box::new(PlexMatchOp(d))))
        }
        "source_match" => {
            let (source, video_id) = key.split_once(SEP).ok_or("bad key")?;
            if !(1..=32).contains(&source.chars().count()) || !is_video_id(video_id) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::SourceMatchDelete { source: source.into(), video_id: video_id.into() });
            }
            let d: SourceMatchData = parse(&need(data)?)?;
            if d.source != source || d.video_id != video_id {
                return Err("key does not match data".into());
            }
            if !d.manual {
                return Err("only manual matches are synced".into());
            }
            if d.item_id.as_deref().is_some_and(|s| s.len() > 512)
                || d.codec.as_deref().is_some_and(|s| s.len() > 128)
                || d.title.as_deref().is_some_and(|s| !text_ok(s, 1000))
                || d.artist.as_deref().is_some_and(|s| !text_ok(s, 1000))
            {
                return Err("a field is too long".into());
            }
            Ok(Op::SourceMatchUpsert(Box::new(SourceMatchOp(d))))
        }
        "missing_audio" => {
            if !is_video_id(key) {
                return Err("bad key".into());
            }
            if deleted {
                return Ok(Op::MissingAudioDelete(key.into()));
            }
            let d: MissingAudioData = parse(&need(data)?)?;
            if d.video_id != key {
                return Err("key does not match data".into());
            }
            if !text_ok(&d.reason, 500) {
                return Err("reason is too long".into());
            }
            Ok(Op::MissingAudioUpsert(MissingAudioOp(d)))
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
        k if FLEX_BOOL_KEYS.contains(&k) => matches!(value, "0" | "1" | "true" | "false"),
        k if SYNC_MODE_KEYS.contains(&k) => ["off", "pull", "both"].contains(&value),
        "prefs.import_pace" => pace_base_ms(value).is_some(),
        "prefs.sources" => serde_json::from_str::<Vec<sources::SourcePref>>(value).is_ok_and(|l| sources::validate(&l).is_ok()),
        "prefs.artwork_sources" => {
            value.len() <= MAX_ARTWORK_SOURCES_BYTES
                && serde_json::from_str::<Vec<crate::routes::art::ArtworkSourceEntry>>(value)
                    .is_ok_and(|l| l.len() <= 32 && l.iter().all(|s| !s.id.is_empty() && s.id.len() <= 64))
        }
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
            let folder_id: Option<i64> = match d.folder_uid.as_deref() {
                Some(fuid) => c.query_row("SELECT id FROM playlist_folders WHERE uid=?1", [fuid], |r| r.get(0)).optional()?,
                None => None,
            };
            let desc = d.description.as_deref().map(str::trim).filter(|s| !s.is_empty());
            let cover = d.cover_data.as_deref().map(str::trim).filter(|s| !s.is_empty());
            if folder_id.is_some() || desc.is_some() || cover.is_some() || d.pinned || d.pinned_at != 0 {
                c.execute(
                    "INSERT INTO playlist_meta(playlist_id, folder_id, description, cover_data, pinned, pinned_at)
                     VALUES(?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(playlist_id) DO UPDATE SET
                       folder_id=excluded.folder_id,
                       description=excluded.description,
                       cover_data=excluded.cover_data,
                       pinned=excluded.pinned,
                       pinned_at=excluded.pinned_at",
                    params![id, folder_id, desc, cover, d.pinned as i64, d.pinned_at],
                )?;
            } else {
                c.execute("DELETE FROM playlist_meta WHERE playlist_id=?1", [id])?;
            }
        }
        Op::PlaylistDelete(uid) => {
            c.execute("DELETE FROM playlist_items WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [uid])?;
            c.execute("DELETE FROM playlist_meta WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?1)", [uid])?;
            c.execute("DELETE FROM playlists WHERE uid=?1", [uid])?;
        }
        Op::PlaylistFolderUpsert(o) => {
            let d = &o.0;
            let id: Option<i64> = c.query_row("SELECT id FROM playlist_folders WHERE uid=?1", [&d.uid], |r| r.get(0)).optional()?;
            match id {
                None => {
                    c.execute(
                        "INSERT INTO playlist_folders(name, position, created_at, uid) VALUES(?1,?2,?3,?4)",
                        params![d.name, d.position, d.created_at, d.uid],
                    )?;
                }
                Some(id) => {
                    c.execute(
                        "UPDATE playlist_folders SET name=?1, position=?2, created_at=?3 WHERE id=?4",
                        params![d.name, d.position, d.created_at, id],
                    )?;
                }
            }
        }
        Op::PlaylistFolderDelete(uid) => {
            c.execute("DELETE FROM playlist_folders WHERE uid=?1", [uid])?;
        }
        Op::PinUpsert(o) => {
            let d = &o.0;
            let db_item_id: String = if d.kind == "playlist" {
                c.query_row("SELECT CAST(id AS TEXT) FROM playlists WHERE uid=?1", [&d.item_id], |r| r.get(0))
                    .optional()?
                    .unwrap_or_else(|| d.item_id.clone())
            } else {
                d.item_id.clone()
            };
            c.execute(
                "INSERT INTO pinned_items(kind, item_id, title, subtitle, thumbnail, pinned_at) VALUES(?1,?2,?3,?4,?5,?6)
                 ON CONFLICT(kind, item_id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle,
                   thumbnail=excluded.thumbnail, pinned_at=excluded.pinned_at",
                params![d.kind, db_item_id, d.title, d.subtitle, d.thumbnail, d.pinned_at],
            )?;
        }
        Op::PinDelete { kind, item_id } => {
            if kind == "playlist" {
                c.execute(
                    "DELETE FROM pinned_items WHERE kind='playlist'
                     AND (item_id=?1 OR item_id=(SELECT CAST(id AS TEXT) FROM playlists WHERE uid=?1))",
                    [item_id],
                )?;
            } else {
                c.execute("DELETE FROM pinned_items WHERE kind=?1 AND item_id=?2", params![kind, item_id])?;
            }
        }
        Op::ContentFilterUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO content_filters(kind, target, label, created_at) VALUES(?1,?2,?3,?4)
                 ON CONFLICT(kind, target) DO UPDATE SET label=excluded.label, created_at=excluded.created_at",
                params![d.kind, d.target, d.label, d.created_at],
            )?;
        }
        Op::ContentFilterDelete { kind, target } => {
            c.execute("DELETE FROM content_filters WHERE kind=?1 AND target=?2", params![kind, target])?;
        }
        Op::FollowedArtistUpsert(o) => {
            let d = &o.0;
            let cid = d
                .channel_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| format!("name:{}", d.artist_key));
            let existing_cid: Option<String> = c
                .query_row(
                    "SELECT channel_id FROM followed_artists WHERE artist_key=?1 OR lower(trim(name))=?1 OR channel_id=?2 LIMIT 1",
                    params![d.artist_key, cid],
                    |r| r.get(0),
                )
                .optional()?;
            match existing_cid {
                Some(old_cid) => {
                    let new_cid = if old_cid.starts_with("name:") && !cid.starts_with("name:") {
                        cid
                    } else {
                        old_cid.clone()
                    };
                    if new_cid != old_cid {
                        c.execute("DELETE FROM followed_artists WHERE channel_id=?1", [&new_cid])?;
                    }
                    c.execute(
                        "UPDATE followed_artists
                         SET channel_id=?1, name=?2, thumbnail=?3, followed_at=?4, last_checked=?5, artist_key=?6
                         WHERE channel_id=?7",
                        params![new_cid, d.name, d.thumbnail, d.followed_at, d.last_checked, d.artist_key, old_cid],
                    )?;
                }
                None => {
                    c.execute(
                        "INSERT INTO followed_artists(channel_id, name, thumbnail, followed_at, last_checked, artist_key)
                         VALUES(?1,?2,?3,?4,?5,?6)",
                        params![cid, d.name, d.thumbnail, d.followed_at, d.last_checked, d.artist_key],
                    )?;
                }
            }
        }
        Op::FollowedArtistDelete(artist_key) => {
            c.execute("DELETE FROM followed_artists WHERE artist_key=?1 OR lower(trim(name))=?1", [artist_key])?;
        }
        Op::NewReleaseUpsert(o) => {
            let d = &o.0;
            let artist_id = d.artist_id.as_deref().unwrap_or("");
            c.execute(
                "INSERT INTO new_releases(id, artist_id, artist_name, title, kind, year, thumbnail, browse_id, discovered_at, seen)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
                 ON CONFLICT(id) DO UPDATE SET artist_id=excluded.artist_id, artist_name=excluded.artist_name,
                   title=excluded.title, kind=excluded.kind, year=excluded.year, thumbnail=excluded.thumbnail,
                   browse_id=excluded.browse_id, discovered_at=excluded.discovered_at, seen=excluded.seen",
                params![d.id, artist_id, d.artist_name, d.title, d.kind, d.year, d.thumbnail, d.browse_id, d.discovered_at, d.seen as i64],
            )?;
        }
        Op::NewReleaseDelete(id) => {
            c.execute("DELETE FROM new_releases WHERE id=?1", [id])?;
        }
        Op::SearchHistoryUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO search_history(query, searched_at) VALUES(?1,?2)
                 ON CONFLICT(query) DO UPDATE SET searched_at=excluded.searched_at",
                params![d.query, d.searched_at],
            )?;
        }
        Op::SearchHistoryDelete(query) => {
            c.execute("DELETE FROM search_history WHERE query=?1", [query])?;
        }
        Op::ArtworkOverrideUpsert(o) => {
            let d = &o.0;
            let src = d.source.as_deref().unwrap_or("");
            c.execute(
                "INSERT INTO artwork_overrides(video_id, mode, url, source, updated_at) VALUES(?1,?2,?3,?4,?5)
                 ON CONFLICT(video_id) DO UPDATE SET mode=excluded.mode, url=excluded.url, source=excluded.source, updated_at=excluded.updated_at",
                params![d.video_id, d.mode, d.url, src, d.updated_at],
            )?;
        }
        Op::ArtworkOverrideDelete(video_id) => {
            c.execute("DELETE FROM artwork_overrides WHERE video_id=?1", [video_id])?;
        }
        Op::ScrobblePlaylistUpsert(o) => {
            let d = &o.d;
            upsert_tracks_tx(c, &d.tracks)?;
            c.execute(
                "INSERT INTO scrobble_playlists(id, target_id, source_id, title, subtitle, tracks_json, synced_at, added_at)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8)
                 ON CONFLICT(id) DO UPDATE SET target_id=excluded.target_id, source_id=excluded.source_id,
                   title=excluded.title, subtitle=excluded.subtitle, tracks_json=excluded.tracks_json,
                   synced_at=excluded.synced_at, added_at=excluded.added_at",
                params![d.id, d.service, d.remote_id, d.name, d.creator, o.tracks_json, d.synced_at, d.added_at],
            )?;
        }
        Op::ScrobblePlaylistDelete(id) => {
            c.execute("DELETE FROM scrobble_playlists WHERE id=?1", [id])?;
        }
        Op::VideoOverrideUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO video_overrides(video_id, target_id, at) VALUES(?1,?2,?3)
                 ON CONFLICT(video_id) DO UPDATE SET target_id=excluded.target_id, at=excluded.at",
                params![d.video_id, d.target_id, d.at],
            )?;
        }
        Op::VideoOverrideDelete(video_id) => {
            c.execute("DELETE FROM video_overrides WHERE video_id=?1", [video_id])?;
        }
        Op::PlexMatchUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO plex_matches(video_id, matched, rating_key, part_key, codec, title, artist, checked_at, manual, version)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,1,?9)
                 ON CONFLICT(video_id) DO UPDATE SET matched=excluded.matched, rating_key=excluded.rating_key,
                   part_key=excluded.part_key, codec=excluded.codec, title=excluded.title, artist=excluded.artist,
                   checked_at=excluded.checked_at, manual=1, version=excluded.version",
                params![d.video_id, d.matched as i64, d.rating_key, d.part_key, d.codec, d.title, d.artist, d.checked_at, d.version],
            )?;
        }
        Op::PlexMatchDelete(video_id) => {
            c.execute("DELETE FROM plex_matches WHERE video_id=?1 AND manual=1", [video_id])?;
        }
        Op::SourceMatchUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO source_matches(source, video_id, matched, item_id, codec, title, artist, checked_at, manual, version)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,1,?9)
                 ON CONFLICT(source, video_id) DO UPDATE SET matched=excluded.matched, item_id=excluded.item_id,
                   codec=excluded.codec, title=excluded.title, artist=excluded.artist,
                   checked_at=excluded.checked_at, manual=1, version=excluded.version",
                params![d.source, d.video_id, d.matched as i64, d.item_id, d.codec, d.title, d.artist, d.checked_at, d.version],
            )?;
        }
        Op::SourceMatchDelete { source, video_id } => {
            c.execute("DELETE FROM source_matches WHERE source=?1 AND video_id=?2 AND manual=1", params![source, video_id])?;
        }
        Op::MissingAudioUpsert(o) => {
            let d = &o.0;
            c.execute(
                "INSERT INTO missing_audio(video_id, reason, at) VALUES(?1,?2,?3)
                 ON CONFLICT(video_id) DO UPDATE SET reason=excluded.reason, at=excluded.at",
                params![d.video_id, d.reason, d.at],
            )?;
        }
        Op::MissingAudioDelete(video_id) => {
            c.execute("DELETE FROM missing_audio WHERE video_id=?1", [video_id])?;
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
