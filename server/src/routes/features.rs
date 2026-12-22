//! Feature parity endpoints: content filters, followed artists & What's New,
//! search history & autocomplete, playlist folders/metadata/pins, and backup/restore.

use std::collections::{HashMap, HashSet};

use axum::{
    extract::{Path, Query, State},
    Json,
};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{json, Value};

use crate::{
    db::row_to_track,
    error::{ApiResult, AppError},
    models::{now, Track},
    services::sources,
    state::SharedState,
};

// ---- Content Filters -------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContentFilter {
    pub kind: String,
    pub target: String,
    pub label: String,
    pub created_at: i64,
}

pub async fn list_filters(State(st): State<SharedState>) -> ApiResult<Value> {
    let filters = st
        .db
        .call(|c| {
            let mut stmt = c.prepare("SELECT kind, target, label, created_at FROM content_filters ORDER BY created_at DESC")?;
            let rows = stmt.query_map([], |r| {
                Ok(ContentFilter {
                    kind: r.get(0)?,
                    target: r.get(1)?,
                    label: r.get(2)?,
                    created_at: r.get(3)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;
    Ok(Json(json!({ "filters": filters })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AddFilterBody {
    kind: String,
    target: String,
    #[serde(default)]
    label: Option<String>,
}

pub async fn add_filter(State(st): State<SharedState>, Json(b): Json<AddFilterBody>) -> ApiResult<Value> {
    if !matches!(b.kind.as_str(), "dislike" | "hide" | "block_artist") {
        return Err(AppError::bad("kind must be dislike, hide, or block_artist"));
    }
    let raw_target = b.target.trim();
    if raw_target.is_empty() || raw_target.len() > 256 {
        return Err(AppError::bad("target required"));
    }
    let target = if b.kind == "block_artist" {
        raw_target.to_lowercase()
    } else {
        raw_target.to_string()
    };
    let label = b
        .label
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(raw_target)
        .to_string();
    let created_at = now();
    let item = ContentFilter {
        kind: b.kind,
        target,
        label,
        created_at,
    };
    let it = item.clone();
    st.db
        .call(move |c| {
            c.execute(
                "INSERT INTO content_filters(kind, target, label, created_at) VALUES(?1,?2,?3,?4)
                 ON CONFLICT(kind, target) DO UPDATE SET label=excluded.label, created_at=excluded.created_at",
                params![it.kind, it.target, it.label, it.created_at],
            )
        })
        .await?;
    Ok(Json(json!({ "ok": true, "filter": item })))
}

#[derive(Deserialize)]
pub struct DeleteFilterQuery {
    kind: String,
    target: String,
}

pub async fn delete_filter(State(st): State<SharedState>, Query(q): Query<DeleteFilterQuery>) -> ApiResult<Value> {
    let target = if q.kind == "block_artist" {
        q.target.trim().to_lowercase()
    } else {
        q.target.trim().to_string()
    };
    let kind = q.kind;
    st.db
        .call(move |c| c.execute("DELETE FROM content_filters WHERE kind=?1 AND target=?2", params![kind, target]))
        .await?;
    Ok(Json(json!({ "ok": true })))
}

pub async fn clear_filters(State(st): State<SharedState>) -> ApiResult<Value> {
    let deleted = st.db.call(|c| c.execute("DELETE FROM content_filters", [])).await?;
    Ok(Json(json!({ "ok": true, "deleted": deleted })))
}

// ---- Followed Artists & What's New -----------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FollowedArtist {
    pub channel_id: String,
    pub name: String,
    pub thumbnail: Option<String>,
    pub followed_at: i64,
    pub last_checked: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewRelease {
    pub id: String,
    pub artist_id: String,
    pub artist_name: String,
    pub title: String,
    pub kind: String,
    pub year: Option<String>,
    pub thumbnail: Option<String>,
    pub browse_id: Option<String>,
    pub discovered_at: i64,
    pub seen: bool,
}

pub async fn list_followed_artists(State(st): State<SharedState>) -> ApiResult<Value> {
    let artists = st
        .db
        .call(|c| {
            let mut stmt = c.prepare(
                "SELECT channel_id, name, thumbnail, followed_at, last_checked FROM followed_artists ORDER BY followed_at DESC",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok(FollowedArtist {
                    channel_id: r.get(0)?,
                    name: r.get(1)?,
                    thumbnail: r.get(2)?,
                    followed_at: r.get(3)?,
                    last_checked: r.get(4)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;
    Ok(Json(json!({ "artists": artists })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FollowArtistBody {
    #[serde(default)]
    channel_id: Option<String>,
    name: String,
    #[serde(default)]
    thumbnail: Option<String>,
}

pub async fn follow_artist(State(st): State<SharedState>, Json(b): Json<FollowArtistBody>) -> ApiResult<Value> {
    let name = b.name.trim().to_string();
    if name.is_empty() {
        return Err(AppError::bad("artist name required"));
    }
    let mut channel_id = b
        .channel_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);
    if channel_id.is_none() && sources::youtube_enabled(&st.db).await {
        channel_id = st.yt.artist_id_for(&name).await.ok().flatten();
    }
    let channel_id = channel_id.unwrap_or_else(|| format!("name:{}", name.to_lowercase()));
    let ts = now();
    let artist = FollowedArtist {
        channel_id: channel_id.clone(),
        name: name.clone(),
        thumbnail: b.thumbnail.clone(),
        followed_at: ts,
        last_checked: 0,
    };
    let a = artist.clone();
    st.db
        .call(move |c| {
            c.execute(
                "INSERT INTO followed_artists(channel_id, name, thumbnail, followed_at, last_checked) VALUES(?1,?2,?3,?4,0)
                 ON CONFLICT(channel_id) DO UPDATE SET name=excluded.name, thumbnail=COALESCE(excluded.thumbnail, followed_artists.thumbnail)",
                params![a.channel_id, a.name, a.thumbnail, a.followed_at],
            )
        })
        .await?;
    Ok(Json(json!({ "ok": true, "artist": artist })))
}

pub async fn unfollow_artist(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<Value> {
    st.db
        .call(move |c| {
            let tx = c.transaction()?;
            tx.execute("DELETE FROM followed_artists WHERE channel_id=?1", [&id])?;
            tx.execute("DELETE FROM new_releases WHERE artist_id=?1", [&id])?;
            tx.commit()
        })
        .await?;
    Ok(Json(json!({ "ok": true })))
}

pub async fn seed_followed_from_library(State(st): State<SharedState>) -> ApiResult<Value> {
    let (added, total) = st
        .db
        .call(|c| {
            let mut counts: HashMap<String, (String, u64, Option<String>)> = HashMap::new();
            let mut tally = |artist: String, thumb: Option<String>, weight: u64| {
                let primary = artist
                    .split([',', ';', '/'])
                    .next()
                    .unwrap_or(&artist)
                    .split(" & ")
                    .next()
                    .unwrap_or(&artist)
                    .trim();
                if primary.is_empty() || primary.eq_ignore_ascii_case("unknown artist") {
                    return;
                }
                let key = primary.to_lowercase();
                let entry = counts.entry(key).or_insert_with(|| (primary.to_string(), 0, thumb.clone()));
                entry.1 += weight;
                if entry.2.is_none() && thumb.is_some() {
                    entry.2 = thumb;
                }
            };

            {
                let mut stmt = c.prepare(
                    "SELECT l.artist, t.thumbnail FROM liked l LEFT JOIN tracks t ON t.video_id = l.video_id",
                )?;
                let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)))?;
                for row in rows.flatten() {
                    tally(row.0, row.1, 2);
                }
            }
            {
                let mut stmt = c.prepare(
                    "SELECT t.artist, t.thumbnail FROM history h JOIN tracks t ON t.video_id = h.video_id",
                )?;
                let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)))?;
                for row in rows.flatten() {
                    tally(row.0, row.1, 1);
                }
            }

            let existing_names: HashSet<String> = {
                let mut stmt = c.prepare("SELECT LOWER(name) FROM followed_artists")?;
                let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
                rows.filter_map(Result::ok).collect()
            };

            let mut ranked: Vec<(String, String, u64, Option<String>)> = counts
                .into_iter()
                .map(|(k, (name, w, thumb))| (k, name, w, thumb))
                .collect();
            ranked.sort_by(|a, b| b.2.cmp(&a.2));

            let ts = now();
            let mut added = 0usize;
            let tx = c.transaction()?;
            for (key, name, _, thumb) in ranked.into_iter().take(25) {
                if existing_names.contains(&key) {
                    continue;
                }
                let cid = format!("name:{key}");
                let n = tx.execute(
                    "INSERT OR IGNORE INTO followed_artists(channel_id, name, thumbnail, followed_at, last_checked) VALUES(?1,?2,?3,?4,0)",
                    params![cid, name, thumb, ts],
                )?;
                added += n;
            }
            let total: i64 = tx.query_row("SELECT COUNT(*) FROM followed_artists", [], |r| r.get(0))?;
            tx.commit()?;
            Ok((added, total))
        })
        .await?;
    Ok(Json(json!({ "ok": true, "added": added, "total": total })))
}

async fn load_whats_new(st: &SharedState) -> anyhow::Result<(i64, i64, Vec<NewRelease>)> {
    st.db
        .call(|c| {
            let unseen: i64 = c.query_row("SELECT COUNT(*) FROM new_releases WHERE seen=0", [], |r| r.get(0))?;
            let followed: i64 = c.query_row("SELECT COUNT(*) FROM followed_artists", [], |r| r.get(0))?;
            let mut stmt = c.prepare(
                "SELECT id, artist_id, artist_name, title, kind, year, thumbnail, browse_id, discovered_at, seen
                 FROM new_releases
                 ORDER BY seen ASC, COALESCE(year, '') DESC, discovered_at DESC
                 LIMIT 100",
            )?;
            let releases = stmt
                .query_map([], |r| {
                    Ok(NewRelease {
                        id: r.get(0)?,
                        artist_id: r.get(1)?,
                        artist_name: r.get(2)?,
                        title: r.get(3)?,
                        kind: r.get(4)?,
                        year: r.get(5)?,
                        thumbnail: r.get(6)?,
                        browse_id: r.get(7)?,
                        discovered_at: r.get(8)?,
                        seen: r.get::<_, i64>(9)? != 0,
                    })
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            Ok((unseen, followed, releases))
        })
        .await
}

pub async fn whats_new(State(st): State<SharedState>) -> ApiResult<Value> {
    let (unseen_count, followed_count, releases) = load_whats_new(&st).await?;
    Ok(Json(json!({
        "unseenCount": unseen_count,
        "followedCount": followed_count,
        "releases": releases,
    })))
}

pub async fn refresh_whats_new(State(st): State<SharedState>) -> ApiResult<Value> {
    if !sources::youtube_enabled(&st.db).await {
        return Err(AppError::NotConfigured(sources::YOUTUBE_OFF.into()));
    }
    let batch: Vec<FollowedArtist> = st
        .db
        .call(|c| {
            let mut stmt = c.prepare(
                "SELECT channel_id, name, thumbnail, followed_at, last_checked
                 FROM followed_artists
                 ORDER BY last_checked ASC
                 LIMIT 12",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok(FollowedArtist {
                    channel_id: r.get(0)?,
                    name: r.get(1)?,
                    thumbnail: r.get(2)?,
                    followed_at: r.get(3)?,
                    last_checked: r.get(4)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;

    let mut checked = 0usize;
    let ts = now();
    for artist in batch {
        let mut cid = artist.channel_id.clone();
        if cid.starts_with("name:") {
            match st.yt.artist_id_for(&artist.name).await {
                Ok(Some(resolved)) => {
                    let old_cid = cid.clone();
                    let new_cid = resolved.clone();
                    let _ = st
                        .db
                        .call(move |c| {
                            let exists: bool = c.query_row(
                                "SELECT EXISTS(SELECT 1 FROM followed_artists WHERE channel_id=?1)",
                                [&new_cid],
                                |r| r.get(0),
                            )?;
                            if exists {
                                c.execute("DELETE FROM followed_artists WHERE channel_id=?1", [&old_cid])?;
                            } else {
                                c.execute(
                                    "UPDATE followed_artists SET channel_id=?1 WHERE channel_id=?2",
                                    params![new_cid, old_cid],
                                )?;
                            }
                            Ok(())
                        })
                        .await;
                    cid = resolved;
                }
                _ => {
                    let old_cid = cid.clone();
                    let _ = st
                        .db
                        .call(move |c| {
                            c.execute("UPDATE followed_artists SET last_checked=?1 WHERE channel_id=?2", params![ts, old_cid])
                        })
                        .await;
                    continue;
                }
            }
        }

        match st.yt.artist(&cid).await {
            Ok(page) => {
                checked += 1;
                let mut found: Vec<NewRelease> = Vec::new();
                for shelf in &page.shelves {
                    let stitle = shelf.title.to_lowercase();
                    let is_release_shelf = stitle.contains("album") || stitle.contains("single") || stitle.contains("ep");
                    for item in &shelf.items {
                        if !(is_release_shelf || item.kind == "album") {
                            continue;
                        }
                        let Some(browse_id) = item.browse_id.clone() else { continue };
                        let sub_low = item.subtitle.to_lowercase();
                        let kind = if stitle.contains("single") || sub_low.contains("single") {
                            "single"
                        } else if sub_low.contains("ep") {
                            "ep"
                        } else {
                            "album"
                        };
                        let year = item
                            .subtitle
                            .split(|c: char| !c.is_ascii_digit())
                            .find(|tok| tok.len() == 4 && (tok.starts_with("19") || tok.starts_with("20")))
                            .map(String::from);
                        found.push(NewRelease {
                            id: browse_id.clone(),
                            artist_id: cid.clone(),
                            artist_name: if page.name.is_empty() { artist.name.clone() } else { page.name.clone() },
                            title: item.title.clone(),
                            kind: kind.to_string(),
                            year,
                            thumbnail: item.thumbnail.clone(),
                            browse_id: Some(browse_id),
                            discovered_at: ts,
                            seen: false,
                        });
                    }
                }
                let cid_db = cid.clone();
                let thumb = page.thumbnail.clone();
                let _ = st
                    .db
                    .call(move |c| {
                        let tx = c.transaction()?;
                        for rel in found {
                            tx.execute(
                                "INSERT OR IGNORE INTO new_releases
                                 (id, artist_id, artist_name, title, kind, year, thumbnail, browse_id, discovered_at, seen)
                                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,0)",
                                params![
                                    rel.id,
                                    rel.artist_id,
                                    rel.artist_name,
                                    rel.title,
                                    rel.kind,
                                    rel.year,
                                    rel.thumbnail,
                                    rel.browse_id,
                                    rel.discovered_at,
                                ],
                            )?;
                        }
                        tx.execute(
                            "UPDATE followed_artists SET last_checked=?1, thumbnail=COALESCE(thumbnail, ?2) WHERE channel_id=?3",
                            params![ts, thumb, cid_db],
                        )?;
                        tx.commit()
                    })
                    .await;
            }
            Err(e) => {
                tracing::debug!("whats-new refresh for {} ({cid}): {e:#}", artist.name);
                let cid_db = cid.clone();
                let _ = st
                    .db
                    .call(move |c| {
                        c.execute("UPDATE followed_artists SET last_checked=?1 WHERE channel_id=?2", params![ts, cid_db])
                    })
                    .await;
            }
        }
    }

    let (unseen_count, followed_count, releases) = load_whats_new(&st).await?;
    Ok(Json(json!({
        "unseenCount": unseen_count,
        "followedCount": followed_count,
        "releases": releases,
        "checked": checked,
    })))
}

#[derive(Deserialize)]
pub struct SeenBody {
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    all: Option<bool>,
}

pub async fn mark_whats_new_seen(State(st): State<SharedState>, Json(b): Json<SeenBody>) -> ApiResult<Value> {
    let unseen: i64 = st
        .db
        .call(move |c| {
            if b.all == Some(true) || b.id.is_none() {
                c.execute("UPDATE new_releases SET seen=1 WHERE seen=0", [])?;
            } else if let Some(id) = b.id {
                c.execute("UPDATE new_releases SET seen=1 WHERE id=?1", [id])?;
            }
            c.query_row("SELECT COUNT(*) FROM new_releases WHERE seen=0", [], |r| r.get(0))
        })
        .await?;
    Ok(Json(json!({ "ok": true, "unseenCount": unseen })))
}

// ---- Search History & Autocomplete -----------------------------------------------------

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchHistoryItem {
    query: String,
    searched_at: i64,
}

pub async fn get_search_history(State(st): State<SharedState>) -> ApiResult<Value> {
    let items = st
        .db
        .call(|c| {
            let mut stmt = c.prepare("SELECT query, searched_at FROM search_history ORDER BY searched_at DESC LIMIT 50")?;
            let rows = stmt.query_map([], |r| {
                Ok(SearchHistoryItem {
                    query: r.get(0)?,
                    searched_at: r.get(1)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;
    Ok(Json(json!({ "items": items })))
}

#[derive(Deserialize)]
pub struct SaveSearchBody {
    query: String,
}

pub async fn add_search_history(State(st): State<SharedState>, Json(b): Json<SaveSearchBody>) -> ApiResult<Value> {
    let q = b.query.trim().to_string();
    if q.is_empty() || q.len() > 200 {
        return Err(AppError::bad("query required"));
    }
    st.db
        .call(move |c| {
            let tx = c.transaction()?;
            tx.execute(
                "INSERT INTO search_history(query, searched_at) VALUES(?1,?2)
                 ON CONFLICT(query) DO UPDATE SET searched_at=excluded.searched_at",
                params![q, now()],
            )?;
            tx.execute(
                "DELETE FROM search_history WHERE query NOT IN (
                    SELECT query FROM search_history ORDER BY searched_at DESC LIMIT 100
                 )",
                [],
            )?;
            tx.commit()
        })
        .await?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
pub struct DeleteSearchQuery {
    #[serde(default)]
    q: Option<String>,
}

pub async fn delete_search_history(State(st): State<SharedState>, Query(q): Query<DeleteSearchQuery>) -> ApiResult<Value> {
    let target = q.q.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    st.db
        .call(move |c| match target {
            Some(term) => c.execute("DELETE FROM search_history WHERE query=?1", [term]),
            None => c.execute("DELETE FROM search_history", []),
        })
        .await?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
pub struct SuggestionQuery {
    #[serde(default)]
    q: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Suggestion {
    text: String,
    kind: &'static str,
}

pub async fn search_suggestions(State(st): State<SharedState>, Query(q): Query<SuggestionQuery>) -> ApiResult<Value> {
    let raw = q.q.trim().to_string();
    let suggestions = st
        .db
        .call(move |c| {
            if raw.is_empty() {
                let mut stmt = c.prepare("SELECT query FROM search_history ORDER BY searched_at DESC LIMIT 8")?;
                let rows = stmt
                    .query_map([], |r| Ok(Suggestion { text: r.get(0)?, kind: "history" }))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                return Ok(rows);
            }
            let lower = raw.to_lowercase();
            let pattern = format!("%{lower}%");
            // (rank_tier, sub_priority, text, kind)
            // rank_tier: 0 = prefix match, 1 = substring match
            let mut candidates: Vec<(u8, u8, String, &'static str)> = Vec::new();
            let mut seen: HashSet<String> = HashSet::new();

            let mut push = |text: String, kind: &'static str, sub_pri: u8| {
                let t = text.trim();
                if t.is_empty() {
                    return;
                }
                let k = t.to_lowercase();
                if !seen.insert(k.clone()) {
                    return;
                }
                let tier = if k.starts_with(&lower) { 0 } else { 1 };
                candidates.push((tier, sub_pri, t.to_string(), kind));
            };

            // 1. search_history
            {
                let mut stmt = c.prepare(
                    "SELECT query FROM search_history WHERE LOWER(query) LIKE ?1 ORDER BY searched_at DESC LIMIT 12",
                )?;
                let rows = stmt.query_map([&pattern], |r| r.get::<_, String>(0))?;
                for r in rows.flatten() {
                    push(r, "history", 0);
                }
            }
            // 2. liked artists
            {
                let mut stmt = c.prepare(
                    "SELECT DISTINCT artist FROM liked WHERE LOWER(artist) LIKE ?1 LIMIT 16",
                )?;
                let rows = stmt.query_map([&pattern], |r| r.get::<_, String>(0))?;
                for r in rows.flatten() {
                    push(r, "artist", 1);
                }
            }
            // 3. tracks / history artists
            {
                let mut stmt = c.prepare(
                    "SELECT DISTINCT t.artist FROM tracks t WHERE LOWER(t.artist) LIKE ?1 LIMIT 16",
                )?;
                let rows = stmt.query_map([&pattern], |r| r.get::<_, String>(0))?;
                for r in rows.flatten() {
                    push(r, "artist", 2);
                }
            }
            // 4. liked track titles
            {
                let mut stmt = c.prepare(
                    "SELECT DISTINCT title FROM liked WHERE LOWER(title) LIKE ?1 LIMIT 16",
                )?;
                let rows = stmt.query_map([&pattern], |r| r.get::<_, String>(0))?;
                for r in rows.flatten() {
                    push(r, "track", 3);
                }
            }
            // 5. tracks / history titles
            {
                let mut stmt = c.prepare(
                    "SELECT DISTINCT t.title FROM history h JOIN tracks t ON t.video_id = h.video_id
                     WHERE LOWER(t.title) LIKE ?1 ORDER BY h.played_at DESC LIMIT 16",
                )?;
                let rows = stmt.query_map([&pattern], |r| r.get::<_, String>(0))?;
                for r in rows.flatten() {
                    push(r, "track", 4);
                }
            }

            candidates.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
            Ok(candidates
                .into_iter()
                .take(8)
                .map(|(_, _, text, kind)| Suggestion { text, kind })
                .collect())
        })
        .await?;
    Ok(Json(json!({ "suggestions": suggestions })))
}

// ---- Playlist Folders, Metadata & Pinned Items -----------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlaylistFolder {
    pub id: i64,
    pub name: String,
    pub position: i64,
    pub created_at: i64,
}

pub async fn list_folders(State(st): State<SharedState>) -> ApiResult<Value> {
    let folders = st
        .db
        .call(|c| {
            let mut stmt = c.prepare("SELECT id, name, position, created_at FROM playlist_folders ORDER BY position ASC, id ASC")?;
            let rows = stmt.query_map([], |r| {
                Ok(PlaylistFolder {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    position: r.get(2)?,
                    created_at: r.get(3)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;
    Ok(Json(json!({ "folders": folders })))
}

#[derive(Deserialize)]
pub struct CreateFolderBody {
    name: String,
}

pub async fn create_folder(State(st): State<SharedState>, Json(b): Json<CreateFolderBody>) -> ApiResult<PlaylistFolder> {
    let name = b.name.trim().to_string();
    if name.is_empty() || name.len() > 120 {
        return Err(AppError::bad("folder name required"));
    }
    let ts = now();
    let folder = st
        .db
        .call(move |c| {
            let pos: i64 = c.query_row("SELECT COALESCE(MAX(position)+1, 0) FROM playlist_folders", [], |r| r.get(0))?;
            c.execute(
                "INSERT INTO playlist_folders(name, position, created_at) VALUES(?1,?2,?3)",
                params![name, pos, ts],
            )?;
            let id = c.last_insert_rowid();
            Ok(PlaylistFolder { id, name, position: pos, created_at: ts })
        })
        .await?;
    Ok(Json(folder))
}

#[derive(Deserialize)]
pub struct UpdateFolderBody {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    position: Option<i64>,
}

pub async fn update_folder(
    State(st): State<SharedState>,
    Path(id): Path<i64>,
    Json(b): Json<UpdateFolderBody>,
) -> ApiResult<PlaylistFolder> {
    let folder = st
        .db
        .call(move |c| {
            let existing: Option<PlaylistFolder> = c
                .query_row(
                    "SELECT id, name, position, created_at FROM playlist_folders WHERE id=?1",
                    [id],
                    |r| Ok(PlaylistFolder { id: r.get(0)?, name: r.get(1)?, position: r.get(2)?, created_at: r.get(3)? }),
                )
                .optional()?;
            let Some(mut f) = existing else { return Ok(None) };
            if let Some(n) = b.name.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                f.name = n.to_string();
            }
            if let Some(p) = b.position {
                f.position = p;
            }
            c.execute(
                "UPDATE playlist_folders SET name=?1, position=?2 WHERE id=?3",
                params![f.name, f.position, id],
            )?;
            Ok(Some(f))
        })
        .await?;
    folder.map(Json).ok_or(AppError::NotFound)
}

pub async fn delete_folder(State(st): State<SharedState>, Path(id): Path<i64>) -> ApiResult<Value> {
    st.db.call(move |c| c.execute("DELETE FROM playlist_folders WHERE id=?1", [id])).await?;
    Ok(Json(json!({ "ok": true })))
}

fn deserialize_double_option<'de, T, D>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where
    T: Deserialize<'de>,
    D: Deserializer<'de>,
{
    Deserialize::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlaylistMetaBody {
    #[serde(default, deserialize_with = "deserialize_double_option")]
    folder_id: Option<Option<i64>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    description: Option<Option<String>>,
    #[serde(default)]
    cover_data: Option<String>,
    #[serde(default)]
    clear_cover: bool,
}

pub async fn set_playlist_meta(
    State(st): State<SharedState>,
    Path(id): Path<i64>,
    Json(b): Json<PlaylistMetaBody>,
) -> ApiResult<Value> {
    if let Some(cover) = &b.cover_data {
        if cover.len() > 2 * 1024 * 1024 {
            return Err(AppError::bad("cover image exceeds 2MB limit"));
        }
        let c = cover.trim();
        if !c.is_empty() && !(c.starts_with("data:image/") || c.starts_with("https://") || c.starts_with("/api/")) {
            return Err(AppError::bad("coverData must be data:image/..., https://..., or /api/..."));
        }
    }
    let meta = st
        .db
        .call(move |c| {
            let exists: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM playlists WHERE id=?1)", [id], |r| r.get(0))?;
            if !exists {
                return Ok(None);
            }
            let cur: (Option<i64>, Option<String>, Option<String>) = c
                .query_row(
                    "SELECT folder_id, description, cover_data FROM playlist_meta WHERE playlist_id=?1",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?
                .unwrap_or((None, None, None));
            let folder_id = match b.folder_id {
                Some(v) => v,
                None => cur.0,
            };
            let description = match b.description {
                Some(v) => v.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()),
                None => cur.1,
            };
            let cover_data = if b.clear_cover {
                None
            } else if let Some(v) = b.cover_data {
                let t = v.trim().to_string();
                if t.is_empty() { None } else { Some(t) }
            } else {
                cur.2
            };
            c.execute(
                "INSERT INTO playlist_meta(playlist_id, folder_id, description, cover_data) VALUES(?1,?2,?3,?4)
                 ON CONFLICT(playlist_id) DO UPDATE SET folder_id=excluded.folder_id, description=excluded.description, cover_data=excluded.cover_data",
                params![id, folder_id, description, cover_data],
            )?;
            Ok(Some((folder_id, description, cover_data)))
        })
        .await?;
    let Some((folder_id, description, custom_cover)) = meta else {
        return Err(AppError::NotFound);
    };
    Ok(Json(json!({
        "ok": true,
        "playlistId": id,
        "folderId": folder_id,
        "description": description,
        "customCover": custom_cover,
    })))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PinnedItem {
    pub kind: String,
    pub item_id: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub thumbnail: Option<String>,
    pub pinned_at: i64,
}

pub async fn list_pins(State(st): State<SharedState>) -> ApiResult<Value> {
    let pins = st
        .db
        .call(|c| {
            let mut stmt = c.prepare(
                "SELECT kind, item_id, title, subtitle, thumbnail, pinned_at FROM pinned_items ORDER BY pinned_at DESC",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok(PinnedItem {
                    kind: r.get(0)?,
                    item_id: r.get(1)?,
                    title: r.get(2)?,
                    subtitle: r.get(3)?,
                    thumbnail: r.get(4)?,
                    pinned_at: r.get(5)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;
    Ok(Json(json!({ "pins": pins })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AddPinBody {
    kind: String,
    item_id: String,
    title: String,
    #[serde(default)]
    subtitle: Option<String>,
    #[serde(default)]
    thumbnail: Option<String>,
}

pub async fn add_pin(State(st): State<SharedState>, Json(b): Json<AddPinBody>) -> ApiResult<Value> {
    let kind = b.kind.trim().to_string();
    let item_id = b.item_id.trim().to_string();
    let title = b.title.trim().to_string();
    if kind.is_empty() || item_id.is_empty() || title.is_empty() {
        return Err(AppError::bad("kind, itemId, and title required"));
    }
    let pin = PinnedItem {
        kind,
        item_id,
        title,
        subtitle: b.subtitle,
        thumbnail: b.thumbnail,
        pinned_at: now(),
    };
    let p = pin.clone();
    st.db
        .call(move |c| {
            c.execute(
                "INSERT INTO pinned_items(kind, item_id, title, subtitle, thumbnail, pinned_at) VALUES(?1,?2,?3,?4,?5,?6)
                 ON CONFLICT(kind, item_id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail, pinned_at=excluded.pinned_at",
                params![p.kind, p.item_id, p.title, p.subtitle, p.thumbnail, p.pinned_at],
            )
        })
        .await?;
    Ok(Json(json!({ "ok": true, "pin": pin })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeletePinQuery {
    kind: String,
    item_id: String,
}

pub async fn delete_pin(State(st): State<SharedState>, Query(q): Query<DeletePinQuery>) -> ApiResult<Value> {
    st.db
        .call(move |c| {
            c.execute(
                "DELETE FROM pinned_items WHERE kind=?1 AND item_id=?2",
                params![q.kind.trim(), q.item_id.trim()],
            )
        })
        .await?;
    Ok(Json(json!({ "ok": true })))
}

// ---- Backup & Restore ------------------------------------------------------------------

fn is_safe_setting_key(k: &str) -> bool {
    (k.starts_with("prefs.") || k.starts_with("sources.") || k == "profile.active")
        && !k.contains("cookie")
        && !k.contains("token")
        && !k.contains("secret")
        && !k.contains("password")
        && !k.contains("session_key")
}

pub async fn export_backup(State(st): State<SharedState>) -> ApiResult<Value> {
    let snapshot = st
        .db
        .call(|c| {
            // liked
            let liked: Vec<Value> = {
                let mut stmt = c.prepare(
                    "SELECT l.provider, l.provider_id, l.title, l.artist, l.album, l.duration, l.video_id, l.status, l.added_at, t.thumbnail
                     FROM liked l LEFT JOIN tracks t ON t.video_id = l.video_id
                     ORDER BY l.added_at DESC",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok(json!({
                        "provider": r.get::<_, String>(0)?,
                        "providerId": r.get::<_, String>(1)?,
                        "title": r.get::<_, String>(2)?,
                        "artist": r.get::<_, String>(3)?,
                        "album": r.get::<_, Option<String>>(4)?,
                        "duration": r.get::<_, Option<u32>>(5)?,
                        "videoId": r.get::<_, Option<String>>(6)?,
                        "status": r.get::<_, String>(7)?,
                        "addedAt": r.get::<_, i64>(8)?,
                        "thumbnail": r.get::<_, Option<String>>(9)?,
                    }))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // playlists + tracks
            let playlists: Vec<Value> = {
                let mut stmt = c.prepare("SELECT id, name, created_at, updated_at FROM playlists ORDER BY id ASC")?;
                let pl_rows: Vec<(i64, String, i64, i64)> = stmt
                    .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                let mut out = Vec::new();
                for (id, name, created_at, updated_at) in pl_rows {
                    let mut tstmt = c.prepare(
                        "SELECT t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
                         FROM playlist_items i JOIN tracks t ON t.video_id = i.video_id
                         WHERE i.playlist_id=?1 ORDER BY i.pos",
                    )?;
                    let tracks = tstmt.query_map([id], row_to_track)?.collect::<rusqlite::Result<Vec<_>>>()?;
                    out.push(json!({
                        "id": id,
                        "name": name,
                        "createdAt": created_at,
                        "updatedAt": updated_at,
                        "tracks": tracks,
                    }));
                }
                out
            };

            // playlist folders
            let playlist_folders: Vec<PlaylistFolder> = {
                let mut stmt = c.prepare("SELECT id, name, position, created_at FROM playlist_folders ORDER BY position ASC, id ASC")?;
                let rows = stmt.query_map([], |r| {
                    Ok(PlaylistFolder { id: r.get(0)?, name: r.get(1)?, position: r.get(2)?, created_at: r.get(3)? })
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // playlist meta
            let playlist_meta: Vec<Value> = {
                let mut stmt = c.prepare("SELECT playlist_id, folder_id, description, cover_data FROM playlist_meta")?;
                let rows = stmt.query_map([], |r| {
                    Ok(json!({
                        "playlistId": r.get::<_, i64>(0)?,
                        "folderId": r.get::<_, Option<i64>>(1)?,
                        "description": r.get::<_, Option<String>>(2)?,
                        "coverData": r.get::<_, Option<String>>(3)?,
                    }))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // linked playlists
            let linked_playlists: Vec<Value> = {
                let mut stmt = c.prepare("SELECT id, title, subtitle, thumbnail, added_at FROM linked_playlists ORDER BY added_at DESC")?;
                let rows = stmt.query_map([], |r| {
                    Ok(json!({
                        "id": r.get::<_, String>(0)?,
                        "title": r.get::<_, String>(1)?,
                        "subtitle": r.get::<_, Option<String>>(2)?,
                        "thumbnail": r.get::<_, Option<String>>(3)?,
                        "addedAt": r.get::<_, i64>(4)?,
                    }))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // pinned items
            let pinned_items: Vec<PinnedItem> = {
                let mut stmt = c.prepare("SELECT kind, item_id, title, subtitle, thumbnail, pinned_at FROM pinned_items ORDER BY pinned_at DESC")?;
                let rows = stmt.query_map([], |r| {
                    Ok(PinnedItem {
                        kind: r.get(0)?,
                        item_id: r.get(1)?,
                        title: r.get(2)?,
                        subtitle: r.get(3)?,
                        thumbnail: r.get(4)?,
                        pinned_at: r.get(5)?,
                    })
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // content filters
            let content_filters: Vec<ContentFilter> = {
                let mut stmt = c.prepare("SELECT kind, target, label, created_at FROM content_filters ORDER BY created_at DESC")?;
                let rows = stmt.query_map([], |r| {
                    Ok(ContentFilter { kind: r.get(0)?, target: r.get(1)?, label: r.get(2)?, created_at: r.get(3)? })
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // followed artists
            let followed_artists: Vec<FollowedArtist> = {
                let mut stmt = c.prepare("SELECT channel_id, name, thumbnail, followed_at, last_checked FROM followed_artists ORDER BY followed_at DESC")?;
                let rows = stmt.query_map([], |r| {
                    Ok(FollowedArtist {
                        channel_id: r.get(0)?,
                        name: r.get(1)?,
                        thumbnail: r.get(2)?,
                        followed_at: r.get(3)?,
                        last_checked: r.get(4)?,
                    })
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // artwork overrides
            let artwork_overrides: Vec<Value> = {
                let mut stmt = c.prepare("SELECT video_id, mode, url, source, updated_at FROM artwork_overrides")?;
                let rows = stmt.query_map([], |r| {
                    Ok(json!({
                        "videoId": r.get::<_, String>(0)?,
                        "mode": r.get::<_, String>(1)?,
                        "url": r.get::<_, Option<String>>(2)?,
                        "source": r.get::<_, Option<String>>(3)?,
                        "updatedAt": r.get::<_, i64>(4)?,
                    }))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            // safe settings only
            let settings: HashMap<String, String> = {
                let mut stmt = c.prepare("SELECT key, value FROM settings")?;
                let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
                let mut m = HashMap::new();
                for row in rows.flatten() {
                    if is_safe_setting_key(&row.0) {
                        m.insert(row.0, row.1);
                    }
                }
                m
            };

            Ok(json!({
                "version": 1,
                "exportedAt": now(),
                "liked": liked,
                "playlists": playlists,
                "playlistFolders": playlist_folders,
                "playlistMeta": playlist_meta,
                "linkedPlaylists": linked_playlists,
                "pinnedItems": pinned_items,
                "contentFilters": content_filters,
                "followedArtists": followed_artists,
                "artworkOverrides": artwork_overrides,
                "settings": settings,
            }))
        })
        .await?;
    Ok(Json(snapshot))
}

#[derive(Deserialize)]
pub struct RestoreBody {
    #[serde(default = "default_merge")]
    mode: String,
    data: Value,
}

fn default_merge() -> String {
    "merge".to_string()
}

pub async fn restore_backup(State(st): State<SharedState>, Json(b): Json<RestoreBody>) -> ApiResult<Value> {
    if !matches!(b.mode.as_str(), "merge" | "replace") {
        return Err(AppError::bad("mode must be merge or replace"));
    }
    let mode = b.mode.clone();
    let data = b.data;
    let counts = st
        .db
        .call(move |c| {
            let tx = c.transaction()?;
            let ts = now();

            if mode == "replace" {
                tx.execute("DELETE FROM liked", [])?;
                tx.execute("DELETE FROM playlist_meta", [])?;
                tx.execute("DELETE FROM playlist_items", [])?;
                tx.execute("DELETE FROM playlists", [])?;
                tx.execute("DELETE FROM playlist_folders", [])?;
                tx.execute("DELETE FROM linked_playlists", [])?;
                tx.execute("DELETE FROM pinned_items", [])?;
                tx.execute("DELETE FROM content_filters", [])?;
                tx.execute("DELETE FROM followed_artists", [])?;
                tx.execute("DELETE FROM artwork_overrides", [])?;
            }

            let mut n_liked = 0usize;
            if let Some(arr) = data["liked"].as_array() {
                for it in arr {
                    let Some(title) = it["title"].as_str() else { continue };
                    let artist = it["artist"].as_str().unwrap_or_default();
                    let provider = it["provider"].as_str().unwrap_or("local");
                    let provider_id = it["providerId"]
                        .as_str()
                        .or_else(|| it["videoId"].as_str())
                        .unwrap_or(title);
                    let album = it["album"].as_str();
                    let duration = it["duration"].as_u64().map(|d| d as u32);
                    let video_id = it["videoId"].as_str();
                    let status = it["status"].as_str().unwrap_or("matched");
                    let added_at = it["addedAt"].as_i64().unwrap_or(ts);
                    let thumbnail = it["thumbnail"].as_str();
                    if let Some(vid) = video_id {
                        tx.execute(
                            "INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at)
                             VALUES(?1,?2,?3,?4,?5,?6,?7)
                             ON CONFLICT(video_id) DO UPDATE SET
                               title=excluded.title,
                               artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
                               album=COALESCE(excluded.album, tracks.album),
                               duration=COALESCE(excluded.duration, tracks.duration),
                               thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail)",
                            params![vid, title, artist, album, duration, thumbnail, ts],
                        )?;
                    }
                    tx.execute(
                        "INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at)
                         VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)
                         ON CONFLICT(provider,provider_id) DO UPDATE SET
                           title=excluded.title, artist=excluded.artist, album=excluded.album,
                           duration=excluded.duration, video_id=COALESCE(excluded.video_id, liked.video_id), status=excluded.status",
                        params![provider, provider_id, title, artist, album, duration, video_id, status, added_at],
                    )?;
                    n_liked += 1;
                }
            }

            // playlist folders (map old id -> new id)
            let mut folder_map: HashMap<i64, i64> = HashMap::new();
            let mut n_folders = 0usize;
            if let Some(arr) = data["playlistFolders"].as_array() {
                for f in arr {
                    let Some(name) = f["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) else { continue };
                    let pos = f["position"].as_i64().unwrap_or(0);
                    let created_at = f["createdAt"].as_i64().unwrap_or(ts);
                    let existing_id: Option<i64> = tx
                        .query_row("SELECT id FROM playlist_folders WHERE name=?1 LIMIT 1", [name], |r| r.get(0))
                        .optional()?;
                    let new_id = if let Some(eid) = existing_id {
                        eid
                    } else {
                        tx.execute(
                            "INSERT INTO playlist_folders(name, position, created_at) VALUES(?1,?2,?3)",
                            params![name, pos, created_at],
                        )?;
                        tx.last_insert_rowid()
                    };
                    if let Some(old_id) = f["id"].as_i64() {
                        folder_map.insert(old_id, new_id);
                    }
                    n_folders += 1;
                }
            }

            // playlists + tracks (map old id -> new id)
            let mut pl_map: HashMap<i64, i64> = HashMap::new();
            let mut n_playlists = 0usize;
            if let Some(arr) = data["playlists"].as_array() {
                for pl in arr {
                    let Some(name) = pl["name"].as_str().map(str::trim).filter(|s| !s.is_empty()) else { continue };
                    let created_at = pl["createdAt"].as_i64().unwrap_or(ts);
                    let updated_at = pl["updatedAt"].as_i64().unwrap_or(ts);
                    tx.execute(
                        "INSERT INTO playlists(name, created_at, updated_at) VALUES(?1,?2,?3)",
                        params![name, created_at, updated_at],
                    )?;
                    let new_id = tx.last_insert_rowid();
                    if let Some(old_id) = pl["id"].as_i64() {
                        pl_map.insert(old_id, new_id);
                    }
                    if let Some(tracks_v) = pl["tracks"].as_array() {
                        for (idx, tv) in tracks_v.iter().enumerate() {
                            if let Ok(t) = serde_json::from_value::<Track>(tv.clone()) {
                                tx.execute(
                                    "INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at)
                                     VALUES(?1,?2,?3,?4,?5,?6,?7)
                                     ON CONFLICT(video_id) DO UPDATE SET
                                       title=excluded.title,
                                       artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
                                       album=COALESCE(excluded.album, tracks.album),
                                       duration=COALESCE(excluded.duration, tracks.duration),
                                       thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail)",
                                    params![t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail, ts],
                                )?;
                                tx.execute(
                                    "INSERT INTO playlist_items(playlist_id, pos, video_id) VALUES(?1,?2,?3)",
                                    params![new_id, idx as i64, t.video_id],
                                )?;
                            }
                        }
                    }
                    n_playlists += 1;
                }
            }

            // playlist meta
            if let Some(arr) = data["playlistMeta"].as_array() {
                for m in arr {
                    let Some(old_pid) = m["playlistId"].as_i64() else { continue };
                    let Some(&new_pid) = pl_map.get(&old_pid) else { continue };
                    let new_fid = m["folderId"].as_i64().and_then(|old_fid| folder_map.get(&old_fid).copied());
                    let desc = m["description"].as_str();
                    let cover = m["coverData"].as_str();
                    tx.execute(
                        "INSERT INTO playlist_meta(playlist_id, folder_id, description, cover_data) VALUES(?1,?2,?3,?4)
                         ON CONFLICT(playlist_id) DO UPDATE SET folder_id=excluded.folder_id, description=excluded.description, cover_data=excluded.cover_data",
                        params![new_pid, new_fid, desc, cover],
                    )?;
                }
            }

            let mut n_linked = 0usize;
            if let Some(arr) = data["linkedPlaylists"].as_array() {
                for lp in arr {
                    let (Some(id), Some(title)) = (lp["id"].as_str(), lp["title"].as_str()) else { continue };
                    tx.execute(
                        "INSERT INTO linked_playlists(id, title, subtitle, thumbnail, added_at) VALUES(?1,?2,?3,?4,?5)
                         ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail",
                        params![id, title, lp["subtitle"].as_str(), lp["thumbnail"].as_str(), lp["addedAt"].as_i64().unwrap_or(ts)],
                    )?;
                    n_linked += 1;
                }
            }

            let mut n_pins = 0usize;
            if let Some(arr) = data["pinnedItems"].as_array() {
                for p in arr {
                    let (Some(kind), Some(item_id), Some(title)) = (p["kind"].as_str(), p["itemId"].as_str(), p["title"].as_str()) else {
                        continue;
                    };
                    tx.execute(
                        "INSERT INTO pinned_items(kind, item_id, title, subtitle, thumbnail, pinned_at) VALUES(?1,?2,?3,?4,?5,?6)
                         ON CONFLICT(kind, item_id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail",
                        params![kind, item_id, title, p["subtitle"].as_str(), p["thumbnail"].as_str(), p["pinnedAt"].as_i64().unwrap_or(ts)],
                    )?;
                    n_pins += 1;
                }
            }

            let mut n_filters = 0usize;
            if let Some(arr) = data["contentFilters"].as_array() {
                for f in arr {
                    let (Some(kind), Some(target)) = (f["kind"].as_str(), f["target"].as_str()) else { continue };
                    let label = f["label"].as_str().unwrap_or(target);
                    tx.execute(
                        "INSERT INTO content_filters(kind, target, label, created_at) VALUES(?1,?2,?3,?4)
                         ON CONFLICT(kind, target) DO UPDATE SET label=excluded.label",
                        params![kind, target, label, f["createdAt"].as_i64().unwrap_or(ts)],
                    )?;
                    n_filters += 1;
                }
            }

            let mut n_followed = 0usize;
            if let Some(arr) = data["followedArtists"].as_array() {
                for a in arr {
                    let (Some(cid), Some(name)) = (a["channelId"].as_str(), a["name"].as_str()) else { continue };
                    tx.execute(
                        "INSERT INTO followed_artists(channel_id, name, thumbnail, followed_at, last_checked) VALUES(?1,?2,?3,?4,?5)
                         ON CONFLICT(channel_id) DO UPDATE SET name=excluded.name, thumbnail=COALESCE(excluded.thumbnail, followed_artists.thumbnail)",
                        params![cid, name, a["thumbnail"].as_str(), a["followedAt"].as_i64().unwrap_or(ts), a["lastChecked"].as_i64().unwrap_or(0)],
                    )?;
                    n_followed += 1;
                }
            }

            let mut n_overrides = 0usize;
            if let Some(arr) = data["artworkOverrides"].as_array() {
                for o in arr {
                    let (Some(vid), Some(m)) = (o["videoId"].as_str(), o["mode"].as_str()) else { continue };
                    tx.execute(
                        "INSERT INTO artwork_overrides(video_id, mode, url, source, updated_at) VALUES(?1,?2,?3,?4,?5)
                         ON CONFLICT(video_id) DO UPDATE SET mode=excluded.mode, url=excluded.url, source=excluded.source, updated_at=excluded.updated_at",
                        params![vid, m, o["url"].as_str(), o["source"].as_str(), o["updatedAt"].as_i64().unwrap_or(ts)],
                    )?;
                    n_overrides += 1;
                }
            }

            let mut n_settings = 0usize;
            if let Some(map) = data["settings"].as_object() {
                for (k, v) in map {
                    if !is_safe_setting_key(k) {
                        continue;
                    }
                    if let Some(val) = v.as_str() {
                        tx.execute(
                            "INSERT INTO settings(key, value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                            params![k, val],
                        )?;
                        n_settings += 1;
                    }
                }
            }

            tx.commit()?;
            Ok(json!({
                "liked": n_liked,
                "playlists": n_playlists,
                "playlistFolders": n_folders,
                "linkedPlaylists": n_linked,
                "pinnedItems": n_pins,
                "contentFilters": n_filters,
                "followedArtists": n_followed,
                "artworkOverrides": n_overrides,
                "settings": n_settings,
            }))
        })
        .await?;

    Ok(Json(json!({
        "ok": true,
        "mode": b.mode,
        "counts": counts,
    })))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{db::Db, services::recommend};

    fn temp_db() -> Db {
        let p = std::env::temp_dir().join(format!("ytp-features-{}.sqlite3", uuid::Uuid::new_v4().simple()));
        Db::open(&p).unwrap()
    }

    #[tokio::test]
    async fn schema_creates_all_new_tables_and_filters_work() {
        let db = temp_db();
        db.call(|c| {
            c.execute(
                "INSERT INTO content_filters(kind, target, label, created_at) VALUES('dislike','vid1','Bad Song',1)",
                [],
            )?;
            c.execute(
                "INSERT INTO content_filters(kind, target, label, created_at) VALUES('block_artist','blocked band','Blocked Band',1)",
                [],
            )?;
            // Verify all new tables exist and accept writes
            c.execute("INSERT INTO followed_artists(channel_id,name,followed_at) VALUES('UC1','Artist',1)", [])?;
            c.execute("INSERT INTO new_releases(id,artist_id,artist_name,title,kind,discovered_at) VALUES('MPRE1','UC1','Artist','LP','album',1)", [])?;
            c.execute("INSERT INTO search_history(query,searched_at) VALUES('daft punk',1)", [])?;
            c.execute("INSERT INTO playlist_folders(name,position,created_at) VALUES('Favorites',0,1)", [])?;
            c.execute("INSERT INTO pinned_items(kind,item_id,title,pinned_at) VALUES('playlist','1','Mix',1)", [])?;
            c.execute("INSERT INTO artwork_overrides(video_id,mode,url,updated_at) VALUES('vid1','custom','https://example.com/a.jpg',1)", [])?;
            c.execute("INSERT INTO lyrics_cache(video_id,synced,plain,source,fetched_at) VALUES('vid1',NULL,'la la','lrclib',1)", [])?;
            c.execute("INSERT INTO scrobble_queue(target_id,title,artist,timestamp) VALUES('listenbrainz','Song','Band',1)", [])?;
            c.execute("INSERT INTO scrobble_playlists(id,target_id,source_id,title,tracks_json,synced_at,added_at) VALUES('p1','lastfm','smart:loved','Loved','[]',1,1)", [])?;
            Ok(())
        })
        .await
        .unwrap();

        let (ids, artists) = recommend::load_content_filters(&db).await;
        let t1 = Track { video_id: "vid1".into(), title: "Bad".into(), artist: "Good".into(), album: None, duration: None, thumbnail: None };
        let t2 = Track { video_id: "vid2".into(), title: "Ok".into(), artist: "Blocked Band, Guest".into(), album: None, duration: None, thumbnail: None };
        let t3 = Track { video_id: "vid3".into(), title: "Nice".into(), artist: "Other".into(), album: None, duration: None, thumbnail: None };
        assert!(recommend::is_filtered(&t1, &ids, &artists));
        assert!(recommend::is_filtered(&t2, &ids, &artists));
        assert!(!recommend::is_filtered(&t3, &ids, &artists));
    }

    #[test]
    fn safe_settings_filter_excludes_secrets() {
        assert!(is_safe_setting_key("prefs.scrobble"));
        assert!(is_safe_setting_key("prefs.artworkSources"));
        assert!(is_safe_setting_key("sources.order"));
        assert!(!is_safe_setting_key("ytmusic.cookie"));
        assert!(!is_safe_setting_key("lastfm.session_key"));
        assert!(!is_safe_setting_key("scrobble.targets"));
        assert!(!is_safe_setting_key("plex.account_token"));
    }
}

