//! Sync with the iPhone app: change feed, push, shared sign-ins and the audio cache (ios/docs/SYNC.md §3, §6, §7).
//! All routes sit behind `require_auth`; the sign-ins and uploads also refuse to work without a
//! configured access token.

use std::path::PathBuf;

use axum::{
    body::{Body, Bytes},
    extract::{DefaultBodyLimit, Path, Query, Request, State},
    http::{header, HeaderMap, HeaderValue, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::get,
    Json, Router,
};
use futures::StreamExt;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};
use tokio::io::AsyncWriteExt;
use tower::ServiceExt;
use tower_http::services::ServeFile;

use crate::{
    models::Track,
    services::{
        audiocache::{is_video_id, Meta},
        sync::{self, credentials, entities, SyncError, ALLOWED_SETTINGS, PROTOCOL},
    },
    state::SharedState,
};

pub const MAX_UPLOAD_BYTES: u64 = 200 * 1024 * 1024;
const MAX_UPLOADS_PER_DAY: u32 = 500;
const MAX_TRACK_HEADER: usize = 8 * 1024;
const NO_TOKEN_MSG: &str = "The server only shares sign-ins when it has an access token (YTP_ACCESS_TOKEN).";

pub fn routes() -> Router<SharedState> {
    Router::new()
        .route("/sync/info", get(info))
        .route("/sync/changes", get(changes))
        .route("/sync/push", axum::routing::post(push).layer(DefaultBodyLimit::max(32 * 1024 * 1024)))
        .route("/sync/credentials", get(credentials_get).put(credentials_put))
        .route("/sync/cache", get(cache_list))
        .route(
            "/sync/cache/{video_id}",
            get(cache_get).put(cache_put).layer(DefaultBodyLimit::max(201 * 1024 * 1024)),
        )
        .layer(middleware::from_fn(no_store))
}

async fn no_store(req: Request, next: Next) -> Response {
    let mut resp = next.run(req).await;
    resp.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    resp
}

// ---- errors ----------------------------------------------------------------------------------

pub struct ApiError {
    status: StatusCode,
    code: &'static str,
    message: String,
    retry_after: Option<u32>,
}

fn err(status: StatusCode, code: &'static str, message: impl Into<String>) -> ApiError {
    ApiError { status, code, message: message.into(), retry_after: None }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut resp = (self.status, Json(json!({ "error": self.message, "code": self.code }))).into_response();
        if let Some(s) = self.retry_after {
            resp.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from(s));
        }
        resp
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        tracing::error!("sync request failed: {e:#}");
        err(StatusCode::INTERNAL_SERVER_ERROR, "internal", "internal error")
    }
}

impl From<SyncError> for ApiError {
    fn from(e: SyncError) -> Self {
        match e {
            SyncError::CursorExpired => err(StatusCode::GONE, "cursor_expired", "cursor expired"),
            SyncError::Invalid(m) => err(StatusCode::BAD_REQUEST, "invalid", m),
            SyncError::Db(e) => {
                tracing::error!("sync database error: {e}");
                err(StatusCode::INTERNAL_SERVER_ERROR, "internal", "internal error")
            }
        }
    }
}

type R<T> = Result<T, ApiError>;

fn require_token(st: &SharedState) -> R<()> {
    if st.cfg.access_token.is_none() {
        return Err(err(StatusCode::PRECONDITION_FAILED, "no_access_token", NO_TOKEN_MSG));
    }
    Ok(())
}

/// The calling device, for the server log only (it's client-supplied: keep it short and plain).
fn device(headers: &HeaderMap) -> String {
    headers
        .get("x-ytp-device")
        .and_then(|v| v.to_str().ok())
        .map(|s| s.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_').take(64).collect())
        .unwrap_or_default()
}

fn uploads_blocked(st: &SharedState) -> Option<&'static str> {
    if st.audio_cache.ffmpeg().is_none() {
        Some("no_ffmpeg")
    } else if st.audio_cache.hours() == 0 {
        Some("cache_off")
    } else if st.cfg.access_token.is_none() {
        Some("no_access_token")
    } else if !st.cfg.sync_uploads {
        Some("uploads_disabled")
    } else {
        None
    }
}

// ---- E1 info -----------------------------------------------------------------------------------

