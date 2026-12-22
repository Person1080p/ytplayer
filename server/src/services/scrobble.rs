//! Multi-target scrobbling hub: Last.fm, ListenBrainz, Libre.fm, and Custom (ListenBrainz-compatible
//! servers like Maloja, Koito, multi-scrobbler). Handles now-playing, scrobble fan-out with retry
//! queue, love/unlove fan-out, and fetching loved/top/recent tracks + JSPF playlists.

use std::{
    collections::{BTreeMap, HashMap},
    time::Duration,
};

use anyhow::{bail, Context};
use md5::{Digest, Md5};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{
    db::Db,
    models::{now, ImportItem, Track},
    services::lastfm::first_artist,
    state::AppState,
};

pub const TARGETS_KEY: &str = "scrobble.targets";
pub const TARGET_IDS: &[&str] = &["lastfm", "listenbrainz", "librefm", "custom"];
const LB_BASE: &str = "https://api.listenbrainz.org";
const LIBREFM_API: &str = "https://libre.fm/2.0/";
const LIBREFM_KEY: &str = "ytpmusic000000000000000000000000";
const LIBREFM_SECRET: &str = "ytpmusicsecret000000000000000000";
const UA: &str = "ytp/0.1 (https://github.com/Person1080p/ytplayer)";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetFeatures {
    #[serde(default = "yes")]
    pub scrobble: bool,
    #[serde(default = "yes")]
    pub love: bool,
    #[serde(default)]
    pub loves_sync: bool,
    #[serde(default = "yes")]
    pub playlists: bool,
    #[serde(default)]
    pub recommendations: bool,
}

fn yes() -> bool {
    true
}

