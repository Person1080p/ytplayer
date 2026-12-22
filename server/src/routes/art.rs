//! Album art cache, multi-source artwork search, and per-track artwork overrides.
//!
//! `/api/art?u=<image url>` downloads artwork once, keeps it on disk under `<data>/art/`, and
//! serves it from there with long-lived cache headers. Only artwork hosts are allowed, so this
//! can't be used as an open proxy.

use std::{
    collections::{HashMap, HashSet},
    time::Duration,
};

use axum::{
    body::Body,
    extract::{Path, Query, State},
    http::{header, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::{
    db::Db,
    error::{ApiResult, AppError},
    models::now,
    state::SharedState,
};

const MAX_BYTES: usize = 5 * 1024 * 1024;
const MAX_OVERRIDE_URL_BYTES: usize = 2 * 1024 * 1024;
const ALLOWED_HOSTS: &[&str] = &[
    "googleusercontent.com",
    "ggpht.com",
    "ytimg.com",
    "lastfm.freetls.fastly.net",
    "last.fm",
    "is1-ssl.mzstatic.com",
    "mzstatic.com",
    "e-cdns-images.dzcdn.net",
    "cdn-images.dzcdn.net",
    "dzcdn.net",
    "coverartarchive.org",
    "archive.org",
];
pub const DEFAULT_SOURCES: &[&str] = &["plex", "itunes", "deezer", "musicbrainz", "lastfm"];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArtworkSourceEntry {
    pub id: String,
    pub on: bool,
}

pub async fn enabled_sources(db: &Db) -> Vec<String> {
    if let Ok(Some(raw)) = db.get_setting("prefs.artwork_sources").await {
        if let Ok(entries) = serde_json::from_str::<Vec<ArtworkSourceEntry>>(&raw) {
            let mut out = Vec::new();
            for e in entries {
                if e.id == "youtube" {
                    break;
                }
                if !e.on {
                    continue;
                }
                let mapped = match e.id.as_str() {
                    "coverart" => "musicbrainz",
                    other => other,
                };
                if DEFAULT_SOURCES.contains(&mapped) && !out.iter().any(|x| x == mapped) {
                    out.push(mapped.to_string());
                }
            }
            return out;
        }
    }
    if let Ok(Some(raw)) = db.get_setting("prefs.artworkSources").await {
        if let Ok(list) = serde_json::from_str::<Vec<String>>(&raw) {
            return list;
        }
    }
    DEFAULT_SOURCES.iter().map(|s| s.to_string()).collect()
}

#[derive(Deserialize)]
pub struct ArtQuery {
    u: String,
}

fn sniff(bytes: &[u8]) -> &'static str {
    match bytes {
        [0xFF, 0xD8, ..] => "image/jpeg",
        [0x89, b'P', b'N', b'G', ..] => "image/png",
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => "image/webp",
        [b'G', b'I', b'F', ..] => "image/gif",
        _ => "application/octet-stream",
    }
}

pub fn image_response(bytes: Vec<u8>) -> Response {
    let mut resp = Response::new(Body::from(bytes.clone()));
    resp.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static(sniff(&bytes)));
    resp.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("public, max-age=31536000, immutable"));
    resp
}