async fn info(State(st): State<SharedState>, headers: HeaderMap) -> R<Json<serde_json::Value>> {
    tracing::debug!("sync info (device {})", device(&headers));
    let c = st.db.call(|c| sync::counters(c)).await?;
    let stats = st.audio_cache.stats().await;
    Ok(Json(json!({
        "protocol": PROTOCOL,
        "serverId": c.server_id,
        "seq": c.seq,
        "minSeq": c.min_seq,
        "serverTimeMs": sync::now_ms(),
        "accessTokenConfigured": st.cfg.access_token.is_some(),
        "settingsKeys": ALLOWED_SETTINGS,
        "cache": {
            "available": stats.available, "hours": stats.hours, "files": stats.files, "bytes": stats.bytes,
            "uploads": uploads_blocked(&st).is_none(), "maxUploadBytes": MAX_UPLOAD_BYTES,
        },
        "version": { "commit": super::settings::version().commit_short },
    })))
}

// ---- E2 changes --------------------------------------------------------------------------------

#[derive(Deserialize)]
struct ChangesQuery {
    since: Option<i64>,
    limit: Option<i64>,
}

async fn changes(State(st): State<SharedState>, headers: HeaderMap, Query(q): Query<ChangesQuery>) -> R<Json<sync::ChangesPage>> {
    tracing::debug!("sync pull (device {})", device(&headers));
    let (since, limit) = (q.since.unwrap_or(0), q.limit.unwrap_or(500));
    if since < 0 {
        return Err(err(StatusCode::BAD_REQUEST, "invalid", "since must be 0 or more"));
    }
    let page = st.db.call(move |c| Ok(sync::changes(c, since, limit))).await?;
    Ok(Json(page?))
}

// ---- E3 push -----------------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PushBody {
    device_id: String,
    changes: Vec<sync::PushChange>,
}

async fn push(State(st): State<SharedState>, headers: HeaderMap, body: Bytes) -> R<Json<serde_json::Value>> {
    let b: PushBody = serde_json::from_slice(&body).map_err(|e| err(StatusCode::BAD_REQUEST, "invalid", format!("bad request body: {e}")))?;
    if b.changes.len() > 500 {
        return Err(err(StatusCode::BAD_REQUEST, "invalid", "at most 500 changes per push"));
    }
    tracing::debug!("sync push of {} changes (device {})", b.changes.len(), device(&headers));
    let device_id = b.device_id.clone();
    let changes = b.changes;
    let (results, changes) = st
        .db
        .call(move |c| {
            let r = sync::push(c, &device_id, &changes);
            Ok((r, changes))
        })
        .await?;
    let results = results?;
    // A synced import pace takes effect at once (the other prefs are read from the database on use). A deleted
    // one falls back to the default the same way.
    for (ch, r) in changes.iter().zip(&results) {
        if r.status == "applied" && ch.entity == "setting" && ch.key == "prefs.import_pace" {
            let pace = super::settings::import_pace(&st).await;
            st.yt.set_pace(&pace);
        } else if r.status == "applied" && ch.entity == "missing_audio" {
            crate::services::missing::sync_cache(&ch.key, !ch.deleted);
        }
    }
    Ok(Json(json!({ "serverTimeMs": sync::now_ms(), "results": results })))
}

// ---- E4/E5 credentials -------------------------------------------------------------------------

async fn credentials_get(State(st): State<SharedState>) -> R<Json<credentials::Credentials>> {
    require_token(&st)?;
    Ok(Json(credentials::gather(&st).await?))
}

async fn credentials_put(State(st): State<SharedState>, body: Bytes) -> R<Json<credentials::StoreResult>> {
    require_token(&st)?;
    // Not echoed on failure: the body holds secrets.
    let c: credentials::Credentials =
        serde_json::from_slice(&body).map_err(|_| err(StatusCode::BAD_REQUEST, "invalid", "bad request body"))?;
    match credentials::store(&st, c).await? {
        Ok(r) => Ok(Json(r)),
        Err(credentials::Invalid(m)) => Err(err(StatusCode::BAD_REQUEST, "invalid", m)),
    }
}

// ---- E6 cache list -----------------------------------------------------------------------------

