//! Multi-target scrobbling hub routes (`/api/scrobble/*`).

use axum::{
    extract::{Path, State},
    Json,
};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{
    error::{ApiResult, AppError},
    models::{now, Track},
    services::{
        importers,
        scrobble::{self, TargetFeatures},
        ytmusic::{pace_base_ms, IMPORT_PACE_KEY},
    },
    state::SharedState,
};

fn valid_target_id(id: &str) -> Result<(), AppError> {
    if scrobble::TARGET_IDS.contains(&id) {
        Ok(())
    } else {
        Err(AppError::bad(format!("unknown scrobble target: {id}")))
    }
}

pub async fn list_targets(State(st): State<SharedState>) -> ApiResult<Value> {
    let targets = scrobble::target_statuses(&st).await;
    let queued = scrobble::queued_count(&st.db).await;
    Ok(Json(json!({
        "targets": targets,
        "queuedCount": queued,
    })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateTargetBody {
    #[serde(default)]
    token: Option<String>,
    #[serde(default)]
    username: Option<String>,
    #[serde(default)]
    endpoint: Option<String>,
    #[serde(default)]
    password: Option<String>,
    #[serde(default)]
    session_key: Option<String>,
    #[serde(default)]
    features: Option<TargetFeatures>,
}

pub async fn update_target(
    State(st): State<SharedState>,
    Path(id): Path<String>,
    Json(b): Json<UpdateTargetBody>,
) -> ApiResult<Value> {
    valid_target_id(&id)?;
    let mut cfgs = scrobble::load_configs(&st.db).await;
    let entry = cfgs.entry(id.clone()).or_default();

    if let Some(features) = b.features {
        entry.features = features;
    }

    match id.as_str() {
        "lastfm" => {
            // Sync feature flags back to legacy prefs so existing UI & code stay consistent.
            st.db
                .set_setting("prefs.scrobble", if entry.features.scrobble { "1" } else { "0" })
                .await?;
            st.db
                .set_setting("prefs.love_on_lastfm", if entry.features.love { "1" } else { "0" })
                .await?;
        }
        "listenbrainz" => {
            if let Some(tok) = b.token.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                let verified_user = scrobble::validate_listenbrainz_token(&st.http, "https://api.listenbrainz.org", tok)
                    .await
                    .map_err(|e| AppError::bad(format!("ListenBrainz token invalid: {e:#}")))?;
                entry.token = Some(tok.to_string());
                entry.username = verified_user.or_else(|| b.username.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(String::from));
                entry.connected = true;
            } else if let Some(u) = b.username.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                entry.username = Some(u.to_string());
            }
        }
        "librefm" => {
            if let Some(u) = b.username.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                entry.username = Some(u.to_string());
            }
            if let Some(pw) = b.password.as_deref().filter(|s| !s.is_empty()) {
                let user = entry
                    .username
                    .clone()
                    .ok_or_else(|| AppError::bad("username required for Libre.fm"))?;
                let (sk, verified_user) = scrobble::librefm_mobile_session(&st.http, &user, pw)
                    .await
                    .map_err(|e| AppError::bad(format!("Libre.fm login failed: {e:#}")))?;
                entry.session_key = Some(sk);
                entry.username = Some(verified_user);
                entry.connected = true;
            } else if let Some(sk) = b
                .session_key
                .as_deref()
                .or(b.token.as_deref())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                entry.session_key = Some(sk.to_string());
                entry.connected = true;
            }
        }
        "custom" => {
            if let Some(ep) = b.endpoint.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                if !(ep.starts_with("http://") || ep.starts_with("https://")) {
                    return Err(AppError::bad("endpoint must start with http:// or https://"));
                }
                entry.endpoint = Some(ep.trim_end_matches('/').to_string());
            }
            if let Some(tok) = b.token.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                entry.token = Some(tok.to_string());
            }
            if let Some(u) = b.username.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                entry.username = Some(u.to_string());
            }
            if entry.endpoint.is_some() && entry.token.is_some() {
                // Best-effort validate-token to resolve username if not provided.
                if entry.username.is_none() {
                    if let (Some(ep), Some(tok)) = (entry.endpoint.as_deref(), entry.token.as_deref()) {
                        if let Ok(Some(u)) = scrobble::validate_listenbrainz_token(&st.http, ep, tok).await {
                            entry.username = Some(u);
                        }
                    }
                }
                entry.connected = true;
            }
        }
        _ => {}
    }

    scrobble::save_configs(&st.db, &cfgs).await?;
    let target = scrobble::target_statuses(&st)
        .await
        .into_iter()
        .find(|t| t.id == id);
    Ok(Json(json!({ "ok": true, "target": target })))
}

