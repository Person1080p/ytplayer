use std::{
    collections::{HashMap, HashSet},
    convert::Infallible,
    time::Duration,
};

use axum::{
    extract::{Path, State},
    response::sse::{Event, KeepAlive, Sse},
    Json,
};
use futures::Stream;
use rand::Rng;
use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, Mutex};
use tokio_stream::{wrappers::BroadcastStream, StreamExt};

use crate::{
    error::{ApiResult, AppError},
    models::{now, Track},
    state::SharedState,
};

const CODE_ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const ROOM_TTL_SECS: i64 = 24 * 3600;

fn generate_code<F>(mut exists: F) -> String
where
    F: FnMut(&str) -> bool,
{
    let mut rng = rand::thread_rng();
    for _ in 0..32 {
        let code: String = (0..6)
            .map(|_| CODE_ALPHABET[rng.gen_range(0..CODE_ALPHABET.len())] as char)
            .collect();
        if !exists(&code) {
            return code;
        }
    }
    uuid::Uuid::new_v4().simple().to_string()[..6].to_uppercase()
}

fn normalize_code(code: &str) -> String {
    code.trim().to_uppercase()
}

// ---- Listening Rooms (Jam) --------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListeningRoom {
    pub id: String,
    pub code: String,
    pub name: String,
    pub host_name: String,
    #[serde(default)]
    pub participants: Vec<String>,
    #[serde(default)]
    pub track: Option<Track>,
    #[serde(default)]
    pub position: f64,
    #[serde(default)]
    pub is_playing: bool,
    #[serde(default)]
    pub queue: Vec<Track>,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum RoomEvent {
    State { room: ListeningRoom },
}

struct RoomEntry {
    room: ListeningRoom,
    tx: broadcast::Sender<RoomEvent>,
}

// ---- Collaborative Playlists & Shared Blends --------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CollaborativeTrack {
    pub id: String,
    pub track: Track,
    pub added_by: String,
    pub added_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CollaborativePlaylist {
    pub id: String,
    pub code: String,
    pub name: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub contributors: Vec<String>,
    #[serde(default)]
    pub tracks: Vec<CollaborativeTrack>,
    pub updated_at: i64,
}

pub struct SocialHub {
    rooms: Mutex<HashMap<String, RoomEntry>>,
    playlists: Mutex<HashMap<String, CollaborativePlaylist>>,
}

impl Default for SocialHub {
    fn default() -> Self {
        Self {
            rooms: Mutex::new(HashMap::new()),
            playlists: Mutex::new(HashMap::new()),
        }
    }
}

// ---- Room Routes ------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateRoomBody {
    pub name: String,
    #[serde(default)]
    pub host_name: String,
    #[serde(default)]
    pub track: Option<Track>,
    #[serde(default)]
    pub position: f64,
    #[serde(default)]
    pub is_playing: bool,
    #[serde(default)]
    pub queue: Vec<Track>,
}

/// `POST /api/social/rooms` — create a new listening room (Jam).
pub async fn create_room(
    State(st): State<SharedState>,
    Json(b): Json<CreateRoomBody>,
) -> ApiResult<ListeningRoom> {
    let name = b.name.trim();
    let name = if name.is_empty() { "Jam Session".to_string() } else { name.chars().take(80).collect() };
    let host = b.host_name.trim();
    let host_name = if host.is_empty() { "Host".to_string() } else { host.chars().take(50).collect() };
    let ts = now();

    let mut rooms = st.social.rooms.lock().await;
    let cutoff = ts - ROOM_TTL_SECS;
    rooms.retain(|_, r| r.room.updated_at >= cutoff);

    let code = generate_code(|c| rooms.contains_key(c));
    let room = ListeningRoom {
        id: uuid::Uuid::new_v4().to_string(),
        code: code.clone(),
        name,
        host_name: host_name.clone(),
        participants: vec![host_name],
        track: b.track,
        position: b.position.max(0.0),
        is_playing: b.is_playing,
        queue: b.queue,
        updated_at: ts,
    };
    let (tx, _) = broadcast::channel(64);
    rooms.insert(code, RoomEntry { room: room.clone(), tx });
    Ok(Json(room))
}

