use std::collections::HashSet;

use axum::{
    extract::{Path, Query, State},
    Json,
};
use serde::{Deserialize, Serialize};

use crate::{
    error::{ApiResult, AppError},
    models::{ArtistPage, GridPage, SearchResults, Shelf, Track},
    services::{
        jellyfin, matching, plex, recommend, resolver,
        sources::{self, YOUTUBE_OFF},
        ytmusic::{HeaderInfo, HomePage, TrackPage},
    },
    state::SharedState,
};

/// For endpoints that only YouTube can answer (artist pages, YouTube playlists, podcasts…).
async fn require_youtube(st: &SharedState) -> Result<(), AppError> {
    if sources::youtube_enabled(&st.db).await {
        Ok(())
    } else {
        Err(AppError::NotConfigured(YOUTUBE_OFF.into()))
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HomeResponse {
    pub shelves: Vec<Shelf>,
    /// Pass to `/home/more` for the next shelves; absent at the end of the feed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub continuation: Option<String>,
}

#[derive(Deserialize)]
pub struct RefreshQuery {
    #[serde(default)]
    refresh: Option<String>,
}

pub async fn home(State(st): State<SharedState>, Query(q): Query<RefreshQuery>) -> ApiResult<HomeResponse> {
    if !sources::youtube_enabled(&st.db).await {
        // Built from history, the library and the library sources: nothing to page through.
        return Ok(Json(HomeResponse { shelves: recommend::library_home(&st).await?, continuation: None }));
    }
    home_response(&st, st.yt.home(q.refresh.is_some()).await?).await
}

#[derive(Deserialize)]
pub struct MoreQuery {
    token: String,
}

/// The next shelves of the home feed (infinite scroll).
pub async fn home_more(State(st): State<SharedState>, Query(q): Query<MoreQuery>) -> ApiResult<HomeResponse> {
    if !q.token.contains('|') || q.token.len() > 8192 {
        return Err(AppError::bad("invalid token"));
    }
    if !sources::youtube_enabled(&st.db).await {
        return Ok(Json(HomeResponse { shelves: Vec::new(), continuation: None }));
    }
    home_response(&st, st.yt.home_more(&q.token).await?).await
}

async fn home_response(st: &SharedState, page: HomePage) -> ApiResult<HomeResponse> {
    let tracks: Vec<Track> = page.shelves.iter().flat_map(|s| s.items.iter().filter_map(|i| i.track.clone())).collect();
    st.db.upsert_tracks(tracks).await?;
    Ok(Json(HomeResponse { shelves: page.shelves, continuation: page.continuation }))
}

pub async fn discover(State(st): State<SharedState>) -> ApiResult<HomeResponse> {
    require_youtube(&st).await?;
    Ok(Json(HomeResponse { shelves: recommend::discover(&st).await?, continuation: None }))
}

#[derive(Deserialize)]
pub struct SearchQuery {
    q: String,
    #[serde(default)]
    limit: Option<usize>,
}

pub async fn search(State(st): State<SharedState>, Query(q): Query<SearchQuery>) -> ApiResult<Vec<Track>> {
    if q.q.trim().is_empty() {
        return Ok(Json(vec![]));
    }
    if !sources::youtube_enabled(&st.db).await {
        return Ok(Json(sources::search_library(&st, &q.q, q.limit.unwrap_or(30)).await));
    }
    let tracks = st.yt.search_songs(&q.q, q.limit.unwrap_or(30)).await?;
    st.db.upsert_tracks(tracks.clone()).await?;
    Ok(Json(tracks))
}

pub async fn radio(State(st): State<SharedState>, Path(video_id): Path<String>) -> ApiResult<Vec<Track>> {
    let (blocked_ids, blocked_artists) = recommend::load_content_filters(&st.db).await;
    if !sources::youtube_enabled(&st.db).await {
        // From the library sources, led by the song itself.
        let seed = track_or_fetch(&st, &video_id).await?;
        let mut tracks = recommend::library_for_track(&st, &seed, 50, &HashSet::new()).await?;
        tracks.insert(0, seed);
        return Ok(Json(tracks));
    }
    if !sources::is_library_id(&video_id) && !resolver::is_deferred_id(&video_id) {
        let mut tracks = st.yt.watch_playlist(Some(&video_id), None, 50).await?;
        st.db.upsert_tracks(tracks.clone()).await?;
        tracks.retain(|t| t.video_id == video_id || !recommend::is_filtered(t, &blocked_ids, &blocked_artists));
        return Ok(Json(tracks));
    }
    // A library-only, Spotify or imported song: radio from its YouTube equivalent, led by the song itself.
    let seed = track_or_fetch(&st, &video_id).await?;
    let Some(id) = recommend::youtube_seed(&st, &seed).await else { return Ok(Json(vec![seed])) };
    let mut tracks = st.yt.watch_playlist(Some(&id), None, 50).await?;
    st.db.upsert_tracks(tracks.clone()).await?;
    tracks.retain(|t| t.video_id != id && !recommend::is_filtered(t, &blocked_ids, &blocked_artists));
    tracks.insert(0, seed);
    Ok(Json(tracks))
}

pub async fn playlist(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<Vec<Track>> {
    require_youtube(&st).await?;
    // A podcast: just its newest episodes (one YouTube call); its page loads more as you scroll.
    let tracks = if id.starts_with("MPSP") {
        st.yt.podcast_episodes(&id).await?.tracks
    } else {
        st.yt.playlist_tracks(&id, 500).await?
    };
    st.db.upsert_tracks(tracks.clone()).await?;
    Ok(Json(tracks))
}

/// A podcast's newest episodes and the token for more: one YouTube call per page.
pub async fn podcast(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<TrackPage> {
    valid_browse_id(&id)?;
    require_youtube(&st).await?;
    let page = st.yt.podcast_episodes(&id).await?;
    st.db.upsert_tracks(page.tracks.clone()).await?;
    Ok(Json(page))
}

/// The next page of a podcast's episodes (`token` from the page before).
pub async fn podcast_more(State(st): State<SharedState>, Query(q): Query<MoreQuery>) -> ApiResult<TrackPage> {
    if q.token.is_empty() || q.token.len() > 8192 {
        return Err(AppError::bad("invalid token"));
    }
    require_youtube(&st).await?;
    let page = st.yt.episodes_more(&q.token).await?;
    st.db.upsert_tracks(page.tracks.clone()).await?;
    Ok(Json(page))
}

/// A playlist's or album's name, owner/artist and cover.
pub async fn playlist_info(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<HeaderInfo> {
    valid_browse_id(&id)?;
    require_youtube(&st).await?;
    Ok(Json(st.yt.playlist_info(&id).await?))
}

#[derive(Deserialize)]
pub struct RecQuery {
    #[serde(default)]
    limit: Option<usize>,
}

/// Blended YouTube radio + Last.fm recommendations seeded by a track.
pub async fn recommendations(
    State(st): State<SharedState>,
    Path(video_id): Path<String>,
    Query(q): Query<RecQuery>,
) -> ApiResult<Vec<Track>> {
    let seed = track_or_fetch(&st, &video_id).await?;
    let exclude: HashSet<String> = st.db.recent_video_ids(30).await?.into_iter().collect();
    Ok(Json(recommend::for_track(&st, &seed, q.limit.unwrap_or(25), &exclude).await?))
}

pub async fn track(State(st): State<SharedState>, Path(video_id): Path<String>) -> ApiResult<Track> {
    Ok(Json(track_or_fetch(&st, &video_id).await?))
}

pub async fn track_or_fetch(st: &SharedState, video_id: &str) -> Result<Track, AppError> {
    if let Some(t) = st.db.get_track(video_id).await? {
        return Ok(t);
    }
    // Spotify and imported songs are stored when imported; there's nothing to ask YouTube.
    if resolver::is_deferred_id(video_id) {
        return Err(AppError::NotFound);
    }
    // A library that isn't connected (any more) can't say what its song is.
    let unreachable = |e: anyhow::Error| AppError::NotConfigured(format!("{e:#}"));
    let t = if let Some(rk) = plex::rating_key(video_id) {
        st.plex.track_by_key(rk).await.map_err(unreachable)?.ok_or(AppError::NotFound)?.to_track()
    } else if let Some(item) = jellyfin::item_id(video_id) {
        st.jellyfin.track_by_id(item).await.map_err(unreachable)?.ok_or(AppError::NotFound)?.to_track()
    } else if sources::youtube_enabled(&st.db).await {
        st.yt.song_info(video_id).await?
    } else {
        // An unknown YouTube video, with YouTube off.
        return Err(AppError::NotFound);
    };
    st.db.upsert_tracks(vec![t.clone()]).await?;
    Ok(t)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryEntry {
    played_at: i64,
    source: String,
    scrobbled: bool,
    track: Track,
}

#[derive(Deserialize)]
pub struct HistoryQuery {
    #[serde(default)]
    q: Option<String>,
    #[serde(default)]
    limit: Option<u32>,
}

pub async fn history(State(st): State<SharedState>, Query(q): Query<HistoryQuery>) -> ApiResult<Vec<HistoryEntry>> {
    let profile = st.db.active_profile().await;
    let limit = q.limit.unwrap_or(200).clamp(1, 500) as i64;
    let filter = q.q.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(|s| format!("%{}%", s.to_lowercase()));
    let rows = st
        .db
        .call(move |c| {
            let mut stmt = c.prepare(
                "SELECT h.played_at, h.source, h.scrobbled, t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
                 FROM history h JOIN tracks t ON t.video_id = h.video_id
                 WHERE h.profile = ?1
                   AND (?2 IS NULL
                        OR LOWER(t.title) LIKE ?2
                        OR LOWER(t.artist) LIKE ?2
                        OR LOWER(COALESCE(t.album, '')) LIKE ?2)
                 ORDER BY h.played_at DESC LIMIT ?3",
            )?;
            let rows = stmt.query_map(rusqlite::params![profile, filter, limit], |r| {
                Ok(HistoryEntry {
                    played_at: r.get(0)?,
                    source: r.get(1)?,
                    scrobbled: r.get::<_, i64>(2)? == 1,
                    track: Track {
                        video_id: r.get(3)?,
                        title: r.get(4)?,
                        artist: r.get(5)?,
                        album: r.get(6)?,
                        duration: r.get(7)?,
                        thumbnail: r.get(8)?,
                    },
                })
            })?;
            rows.collect()
        })
        .await?;
    Ok(Json(rows))
}

// ---- listening stats -------------------------------------------------------------------

#[derive(Deserialize)]
pub struct StatsQuery {
    #[serde(default)]
    period: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DailyStat {
    date: String,
    label: String,
    plays: u64,
    seconds: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TopArtistStat {
    artist: String,
    plays: u64,
    seconds: u64,
    thumbnail: Option<String>,
    sample_video_id: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TopTrackStat {
    track: Track,
    plays: u64,
    seconds: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ListeningStats {
    period: String,
    profile: String,
    total_plays: u64,
    total_seconds: u64,
    streak_days: u64,
    unique_artists: usize,
    unique_tracks: usize,
    peak_hour: Option<u32>,
    active_days: usize,
    avg_plays_per_day: f64,
    daily: Vec<DailyStat>,
    top_artists: Vec<TopArtistStat>,
    top_tracks: Vec<TopTrackStat>,
}

fn month_short(m: u32) -> &'static str {
    match m {
        1 => "Jan",
        2 => "Feb",
        3 => "Mar",
        4 => "Apr",
        5 => "May",
        6 => "Jun",
        7 => "Jul",
        8 => "Aug",
        9 => "Sep",
        10 => "Oct",
        11 => "Nov",
        12 => "Dec",
        _ => "",
    }
}

fn format_day(day_num: i64) -> (String, String) {
    let (y, m, d) = crate::services::ytmusic::civil_from_days(day_num);
    (format!("{y:04}-{m:02}-{d:02}"), format!("{} {d}", month_short(m)))
}

pub async fn stats(State(st): State<SharedState>, Query(q): Query<StatsQuery>) -> ApiResult<ListeningStats> {
    let profile = st.db.active_profile().await;
    let period = match q.period.as_deref() {
        Some("week") => "week",
        Some("month") => "month",
        Some("year") => "year",
        _ => "all",
    }
    .to_string();
    let now_ts = crate::models::now();
    let cutoff = match period.as_str() {
        "week" => now_ts - 7 * 86400,
        "month" => now_ts - 30 * 86400,
        "year" => now_ts - 365 * 86400,
        _ => 0,
    };

    let prof = profile.clone();
    let (rows, all_days): (Vec<(i64, Track)>, Vec<i64>) = st
        .db
        .call(move |c| {
            let mut stmt = c.prepare(
                "SELECT h.played_at, t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
                 FROM history h JOIN tracks t ON t.video_id = h.video_id
                 WHERE h.profile = ?1 AND h.played_at >= ?2
                 ORDER BY h.played_at ASC",
            )?;
            let rows = stmt
                .query_map(rusqlite::params![prof, cutoff], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        Track {
                            video_id: r.get(1)?,
                            title: r.get(2)?,
                            artist: r.get(3)?,
                            album: r.get(4)?,
                            duration: r.get(5)?,
                            thumbnail: r.get(6)?,
                        },
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;

            let mut dstmt = c.prepare("SELECT DISTINCT played_at / 86400 AS d FROM history WHERE profile = ?1 ORDER BY d DESC")?;
            let all_days = dstmt.query_map([prof], |r| r.get::<_, i64>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
            Ok((rows, all_days))
        })
        .await?;

    // Compute streak (consecutive UTC days ending today or yesterday).
    let today = now_ts.div_euclid(86400);
    let mut streak_days = 0u64;
    if let Some(&first) = all_days.first() {
        if first == today || first == today - 1 {
            let mut expect = first;
            for d in &all_days {
                if *d == expect {
                    streak_days += 1;
                    expect -= 1;
                } else if *d < expect {
                    break;
                }
            }
        }
    }

    use std::collections::{BTreeMap, HashMap};
    let mut total_plays = 0u64;
    let mut total_seconds = 0u64;
    let mut hours = [0u64; 24];
    let mut by_day: BTreeMap<i64, (u64, u64)> = BTreeMap::new();
    let mut by_artist: HashMap<String, (String, u64, u64, Option<String>, String)> = HashMap::new();
    let mut by_track: HashMap<String, (Track, u64, u64)> = HashMap::new();

    for (played_at, track) in rows {
        let dur = track.duration.unwrap_or(210) as u64;
        total_plays += 1;
        total_seconds += dur;
        let hour = (played_at.rem_euclid(86400) / 3600) as usize;
        hours[hour.min(23)] += 1;
        let day = played_at.div_euclid(86400);
        let de = by_day.entry(day).or_insert((0, 0));
        de.0 += 1;
        de.1 += dur;

        let primary = track
            .artist
            .split([',', ';', '/'])
            .next()
            .unwrap_or(&track.artist)
            .split(" & ")
            .next()
            .unwrap_or(&track.artist)
            .trim();
        let artist_display = if primary.is_empty() { "Unknown Artist" } else { primary };
        let akey = artist_display.to_lowercase();
        let ae = by_artist.entry(akey).or_insert_with(|| {
            (artist_display.to_string(), 0, 0, track.thumbnail.clone(), track.video_id.clone())
        });
        ae.1 += 1;
        ae.2 += dur;
        if ae.3.is_none() && track.thumbnail.is_some() {
            ae.3 = track.thumbnail.clone();
        }

        let te = by_track.entry(track.video_id.clone()).or_insert_with(|| (track.clone(), 0, 0));
        te.1 += 1;
        te.2 += dur;
    }

    let active_days = by_day.len();
    let avg_plays_per_day = if active_days > 0 {
        ((total_plays as f64 / active_days as f64) * 10.0).round() / 10.0
    } else {
        0.0
    };
    let peak_hour = if total_plays > 0 {
        hours.iter().enumerate().max_by_key(|(_, &c)| c).map(|(h, _)| h as u32)
    } else {
        None
    };

    let daily: Vec<DailyStat> = match period.as_str() {
        "week" | "month" => {
            let span = if period == "week" { 7 } else { 30 };
            ((today - span + 1)..=today)
                .map(|d| {
                    let (plays, seconds) = by_day.get(&d).copied().unwrap_or((0, 0));
                    let (date, label) = format_day(d);
                    DailyStat { date, label, plays, seconds }
                })
                .collect()
        }
        _ => by_day
            .into_iter()
            .map(|(d, (plays, seconds))| {
                let (date, label) = format_day(d);
                DailyStat { date, label, plays, seconds }
            })
            .collect(),
    };

    let mut top_artists: Vec<TopArtistStat> = by_artist
        .into_values()
        .map(|(artist, plays, seconds, thumbnail, sample_video_id)| TopArtistStat {
            artist,
            plays,
            seconds,
            thumbnail,
            sample_video_id,
        })
        .collect();
    top_artists.sort_by(|a, b| b.plays.cmp(&a.plays).then_with(|| b.seconds.cmp(&a.seconds)));
    let unique_artists = top_artists.len();
    top_artists.truncate(20);

    let mut top_tracks: Vec<TopTrackStat> = by_track
        .into_values()
        .map(|(track, plays, seconds)| TopTrackStat { track, plays, seconds })
        .collect();
    top_tracks.sort_by(|a, b| b.plays.cmp(&a.plays).then_with(|| b.seconds.cmp(&a.seconds)));
    let unique_tracks = top_tracks.len();
    top_tracks.truncate(20);

    Ok(Json(ListeningStats {
        period,
        profile,
        total_plays,
        total_seconds,
        streak_days,
        unique_artists,
        unique_tracks,
        peak_hour,
        active_days,
        avg_plays_per_day,
        daily,
        top_artists,
        top_tracks,
    }))
}

// ---- track info & lyrics ---------------------------------------------------------------

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrackInfoResponse {
    track: Track,
    liked: bool,
    play_count: i64,
    last_played: Option<i64>,
    source: String,
    codec: Option<String>,
    bitrate_kbps: Option<u32>,
    loudness_db: Option<f64>,
    file_size_bytes: Option<u64>,
    cached: bool,
}

pub async fn track_info(State(st): State<SharedState>, Path(video_id): Path<String>) -> ApiResult<TrackInfoResponse> {
    let track = track_or_fetch(&st, &video_id).await?;
    let profile = st.db.active_profile().await;
    let vid = video_id.clone();
    let (liked, play_count, last_played): (bool, i64, Option<i64>) = st
        .db
        .call(move |c| {
            let liked: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM liked WHERE video_id=?1)", [&vid], |r| r.get(0))?;
            let (cnt, last): (i64, Option<i64>) = c.query_row(
                "SELECT COUNT(*), MAX(played_at) FROM history WHERE video_id=?1 AND profile=?2",
                rusqlite::params![vid, profile],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?;
            Ok((liked, cnt, last))
        })
        .await?;

    // Resolve underlying YouTube ID (if any) for audio cache & yt-dlp metadata.
    let yt_id: Option<String> = if sources::is_library_id(&video_id) {
        None
    } else if resolver::is_deferred_id(&video_id) {
        resolver::remembered(&st.db, &track.artist, &track.title).await.ok().flatten().flatten()
    } else {
        Some(resolver::video_override(&st.db, &video_id).await.ok().flatten().unwrap_or_else(|| video_id.clone()))
    };

    let cached_path = yt_id.as_deref().and_then(|id| st.audio_cache.fresh_file(id));
    let cached = cached_path.is_some();
    let mut source = "youtube".to_string();
    let mut codec: Option<String> = None;
    let mut bitrate_kbps: Option<u32> = None;
    let mut loudness_db: Option<f64> = None;
    let mut file_size_bytes: Option<u64> = None;

    if let Some(id) = yt_id.as_deref() {
        if let Some(r) = st.ytdlp.peek_cached(id).await {
            loudness_db = r.loudness_db;
            codec = r.acodec;
            bitrate_kbps = r.kbps;
            file_size_bytes = r.content_length;
        }
    }

    let plan = sources::play_plan(&st, &video_id).await;
    for s in plan {
        match s {
            sources::Source::Youtube => {
                if let Some(path) = &cached_path {
                    source = "cache".to_string();
                    codec = Some("mp3".to_string());
                    bitrate_kbps = Some(crate::services::audiocache::KBPS);
                    file_size_bytes = std::fs::metadata(path).ok().map(|m| m.len());
                } else {
                    source = "youtube".to_string();
                }
                break;
            }
            lib => {
                if let Ok(Some(item)) = sources::find_item(&st, lib, &video_id, Some(&track)).await {
                    source = item.source().as_str().to_string();
                    match &item {
                        sources::LibraryItem::Plex(pt) => {
                            codec = pt.codec.clone();
                            bitrate_kbps = st.plex.stream_url(pt, None).await.ok().map(|(_, k)| k);
                        }
                        sources::LibraryItem::Jellyfin(jt) => {
                            codec = jt.codec.clone();
                            bitrate_kbps = st.jellyfin.stream_url(jt, None).await.ok().map(|(_, k)| k);
                        }
                    }
                    break;
                }
            }
        }
    }

    Ok(Json(TrackInfoResponse {
        track,
        liked,
        play_count,
        last_played,
        source,
        codec,
        bitrate_kbps,
        loudness_db,
        file_size_bytes,
        cached,
    }))
}

#[derive(Deserialize)]
pub struct LyricsQuery {
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    artist: Option<String>,
    #[serde(default)]
    album: Option<String>,
    #[serde(default)]
    duration: Option<u32>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LyricsResponse {
    synced: Option<String>,
    plain: Option<String>,
    source: String,
}

const LYRICS_TTL_SECS: i64 = 30 * 86400;

pub async fn lyrics(
    State(st): State<SharedState>,
    Path(video_id): Path<String>,
    Query(q): Query<LyricsQuery>,
) -> ApiResult<LyricsResponse> {
    let vid = video_id.clone();
    let now_ts = crate::models::now();
    let cached: Option<(Option<String>, Option<String>, String, i64)> = st
        .db
        .call(move |c| {
            use rusqlite::OptionalExtension;
            c.query_row(
                "SELECT synced, plain, source, fetched_at FROM lyrics_cache WHERE video_id=?1",
                [vid],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
        })
        .await?;
    if let Some((synced, plain, source, fetched_at)) = cached {
        if now_ts - fetched_at < LYRICS_TTL_SECS {
            return Ok(Json(LyricsResponse { synced, plain, source }));
        }
    }

    let db_track = st.db.get_track(&video_id).await.ok().flatten();
    let title = q
        .title
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| db_track.as_ref().map(|t| t.title.clone()))
        .unwrap_or_default();
    let artist = q
        .artist
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| db_track.as_ref().map(|t| t.artist.clone()))
        .unwrap_or_default();
    let album = q
        .album
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| db_track.as_ref().and_then(|t| t.album.clone()));
    let duration = q.duration.or_else(|| db_track.as_ref().and_then(|t| t.duration));

    let mut synced: Option<String> = None;
    let mut plain: Option<String> = None;
    let mut source = "none".to_string();

    if !title.is_empty() && !artist.is_empty() {
        if let Some((s, p)) = fetch_lrclib(&st.http, &title, &artist, album.as_deref(), duration).await {
            synced = s;
            plain = p;
            source = "lrclib".to_string();
        }
    }

    if synced.is_none() && plain.is_none() && sources::youtube_enabled(&st.db).await {
        let yt_id = if !sources::is_library_id(&video_id) && !resolver::is_deferred_id(&video_id) {
            Some(video_id.clone())
        } else if let Some(t) = &db_track {
            resolver::remembered(&st.db, &t.artist, &t.title).await.ok().flatten().flatten()
        } else {
            None
        };
        if let Some(id) = yt_id {
            if let Ok(Some(text)) = st.yt.lyrics(&id).await {
                plain = Some(text);
                source = "ytmusic".to_string();
            }
        }
    }

    // Cache hits for 30 days; cache misses for 1 day so retries happen sooner.
    let cache_ts = if source == "none" { now_ts - (LYRICS_TTL_SECS - 86400) } else { now_ts };
    let (v, s_c, p_c, src_c) = (video_id, synced.clone(), plain.clone(), source.clone());
    let _ = st
        .db
        .call(move |c| {
            c.execute(
                "INSERT INTO lyrics_cache(video_id, synced, plain, source, fetched_at) VALUES(?1,?2,?3,?4,?5)
                 ON CONFLICT(video_id) DO UPDATE SET synced=excluded.synced, plain=excluded.plain, source=excluded.source, fetched_at=excluded.fetched_at",
                rusqlite::params![v, s_c, p_c, src_c, cache_ts],
            )
        })
        .await;

    Ok(Json(LyricsResponse { synced, plain, source }))
}

async fn fetch_lrclib(
    http: &reqwest::Client,
    title: &str,
    artist: &str,
    album: Option<&str>,
    duration: Option<u32>,
) -> Option<(Option<String>, Option<String>)> {
    const UA: &str = "ytp/0.1 (https://github.com/Person1080p/ytplayer)";
    let clean_artist = artist
        .split([',', ';'])
        .next()
        .unwrap_or(artist)
        .trim();

    let mut params: Vec<(&str, String)> = vec![
        ("track_name", title.to_string()),
        ("artist_name", clean_artist.to_string()),
    ];
    if let Some(a) = album {
        params.push(("album_name", a.to_string()));
    }
    if let Some(d) = duration {
        params.push(("duration", d.to_string()));
    }

    if let Ok(resp) = http
        .get("https://lrclib.net/api/get")
        .header("user-agent", UA)
        .query(&params)
        .timeout(std::time::Duration::from_secs(8))
        .send()
        .await
    {
        if resp.status().is_success() {
            if let Ok(v) = resp.json::<serde_json::Value>().await {
                let s = v["syncedLyrics"].as_str().map(str::trim).filter(|x| !x.is_empty()).map(String::from);
                let p = v["plainLyrics"].as_str().map(str::trim).filter(|x| !x.is_empty()).map(String::from);
                if s.is_some() || p.is_some() {
                    return Some((s, p));
                }
            }
        }
    }

    // Fallback to /api/search
    let q = format!("{clean_artist} {title}");
    let resp = http
        .get("https://lrclib.net/api/search")
        .header("user-agent", UA)
        .query(&[("q", q)])
        .timeout(std::time::Duration::from_secs(8))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let arr = resp.json::<serde_json::Value>().await.ok()?;
    let items = arr.as_array()?;
    let norm_title = matching::normalize(title);
    let norm_artist = matching::primary_artist(artist);

    let mut best: Option<(f32, Option<String>, Option<String>)> = None;
    for item in items {
        let s = item["syncedLyrics"].as_str().map(str::trim).filter(|x| !x.is_empty()).map(String::from);
        let p = item["plainLyrics"].as_str().map(str::trim).filter(|x| !x.is_empty()).map(String::from);
        if s.is_none() && p.is_none() {
            continue;
        }
        let it_title = item["trackName"].as_str().unwrap_or_default();
        let it_artist = item["artistName"].as_str().unwrap_or_default();
        let it_dur = item["duration"].as_f64().map(|d| d.round() as u32);
        let ts = matching::similarity(&norm_title, &matching::normalize(it_title));
        let as_ = matching::similarity(&norm_artist, &matching::primary_artist(it_artist));
        let mut score = ts * 0.6 + as_ * 0.4;
        if let (Some(d1), Some(d2)) = (duration, it_dur) {
            let diff = d1.abs_diff(d2);
            if diff <= 3 {
                score += 0.15;
            } else if diff > 25 {
                score -= 0.2;
            }
        }
        if s.is_some() {
            score += 0.1; // prefer synced lyrics
        }
        if score >= 0.65 && best.as_ref().is_none_or(|b| score > b.0) {
            best = Some((score, s, p));
        }
    }
    best.map(|(_, s, p)| (s, p))
}

#[derive(Deserialize)]
pub struct SearchAllQuery {
    q: String,
    /// artists | albums | songs (default: everything)
    #[serde(default)]
    filter: Option<String>,
}

/// Search across songs, artists, albums, videos and playlists (or one kind with `filter`).
pub async fn search_all(State(st): State<SharedState>, Query(q): Query<SearchAllQuery>) -> ApiResult<SearchResults> {
    if q.q.trim().is_empty() {
        return Ok(Json(SearchResults::default()));
    }
    if !sources::youtube_enabled(&st.db).await {
        // Songs only: the libraries have no artist or album pages.
        let songs = match q.filter.as_deref() {
            None | Some("songs") => sources::search_library(&st, &q.q, 50).await,
            _ => Vec::new(),
        };
        return Ok(Json(SearchResults { songs, ..Default::default() }));
    }
    let res = match q.filter.as_deref() {
        Some("songs") => st.yt.search_songs(&q.q, 30).await.map(|songs| SearchResults { songs, ..Default::default() }),
        f => st.yt.search_all(&q.q, f).await,
    };
    let res = match res {
        Ok(r) => r,
        Err(e) => {
            tracing::warn!("youtube search failed, searching the libraries and the audio cache: {e:#}");
            return Ok(Json(offline_search(&st, &q.q, &format!("{e:#}")).await));
        }
    };
    let mut tracks = res.songs.clone();
    tracks.extend(res.top.iter().filter_map(|t| t.track.clone()));
    st.db.upsert_tracks(tracks).await?;
    Ok(Json(res))
}

/// Songs that play without YouTube: from the library sources, and songs with an MP3 in the
/// audio cache.
async fn offline_search(st: &SharedState, query: &str, error: &str) -> SearchResults {
    let words: Vec<String> = matching::normalize(query).split_whitespace().map(String::from).collect();
    let matches = |t: &Track| {
        let hay = matching::normalize(&format!("{} {} {}", t.artist, t.title, t.album.as_deref().unwrap_or_default()));
        words.iter().all(|w| hay.contains(w.as_str()))
    };

    let mut songs = sources::search_library(st, query, 50).await;
    let mut seen: HashSet<String> = songs.iter().map(sources::name_key).collect();
    for vid in st.audio_cache.fresh_ids() {
        let Ok(Some(t)) = st.db.get_track(&vid).await else { continue };
        // A library has it already: the library plays better.
        if matches(&t) && seen.insert(sources::name_key(&t)) {
            songs.push(t);
        }
    }
    let brief = error.lines().next().unwrap_or(error).chars().take(160).collect::<String>();
    SearchResults { songs, fallback: Some(brief), ..Default::default() }
}

fn valid_browse_id(id: &str) -> Result<(), AppError> {
    if id.is_empty() || id.len() > 64 || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
        return Err(AppError::bad("invalid id"));
    }
    Ok(())
}

pub async fn artist(State(st): State<SharedState>, Path(id): Path<String>) -> ApiResult<ArtistPage> {
    valid_browse_id(&id)?;
    require_youtube(&st).await?;
    let page = st.yt.artist(&id).await?;
    st.db.upsert_tracks(page.top_songs.clone()).await?;
    Ok(Json(page))
}

#[derive(Deserialize)]
pub struct ArtistLookup {
    name: String,
}

/// The artist page id for a name: `{ "id": "UC…" }` or `{ "id": null }`.
pub async fn artist_lookup(State(st): State<SharedState>, Query(q): Query<ArtistLookup>) -> ApiResult<serde_json::Value> {
    let name = q.name.trim();
    if name.is_empty() {
        return Err(AppError::bad("name required"));
    }
    require_youtube(&st).await?;
    Ok(Json(serde_json::json!({ "id": st.yt.artist_id_for(name).await? })))
}

#[derive(Deserialize)]
pub struct GridQuery {
    id: String,
    #[serde(default)]
    params: Option<String>,
}

/// A grid page, e.g. an artist's full discography (the "See all" of Albums / Singles).
pub async fn browse_grid(State(st): State<SharedState>, Query(q): Query<GridQuery>) -> ApiResult<GridPage> {
    valid_browse_id(&q.id)?;
    require_youtube(&st).await?;
    Ok(Json(st.yt.browse_grid(&q.id, q.params.as_deref()).await?))
}

// ---- a song's YouTube match ---------------------------------------------------------------

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct YoutubeMatch {
    /// `self`: a YouTube song playing from its own video (`track`); `picked`: a YouTube song playing
    /// from another video you picked (`track`); `matched`: a song from elsewhere playing from
    /// `track`; `none`: looked up and nothing found; `unknown`: not looked up yet (it is when it
    /// first plays); `plex`: a Plex-only song; `library`: a song only in Jellyfin or the local folder.
    kind: &'static str,
    track: Option<Track>,
    /// Nothing can play the song right now.
    missing: bool,
}

async fn youtube_match_of(st: &SharedState, video_id: &str) -> Result<YoutubeMatch, AppError> {
    let missing = crate::services::missing::list(st).await.iter().any(|m| m == video_id);
    if plex::is_plex_id(video_id) {
        return Ok(YoutubeMatch { kind: "plex", track: None, missing });
    }
    if sources::is_library_id(video_id) {
        return Ok(YoutubeMatch { kind: "library", track: None, missing });
    }
    if !resolver::is_deferred_id(video_id) {
        if let Some(target) = crate::services::resolver::video_override(&st.db, video_id).await? {
            return Ok(YoutubeMatch { kind: "picked", track: st.db.get_track(&target).await?, missing });
        }
        return Ok(YoutubeMatch { kind: "self", track: st.db.get_track(video_id).await?, missing });
    }
    let t = track_or_fetch(st, video_id).await?;
    Ok(match crate::services::resolver::remembered(&st.db, &t.artist, &t.title).await? {
        Some(Some(id)) => YoutubeMatch { kind: "matched", track: st.db.get_track(&id).await?, missing },
        Some(None) => YoutubeMatch { kind: "none", track: None, missing },
        None => YoutubeMatch { kind: "unknown", track: None, missing },
    })
}

/// Which YouTube video a song plays from (for songs from other services).
pub async fn youtube_match(State(st): State<SharedState>, Path(video_id): Path<String>) -> ApiResult<YoutubeMatch> {
    Ok(Json(youtube_match_of(&st, &video_id).await?))
}

#[derive(Deserialize)]
pub struct YoutubePick {
    track: Track,
}

/// Play a song from this YouTube video from now on (a YouTube song: instead of its own video).
pub async fn set_youtube_match(
    State(st): State<SharedState>,
    Path(video_id): Path<String>,
    Json(b): Json<YoutubePick>,
) -> ApiResult<YoutubeMatch> {
    require_youtube(&st).await?;
    if let Some(s) = sources::own_source(&video_id) {
        return Err(AppError::bad(format!("This song is only in {}", s.label())));
    }
    if resolver::is_deferred_id(&b.track.video_id) || sources::is_library_id(&b.track.video_id) {
        return Err(AppError::bad("Pick a YouTube video"));
    }
    st.db.upsert_tracks(vec![b.track.clone()]).await?;
    if resolver::is_deferred_id(&video_id) {
        let t = track_or_fetch(&st, &video_id).await?;
        crate::services::resolver::remember(&st.db, &t.artist, &t.title, &b.track.video_id).await?;
    } else {
        crate::services::resolver::set_video_override(&st.db, &video_id, Some(&b.track.video_id)).await?;
    }
    crate::services::missing::clear(&st, &video_id).await;
    Ok(Json(youtube_match_of(&st, &video_id).await?))
}

/// Forget a song's YouTube match and look again now (also past an earlier "nothing found"). A
/// YouTube song goes back to playing from its own video.
pub async fn retry_youtube_match(State(st): State<SharedState>, Path(video_id): Path<String>) -> ApiResult<YoutubeMatch> {
    require_youtube(&st).await?;
    if let Some(s) = sources::own_source(&video_id) {
        return Err(AppError::bad(format!("This song is only in {}", s.label())));
    }
    if !resolver::is_deferred_id(&video_id) {
        crate::services::resolver::set_video_override(&st.db, &video_id, None).await?;
        crate::services::missing::clear(&st, &video_id).await;
        return Ok(Json(youtube_match_of(&st, &video_id).await?));
    }
    let t = track_or_fetch(&st, &video_id).await?;
    let found = crate::services::resolver::resolve_opts(&st.yt, &st.db, &t.artist, &t.title, t.duration, true).await?;
    match found {
        Some(_) => crate::services::missing::clear(&st, &video_id).await,
        None => crate::services::missing::mark(&st, &video_id, "no match on YouTube").await,
    }
    Ok(Json(youtube_match_of(&st, &video_id).await?))
}

/// Songs nothing can play right now (shown with a mark on their artwork).
pub async fn missing(State(st): State<SharedState>) -> ApiResult<Vec<String>> {
    Ok(Json(crate::services::missing::list(&st).await))
}

/// YouTube videos only (for picking a song's audio by hand: uploads that aren't in the song catalogue).
pub async fn search_videos(State(st): State<SharedState>, Query(q): Query<SearchQuery>) -> ApiResult<Vec<Track>> {
    if q.q.trim().is_empty() {
        return Ok(Json(vec![]));
    }
    require_youtube(&st).await?;
    let tracks = st.yt.search_videos(&q.q, q.limit.unwrap_or(20)).await?;
    st.db.upsert_tracks(tracks.clone()).await?;
    Ok(Json(tracks))
}

#[derive(Deserialize)]
pub struct LibrarySearchQuery {
    q: String,
}

/// Songs from every library source that's on (Plex, Jellyfin, local folder), in priority
/// order, under their source-only ids. Never asks YouTube.
pub async fn library_search(State(st): State<SharedState>, Query(q): Query<LibrarySearchQuery>) -> ApiResult<Vec<Track>> {
    Ok(Json(sources::search_library(&st, q.q.trim(), 50).await))
}
