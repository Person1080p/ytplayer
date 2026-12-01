//! Sharing the server's Plex, Last.fm and Jellyfin sign-ins with the phone (SYNC.md §6).
//! Values are secrets: nothing in here logs them.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::state::AppState;

#[derive(Serialize, Deserialize, Debug, Default, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Plex {
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub token: Option<String>,
    #[serde(default)]
    pub account_token: Option<String>,
}

#[derive(Serialize, Deserialize, Debug, Default, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Lastfm {
    #[serde(default)]
    pub api_key: Option<String>,
    #[serde(default)]
    pub api_secret: Option<String>,
    #[serde(default)]
    pub keys_from_env: bool,
    #[serde(default)]
    pub session_key: Option<String>,
    #[serde(default)]
    pub username: Option<String>,
}

#[derive(Serialize, Deserialize, Debug, Default, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Jellyfin {
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub token: Option<String>,
    #[serde(default)]
    pub user_id: Option<String>,
    #[serde(default)]
    pub user: Option<String>,
    #[serde(default)]
    pub server_name: Option<String>,
    #[serde(default)]
    pub device_id: Option<String>,
}

/// Body of GET (and PUT) `/api/sync/credentials`. A service is None when not connected.
#[derive(Serialize, Deserialize, Debug, Default, PartialEq, Clone)]
pub struct Credentials {
    #[serde(default)]
    pub plex: Option<Plex>,
    #[serde(default)]
    pub lastfm: Option<Lastfm>,
    #[serde(default)]
    pub jellyfin: Option<Jellyfin>,
}

/// Answer of PUT: per service "stored", "exists", "key_mismatch" or null (not sent).
#[derive(Serialize, Debug, Default, PartialEq)]
pub struct StoreResult {
    pub plex: Option<&'static str>,
    pub lastfm: Option<&'static str>,
    pub jellyfin: Option<&'static str>,
}

async fn settings(st: &AppState, keys: &[&str]) -> anyhow::Result<HashMap<String, String>> {
    let keys: Vec<String> = keys.iter().map(|k| k.to_string()).collect();
    st.db
        .call(move |c| {
            let mut out = HashMap::new();
            let mut stmt = c.prepare("SELECT value FROM settings WHERE key=?1")?;
            for k in keys {
                if let Some(v) = stmt.query_row([&k], |r| r.get::<_, String>(0)).ok().filter(|v: &String| !v.is_empty()) {
                    out.insert(k, v);
                }
            }
            Ok(out)
        })
        .await
}

fn plex_connected(p: &Plex) -> bool {
    (p.url.is_some() && p.token.is_some()) || p.account_token.is_some()
}

fn jellyfin_connected(j: &Jellyfin) -> bool {
    j.url.is_some() && j.token.is_some()
}

fn keys_from_env(st: &AppState) -> bool {
    st.cfg.lastfm_api_key.is_some() && st.cfg.lastfm_api_secret.is_some()
}

pub async fn gather(st: &AppState) -> anyhow::Result<Credentials> {
    let s = settings(
        st,
        &[
            "plex.url",
            "plex.token",
            "plex.account_token",
            "lastfm.session_key",
            "lastfm.username",
            "jellyfin.url",
            "jellyfin.token",
            "jellyfin.user_id",
            "jellyfin.user",
            "jellyfin.server_name",
            "jellyfin.device_id",
        ],
    )
    .await?;
    let get = |k: &str| s.get(k).cloned();
    let plex = Plex { url: get("plex.url"), token: get("plex.token"), account_token: get("plex.account_token") };
    let jf = Jellyfin {
        url: get("jellyfin.url"),
        token: get("jellyfin.token"),
        user_id: get("jellyfin.user_id"),
        user: get("jellyfin.user"),
        server_name: get("jellyfin.server_name"),
        device_id: get("jellyfin.device_id"),
    };
    let keys = st.lastfm.keys().await;
    let session_key = get("lastfm.session_key");
    let lastfm = (keys.is_some() || session_key.is_some()).then(|| Lastfm {
        api_key: keys.as_ref().map(|k| k.0.clone()),
        api_secret: keys.as_ref().map(|k| k.1.clone()),
        keys_from_env: keys_from_env(st),
        username: session_key.as_ref().and_then(|_| get("lastfm.username")),
        session_key,
    });
    Ok(Credentials { plex: plex_connected(&plex).then_some(plex), lastfm, jellyfin: jellyfin_connected(&jf).then_some(jf) })
}

/// Why a PUT body was refused (the whole request: nothing is stored).
#[derive(Debug, PartialEq)]
pub struct Invalid(pub String);