pub async fn art(State(st): State<SharedState>, Query(q): Query<ArtQuery>) -> Result<Response, AppError> {
    let url = reqwest::Url::parse(&q.u).map_err(|_| AppError::bad("invalid url"))?;
    let host = url.host_str().unwrap_or_default();
    if url.scheme() != "https" || !ALLOWED_HOSTS.iter().any(|h| host == *h || host.ends_with(&format!(".{h}"))) {
        return Err(AppError::bad("not an artwork url"));
    }

    let dir = st.cfg.data_dir.join("art");
    let name = hex::encode(Sha256::digest(q.u.as_bytes()));
    let path = dir.join(&name[..2]).join(&name);
    if let Ok(bytes) = tokio::fs::read(&path).await {
        return Ok(image_response(bytes));
    }

    let yt = host.contains("googleusercontent") || host.contains("ggpht") || host.contains("ytimg");
    let timer = yt.then(|| crate::services::ytlog::start("art", "image", url.path().chars().take(60).collect::<String>()));
    let resp = match st.http.get(url).timeout(Duration::from_secs(20)).send().await {
        Ok(r) => r,
        Err(e) => {
            if let Some(t) = timer {
                t.done(if e.is_timeout() { "timeout" } else { "network-error" }, None, 1, Some(e.to_string()));
            }
            return Err(e.into());
        }
    };
    if let Some(t) = timer {
        let ok = resp.status().is_success();
        t.done(if ok { "ok" } else { "http-error" }, Some(resp.status().as_u16()), 1, None);
    }
    if !resp.status().is_success() {
        return Ok((StatusCode::BAD_GATEWAY, "artwork unavailable").into_response());
    }
    let bytes = resp.bytes().await?;
    if bytes.len() > MAX_BYTES || !sniff(&bytes).starts_with("image/") {
        return Ok((StatusCode::BAD_GATEWAY, "not an image").into_response());
    }
    if let Some(parent) = path.parent() {
        let _ = tokio::fs::create_dir_all(parent).await;
    }
    let tmp = path.with_extension("tmp");
    if tokio::fs::write(&tmp, &bytes).await.is_ok() {
        let _ = tokio::fs::rename(&tmp, &path).await;
    }
    Ok(image_response(bytes.to_vec()))
}

// ---- multi-source artwork search ---------------------------------------------------------

#[derive(Deserialize)]
pub struct ArtSearchQuery {
    #[serde(default)]
    q: Option<String>,
    #[serde(default)]
    artist: Option<String>,
    #[serde(default)]
    album: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtResult {
    pub url: String,
    pub source: String,
    pub title: String,
    pub artist: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
}

pub async fn search(State(st): State<SharedState>, Query(q): Query<ArtSearchQuery>) -> ApiResult<Value> {
    let query = match q.q.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(s) => s.to_string(),
        None => format!(
            "{} {}",
            q.artist.as_deref().unwrap_or_default().trim(),
            q.album.as_deref().unwrap_or_default().trim()
        )
        .trim()
        .to_string(),
    };
    if query.is_empty() {
        return Ok(Json(json!({ "results": [] })));
    }

    let sources = enabled_sources(&st.db).await;
    let enabled = |name: &str| sources.iter().any(|s| s == name);

    let (plex_r, itunes_r, deezer_r, mb_r, lastfm_r) = tokio::join!(
        async {
            if enabled("plex") {
                tokio::time::timeout(Duration::from_secs(6), search_plex(&st, &query)).await.unwrap_or_default()
            } else {
                vec![]
            }
        },
        async {
            if enabled("itunes") {
                tokio::time::timeout(Duration::from_secs(6), search_itunes(&st.http, &query)).await.unwrap_or_default()
            } else {
                vec![]
            }
        },
        async {
            if enabled("deezer") {
                tokio::time::timeout(Duration::from_secs(6), search_deezer(&st.http, &query)).await.unwrap_or_default()
            } else {
                vec![]
            }
        },
        async {
            if enabled("musicbrainz") {
                tokio::time::timeout(Duration::from_secs(6), search_musicbrainz(&st.http, &query)).await.unwrap_or_default()
            } else {
                vec![]
            }
        },
        async {
            if enabled("lastfm") {
                tokio::time::timeout(Duration::from_secs(6), search_lastfm(&st, &query)).await.unwrap_or_default()
            } else {
                vec![]
            }
        },
    );

    let mut by_source: HashMap<&str, Vec<ArtResult>> = HashMap::new();
    by_source.insert("plex", plex_r);
    by_source.insert("itunes", itunes_r);
    by_source.insert("deezer", deezer_r);
    by_source.insert("musicbrainz", mb_r);
    by_source.insert("lastfm", lastfm_r);

    let mut results = Vec::new();
    let mut seen = HashSet::new();
    for s in &sources {
        if let Some(items) = by_source.remove(s.as_str()) {
            for it in items {
                if seen.insert(it.url.clone()) {
                    results.push(it);
                }
            }
        }
    }
    Ok(Json(json!({ "results": results })))
}