pub async fn delete_target(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<Value> {
    valid_target_id(&id)?;
    if id == "lastfm" {
        st.lastfm.disconnect().await?;
    }
    let mut cfgs = scrobble::load_configs(&st.db).await;
    cfgs.remove(&id);
    scrobble::save_configs(&st.db, &cfgs).await?;
    Ok(Json(json!({ "ok": true })))
}

pub async fn flush(State(st): State<SharedState>) -> ApiResult<Value> {
    let (flushed, failed, remaining) = scrobble::flush_queue(&st).await?;
    Ok(Json(json!({
        "ok": true,
        "flushed": flushed,
        "failed": failed,
        "remaining": remaining,
    })))
}

#[derive(Deserialize)]
pub struct ImportTargetBody {
    kind: String,
    #[serde(default)]
    pace: Option<String>,
}

pub async fn import_target(
    State(st): State<SharedState>,
    Path(id): Path<String>,
    Json(b): Json<ImportTargetBody>,
) -> ApiResult<Value> {
    valid_target_id(&id)?;
    let kind = match b.kind.as_str() {
        k @ ("loved" | "top" | "recent") => k.to_string(),
        _ => return Err(AppError::bad("kind must be loved, top, or recent")),
    };
    let status = scrobble::target_statuses(&st)
        .await
        .into_iter()
        .find(|t| t.id == id)
        .ok_or_else(|| AppError::bad("unknown target"))?;
    if !status.connected {
        return Err(AppError::NotConfigured(format!("Connect {} first", status.name)));
    }
    if let Some(pace) = b.pace.as_deref() {
        if pace_base_ms(pace).is_some() {
            st.db.set_setting(IMPORT_PACE_KEY, pace).await?;
            st.yt.set_pace(pace);
        }
    }
    let provider = format!("{id}-{kind}");
    let st2 = st.clone();
    let tid = id.clone();
    let job_id = importers::start(st.clone(), &provider, async move {
        let fetched = scrobble::fetch_tracks(&st2, &tid, &kind).await?;
        Ok(scrobble::to_import_items(fetched))
    })
    .await?;
    Ok(Json(json!({ "jobId": job_id })))
}

pub async fn browse_target_playlists(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<Value> {
    valid_target_id(&id)?;
    let playlists = scrobble::browse_playlists(&st, &id)
        .await
        .map_err(|e| AppError::bad(format!("{e:#}")))?;
    Ok(Json(json!({
        "targetId": id,
        "playlists": playlists,
    })))
}

// ---- Saved Scrobble Playlists ----------------------------------------------------------

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScrobblePlaylistSummary {
    id: String,
    target_id: String,
    source_id: String,
    title: String,
    subtitle: Option<String>,
    count: usize,
    synced_at: i64,
    added_at: i64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScrobblePlaylistDetail {
    id: String,
    target_id: String,
    source_id: String,
    title: String,
    subtitle: Option<String>,
    tracks: Vec<Track>,
    count: usize,
    synced_at: i64,
    added_at: i64,
}

pub async fn list_playlists(State(st): State<SharedState>) -> ApiResult<Value> {
    let playlists = st
        .db
        .call(|c| {
            let mut stmt = c.prepare(
                "SELECT id, target_id, source_id, title, subtitle, tracks_json, synced_at, added_at
                 FROM scrobble_playlists ORDER BY added_at DESC",
            )?;
            let rows = stmt.query_map([], |r| {
                let raw: String = r.get(5)?;
                let tracks: Vec<Track> = serde_json::from_str(&raw).unwrap_or_default();
                Ok(ScrobblePlaylistSummary {
                    id: r.get(0)?,
                    target_id: r.get(1)?,
                    source_id: r.get(2)?,
                    title: r.get(3)?,
                    subtitle: r.get(4)?,
                    count: tracks.len(),
                    synced_at: r.get(6)?,
                    added_at: r.get(7)?,
                })
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;
    Ok(Json(json!({ "playlists": playlists })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavePlaylistBody {
    target_id: String,
    #[serde(default)]
    source_id: Option<String>,
    #[serde(default)]
    url: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    subtitle: Option<String>,
}

fn extract_jspf_uuid(input: &str) -> Option<String> {
    let trimmed = input.trim().trim_end_matches('/');
    let last = trimmed.rsplit('/').next().unwrap_or(trimmed);
    let clean = last.split('?').next().unwrap_or(last);
    if clean.len() == 36 && clean.chars().all(|c| c.is_ascii_hexdigit() || c == '-') {
        Some(clean.to_string())
    } else {
        None
    }
}

pub async fn save_playlist(State(st): State<SharedState>, Json(b): Json<SavePlaylistBody>) -> ApiResult<ScrobblePlaylistDetail> {
    valid_target_id(&b.target_id)?;
    let source_id = if let Some(u) = b.url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let uuid = extract_jspf_uuid(u).ok_or_else(|| AppError::bad("invalid ListenBrainz playlist URL or UUID"))?;
        format!("jspf:{uuid}")
    } else if let Some(s) = b.source_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        s.to_string()
    } else {
        return Err(AppError::bad("sourceId or url required"));
    };

    let (fetched, auto_title, auto_subtitle) = if let Some(mbid) = source_id.strip_prefix("jspf:") {
        let cfgs = scrobble::load_configs(&st.db).await;
        let cfg = cfgs.get(&b.target_id);
        let base = if b.target_id == "custom" {
            cfg.and_then(|c| c.endpoint.as_deref())
                .ok_or_else(|| AppError::NotConfigured("Custom target not configured".into()))?
        } else {
            "https://api.listenbrainz.org"
        };
        let token = cfg.and_then(|c| c.token.as_deref());
        let (t, sub, tracks) = scrobble::fetch_lb_playlist(&st.http, base, token, mbid)
            .await
            .map_err(|e| AppError::bad(format!("{e:#}")))?;
        (tracks, Some(t), sub)
    } else {
        let tracks = scrobble::fetch_tracks(&st, &b.target_id, &source_id)
            .await
            .map_err(|e| AppError::bad(format!("{e:#}")))?;
        (tracks, None, None)
    };

    let tracks = scrobble::materialize_tracks(&st, fetched).await?;
    let title = b
        .title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or(auto_title)
        .unwrap_or_else(|| default_playlist_title(&b.target_id, &source_id));
    let subtitle = b
        .subtitle
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or(auto_subtitle);
    let ts = now();
    let id = format!("{}:{}", b.target_id, source_id);
    let tracks_json = serde_json::to_string(&tracks).map_err(|e| AppError::Other(e.into()))?;
    let detail = ScrobblePlaylistDetail {
        id: id.clone(),
        target_id: b.target_id.clone(),
        source_id: source_id.clone(),
        title: title.clone(),
        subtitle: subtitle.clone(),
        count: tracks.len(),
        tracks,
        synced_at: ts,
        added_at: ts,
    };
    let (id_db, tid_db, sid_db, title_db, sub_db) = (id, b.target_id, source_id, title, subtitle);
    st.db
        .call(move |c| {
            c.execute(
                "INSERT INTO scrobble_playlists(id, target_id, source_id, title, subtitle, tracks_json, synced_at, added_at)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8)
                 ON CONFLICT(id) DO UPDATE SET
                   title=excluded.title, subtitle=excluded.subtitle, tracks_json=excluded.tracks_json, synced_at=excluded.synced_at",
                params![id_db, tid_db, sid_db, title_db, sub_db, tracks_json, ts, ts],
            )
        })
        .await?;
    Ok(Json(detail))
}

fn default_playlist_title(target_id: &str, source_id: &str) -> String {
    let name = scrobble::display_name(target_id);
    match source_id {
        "smart:loved" => format!("{name} Loved Tracks"),
        "smart:top_month" => format!("{name} Top Tracks (Month)"),
        "smart:top_all" => format!("{name} Top Tracks (All Time)"),
        "smart:recent" => format!("{name} Recent Listens"),
        _ => format!("{name} Playlist"),
    }
}

pub async fn get_playlist(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<ScrobblePlaylistDetail> {
    let res = st
        .db
        .call(move |c| {
            c.query_row(
                "SELECT id, target_id, source_id, title, subtitle, tracks_json, synced_at, added_at
                 FROM scrobble_playlists WHERE id=?1",
                [id],
                |r| {
                    let raw: String = r.get(5)?;
                    let tracks: Vec<Track> = serde_json::from_str(&raw).unwrap_or_default();
                    Ok(ScrobblePlaylistDetail {
                        id: r.get(0)?,
                        target_id: r.get(1)?,
                        source_id: r.get(2)?,
                        title: r.get(3)?,
                        subtitle: r.get(4)?,
                        count: tracks.len(),
                        tracks,
                        synced_at: r.get(6)?,
                        added_at: r.get(7)?,
                    })
                },
            )
            .optional()
        })
        .await?;
    res.map(Json).ok_or(AppError::NotFound)
}

pub async fn sync_playlist(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<ScrobblePlaylistDetail> {
    let id_lookup = id.clone();
    let existing: Option<(String, String, String, Option<String>, i64)> = st
        .db
        .call(move |c| {
            c.query_row(
                "SELECT target_id, source_id, title, subtitle, added_at FROM scrobble_playlists WHERE id=?1",
                [id_lookup],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()
        })
        .await?;
    let Some((target_id, source_id, title, subtitle, added_at)) = existing else {
        return Err(AppError::NotFound);
    };
    let fetched = scrobble::fetch_tracks(&st, &target_id, &source_id)
        .await
        .map_err(|e| AppError::bad(format!("{e:#}")))?;
    let tracks = scrobble::materialize_tracks(&st, fetched).await?;
    let ts = now();
    let tracks_json = serde_json::to_string(&tracks).map_err(|e| AppError::Other(e.into()))?;
    let id_up = id.clone();
    st.db
        .call(move |c| {
            c.execute(
                "UPDATE scrobble_playlists SET tracks_json=?1, synced_at=?2 WHERE id=?3",
                params![tracks_json, ts, id_up],
            )
        })
        .await?;
    Ok(Json(ScrobblePlaylistDetail {
        id,
        target_id,
        source_id,
        title,
        subtitle,
        count: tracks.len(),
        tracks,
        synced_at: ts,
        added_at,
    }))
}

pub async fn delete_playlist(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<Value> {
    st.db
        .call(move |c| c.execute("DELETE FROM scrobble_playlists WHERE id=?1", [id]))
        .await?;
    Ok(Json(json!({ "ok": true })))
}