async fn cache_list(State(st): State<SharedState>) -> R<Json<serde_json::Value>> {
    let cache = st.audio_cache.clone();
    let files = tokio::task::spawn_blocking(move || cache.list_fresh()).await.map_err(anyhow::Error::from)?;
    Ok(Json(json!({
        "available": st.audio_cache.ffmpeg().is_some(),
        "hours": st.audio_cache.hours(),
        "uploads": uploads_blocked(&st).is_none(),
        "maxUploadBytes": MAX_UPLOAD_BYTES,
        "files": files,
    })))
}

// ---- E7 cache download -------------------------------------------------------------------------

async fn cache_get(State(st): State<SharedState>, Path(video_id): Path<String>, headers: HeaderMap) -> R<Response> {
    if !is_video_id(&video_id) {
        return Err(err(StatusCode::BAD_REQUEST, "invalid", "invalid video id"));
    }
    let Some(path) = st.audio_cache.fresh_file(&video_id) else {
        return Err(err(StatusCode::NOT_FOUND, "not_found", "no cached copy"));
    };
    let mut range = headers.get(header::RANGE).cloned();
    if let (Some(_), Some(if_range)) = (&range, headers.get(header::IF_RANGE)) {
        // A ranged request is only honoured if the file is still the one the client started with.
        let probe = serve(&path, None).await;
        let same = probe.as_ref().and_then(|r| r.headers().get(header::LAST_MODIFIED)) == Some(if_range);
        if !same {
            range = None;
        }
    }
    match serve(&path, range).await {
        Some(mut resp) => {
            resp.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("audio/mpeg"));
            Ok(resp)
        }
        None => Err(err(StatusCode::NOT_FOUND, "not_found", "no cached copy")),
    }
}

async fn serve(path: &std::path::Path, range: Option<HeaderValue>) -> Option<Response> {
    let mut req = Request::builder().uri("/");
    if let Some(r) = range {
        req = req.header(header::RANGE, r);
    }
    let resp = ServeFile::new(path).oneshot(req.body(Body::empty()).ok()?).await.ok()?;
    (resp.status() != StatusCode::NOT_FOUND).then(|| resp.map(Body::new))
}

// ---- E8 cache upload ---------------------------------------------------------------------------

/// base64url (RFC 4648 §5), padding optional.
fn b64url_decode(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0u32);
    for b in s.trim_end_matches('=').bytes() {
        let v = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'-' | b'+' => 62,
            b'_' | b'/' => 63,
            _ => return None,
        } as u32;
        acc = (acc << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Some(out)
}

fn track_header(headers: &HeaderMap, video_id: &str) -> R<Option<Track>> {
    let Some(v) = headers.get("x-ytp-track") else { return Ok(None) };
    let bad = || err(StatusCode::BAD_REQUEST, "invalid", "bad X-YTP-Track header");
    let raw = v.to_str().map_err(|_| bad())?;
    if raw.len() > MAX_TRACK_HEADER * 4 / 3 + 4 {
        return Err(bad());
    }
    let bytes = b64url_decode(raw).filter(|b| b.len() <= MAX_TRACK_HEADER).ok_or_else(bad)?;
    let t: Track = serde_json::from_slice(&bytes).map_err(|_| bad())?;
    if t.video_id != video_id || entities::check_track(&t).is_err() {
        return Err(bad());
    }
    Ok(Some(t))
}