/// `GET /api/social/rooms` — list active listening rooms.
pub async fn list_rooms(State(st): State<SharedState>) -> ApiResult<Vec<ListeningRoom>> {
    let cutoff = now() - ROOM_TTL_SECS;
    let mut rooms = st.social.rooms.lock().await;
    rooms.retain(|_, r| r.room.updated_at >= cutoff);
    let mut list: Vec<ListeningRoom> = rooms.values().map(|e| e.room.clone()).collect();
    list.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    Ok(Json(list))
}

/// `GET /api/social/rooms/{code}` — get a listening room by join code.
pub async fn get_room(
    State(st): State<SharedState>,
    Path(code): Path<String>,
) -> ApiResult<ListeningRoom> {
    let code = normalize_code(&code);
    let rooms = st.social.rooms.lock().await;
    let entry = rooms.get(&code).ok_or(AppError::NotFound)?;
    Ok(Json(entry.room.clone()))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JoinRoomBody {
    pub display_name: String,
}

/// `POST /api/social/rooms/{code}/join` — join a listening room with a display name.
pub async fn join_room(
    State(st): State<SharedState>,
    Path(code): Path<String>,
    Json(b): Json<JoinRoomBody>,
) -> ApiResult<ListeningRoom> {
    let code = normalize_code(&code);
    let display = b.display_name.trim();
    let display = if display.is_empty() { "Guest".to_string() } else { display.chars().take(50).collect() };

    let mut rooms = st.social.rooms.lock().await;
    let entry = rooms.get_mut(&code).ok_or(AppError::NotFound)?;
    if !entry.room.participants.iter().any(|p| p.eq_ignore_ascii_case(&display)) {
        entry.room.participants.push(display);
    }
    entry.room.updated_at = now();
    let snapshot = entry.room.clone();
    let _ = entry.tx.send(RoomEvent::State { room: snapshot.clone() });
    Ok(Json(snapshot))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRoomBody {
    #[serde(default)]
    pub track: Option<Track>,
    #[serde(default)]
    pub position: Option<f64>,
    #[serde(default)]
    pub is_playing: Option<bool>,
    #[serde(default)]
    pub queue: Option<Vec<Track>>,
    /// Guest or host appends a track to the shared room queue.
    #[serde(default)]
    pub add_track: Option<Track>,
    #[serde(default)]
    pub added_by: Option<String>,
}

/// `POST /api/social/rooms/{code}/sync` — push host playback state or add a track to the shared room queue.
pub async fn sync_room(
    State(st): State<SharedState>,
    Path(code): Path<String>,
    Json(b): Json<SyncRoomBody>,
) -> ApiResult<ListeningRoom> {
    let code = normalize_code(&code);
    let mut rooms = st.social.rooms.lock().await;
    let entry = rooms.get_mut(&code).ok_or(AppError::NotFound)?;

    if let Some(track) = b.track {
        entry.room.track = Some(track);
    }
    if let Some(position) = b.position {
        entry.room.position = position.max(0.0);
    }
    if let Some(is_playing) = b.is_playing {
        entry.room.is_playing = is_playing;
    }
    if let Some(queue) = b.queue {
        entry.room.queue = queue;
    }
    if let Some(add_track) = b.add_track {
        if entry.room.track.is_none() {
            entry.room.track = Some(add_track.clone());
        }
        entry.room.queue.push(add_track);
    }
    if let Some(name) = b.added_by {
        let name = name.trim();
        if !name.is_empty() && !entry.room.participants.iter().any(|p| p.eq_ignore_ascii_case(name)) {
            entry.room.participants.push(name.chars().take(50).collect());
        }
    }

    entry.room.updated_at = now();
    let snapshot = entry.room.clone();
    let _ = entry.tx.send(RoomEvent::State { room: snapshot.clone() });
    Ok(Json(snapshot))
}

/// `GET /api/social/rooms/{code}/events` — SSE stream for live room playback & queue sync.
pub async fn room_events(
    State(st): State<SharedState>,
    Path(code): Path<String>,
) -> Result<Sse<impl Stream<Item = Result<Event, Infallible>>>, AppError> {
    let code = normalize_code(&code);
    let (initial, rx) = {
        let rooms = st.social.rooms.lock().await;
        let entry = rooms.get(&code).ok_or(AppError::NotFound)?;
        (entry.room.clone(), entry.tx.subscribe())
    };
    let init_ev = RoomEvent::State { room: initial };
    let initial_stream = futures::stream::once(async move {
        Ok(Event::default().json_data(init_ev).unwrap_or_default())
    });
    let live_stream = BroadcastStream::new(rx).filter_map(|msg| {
        let ev = msg.ok()?;
        Some(Ok(Event::default().json_data(ev).unwrap_or_default()))
    });
    Ok(Sse::new(initial_stream.chain(live_stream))
        .keep_alive(KeepAlive::new().interval(Duration::from_secs(20))))
}

// ---- Collaborative Playlists & Shared Blends Routes -------------------------------

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateCollabPlaylistBody {
    pub name: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub created_by: String,
    #[serde(default)]
    pub tracks: Vec<Track>,
}

/// `POST /api/social/playlists` — create a collaborative playlist.
pub async fn create_playlist(
    State(st): State<SharedState>,
    Json(b): Json<CreateCollabPlaylistBody>,
) -> ApiResult<CollaborativePlaylist> {
    let name = b.name.trim();
    if name.is_empty() {
        return Err(AppError::bad("playlist name is required"));
    }
    let creator = b.created_by.trim();
    let creator = if creator.is_empty() { "Listener".to_string() } else { creator.chars().take(50).collect() };
    let ts = now();

    let mut playlists = st.social.playlists.lock().await;
    let code = generate_code(|c| playlists.contains_key(c));
    let tracks: Vec<CollaborativeTrack> = b
        .tracks
        .into_iter()
        .map(|track| CollaborativeTrack {
            id: uuid::Uuid::new_v4().to_string(),
            track,
            added_by: creator.clone(),
            added_at: ts,
        })
        .collect();

    let playlist = CollaborativePlaylist {
        id: uuid::Uuid::new_v4().to_string(),
        code: code.clone(),
        name: name.chars().take(100).collect(),
        description: b.description.map(|d| d.trim().to_string()).filter(|d| !d.is_empty()),
        contributors: vec![creator],
        tracks,
        updated_at: ts,
    };
    playlists.insert(code, playlist.clone());
    Ok(Json(playlist))
}

/// `GET /api/social/playlists` — list collaborative playlists.
pub async fn list_playlists(State(st): State<SharedState>) -> ApiResult<Vec<CollaborativePlaylist>> {
    let playlists = st.social.playlists.lock().await;
    let mut list: Vec<CollaborativePlaylist> = playlists.values().cloned().collect();
    list.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    Ok(Json(list))
}

/// `GET /api/social/playlists/{code}` — fetch a collaborative playlist by share code.
pub async fn get_playlist(
    State(st): State<SharedState>,
    Path(code): Path<String>,
) -> ApiResult<CollaborativePlaylist> {
    let code = normalize_code(&code);
    let playlists = st.social.playlists.lock().await;
    let playlist = playlists.get(&code).ok_or(AppError::NotFound)?;
    Ok(Json(playlist.clone()))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AddCollabTrackBody {
    pub track: Track,
    #[serde(default)]
    pub added_by: String,
}

/// `POST /api/social/playlists/{code}/tracks` — add a track with `addedBy`.
pub async fn add_track(
    State(st): State<SharedState>,
    Path(code): Path<String>,
    Json(b): Json<AddCollabTrackBody>,
) -> ApiResult<CollaborativePlaylist> {
    let code = normalize_code(&code);
    let added_by = b.added_by.trim();
    let added_by = if added_by.is_empty() { "Listener".to_string() } else { added_by.chars().take(50).collect() };
    let ts = now();

    let mut playlists = st.social.playlists.lock().await;
    let playlist = playlists.get_mut(&code).ok_or(AppError::NotFound)?;
    if !playlist.contributors.iter().any(|c| c.eq_ignore_ascii_case(&added_by)) {
        playlist.contributors.push(added_by.clone());
    }
    playlist.tracks.push(CollaborativeTrack {
        id: uuid::Uuid::new_v4().to_string(),
        track: b.track,
        added_by,
        added_at: ts,
    });
    playlist.updated_at = ts;
    Ok(Json(playlist.clone()))
}

/// `DELETE /api/social/playlists/{code}/tracks/{track_id}` — remove a track by collaborative track id or videoId.
pub async fn remove_track(
    State(st): State<SharedState>,
    Path((code, track_id)): Path<(String, String)>,
) -> ApiResult<CollaborativePlaylist> {
    let code = normalize_code(&code);
    let mut playlists = st.social.playlists.lock().await;
    let playlist = playlists.get_mut(&code).ok_or(AppError::NotFound)?;
    let before = playlist.tracks.len();
    playlist
        .tracks
        .retain(|t| t.id != track_id && t.track.video_id != track_id);
    if playlist.tracks.len() == before {
        return Err(AppError::NotFound);
    }
    playlist.updated_at = now();
    Ok(Json(playlist.clone()))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BlendContributor {
    pub name: String,
    #[serde(default)]
    pub tracks: Vec<Track>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateBlendBody {
    #[serde(default)]
    pub name: Option<String>,
    pub contributors: Vec<BlendContributor>,
}

/// `POST /api/social/blend` — create a Shared Blend playlist interleaving tracks from contributors.
pub async fn create_blend(
    State(st): State<SharedState>,
    Json(b): Json<CreateBlendBody>,
) -> ApiResult<CollaborativePlaylist> {
    if b.contributors.is_empty() {
        return Err(AppError::bad("at least one contributor is required"));
    }

    let ts = now();
    let mut names: Vec<String> = Vec::new();
    let mut buckets: Vec<(String, Vec<Track>)> = Vec::new();
    for c in b.contributors {
        let name = c.name.trim();
        let name = if name.is_empty() { "Listener".to_string() } else { name.chars().take(50).collect() };
        if !names.iter().any(|n| n.eq_ignore_ascii_case(&name)) {
            names.push(name.clone());
        }
        buckets.push((name, c.tracks));
    }

    // Interleave tracks round-robin across contributors, deduplicating by videoId.
    let mut seen = HashSet::<String>::new();
    let mut blended: Vec<CollaborativeTrack> = Vec::new();
    let max_len = buckets.iter().map(|(_, tracks)| tracks.len()).max().unwrap_or(0);
    for idx in 0..max_len {
        for (contributor, tracks) in &buckets {
            if let Some(track) = tracks.get(idx) {
                if seen.insert(track.video_id.clone()) {
                    blended.push(CollaborativeTrack {
                        id: uuid::Uuid::new_v4().to_string(),
                        track: track.clone(),
                        added_by: contributor.clone(),
                        added_at: ts,
                    });
                }
            }
        }
    }

    let title = b
        .name
        .map(|n| n.trim().to_string())
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| {
            if names.len() >= 2 {
                format!("{} + {} Blend", names[0], names[1])
            } else {
                format!("{} Blend", names[0])
            }
        });

    let description = Some(format!("Shared Blend featuring {}", names.join(" & ")));
    let mut playlists = st.social.playlists.lock().await;
    let code = generate_code(|c| playlists.contains_key(c));
    let playlist = CollaborativePlaylist {
        id: uuid::Uuid::new_v4().to_string(),
        code: code.clone(),
        name: title,
        description,
        contributors: names,
        tracks: blended,
        updated_at: ts,
    };
    playlists.insert(code, playlist.clone());
    Ok(Json(playlist))
}