async fn search_plex(st: &SharedState, query: &str) -> Vec<ArtResult> {
    if st.plex.server().await.is_none() {
        return vec![];
    }
    let Ok(hits) = st.plex.search(query).await else { return vec![] };
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for h in hits {
        let Some(thumb) = h.thumb else { continue };
        if !seen.insert(thumb.clone()) {
            continue;
        }
        out.push(ArtResult {
            url: format!("/api/plex/art?path={}", urlencoding::encode(&thumb)),
            source: "plex".into(),
            title: h.album.unwrap_or(h.track.title),
            artist: h.track.artist,
            width: None,
            height: None,
        });
        if out.len() >= 8 {
            break;
        }
    }
    out
}

async fn search_itunes(http: &reqwest::Client, query: &str) -> Vec<ArtResult> {
    let resp = match http
        .get("https://itunes.apple.com/search")
        .query(&[("term", query), ("entity", "album"), ("limit", "8")])
        .timeout(Duration::from_secs(5))
        .send()
        .await
    {
        Ok(r) if r.status().is_success() => r,
        _ => return vec![],
    };
    let Ok(v) = resp.json::<Value>().await else { return vec![] };
    v["results"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| {
            let raw = item["artworkUrl100"].as_str()?;
            let url = raw.replace("100x100bb", "600x600bb");
            Some(ArtResult {
                url,
                source: "itunes".into(),
                title: item["collectionName"].as_str().unwrap_or_default().to_string(),
                artist: item["artistName"].as_str().unwrap_or_default().to_string(),
                width: Some(600),
                height: Some(600),
            })
        })
        .collect()
}

async fn search_deezer(http: &reqwest::Client, query: &str) -> Vec<ArtResult> {
    let resp = match http
        .get("https://api.deezer.com/search/album")
        .query(&[("q", query), ("limit", "8")])
        .timeout(Duration::from_secs(5))
        .send()
        .await
    {
        Ok(r) if r.status().is_success() => r,
        _ => return vec![],
    };
    let Ok(v) = resp.json::<Value>().await else { return vec![] };
    v["data"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| {
            let (url, size) = if let Some(u) = item["cover_xl"].as_str().filter(|s| !s.is_empty()) {
                (u.to_string(), Some(1000))
            } else if let Some(u) = item["cover_big"].as_str().filter(|s| !s.is_empty()) {
                (u.to_string(), Some(500))
            } else {
                return None;
            };
            Some(ArtResult {
                url,
                source: "deezer".into(),
                title: item["title"].as_str().unwrap_or_default().to_string(),
                artist: item["artist"]["name"].as_str().unwrap_or_default().to_string(),
                width: size,
                height: size,
            })
        })
        .collect()
}

async fn search_musicbrainz(http: &reqwest::Client, query: &str) -> Vec<ArtResult> {
    let resp = match http
        .get("https://musicbrainz.org/ws/2/release/")
        .header("user-agent", "ytp/0.1 (https://github.com/Person1080p/ytplayer)")
        .query(&[("query", query), ("fmt", "json"), ("limit", "5")])
        .timeout(Duration::from_secs(5))
        .send()
        .await
    {
        Ok(r) if r.status().is_success() => r,
        _ => return vec![],
    };
    let Ok(v) = resp.json::<Value>().await else { return vec![] };
    let releases = v["releases"].as_array().cloned().unwrap_or_default();
    let futs = releases.into_iter().filter_map(|r| {
        let id = r["id"].as_str()?.to_string();
        let title = r["title"].as_str().unwrap_or_default().to_string();
        let artist = r["artist-credit"][0]["name"]
            .as_str()
            .or_else(|| r["artist-credit"][0]["artist"]["name"].as_str())
            .unwrap_or_default()
            .to_string();
        let url = format!("https://coverartarchive.org/release/{id}/front-500");
        let http = http.clone();
        Some(async move {
            let ok = http
                .head(&url)
                .header("user-agent", "ytp/0.1 (https://github.com/Person1080p/ytplayer)")
                .timeout(Duration::from_secs(3))
                .send()
                .await
                .is_ok_and(|res| res.status().is_success());
            ok.then_some(ArtResult {
                url,
                source: "musicbrainz".into(),
                title,
                artist,
                width: Some(500),
                height: Some(500),
            })
        })
    });
    futures::future::join_all(futs).await.into_iter().flatten().collect()
}