impl Default for TargetFeatures {
    fn default() -> Self {
        Self {
            scrobble: true,
            love: true,
            loves_sync: false,
            playlists: true,
            recommendations: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct TargetConfig {
    #[serde(default)]
    pub connected: bool,
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub token: Option<String>,
    #[serde(default)]
    pub session_key: Option<String>,
    #[serde(default)]
    pub endpoint: Option<String>,
    #[serde(default)]
    pub features: TargetFeatures,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetStatus {
    pub id: String,
    pub name: String,
    pub connected: bool,
    pub username: Option<String>,
    pub endpoint: Option<String>,
    pub features: TargetFeatures,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemotePlaylistInfo {
    pub source_id: String,
    pub title: String,
    pub subtitle: Option<String>,
    /// "smart" | "jspf"
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub track_count: Option<usize>,
}

#[derive(Debug, Clone)]
pub struct FetchedTrack {
    pub artist: String,
    pub title: String,
    pub album: Option<String>,
    pub duration: Option<u32>,
}

pub fn display_name(id: &str) -> &'static str {
    match id {
        "lastfm" => "Last.fm",
        "listenbrainz" => "ListenBrainz",
        "librefm" => "Libre.fm",
        "custom" => "Custom (ListenBrainz API)",
        _ => "Unknown",
    }
}

fn parse_bool_setting(v: &str) -> Option<bool> {
    match v {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

pub async fn load_configs(db: &Db) -> HashMap<String, TargetConfig> {
    db.call(|c| {
        let mut stmt = c.prepare(
            "SELECT key, value FROM settings
             WHERE key = ?1
                OR key IN ('prefs.scrobble', 'prefs.love_on_lastfm', 'prefs.lastfm_sync_mode')
                OR key LIKE 'scrobble.target.%'",
        )?;
        let rows = stmt.query_map([TARGETS_KEY], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        let mut kv: HashMap<String, String> = HashMap::new();
        for row in rows.flatten() {
            kv.insert(row.0, row.1);
        }

        let mut map: HashMap<String, TargetConfig> = kv
            .get(TARGETS_KEY)
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_default();

        // Overlay Last.fm synced feature toggles.
        let lfm_scrobble = kv.get("prefs.scrobble").and_then(|v| parse_bool_setting(v));
        let lfm_love = kv.get("prefs.love_on_lastfm").and_then(|v| parse_bool_setting(v));
        let lfm_sync = kv.get("prefs.lastfm_sync_mode").map(|v| v != "off");
        let lfm_playlists = kv.get("scrobble.target.lastfm.playlists").and_then(|v| parse_bool_setting(v));
        let lfm_recs = kv.get("scrobble.target.lastfm.recommendations").and_then(|v| parse_bool_setting(v));
        if map.contains_key("lastfm")
            || lfm_scrobble.is_some()
            || lfm_love.is_some()
            || lfm_sync.is_some()
            || lfm_playlists.is_some()
            || lfm_recs.is_some()
        {
            let entry = map.entry("lastfm".to_string()).or_insert_with(|| TargetConfig {
                features: TargetFeatures {
                    scrobble: true,
                    love: true,
                    loves_sync: false,
                    playlists: true,
                    recommendations: true,
                },
                ..Default::default()
            });
            if let Some(v) = lfm_scrobble {
                entry.features.scrobble = v;
            }
            if let Some(v) = lfm_love {
                entry.features.love = v;
            }
            if let Some(v) = lfm_sync {
                entry.features.loves_sync = v;
            }
            if let Some(v) = lfm_playlists {
                entry.features.playlists = v;
            }
            if let Some(v) = lfm_recs {
                entry.features.recommendations = v;
            }
        }

        // Overlay ListenBrainz, Libre.fm, and Custom synced feature toggles.
        for id in ["listenbrainz", "librefm", "custom"] {
            let enabled = kv.get(&format!("scrobble.target.{id}.enabled")).and_then(|v| parse_bool_setting(v));
            let love = kv.get(&format!("scrobble.target.{id}.love")).and_then(|v| parse_bool_setting(v));
            let sync_mode = kv.get(&format!("scrobble.target.{id}.sync_mode")).map(|v| v != "off");
            let playlists = kv.get(&format!("scrobble.target.{id}.playlists")).and_then(|v| parse_bool_setting(v));
            let recs = kv.get(&format!("scrobble.target.{id}.recommendations")).and_then(|v| parse_bool_setting(v));
            if map.contains_key(id)
                || enabled.is_some()
                || love.is_some()
                || sync_mode.is_some()
                || playlists.is_some()
                || recs.is_some()
            {
                let entry = map.entry(id.to_string()).or_default();
                if let Some(v) = enabled {
                    entry.features.scrobble = v;
                }
                if let Some(v) = love {
                    entry.features.love = v;
                }
                if let Some(v) = sync_mode {
                    entry.features.loves_sync = v;
                }
                if let Some(v) = playlists {
                    entry.features.playlists = v;
                }
                if let Some(v) = recs {
                    entry.features.recommendations = v;
                }
            }
        }

        Ok(map)
    })
    .await
    .unwrap_or_default()
}

pub async fn save_configs(db: &Db, map: &HashMap<String, TargetConfig>) -> anyhow::Result<()> {
    let raw = serde_json::to_string(map)?;
    let map = map.clone();
    db.call(move |c| {
        let tx = c.transaction()?;
        let upsert = |tx: &rusqlite::Transaction, k: &str, v: &str| -> rusqlite::Result<()> {
            tx.execute(
                "INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                params![k, v],
            )?;
            Ok(())
        };
        let resolve_sync_mode = |tx: &rusqlite::Transaction, key: &str, on: bool| -> rusqlite::Result<String> {
            if !on {
                return Ok("off".to_string());
            }
            let cur: Option<String> = tx
                .query_row("SELECT value FROM settings WHERE key=?1", [key], |r| r.get(0))
                .ok();
            match cur.as_deref() {
                Some(m @ ("pull" | "both")) => Ok(m.to_string()),
                _ => Ok("both".to_string()),
            }
        };

        upsert(&tx, TARGETS_KEY, &raw)?;
        for (id, cfg) in &map {
            let b = |v: bool| if v { "1" } else { "0" };
            match id.as_str() {
                "lastfm" => {
                    upsert(&tx, "prefs.scrobble", b(cfg.features.scrobble))?;
                    upsert(&tx, "prefs.love_on_lastfm", b(cfg.features.love))?;
                    let mode = resolve_sync_mode(&tx, "prefs.lastfm_sync_mode", cfg.features.loves_sync)?;
                    upsert(&tx, "prefs.lastfm_sync_mode", &mode)?;
                    upsert(&tx, "scrobble.target.lastfm.playlists", b(cfg.features.playlists))?;
                    upsert(&tx, "scrobble.target.lastfm.recommendations", b(cfg.features.recommendations))?;
                }
                "listenbrainz" | "librefm" | "custom" => {
                    upsert(&tx, &format!("scrobble.target.{id}.enabled"), b(cfg.features.scrobble))?;
                    upsert(&tx, &format!("scrobble.target.{id}.love"), b(cfg.features.love))?;
                    let mode_key = format!("scrobble.target.{id}.sync_mode");
                    let mode = resolve_sync_mode(&tx, &mode_key, cfg.features.loves_sync)?;
                    upsert(&tx, &mode_key, &mode)?;
                    upsert(&tx, &format!("scrobble.target.{id}.playlists"), b(cfg.features.playlists))?;
                    upsert(&tx, &format!("scrobble.target.{id}.recommendations"), b(cfg.features.recommendations))?;
                }
                _ => {}
            }
        }
        tx.commit()
    })
    .await
}

pub async fn target_statuses(st: &AppState) -> Vec<TargetStatus> {
    let cfgs = load_configs(&st.db).await;
    let lfm_session = st.lastfm.session().await;
    let lfm_scrobble = st.db.get_bool("prefs.scrobble", true).await;
    let lfm_love = st.db.get_bool("prefs.love_on_lastfm", true).await;
    let lfm_sync = crate::services::importers::lastfm_sync_mode(&st.db).await != "off";

    TARGET_IDS
        .iter()
        .map(|&id| {
            let c = cfgs.get(id).cloned().unwrap_or_default();
            if id == "lastfm" {
                let mut f = cfgs
                    .get("lastfm")
                    .map(|x| x.features.clone())
                    .unwrap_or(TargetFeatures {
                        scrobble: lfm_scrobble,
                        love: lfm_love,
                        loves_sync: lfm_sync,
                        playlists: true,
                        recommendations: true,
                    });
                if !cfgs.contains_key("lastfm") {
                    f.scrobble = lfm_scrobble;
                    f.love = lfm_love;
                    f.loves_sync = lfm_sync;
                }
                TargetStatus {
                    id: id.to_string(),
                    name: display_name(id).to_string(),
                    connected: lfm_session.is_some(),
                    username: lfm_session.as_ref().map(|(_, u)| u.clone()),
                    endpoint: None,
                    features: f,
                }
            } else {
                TargetStatus {
                    id: id.to_string(),
                    name: display_name(id).to_string(),
                    connected: c.connected,
                    username: c.username,
                    endpoint: c.endpoint,
                    features: c.features,
                }
            }
        })
        .collect()
}

pub async fn queued_count(db: &Db) -> i64 {
    db.call(|c| c.query_row("SELECT COUNT(*) FROM scrobble_queue", [], |r| r.get(0)))
        .await
        .unwrap_or(0)
}

// ---- Auth / validation helpers ---------------------------------------------------------

pub async fn validate_listenbrainz_token(http: &reqwest::Client, base: &str, token: &str) -> anyhow::Result<Option<String>> {
    let url = lb_url(base, "validate-token");
    let resp = http
        .get(&url)
        .header("authorization", format!("Token {token}"))
        .header("user-agent", UA)
        .timeout(Duration::from_secs(15))
        .send()
        .await?;
    if !resp.status().is_success() {
        bail!("token validation failed: HTTP {}", resp.status());
    }
    let v: Value = resp.json().await?;
    if v["valid"].as_bool() == Some(false) {
        bail!("invalid token");
    }
    Ok(v["user_name"].as_str().map(String::from))
}

pub async fn librefm_mobile_session(http: &reqwest::Client, username: &str, password: &str) -> anyhow::Result<(String, String)> {
    let pw_md5 = hex::encode(Md5::digest(password.as_bytes()));
    let auth_token = hex::encode(Md5::digest(format!("{}{}", username.to_lowercase(), pw_md5).as_bytes()));
    let v = librefm_call(
        http,
        "auth.getMobileSession",
        vec![("username", username.to_string()), ("authToken", auth_token)],
        true,
        None,
    )
    .await?;
    let sk = v["session"]["key"].as_str().context("Libre.fm returned no session key")?.to_string();
    let name = v["session"]["name"].as_str().unwrap_or(username).to_string();
    Ok((sk, name))
}

fn lb_url(base: &str, path: &str) -> String {
    let trimmed = base.trim_end_matches('/');
    if trimmed.ends_with("/1") {
        format!("{trimmed}/{path}")
    } else {
        format!("{trimmed}/1/{path}")
    }
}

async fn librefm_call(
    http: &reqwest::Client,
    method: &str,
    params_in: Vec<(&str, String)>,
    signed: bool,
    session_key: Option<&str>,
) -> anyhow::Result<Value> {
    let mut p: BTreeMap<String, String> = params_in.into_iter().map(|(k, v)| (k.to_string(), v)).collect();
    p.insert("method".into(), method.into());
    p.insert("api_key".into(), LIBREFM_KEY.into());
    if let Some(sk) = session_key {
        p.insert("sk".into(), sk.to_string());
    }
    if signed {
        let mut base = String::new();
        for (k, v) in &p {
            base.push_str(k);
            base.push_str(v);
        }
        base.push_str(LIBREFM_SECRET);
        p.insert("api_sig".into(), hex::encode(Md5::digest(base.as_bytes())));
    }
    p.insert("format".into(), "json".into());

    let req = if signed { http.post(LIBREFM_API).form(&p) } else { http.get(LIBREFM_API).query(&p) };
    let v: Value = req.header("user-agent", UA).timeout(Duration::from_secs(20)).send().await?.json().await?;
    if let Some(code) = v["error"].as_i64() {
        bail!("libre.fm {method} error {code}: {}", v["message"].as_str().unwrap_or_default());
    }
    Ok(v)
}

// ---- Fan-out: now_playing, scrobble, love, flush ---------------------------------------

pub async fn now_playing(st: &AppState, track: &Track) {
    let cfgs = load_configs(&st.db).await;
    let global_scrobble = st.db.get_bool("prefs.scrobble", true).await;
    if !global_scrobble {
        return;
    }

    // Last.fm
    let lfm_enabled = cfgs.get("lastfm").map(|c| c.features.scrobble).unwrap_or(true);
    if lfm_enabled && st.lastfm.session().await.is_some() {
        if let Err(e) = st.lastfm.now_playing(track).await {
            tracing::warn!("last.fm now playing: {e:#}");
        }
    }

    // ListenBrainz, Libre.fm, Custom
    for id in ["listenbrainz", "librefm", "custom"] {
        let Some(cfg) = cfgs.get(id) else { continue };
        if !cfg.connected || !cfg.features.scrobble {
            continue;
        }
        if let Err(e) = send_now_playing_target(st, id, cfg, track).await {
            tracing::warn!("{id} now playing: {e:#}");
        }
    }
}

async fn send_now_playing_target(st: &AppState, id: &str, cfg: &TargetConfig, track: &Track) -> anyhow::Result<()> {
    match id {
        "listenbrainz" | "custom" => {
            let base = if id == "listenbrainz" {
                LB_BASE
            } else {
                cfg.endpoint.as_deref().context("missing custom endpoint")?
            };
            let token = cfg.token.as_deref().context("missing token")?;
            let payload = lb_listen_payload("playing_now", track, None);
            let resp = st
                .http
                .post(lb_url(base, "submit-listens"))
                .header("authorization", format!("Token {token}"))
                .header("user-agent", UA)
                .json(&payload)
                .timeout(Duration::from_secs(15))
                .send()
                .await?;
            if !resp.status().is_success() {
                bail!("HTTP {}", resp.status());
            }
            Ok(())
        }
        "librefm" => {
            let sk = cfg.session_key.as_deref().context("missing libre.fm session key")?;
            let mut p = vec![("artist", first_artist(&track.artist)), ("track", track.title.clone())];
            if let Some(a) = &track.album {
                p.push(("album", a.clone()));
            }
            if let Some(d) = track.duration {
                p.push(("duration", d.to_string()));
            }
            librefm_call(&st.http, "track.updateNowPlaying", p, true, Some(sk)).await.map(|_| ())
        }
        _ => Ok(()),
    }
}

/// Scrobble `track` at `ts` to all connected targets with `features.scrobble == true`.
/// Failed target submissions are queued in `scrobble_queue`. Returns `(any_sent, lastfm_ok)`.
pub async fn scrobble(st: &AppState, track: &Track, ts: i64) -> (bool, Option<bool>) {
    let cfgs = load_configs(&st.db).await;
    let mut any_ok = false;
    let mut lastfm_ok: Option<bool> = None;

    // Last.fm
    let lfm_enabled = cfgs.get("lastfm").map(|c| c.features.scrobble).unwrap_or(true);
    if lfm_enabled && st.lastfm.session().await.is_some() {
        match st.lastfm.scrobble(track, ts).await {
            Ok(()) => {
                any_ok = true;
                lastfm_ok = Some(true);
                tracing::info!("scrobbled (lastfm) {} - {}", track.artist, track.title);
            }
            Err(e) => {
                lastfm_ok = Some(false);
                tracing::warn!("lastfm scrobble failed (queued): {e:#}");
                enqueue(&st.db, "lastfm", track, ts).await;
            }
        }
    }

    // ListenBrainz, Libre.fm, Custom
    for id in ["listenbrainz", "librefm", "custom"] {
        let Some(cfg) = cfgs.get(id) else { continue };
        if !cfg.connected || !cfg.features.scrobble {
            continue;
        }
        match send_scrobble_target(st, id, cfg, track, ts).await {
            Ok(()) => {
                any_ok = true;
                tracing::info!("scrobbled ({id}) {} - {}", track.artist, track.title);
            }
            Err(e) => {
                tracing::warn!("{id} scrobble failed (queued): {e:#}");
                enqueue(&st.db, id, track, ts).await;
            }
        }
    }

    (any_ok, lastfm_ok)
}

async fn send_scrobble_target(st: &AppState, id: &str, cfg: &TargetConfig, track: &Track, ts: i64) -> anyhow::Result<()> {
    match id {
        "lastfm" => st.lastfm.scrobble(track, ts).await,
        "listenbrainz" | "custom" => {
            let base = if id == "listenbrainz" {
                LB_BASE
            } else {
                cfg.endpoint.as_deref().context("missing custom endpoint")?
            };
            let token = cfg.token.as_deref().context("missing token")?;
            let payload = lb_listen_payload("single", track, Some(ts));
            let resp = st
                .http
                .post(lb_url(base, "submit-listens"))
                .header("authorization", format!("Token {token}"))
                .header("user-agent", UA)
                .json(&payload)
                .timeout(Duration::from_secs(15))
                .send()
                .await?;
            if !resp.status().is_success() {
                bail!("HTTP {}", resp.status());
            }
            Ok(())
        }
        "librefm" => {
            let sk = cfg.session_key.as_deref().context("missing libre.fm session key")?;
            let mut p = vec![
                ("artist", first_artist(&track.artist)),
                ("track", track.title.clone()),
                ("timestamp", ts.to_string()),
            ];
            if let Some(a) = &track.album {
                p.push(("album", a.clone()));
            }
            if let Some(d) = track.duration {
                p.push(("duration", d.to_string()));
            }
            librefm_call(&st.http, "track.scrobble", p, true, Some(sk)).await.map(|_| ())
        }
        _ => bail!("unknown scrobble target {id}"),
    }
}

fn lb_listen_payload(listen_type: &str, track: &Track, ts: Option<i64>) -> Value {
    let mut info = json!({ "media_player": "YTP Music" });
    if let Some(d) = track.duration {
        info["duration"] = json!(d);
    }
    let mut meta = json!({
        "artist_name": first_artist(&track.artist),
        "track_name": track.title,
        "additional_info": info,
    });
    if let Some(a) = &track.album {
        if !a.trim().is_empty() {
            meta["release_name"] = json!(a);
        }
    }
    let mut item = json!({ "track_metadata": meta });
    if let Some(t) = ts {
        item["listened_at"] = json!(t);
    }
    json!({
        "listen_type": listen_type,
        "payload": [item],
    })
}

async fn enqueue(db: &Db, target_id: &str, track: &Track, ts: i64) {
    let tid = target_id.to_string();
    let title = track.title.clone();
    let artist = track.artist.clone();
    let album = track.album.clone();
    let duration = track.duration;
    let next_try = now() + 300;
    let _ = db
        .call(move |c| {
            c.execute(
                "INSERT INTO scrobble_queue(target_id, title, artist, album, duration, timestamp, attempts, next_try_at)
                 VALUES(?1,?2,?3,?4,?5,?6,1,?7)",
                params![tid, title, artist, album, duration, ts, next_try],
            )
        })
        .await;
}

pub async fn flush_queue(st: &AppState) -> anyhow::Result<(usize, usize, i64)> {
    let cfgs = load_configs(&st.db).await;
    let rows: Vec<(i64, String, String, String, Option<String>, Option<u32>, i64, i64)> = st
        .db
        .call(|c| {
            let mut stmt = c.prepare(
                "SELECT id, target_id, title, artist, album, duration, timestamp, attempts
                 FROM scrobble_queue
                 WHERE attempts < 10
                 ORDER BY timestamp ASC
                 LIMIT 50",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?))
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()
        })
        .await?;

    let mut flushed = 0usize;
    let mut failed = 0usize;
    for (id, target_id, title, artist, album, duration, ts, attempts) in rows {
        let track = Track {
            video_id: String::new(),
            title,
            artist,
            album,
            duration,
            thumbnail: None,
        };
        let res = if target_id == "lastfm" {
            if st.lastfm.session().await.is_none() {
                continue;
            }
            st.lastfm.scrobble(&track, ts).await
        } else {
            let Some(cfg) = cfgs.get(&target_id) else { continue };
            if !cfg.connected {
                continue;
            }
            send_scrobble_target(st, &target_id, cfg, &track, ts).await
        };
        match res {
            Ok(()) => {
                flushed += 1;
                let _ = st.db.call(move |c| c.execute("DELETE FROM scrobble_queue WHERE id=?1", [id])).await;
            }
            Err(_) => {
                failed += 1;
                let next_attempts = attempts + 1;
                let backoff = 300i64 * (1i64 << (next_attempts.min(6) as u32));
                let next_try = now() + backoff;
                let _ = st
                    .db
                    .call(move |c| {
                        c.execute(
                            "UPDATE scrobble_queue SET attempts=?1, next_try_at=?2 WHERE id=?3",
                            params![next_attempts, next_try, id],
                        )
                    })
                    .await;
            }
        }
    }
    let remaining = queued_count(&st.db).await;
    Ok((flushed, failed, remaining))
}

/// Fan out love/unlove to all connected targets with `features.love == true`.
/// Returns `Option<bool>` for Last.fm love status (for `LikedState`).
pub async fn love(st: &AppState, artist: &str, title: &str, loved: bool) -> Option<bool> {
    let cfgs = load_configs(&st.db).await;
    let mut lastfm_result: Option<bool> = None;

    // Last.fm
    let lfm_love_enabled = cfgs
        .get("lastfm")
        .map(|c| c.features.love)
        .unwrap_or(st.db.get_bool("prefs.love_on_lastfm", true).await);
    if lfm_love_enabled && st.lastfm.session().await.is_some() {
        let a = first_artist(artist);
        let r = if loved {
            st.lastfm.love_by_name(&a, title).await
        } else {
            st.lastfm.unlove_by_name(&a, title).await
        };
        match r {
            Ok(()) => lastfm_result = Some(loved),
            Err(e) => tracing::warn!("Last.fm love/unlove failed: {e:#}"),
        }
    }

    // Libre.fm
    if let Some(cfg) = cfgs.get("librefm") {
        if cfg.connected && cfg.features.love {
            if let Some(sk) = cfg.session_key.as_deref() {
                let method = if loved { "track.love" } else { "track.unlove" };
                if let Err(e) = librefm_call(
                    &st.http,
                    method,
                    vec![("artist", first_artist(artist)), ("track", title.to_string())],
                    true,
                    Some(sk),
                )
                .await
                {
                    tracing::warn!("Libre.fm love/unlove failed: {e:#}");
                }
            }
        }
    }

    // ListenBrainz & Custom
    let lb_targets: Vec<(&str, &TargetConfig)> = ["listenbrainz", "custom"]
        .into_iter()
        .filter_map(|id| {
            let c = cfgs.get(id)?;
            (c.connected && c.features.love && c.token.is_some()).then_some((id, c))
        })
        .collect();
    if !lb_targets.is_empty() {
        if let Some(mbid) = resolve_recording_mbid(&st.http, &first_artist(artist), title).await {
            for (id, cfg) in lb_targets {
                let base = if id == "listenbrainz" {
                    LB_BASE
                } else {
                    match cfg.endpoint.as_deref() {
                        Some(u) => u,
                        None => continue,
                    }
                };
                let Some(token) = cfg.token.as_deref() else { continue };
                let body = json!({
                    "recording_mbid": mbid,
                    "score": if loved { 1 } else { 0 },
                });
                if let Err(e) = st
                    .http
                    .post(lb_url(base, "feedback/recording-feedback"))
                    .header("authorization", format!("Token {token}"))
                    .header("user-agent", UA)
                    .json(&body)
                    .timeout(Duration::from_secs(10))
                    .send()
                    .await
                {
                    tracing::warn!("{id} feedback failed: {e:#}");
                }
            }
        }
    }

    lastfm_result
}

async fn resolve_recording_mbid(http: &reqwest::Client, artist: &str, title: &str) -> Option<String> {
    let q = format!("recording:\"{}\" AND artist:\"{}\"", title.replace('"', ""), artist.replace('"', ""));
    let resp = http
        .get("https://musicbrainz.org/ws/2/recording/")
        .header("user-agent", UA)
        .query(&[("query", q.as_str()), ("fmt", "json"), ("limit", "1")])
        .timeout(Duration::from_secs(6))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let v: Value = resp.json().await.ok()?;
    v["recordings"][0]["id"].as_str().map(String::from)
}

// ---- Track & Playlist Fetchers ---------------------------------------------------------

pub async fn fetch_tracks(st: &AppState, target_id: &str, source_id: &str) -> anyhow::Result<Vec<FetchedTrack>> {
    let cfgs = load_configs(&st.db).await;
    match target_id {
        "lastfm" => {
            if st.lastfm.session().await.is_none() {
                bail!("Last.fm is not connected");
            }
            match source_id {
                "loved" | "smart:loved" => Ok(st
                    .lastfm
                    .loved_tracks()
                    .await?
                    .into_iter()
                    .map(|(artist, title)| FetchedTrack { artist, title, album: None, duration: None })
                    .collect()),
                "top" | "smart:top_month" => Ok(st
                    .lastfm
                    .top_tracks_period("1month", 100)
                    .await?
                    .into_iter()
                    .map(|s| FetchedTrack { artist: s.artist, title: s.title, album: None, duration: None })
                    .collect()),
                "smart:top_all" => Ok(st
                    .lastfm
                    .top_tracks_period("overall", 100)
                    .await?
                    .into_iter()
                    .map(|s| FetchedTrack { artist: s.artist, title: s.title, album: None, duration: None })
                    .collect()),
                "recent" | "smart:recent" => Ok(st
                    .lastfm
                    .recent_tracks(100)
                    .await?
                    .into_iter()
                    .map(|(artist, title, album)| FetchedTrack { artist, title, album, duration: None })
                    .collect()),
                other => bail!("unsupported Last.fm source {other}"),
            }
        }
        "librefm" => {
            let cfg = cfgs.get("librefm").filter(|c| c.connected).context("Libre.fm is not connected")?;
            let user = cfg.username.as_deref().context("Libre.fm username missing")?;
            match source_id {
                "loved" | "smart:loved" => {
                    let v = librefm_call(
                        &st.http,
                        "user.getLovedTracks",
                        vec![("user", user.to_string()), ("limit", "200".into())],
                        false,
                        None,
                    )
                    .await?;
                    Ok(parse_audioscrobbler_tracks(&v["lovedtracks"]["track"]))
                }
                "top" | "smart:top_month" => {
                    let v = librefm_call(
                        &st.http,
                        "user.getTopTracks",
                        vec![("user", user.to_string()), ("period", "1month".into()), ("limit", "100".into())],
                        false,
                        None,
                    )
                    .await?;
                    Ok(parse_audioscrobbler_tracks(&v["toptracks"]["track"]))
                }
                "smart:top_all" => {
                    let v = librefm_call(
                        &st.http,
                        "user.getTopTracks",
                        vec![("user", user.to_string()), ("period", "overall".into()), ("limit", "100".into())],
                        false,
                        None,
                    )
                    .await?;
                    Ok(parse_audioscrobbler_tracks(&v["toptracks"]["track"]))
                }
                "recent" | "smart:recent" => {
                    let v = librefm_call(
                        &st.http,
                        "user.getRecentTracks",
                        vec![("user", user.to_string()), ("limit", "100".into())],
                        false,
                        None,
                    )
                    .await?;
                    Ok(parse_audioscrobbler_tracks(&v["recenttracks"]["track"]))
                }
                other => bail!("unsupported Libre.fm source {other}"),
            }
        }
        "listenbrainz" | "custom" => {
            let cfg = cfgs.get(target_id).filter(|c| c.connected).with_context(|| format!("{target_id} is not connected"))?;
            let base = if target_id == "listenbrainz" {
                LB_BASE
            } else {
                cfg.endpoint.as_deref().context("custom endpoint missing")?
            };
            let token = cfg.token.as_deref();
            if let Some(mbid) = source_id.strip_prefix("jspf:") {
                return fetch_lb_playlist(&st.http, base, token, mbid).await.map(|(_, _, tracks)| tracks);
            }
            let user = cfg.username.as_deref().context("username required for this target")?;
            match source_id {
                "loved" | "smart:loved" => fetch_lb_loved(&st.http, base, token, user).await,
                "top" | "smart:top_month" => fetch_lb_top(&st.http, base, token, user, "month").await,
                "smart:top_all" => fetch_lb_top(&st.http, base, token, user, "all_time").await,
                "recent" | "smart:recent" => fetch_lb_recent(&st.http, base, token, user).await,
                other => bail!("unsupported source {other}"),
            }
        }
        other => bail!("unknown target {other}"),
    }
}

fn parse_audioscrobbler_tracks(v: &Value) -> Vec<FetchedTrack> {
    v.as_array()
        .into_iter()
        .flatten()
        .filter_map(|t| {
            let artist = t["artist"]["name"].as_str().or_else(|| t["artist"]["#text"].as_str())?.to_string();
            let title = t["name"].as_str()?.to_string();
            let album = t["album"]["#text"].as_str().filter(|s| !s.is_empty()).map(String::from);
            Some(FetchedTrack { artist, title, album, duration: None })
        })
        .collect()
}

fn lb_get(http: &reqwest::Client, url: &str, token: Option<&str>) -> reqwest::RequestBuilder {
    let mut req = http.get(url).header("user-agent", UA).timeout(Duration::from_secs(20));
    if let Some(t) = token {
        req = req.header("authorization", format!("Token {t}"));
    }
    req
}

async fn fetch_lb_loved(http: &reqwest::Client, base: &str, token: Option<&str>, user: &str) -> anyhow::Result<Vec<FetchedTrack>> {
    let mut out = Vec::new();
    let mut offset = 0usize;
    loop {
        let url = format!(
            "{}?score=1&metadata=true&count=100&offset={offset}",
            lb_url(base, &format!("feedback/user/{}/get-feedback", urlencoding::encode(user)))
        );
        let resp = lb_get(http, &url, token).send().await?;
        if !resp.status().is_success() {
            bail!("HTTP {}", resp.status());
        }
        let v: Value = resp.json().await?;
        let arr = v["feedback"].as_array().cloned().unwrap_or_default();
        if arr.is_empty() {
            break;
        }
        for item in &arr {
            let meta = &item["track_metadata"];
            let artist = meta["artist_name"].as_str().unwrap_or_default().trim();
            let title = meta["track_name"].as_str().unwrap_or_default().trim();
            if !artist.is_empty() && !title.is_empty() {
                out.push(FetchedTrack {
                    artist: artist.to_string(),
                    title: title.to_string(),
                    album: meta["release_name"].as_str().filter(|s| !s.is_empty()).map(String::from),
                    duration: None,
                });
            }
        }
        offset += arr.len();
        if arr.len() < 100 || offset >= 1000 {
            break;
        }
    }
    Ok(out)
}

async fn fetch_lb_top(
    http: &reqwest::Client,
    base: &str,
    token: Option<&str>,
    user: &str,
    range: &str,
) -> anyhow::Result<Vec<FetchedTrack>> {
    let url = format!(
        "{}?range={range}&count=100",
        lb_url(base, &format!("stats/user/{}/recordings", urlencoding::encode(user)))
    );
    let resp = lb_get(http, &url, token).send().await?;
    if !resp.status().is_success() {
        bail!("HTTP {}", resp.status());
    }
    let v: Value = resp.json().await?;
    let mut out = Vec::new();
    for r in v["payload"]["recordings"].as_array().into_iter().flatten() {
        let artist = r["artist_name"].as_str().unwrap_or_default().trim();
        let title = r["track_name"].as_str().unwrap_or_default().trim();
        if !artist.is_empty() && !title.is_empty() {
            out.push(FetchedTrack {
                artist: artist.to_string(),
                title: title.to_string(),
                album: r["release_name"].as_str().filter(|s| !s.is_empty()).map(String::from),
                duration: None,
            });
        }
    }
    Ok(out)
}

async fn fetch_lb_recent(http: &reqwest::Client, base: &str, token: Option<&str>, user: &str) -> anyhow::Result<Vec<FetchedTrack>> {
    let url = format!(
        "{}?count=100",
        lb_url(base, &format!("user/{}/listens", urlencoding::encode(user)))
    );
    let resp = lb_get(http, &url, token).send().await?;
    if !resp.status().is_success() {
        bail!("HTTP {}", resp.status());
    }
    let v: Value = resp.json().await?;
    let mut out = Vec::new();
    for l in v["payload"]["listens"].as_array().into_iter().flatten() {
        let meta = &l["track_metadata"];
        let artist = meta["artist_name"].as_str().unwrap_or_default().trim();
        let title = meta["track_name"].as_str().unwrap_or_default().trim();
        if !artist.is_empty() && !title.is_empty() {
            out.push(FetchedTrack {
                artist: artist.to_string(),
                title: title.to_string(),
                album: meta["release_name"].as_str().filter(|s| !s.is_empty()).map(String::from),
                duration: meta["additional_info"]["duration"].as_u64().map(|d| d as u32),
            });
        }
    }
    Ok(out)
}

pub async fn fetch_lb_playlist(
    http: &reqwest::Client,
    base: &str,
    token: Option<&str>,
    mbid: &str,
) -> anyhow::Result<(String, Option<String>, Vec<FetchedTrack>)> {
    let url = lb_url(base, &format!("playlist/{}", urlencoding::encode(mbid)));
    let resp = lb_get(http, &url, token).send().await?;
    if !resp.status().is_success() {
        bail!("ListenBrainz playlist HTTP {}", resp.status());
    }
    let v: Value = resp.json().await?;
    let pl = &v["playlist"];
    let title = pl["title"].as_str().unwrap_or("ListenBrainz Playlist").to_string();
    let subtitle = pl["creator"]
        .as_str()
        .map(|c| format!("by {c}"))
        .or_else(|| pl["annotation"].as_str().filter(|s| !s.is_empty()).map(String::from));
    let mut tracks = Vec::new();
    for t in pl["track"].as_array().into_iter().flatten() {
        let artist = t["creator"].as_str().unwrap_or_default().trim();
        let name = t["title"].as_str().unwrap_or_default().trim();
        if !name.is_empty() {
            tracks.push(FetchedTrack {
                artist: artist.to_string(),
                title: name.to_string(),
                album: t["album"].as_str().filter(|s| !s.is_empty()).map(String::from),
                duration: t["duration"].as_u64().map(|ms| (ms / 1000) as u32),
            });
        }
    }
    Ok((title, subtitle, tracks))
}

pub async fn browse_playlists(st: &AppState, target_id: &str) -> anyhow::Result<Vec<RemotePlaylistInfo>> {
    let statuses = target_statuses(st).await;
    let status = statuses.iter().find(|s| s.id == target_id).context("unknown target")?;
    if !status.connected {
        bail!("{} is not connected", status.name);
    }

    let mut out = vec![
        RemotePlaylistInfo {
            source_id: "smart:loved".into(),
            title: "Loved Tracks".into(),
            subtitle: Some(format!("{} loved tracks", status.name)),
            kind: "smart".into(),
            track_count: None,
        },
        RemotePlaylistInfo {
            source_id: "smart:top_month".into(),
            title: "Top Tracks (This Month)".into(),
            subtitle: Some(format!("{} top tracks · 30 days", status.name)),
            kind: "smart".into(),
            track_count: None,
        },
        RemotePlaylistInfo {
            source_id: "smart:top_all".into(),
            title: "Top Tracks (All Time)".into(),
            subtitle: Some(format!("{} top tracks · all time", status.name)),
            kind: "smart".into(),
            track_count: None,
        },
        RemotePlaylistInfo {
            source_id: "smart:recent".into(),
            title: "Recent Listens".into(),
            subtitle: Some(format!("{} recent listens", status.name)),
            kind: "smart".into(),
            track_count: None,
        },
    ];

    if matches!(target_id, "listenbrainz" | "custom") {
        let cfgs = load_configs(&st.db).await;
        if let Some(cfg) = cfgs.get(target_id) {
            let base = if target_id == "listenbrainz" {
                Some(LB_BASE)
            } else {
                cfg.endpoint.as_deref()
            };
            if let (Some(base), Some(user)) = (base, cfg.username.as_deref()) {
                let token = cfg.token.as_deref();
                for (path, label) in [
                    (format!("user/{}/playlists/createdfor", urlencoding::encode(user)), "Created for you"),
                    (format!("user/{}/playlists", urlencoding::encode(user)), "User playlist"),
                ] {
                    if let Ok(resp) = lb_get(&st.http, &lb_url(base, &path), token).send().await {
                        if resp.status().is_success() {
                            if let Ok(v) = resp.json::<Value>().await {
                                for entry in v["playlists"].as_array().into_iter().flatten() {
                                    let pl = &entry["playlist"];
                                    let Some(ident) = pl["identifier"].as_str() else { continue };
                                    let mbid = ident.trim_end_matches('/').rsplit('/').next().unwrap_or(ident);
                                    if mbid.is_empty() {
                                        continue;
                                    }
                                    let title = pl["title"].as_str().unwrap_or("Playlist").to_string();
                                    let creator = pl["creator"].as_str().unwrap_or(label);
                                    out.push(RemotePlaylistInfo {
                                        source_id: format!("jspf:{mbid}"),
                                        title,
                                        subtitle: Some(creator.to_string()),
                                        kind: "jspf".into(),
                                        track_count: pl["track"].as_array().map(|a| a.len()),
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    Ok(out)
}

pub fn to_import_items(tracks: Vec<FetchedTrack>) -> Vec<ImportItem> {
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for t in tracks {
        let pid = format!("{}|{}", t.artist.to_lowercase(), t.title.to_lowercase());
        if !seen.insert(pid.clone()) {
            continue;
        }
        out.push(ImportItem {
            provider_id: pid,
            title: t.title,
            artist: t.artist,
            album: t.album,
            duration: t.duration,
            video_id: None,
        });
    }
    out
}

/// Convert fetched tracks to playable `Track` entries (using remembered YouTube matches when known,
/// or deferred `song_...` IDs that resolve seamlessly on first play).
pub async fn materialize_tracks(st: &AppState, fetched: Vec<FetchedTrack>) -> anyhow::Result<Vec<Track>> {
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::with_capacity(fetched.len());
    for f in fetched {
        let key = format!("{}|{}", f.artist.to_lowercase(), f.title.to_lowercase());
        if !seen.insert(key) {
            continue;
        }
        let remembered = crate::services::resolver::remembered(&st.db, &f.artist, &f.title)
            .await
            .ok()
            .flatten()
            .flatten();
        if let Some(vid) = remembered {
            if let Ok(Some(t)) = st.db.get_track(&vid).await {
                out.push(t);
                continue;
            }
        }
        let id = crate::services::resolver::song_id(&f.artist, &f.title);
        out.push(Track {
            video_id: id,
            title: f.title,
            artist: f.artist,
            album: f.album,
            duration: f.duration,
            thumbnail: None,
        });
    }
    st.db.upsert_tracks(out.clone()).await?;
    Ok(out)
}
