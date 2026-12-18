use std::{
    collections::{HashMap, VecDeque},
    convert::Infallible,
    time::Duration,
};

use axum::{
    extract::{Query, State},
    response::sse::{Event, KeepAlive, Sse},
    Json,
};
use futures::Stream;
use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, Mutex};
use tokio_stream::{wrappers::BroadcastStream, StreamExt};

use crate::{
    error::{ApiResult, AppError},
    models::{now, Track},
    state::SharedState,
};

/// Devices not heard from within this window are treated as offline.
const DEVICE_TTL_SECS: i64 = 45;
/// Queued commands older than this are dropped from the polling buffer.
const COMMAND_TTL_SECS: i64 = 30;
const MAX_PENDING_COMMANDS: usize = 16;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteDeviceState {
    pub device_id: String,
    pub name: String,
    #[serde(default = "default_platform")]
    pub platform: String,
    #[serde(default)]
    pub is_playing: bool,
    #[serde(default)]
    pub track: Option<Track>,
    #[serde(default)]
    pub position: f64,
    #[serde(default)]
    pub duration: f64,
    #[serde(default)]
    pub queue_count: usize,
    #[serde(default)]
    pub updated_at: i64,
    #[serde(default)]
    pub is_active: bool,
}

fn default_platform() -> String {
    "web".into()
}