async fn search_lastfm(st: &SharedState, query: &str) -> Vec<ArtResult> {
    let Ok(albums) = st.lastfm.album_search(query, 8).await else { return vec![] };
    albums
        .into_iter()
        .map(|(title, artist, url)| ArtResult {
            url,
            source: "lastfm".into(),
            title,
            artist,
            width: Some(300),
            height: Some(300),
        })
        .collect()
}

// ---- artwork overrides & cache clearing --------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtworkOverride {
    pub mode: String,
    pub url: Option<String>,
    pub source: Option<String>,
    pub updated_at: i64,
}

pub async fn list_overrides(State(st): State<SharedState>) -> ApiResult<Value> {
    let map: HashMap<String, ArtworkOverride> = st
        .db
        .call(|c| {
            let mut stmt = c.prepare("SELECT video_id, mode, url, source, updated_at FROM artwork_overrides")?;
            let rows = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    ArtworkOverride {
                        mode: r.get(1)?,
                        url: r.get(2)?,
                        source: r.get(3)?,
                        updated_at: r.get(4)?,
                    },
                ))
            })?;
            let mut out = HashMap::new();
            for row in rows {
                let (k, v) = row?;
                out.insert(k, v);
            }
            Ok(out)
        })
        .await?;
    Ok(Json(json!({ "overrides": map })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetOverrideBody {
    mode: String,
    #[serde(default)]
    url: Option<String>,
    #[serde(default)]
    source: Option<String>,
}

pub async fn set_override(
    State(st): State<SharedState>,
    Path(video_id): Path<String>,
    Json(b): Json<SetOverrideBody>,
) -> ApiResult<Value> {
    if video_id.trim().is_empty() || video_id.len() > 64 {
        return Err(AppError::bad("invalid video_id"));
    }
    if !matches!(b.mode.as_str(), "custom" | "original") {
        return Err(AppError::bad("mode must be custom or original"));
    }
    let url = b.url.map(|u| u.trim().to_string()).filter(|u| !u.is_empty());
    if b.mode == "custom" {
        let Some(u) = &url else {
            return Err(AppError::bad("url required for custom mode"));
        };
        if u.len() > MAX_OVERRIDE_URL_BYTES {
            return Err(AppError::bad("artwork data exceeds 2MB limit"));
        }
        let valid_prefix = u.starts_with("https://")
            || u.starts_with("http://")
            || u.starts_with("/api/")
            || u.starts_with("data:image/");
        if !valid_prefix {
            return Err(AppError::bad("url must be http(s)://, /api/..., or data:image/..."));
        }
    }
    let ts = now();
    let entry = ArtworkOverride {
        mode: b.mode,
        url,
        source: b.source,
        updated_at: ts,
    };
    let (vid, e) = (video_id, entry.clone());
    st.db
        .call(move |c| {
            c.execute(
                "INSERT INTO artwork_overrides(video_id, mode, url, source, updated_at) VALUES(?1,?2,?3,?4,?5)
                 ON CONFLICT(video_id) DO UPDATE SET mode=excluded.mode, url=excluded.url, source=excluded.source, updated_at=excluded.updated_at",
                params![vid, e.mode, e.url, e.source, e.updated_at],
            )
        })
        .await?;
    Ok(Json(json!({ "ok": true, "override": entry })))
}

pub async fn delete_override(State(st): State<SharedState>, Path(video_id): Path<String>) -> ApiResult<Value> {
    st.db
        .call(move |c| c.execute("DELETE FROM artwork_overrides WHERE video_id=?1", [video_id]))
        .await?;
    Ok(Json(json!({ "ok": true })))
}

pub async fn clear_cache(State(st): State<SharedState>) -> ApiResult<Value> {
    let dir = st.cfg.data_dir.join("art");
    let cleared = tokio::task::spawn_blocking(move || remove_files_recursive(&dir))
        .await
        .unwrap_or(0);
    Ok(Json(json!({ "ok": true, "cleared": cleared })))
}

fn remove_files_recursive(dir: &std::path::Path) -> usize {
    let Ok(entries) = std::fs::read_dir(dir) else { return 0 };
    let mut count = 0usize;
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            count += remove_files_recursive(&p);
        } else if std::fs::remove_file(&p).is_ok() {
            count += 1;
        }
    }
    count
}