async fn cache_put(State(st): State<SharedState>, Path(video_id): Path<String>, headers: HeaderMap, body: Body) -> R<Response> {
    require_token(&st)?;
    if !st.cfg.sync_uploads {
        return Err(err(StatusCode::PRECONDITION_FAILED, "uploads_disabled", "uploads are turned off on this server"));
    }
    // YouTube ids only: 11 characters, so the name built from it can't be anything else.
    if video_id.len() != 11 || !is_video_id(&video_id) {
        return Err(err(StatusCode::BAD_REQUEST, "invalid", "invalid video id"));
    }
    if st.audio_cache.ffmpeg().is_none() {
        return Err(err(StatusCode::PRECONDITION_FAILED, "no_ffmpeg", "the server has no ffmpeg"));
    }
    if !st.audio_cache.cache_enabled() {
        return Err(err(StatusCode::PRECONDITION_FAILED, "cache_off", "the server's audio cache is off"));
    }
    if st.audio_cache.has_fresh(&video_id) {
        return Ok(Json(json!({ "status": "exists" })).into_response());
    }
    let len: u64 = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse().ok())
        .ok_or_else(|| err(StatusCode::LENGTH_REQUIRED, "length_required", "Content-Length is required"))?;
    if len > MAX_UPLOAD_BYTES {
        return Err(err(StatusCode::PAYLOAD_TOO_LARGE, "too_large", "file is too large"));
    }
    let want_sha = headers
        .get("x-ytp-sha256")
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "invalid", "X-YTP-SHA256 is required"))?;
    let track = track_header(&headers, &video_id)?;
    let cache = st.audio_cache.clone();
    let used = tokio::task::spawn_blocking(move || cache.total_bytes()).await.map_err(anyhow::Error::from)?;
    if used.saturating_add(len) > st.cfg.sync_cache_max_bytes {
        return Err(err(StatusCode::INSUFFICIENT_STORAGE, "cache_full", "the server's audio cache is full"));
    }
    let busy = || ApiError { retry_after: Some(30), ..err(StatusCode::TOO_MANY_REQUESTS, "busy", "the server is busy with another upload") };
    let _slot = st.audio_cache.try_upload_slot().ok_or_else(busy)?;
    if !st.audio_cache.count_upload(MAX_UPLOADS_PER_DAY) {
        return Err(busy());
    }

    let rand: u32 = rand::random();
    let part: PathBuf = st.audio_cache.dir().join(format!(".upload-{video_id}-{rand:08x}.part"));
    let result = receive_and_ingest(&st, &video_id, &part, body, len, &want_sha, track).await;
    let _ = tokio::fs::remove_file(&part).await;
    let (name, bytes) = result?;
    Ok((StatusCode::CREATED, Json(json!({ "status": "stored", "name": name, "bytes": bytes }))).into_response())
}

async fn receive_and_ingest(
    st: &SharedState,
    video_id: &str,
    part: &std::path::Path,
    body: Body,
    len: u64,
    want_sha: &str,
    track: Option<Track>,
) -> R<(String, u64)> {
    let bad = |code: &'static str, m: &str| err(StatusCode::BAD_REQUEST, code, m);
    let mut f = tokio::fs::OpenOptions::new().write(true).create_new(true).open(part).await.map_err(anyhow::Error::from)?;
    let mut hasher = Sha256::new();
    let mut total: u64 = 0;
    let mut head: Vec<u8> = Vec::with_capacity(16);
    let mut stream = body.into_data_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|_| bad("invalid", "upload interrupted"))?;
        total += chunk.len() as u64;
        if total > len {
            return Err(bad("hash_mismatch", "body is longer than Content-Length"));
        }
        if head.len() < 12 {
            head.extend_from_slice(&chunk[..chunk.len().min(12 - head.len())]);
        }
        hasher.update(&chunk);
        f.write_all(&chunk).await.map_err(anyhow::Error::from)?;
    }
    f.flush().await.map_err(anyhow::Error::from)?;
    drop(f);
    if total != len || hex::encode(hasher.finalize()) != want_sha {
        return Err(bad("hash_mismatch", "size or SHA-256 does not match"));
    }
    if head.len() < 8 || &head[4..8] != b"ftyp" {
        return Err(bad("not_mp4", "not an MP4/M4A file"));
    }
    let mut meta = Meta::default();
    if let Some(t) = track {
        // The tags are right when the server has no row for the song yet.
        if st.db.get_track(video_id).await?.is_none() {
            st.db.upsert_tracks(vec![t.clone()]).await?;
        }
        meta = Meta { title: Some(t.title), artist: Some(t.artist), album: t.album, thumbnail: t.thumbnail };
    }
    match st.audio_cache.ingest_upload(video_id, part, meta).await {
        Ok((path, bytes)) => Ok((path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(), bytes)),
        Err(e) => {
            tracing::warn!("sync upload of {video_id}: transcode failed: {e:#}");
            Err(err(StatusCode::INTERNAL_SERVER_ERROR, "transcode_failed", "transcoding failed"))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64url_decodes_with_and_without_padding() {
        assert_eq!(b64url_decode("aGVsbG8").unwrap(), b"hello");
        assert_eq!(b64url_decode("aGVsbG8=").unwrap(), b"hello");
        assert_eq!(b64url_decode("-_8").unwrap(), vec![0xfb, 0xff]);
        assert!(b64url_decode("a b").is_none());
    }
}