#[derive(Debug, Clone)]
struct StoredDevice {
    state: RemoteDeviceState,
    queue: Vec<Track>,
    queue_index: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteCommand {
    pub id: String,
    pub target_device_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_device_id: Option<String>,
    /// "play" | "pause" | "next" | "previous" | "seek" | "transfer" | "requestTransfer"
    pub command: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub position: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tracks: Option<Vec<Track>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_play: Option<bool>,
    pub sent_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum ConnectEvent {
    Devices { devices: Vec<RemoteDeviceState> },
    Command { command: RemoteCommand },
}

pub struct ConnectHub {
    devices: Mutex<HashMap<String, StoredDevice>>,
    pending_commands: Mutex<HashMap<String, VecDeque<RemoteCommand>>>,
    pub tx: broadcast::Sender<ConnectEvent>,
}

impl Default for ConnectHub {
    fn default() -> Self {
        let (tx, _) = broadcast::channel(128);
        Self {
            devices: Mutex::new(HashMap::new()),
            pending_commands: Mutex::new(HashMap::new()),
            tx,
        }
    }
}

impl ConnectHub {
    fn emit(&self, ev: ConnectEvent) {
        let _ = self.tx.send(ev);
    }

    async fn active_devices(&self) -> Vec<RemoteDeviceState> {
        let cutoff = now() - DEVICE_TTL_SECS;
        let mut map = self.devices.lock().await;
        map.retain(|_, d| d.state.updated_at >= cutoff);
        let mut list: Vec<RemoteDeviceState> = map.values().map(|d| d.state.clone()).collect();
        list.sort_by(|a, b| {
            b.is_playing
                .cmp(&a.is_playing)
                .then_with(|| b.is_active.cmp(&a.is_active))
                .then_with(|| b.updated_at.cmp(&a.updated_at))
        });
        list
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceStateBody {
    pub device_id: String,
    pub name: String,
    #[serde(default = "default_platform")]
    pub platform: String,
    #[serde(default)]
    pub is_playing: bool,
    #[serde(default)]
    pub track: Option<Track>,
    #[serde(default)]
    pub position: f64,
    #[serde(default)]
    pub duration: f64,
    #[serde(default)]
    pub queue_count: usize,
    #[serde(default)]
    pub is_active: Option<bool>,
    #[serde(default)]
    pub tracks: Option<Vec<Track>>,
    #[serde(default)]
    pub index: Option<usize>,
}

/// `POST /api/connect/state` — register or heartbeat a device's current playback state.
pub async fn update_state(
    State(st): State<SharedState>,
    Json(b): Json<DeviceStateBody>,
) -> ApiResult<RemoteDeviceState> {
    let id = b.device_id.trim().to_string();
    if id.is_empty() || id.len() > 80 {
        return Err(AppError::bad("invalid deviceId"));
    }
    let name = b.name.trim();
    let name = if name.is_empty() { "YTP Device".to_string() } else { name.chars().take(80).collect() };
    let platform = b.platform.trim().to_lowercase();
    let platform = if platform.is_empty() { "web".into() } else { platform };
    let ts = now();

    let state = RemoteDeviceState {
        device_id: id.clone(),
        name,
        platform,
        is_playing: b.is_playing,
        track: b.track,
        position: b.position.max(0.0),
        duration: b.duration.max(0.0),
        queue_count: b.queue_count,
        updated_at: ts,
        is_active: b.is_active.unwrap_or(b.is_playing),
    };

    let devices = {
        let mut map = st.connect.devices.lock().await;
        if state.is_playing {
            for (k, existing) in map.iter_mut() {
                if k != &id {
                    existing.state.is_active = false;
                }
            }
        }
        let prev_queue = map.get(&id).map(|d| (d.queue.clone(), d.queue_index));
        let queue = b
            .tracks
            .or_else(|| prev_queue.as_ref().map(|p| p.0.clone()))
            .unwrap_or_default();
        let queue_index = b
            .index
            .or_else(|| prev_queue.map(|p| p.1))
            .unwrap_or(0);
        map.insert(
            id,
            StoredDevice {
                state: state.clone(),
                queue,
                queue_index,
            },
        );
        let cutoff = ts - DEVICE_TTL_SECS;
        map.retain(|_, d| d.state.updated_at >= cutoff);
        let mut list: Vec<RemoteDeviceState> = map.values().map(|d| d.state.clone()).collect();
        list.sort_by(|a, b| {
            b.is_playing
                .cmp(&a.is_playing)
                .then_with(|| b.is_active.cmp(&a.is_active))
                .then_with(|| b.updated_at.cmp(&a.updated_at))
        });
        list
    };

    st.connect.emit(ConnectEvent::Devices { devices });
    Ok(Json(state))
}

/// `GET /api/connect/devices` — list active devices seen within the last 45 seconds.
pub async fn devices(State(st): State<SharedState>) -> ApiResult<Vec<RemoteDeviceState>> {
    Ok(Json(st.connect.active_devices().await))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandBody {
    pub target_device_id: String,
    #[serde(default)]
    pub from_device_id: Option<String>,
    pub command: String,
    #[serde(default)]
    pub position: Option<f64>,
    #[serde(default)]
    pub tracks: Option<Vec<Track>>,
    #[serde(default)]
    pub index: Option<usize>,
    #[serde(default)]
    pub auto_play: Option<bool>,
}

/// `POST /api/connect/command` — send a live playback/handoff command to a target device.
pub async fn command(
    State(st): State<SharedState>,
    Json(b): Json<CommandBody>,
) -> ApiResult<RemoteCommand> {
    let target = b.target_device_id.trim().to_string();
    if target.is_empty() {
        return Err(AppError::bad("targetDeviceId is required"));
    }
    let kind = b.command.trim().to_string();
    match kind.as_str() {
        "play" | "pause" | "next" | "previous" | "seek" | "transfer" | "requestTransfer" => {}
        _ => return Err(AppError::bad(format!("unsupported command: {kind}"))),
    }

    let mut tracks = b.tracks;
    let mut index = b.index;
    let mut position = b.position;

    // If transferring without explicit tracks, fall back to the sender's last reported queue/track.
    if kind == "transfer" && tracks.as_ref().map(|t| t.is_empty()).unwrap_or(true) {
        if let Some(from) = &b.from_device_id {
            let map = st.connect.devices.lock().await;
            if let Some(src) = map.get(from) {
                if !src.queue.is_empty() {
                    tracks = Some(src.queue.clone());
                    index = index.or(Some(src.queue_index));
                } else if let Some(t) = &src.state.track {
                    tracks = Some(vec![t.clone()]);
                    index = index.or(Some(0));
                }
                position = position.or(Some(src.state.position));
            }
        }
    }

    let ts = now();
    let cmd = RemoteCommand {
        id: uuid::Uuid::new_v4().to_string(),
        target_device_id: target.clone(),
        from_device_id: b.from_device_id,
        command: kind,
        position,
        tracks,
        index,
        auto_play: b.auto_play,
        sent_at: ts,
    };

    {
        let mut pending = st.connect.pending_commands.lock().await;
        let q = pending.entry(target).or_default();
        let cutoff = ts - COMMAND_TTL_SECS;
        while q.front().map(|c| c.sent_at < cutoff).unwrap_or(false) {
            q.pop_front();
        }
        if q.len() >= MAX_PENDING_COMMANDS {
            q.pop_front();
        }
        q.push_back(cmd.clone());
    }

    st.connect.emit(ConnectEvent::Command { command: cmd.clone() });
    Ok(Json(cmd))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PollCommandsQuery {
    pub device_id: String,
}

/// `GET /api/connect/commands?deviceId=...` — drain pending remote commands (fallback for polling clients).
pub async fn poll_commands(
    State(st): State<SharedState>,
    Query(q): Query<PollCommandsQuery>,
) -> ApiResult<Vec<RemoteCommand>> {
    let cutoff = now() - COMMAND_TTL_SECS;
    let mut pending = st.connect.pending_commands.lock().await;
    let Some(queue) = pending.get_mut(q.device_id.trim()) else {
        return Ok(Json(Vec::new()));
    };
    let cmds: Vec<RemoteCommand> = queue.drain(..).filter(|c| c.sent_at >= cutoff).collect();
    Ok(Json(cmds))
}

/// `GET /api/connect/events` — SSE stream pushing live device list updates & remote commands.
pub async fn events(
    State(st): State<SharedState>,
) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let initial = st.connect.active_devices().await;
    let rx = st.connect.tx.subscribe();
    let init_ev = ConnectEvent::Devices { devices: initial };
    let initial_stream = futures::stream::once(async move {
        Ok(Event::default().json_data(init_ev).unwrap_or_default())
    });
    let live_stream = BroadcastStream::new(rx).filter_map(|msg| {
        let ev = msg.ok()?;
        Some(Ok(Event::default().json_data(ev).unwrap_or_default()))
    });
    Sse::new(initial_stream.chain(live_stream))
        .keep_alive(KeepAlive::new().interval(Duration::from_secs(20)))
}
