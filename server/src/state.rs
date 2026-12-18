use std::{collections::HashMap, sync::Arc};

use serde::Serialize;
use tokio::sync::{broadcast, Mutex};

use crate::{
    config::Config,
    db::Db,
    routes::{connect::ConnectHub, social::SocialHub},
    services::{
        audiocache::AudioCache,
        jellyfin::Jellyfin,
        lastfm::LastFm,
        playback::PlaySession,
        plex::Plex,
        queue::Queue,
        tailscale::TailscaleInfo,
        ytdlp::YtDlp,
        ytmusic::YtMusic,
    },
};

/// Pushed to clients over Server-Sent Events so every device stays in sync.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum ServerEvent {
    Queue { queue: Queue },
    Import { job_id: i64 },
    Scrobbled { video_id: String },
    Profile { active: String },
    /// A song has no audio anywhere (`missing`), or has again.
    #[serde(rename_all = "camelCase")]
    Missing { video_id: String, missing: bool },
    /// Device `device_id` started playing: the others stop, so one device plays the shared queue.
    #[serde(rename_all = "camelCase")]
    Player { device_id: String },
}

pub struct AppState {
    pub cfg: Config,
    pub db: Db,
    pub http: reqwest::Client,
    pub yt: YtMusic,
    pub ytdlp: YtDlp,
    /// Short-lived MP3 copies of YouTube tracks (the "cache" audio source).
    pub audio_cache: Arc<AudioCache>,
    pub plex: Plex,
    pub jellyfin: Jellyfin,
    pub lastfm: LastFm,
    pub queue: Mutex<Queue>,
    pub sessions: Mutex<HashMap<String, PlaySession>>,
    /// The device that last started playing (`/player/claim`). Returned with playback reports, for
    /// a device that missed the event (iOS drops the event stream in the background).
    pub player: std::sync::Mutex<Option<String>>,
    pub events: broadcast::Sender<ServerEvent>,
    pub tailscale: Arc<Mutex<TailscaleInfo>>,
    pub connect: ConnectHub,
    pub social: SocialHub,
}

pub type SharedState = Arc<AppState>;

impl AppState {
    pub fn emit(&self, ev: ServerEvent) {
        let _ = self.events.send(ev);
    }
}