fn token_ok(t: &Option<String>) -> bool {
    t.as_deref().is_none_or(|t| (1..=512).contains(&t.len()))
}

fn url_ok(u: &Option<String>) -> bool {
    u.as_deref().is_none_or(|u| u.len() <= 512 && (u.starts_with("http://") || u.starts_with("https://")))
}

fn short_ok(t: &Option<String>) -> bool {
    t.as_deref().is_none_or(|t| t.len() <= 256)
}

fn validate(c: &Credentials, env_keys: bool) -> Result<(), Invalid> {
    let bad = |m: &str| Err(Invalid(m.to_string()));
    if let Some(p) = &c.plex {
        if !url_ok(&p.url) || !token_ok(&p.token) || !token_ok(&p.account_token) {
            return bad("invalid plex block");
        }
        if !plex_connected(p) {
            return bad("plex needs url and token, or accountToken");
        }
    }
    if let Some(j) = &c.jellyfin {
        if !url_ok(&j.url) || !token_ok(&j.token) || ![&j.user_id, &j.user, &j.server_name, &j.device_id].into_iter().all(short_ok) {
            return bad("invalid jellyfin block");
        }
        if !jellyfin_connected(j) {
            return bad("jellyfin needs url and token");
        }
    }
    if let Some(l) = &c.lastfm {
        if !token_ok(&l.session_key) || !token_ok(&l.api_key) || !token_ok(&l.api_secret) || !short_ok(&l.username) {
            return bad("invalid lastfm block");
        }
        if l.session_key.is_none() {
            return bad("lastfm needs a sessionKey");
        }
        if !env_keys && (l.api_key.is_none() || l.api_secret.is_none()) {
            return bad("lastfm needs apiKey and apiSecret");
        }
    }
    Ok(())
}

/// Seed the server with sign-ins it doesn't have (never replaces one it has).
pub async fn store(st: &AppState, c: Credentials) -> anyhow::Result<Result<StoreResult, Invalid>> {
    if let Err(e) = validate(&c, keys_from_env(st)) {
        return Ok(Err(e));
    }
    let have = gather(st).await?;
    let has_session = settings(st, &["lastfm.session_key"]).await?.contains_key("lastfm.session_key");
    let mut res = StoreResult::default();
    let mut sets: Vec<(&'static str, String)> = Vec::new();
    let mut clear_plex = false;

    if let Some(p) = &c.plex {
        if have.plex.is_some() {
            res.plex = Some("exists");
        } else {
            for (k, v) in [("plex.url", &p.url), ("plex.token", &p.token), ("plex.account_token", &p.account_token)] {
                if let Some(v) = v {
                    sets.push((k, v.clone()));
                }
            }
            clear_plex = true;
            res.plex = Some("stored");
        }
    }
    if let Some(l) = &c.lastfm {
        if has_session {
            res.lastfm = Some("exists");
        } else if keys_from_env(st) && l.api_key != st.cfg.lastfm_api_key {
            res.lastfm = Some("key_mismatch");
        } else {
            if let Some(v) = &l.session_key {
                sets.push(("lastfm.session_key", v.clone()));
            }
            sets.push(("lastfm.username", l.username.clone().unwrap_or_default()));
            if !keys_from_env(st) {
                for (k, v) in [("lastfm.api_key", &l.api_key), ("lastfm.api_secret", &l.api_secret)] {
                    if let Some(v) = v {
                        sets.push((k, v.clone()));
                    }
                }
            }
            res.lastfm = Some("stored");
        }
    }
    if let Some(j) = &c.jellyfin {
        if have.jellyfin.is_some() {
            res.jellyfin = Some("exists");
        } else {
            for (k, v) in [
                ("jellyfin.url", &j.url),
                ("jellyfin.token", &j.token),
                ("jellyfin.user_id", &j.user_id),
                ("jellyfin.user", &j.user),
                ("jellyfin.server_name", &j.server_name),
                ("jellyfin.device_id", &j.device_id),
            ] {
                if let Some(v) = v {
                    sets.push((k, v.clone()));
                }
            }
            res.jellyfin = Some("stored");
        }
    }
    if !sets.is_empty() {
        st.db
            .call(move |conn| {
                let tx = conn.transaction()?;
                for (k, v) in &sets {
                    tx.execute("INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", rusqlite::params![k, v])?;
                }
                if clear_plex {
                    tx.execute("DELETE FROM plex_matches", [])?;
                }
                tx.commit()
            })
            .await?;
    }
    Ok(Ok(res))
}
