# YTP Music iOS: port spec for the server's logic (everything except stream.rs and the UI)

Source of truth: `server/src/**` as of commit d8530fd. This document lets you port to Swift without reading the Rust. Rust file names are given in `(file.rs)` where useful. Playback/stream resolution (`routes/stream.rs`, `services/ytdlp.rs`, `services/audiocache.rs`) and the UI belong to other specs; the interfaces this spec expects from them are in section 0.3.

Conventions: "KEEP" = port as is, "ADAPT" = same behaviour, different mechanics, "DROP" = does not exist on iOS.

---

## 0. Architecture of the standalone app

### 0.1 Mapping: server concept to iOS concept

| Server | iOS |
|---|---|
| axum HTTP routes consumed by the web UI | Swift service objects with async methods (`LibraryService`, `QueueService`, ...). The UI calls them directly; no HTTP server, no JSON round trip. Keep the JSON shapes of section 1 as the Codable model types so persisted blobs and test fixtures are identical. |
| SQLite `ytp.sqlite3` in `YTP_DATA_DIR` | SQLite in Application Support (section 4). |
| `settings` table incl. secrets (cookie, Plex token, Last.fm session...) | Secrets move to Keychain (section 3.4); non-secret settings stay in the `settings` table. |
| `AppState` singletons (`yt`, `plex`, `jellyfin`, `lastfm`, `queue`, `sessions`) | One `AppCore` actor graph created at launch. |
| SSE `/api/events` (queue, import, scrobbled, profile, missing, player) | `AsyncStream`/Combine publishers (`@Observable` stores). No cross-device sync. |
| tokio background loops | Section 10. |
| `ytlog` request log | Optional: in-app ring buffer debug log (DROP the file and the UI unless wanted). |

### 0.2 Suggested Swift package layout (testable on Linux)

```
YTPCore (SwiftPM library, no UIKit/WebKit/Security imports; builds on Linux)
  Models/           Track, HomeItem, Shelf, SearchResults, ArtistPage, QueueState ...
  InnerTube/        InnerTubeClient (transport, auth, pacing), Parsers (pure functions over JSON), Endpoints
  Matching/         normalize, similarity, score, looksLive
  Store/            Database (GRDB), repositories, migrations
  Queue/            QueueState (pure value type with mutations)
  Import/           Text/CSV, FileImport (zip/gzip/plist/sqlite/json/m3u), Importer job runner, LastFmSyncPlanner
  Sources/          PlexClient, JellyfinClient, SourceRegistry
  LastFm/           LastFmClient, Signer
  Playback/         PlaybackReporter (scrobble/history rules)
  Auth/             SAPISIDHash, CookieHeader builder, CookieStore protocol
YTPApp (iOS target): WKWebView login, Keychain impl of CookieStore/SecretStore, BGTaskScheduler, UI
```

Platform abstraction protocols implemented by the app (faked in tests): `SecretStore` (get/set/delete string), `HTTPTransport` (wraps URLSession; on Linux `FoundationNetworking`), `Clock`, `RandomSource`.

Dependencies (SwiftPM): GRDB.swift (SQLite; builds on Linux against system libsqlite3, or use `GRDB` with `SQLCipher`-free default), `swift-crypto` (`import Crypto`: `Insecure.SHA1`, `Insecure.MD5`, `SHA256`; CryptoKit is not on Linux), SWCompression (zip + gzip, pure Swift, Linux ok; alternative ZIPFoundation). No CSV library: write a small RFC 4180 parser (section 7.2). plist: `PropertyListSerialization` (supports binary and XML plists on both Apple and Linux). If dependencies are a problem: raw `sqlite3` C API behind a 100-line wrapper works; the schema and queries below are plain SQL.

### 0.3 Interfaces with the other agents

- Stream/playback agent consumes: `AudioSourcePlanner.plan(videoId) -> [Source]` (section 8.3), `PlexClient.streamURL(track, budgetKbps)`, `JellyfinClient.streamURL(...)`, `MissingAudioStore.mark/clear/list`, `Resolver.deferredYouTubeId(videoId)` (resolves `song_/spotify_/local_` ids to a YouTube video id), `Resolver.videoOverride(videoId)`, `InnerTubeClient.player(videoId)` body builder + signature timestamp (section 2.9) and `signedIn`/cookie header builder (section 2.1). It calls `PlaybackReporter.handle(event)` (section 5.5) for start/progress/end.
- UI consumes the services in section 1's "iOS replacement" column.

### 0.4 ID formats (used everywhere as `Track.videoId`, the canonical key)

| Prefix | Meaning | Validation |
|---|---|---|
| (none) | YouTube video id | 11 chars `[A-Za-z0-9_-]` |
| `plex_<ratingKey>` | Plex-only song | key = 1 to 15 digits |
| `jf_<32 hex>` | Jellyfin-only song | exactly 32 hex digits, lowercase, no dashes |
| `spotify_<22 base62>` | Spotify playlist song, matched to audio when it plays | 22 alnum chars |
| `song_<16 hex>` | Song added by an import without YouTube lookup: `"song_" + hex(sha256(key))[0..8 bytes]` where `key = primaryArtist(artist) + "|" + normalize(title)` (16 hex chars) | |
| `local_<16 hex>` | Song from a device music folder (web app only); treated like `song_` | |

"Deferred ids" = `spotify_`, `song_`, `local_`. "Library ids" = `plex_`, `jf_` (never go to YouTube).

---

## 1. HTTP API inventory

All routes are under `/api`. Middleware, in order: `tag_origin` (request log label), `require_auth` (optional shared secret `YTP_ACCESS_TOKEN`; `Authorization: Bearer`, cookie `ytp_token`, or `?token=`; 401 `{"error":"unauthorized"}`), except `/auth/*`. Unknown API path: 404 `{"error":"no such API endpoint (is the server up to date?)"}`.

Error envelope for every route: `{"error": "<message>"}`. Status mapping (error.rs): `BadRequest` 400, `NotFound` 404 (`"not found"`), `NotConfigured` 412 (Precondition Failed), anything else 500. iOS: model as `enum AppError: Error { badRequest(String), notFound, notConfigured(String), other(Error) }`; the UI shows the message. `NotConfigured` is used for "YouTube is turned off in Settings -> Audio sources", "Connect Plex/Jellyfin/Last.fm in Settings first", "Add your YouTube Music cookie in Settings first".

Shared JSON types (models.rs, camelCase):

```
Track      { videoId, title, artist, album?, duration? (seconds, u32), thumbnail? }
HomeItem   { kind: "song"|"video"|"playlist"|"album"|"artist", title, subtitle, thumbnail?, videoId?, playlistId?, browseId?, track? }
Shelf      { title, items: [HomeItem] }
SearchResults { top?: HomeItem, songs:[Track], artists:[HomeItem], albums:[HomeItem], playlists:[HomeItem], videos:[Track], fallback?: string }
BrowseRef  { browseId, params? }
ArtistShelf{ title, items:[HomeItem], more?: BrowseRef }
ArtistPage { id, name, thumbnail?, description?, stats?, radioPlaylistId?, topSongs:[Track], songsPlaylistId?, shelves:[ArtistShelf] }
GridPage   { title, items:[HomeItem] }
HeaderInfo { title?, artist?, thumbnail? }       (NOT renamed: fields are already single words)
HomePage   { shelves:[Shelf], continuation? }    (served as {shelves, continuation?})
TrackPage  { tracks:[Track], continuation? }
```

Note: `Track.thumbnail` for Plex/Jellyfin songs is a server-relative path (`/api/plex/art?path=...`, `/api/jellyfin/art?id=...`). On iOS store instead a custom URL scheme or absolute URL (see section 8.4).

### 1.1 Music / browse

| Method + path | Params | Response | Errors | Behaviour | iOS |
|---|---|---|---|---|---|
| GET `/home` | `refresh` (any value: bypass cache) | `{shelves:[Shelf], continuation?}` | | YouTube on: `YtMusic.home(refresh)` (2.4), tracks of song items upserted into `tracks`. YouTube off: `recommend::library_home` (section 6.6), no continuation. | KEEP -> `HomeService.home(refresh:)` |
| GET `/home/more` | `token` (opaque `visitor|token`) | same as `/home` | 400 "invalid token" if no `|` or len>8192 | YouTube off: empty. | KEEP |
| GET `/discover` | | `{shelves}` | 412 YouTube off | `recommend::discover` (6.7). | KEEP |
| GET `/search` | `q`, `limit` (default 30) | `[Track]` | | empty q -> `[]`; YouTube off -> library search (8.5); else `search_songs` (2.2), upsert tracks. | KEEP |
| GET `/search/all` | `q`, `filter` = `artists`/`albums`/`songs`/none | `SearchResults` | 500 on unknown filter (bail) | empty q -> empty results. YouTube off -> songs from libraries only. `songs` filter -> `search_songs(q,30)` wrapped. On InnerTube failure: returns `offline_search` (library songs + songs whose MP3 is in the audio cache, all words must match normalized `artist title album`) with `fallback` = first line of error, max 160 chars. | KEEP (audio-cache part: ask the stream agent for `AudioCache.freshIds()`) |
| GET `/search/videos` | `q`, `limit` (20) | `[Track]` | 412 YouTube off | videos-only filter (2.2). | KEEP |
| GET `/artist/{id}` | id: 1-64 chars `[A-Za-z0-9_-]` | `ArtistPage` | 400 "invalid id"; 412; 500 "not an artist page" | 2.5. top songs upserted. | KEEP |
| GET `/artist-lookup` | `name` | `{id: "UC..."|null}` | 400 "name required"; 412 | artist-filter search; prefer exact normalized name match else first artist. | KEEP |
| GET `/browse/grid` | `id`, `params?` | `GridPage` | 400; 412 | 2.5 grid. | KEEP |
| GET `/radio/{video_id}` | | `[Track]` | | YouTube off: `library_for_track(seed,50)` with seed first. Normal YouTube id: `watch_playlist(videoId, limit 50)` (2.3). Library/deferred id: seed track + radio of its YouTube equivalent (`youtube_seed`), seed first, the YouTube equivalent removed. | KEEP |
| GET `/playlist/{id}` | | `[Track]` | 412 | id starting `MPSP` (podcast): newest episodes page only. Else `playlist_tracks(id, 500)` (2.6). Upsert tracks. | KEEP |
| GET `/playlist/{id}/info` | | `HeaderInfo` | 400 invalid id; 412 | 2.6 header. | KEEP |
| GET `/podcast/{id}` | | `TrackPage` | 400; 412 | 2.7. | KEEP |
| GET `/podcast/{id}/more` | `token` (len 1..8192) | `TrackPage` | 400; 412 | 2.7. | KEEP |
| GET `/recommendations/{video_id}` | `limit` (25) | `[Track]` | | `recommend::for_track`, excluding last 30 played ids (6.5). | KEEP |
| GET `/tracks/{video_id}` | | `Track` | 404 for deferred id not in DB; 412 library unreachable | `track_or_fetch`: DB first; deferred -> 404; `plex_` -> Plex metadata; `jf_` -> Jellyfin; YouTube on -> `song_info` (player endpoint, 2.9); YouTube off -> 404. Result upserted. | KEEP |
| GET `/tracks/{video_id}/source` | quality params | `SourceInfo {source, plex?, kbps?, item?}` | | STREAM AGENT. | stream agent |
| GET `/tracks/{video_id}/youtube` | | `{kind, track?, missing}` | | `kind`: `plex`, `library`, `picked` (override target), `self`, `matched` (deferred song matched; `track` = YouTube track), `none` (looked up, nothing; remembered negative), `unknown` (never looked up). `missing` = id in `missing_audio`. | KEEP |
| PUT `/tracks/{video_id}/youtube` | body `{track: Track}` | same as above | 400 "This song is only in <Source>"; 400 "Pick a YouTube video"; 412 | Upsert track; deferred id -> `resolver.remember(artist,title,pickedVideoId)` (lookup_cache); YouTube id -> `video_overrides` row; clears missing. | KEEP |
| POST `/tracks/{video_id}/youtube/retry` | | same | 400; 412 | YouTube id: delete override, clear missing. Deferred: `resolve_opts(force=true)`; found -> clear missing, else mark missing `"no match on YouTube"`. | KEEP |
| GET `/missing` | | `[videoId]` | | `missing_audio` ids. | KEEP |
| GET `/history` | | `[{playedAt, source, scrobbled:Bool, track}]` | | Active profile, `ORDER BY played_at DESC LIMIT 200`, joined with `tracks` (4.3). | KEEP |
| POST `/playback` | `PlaybackEvent {sessionId, track, event: "start"|"progress"|"end", position (s, double), duration?, source?}` | `{ok:true, player: deviceId|null}` | | Section 5.5. `player` is the cross-device claim: DROP the field. | ADAPT -> `PlaybackReporter.handle` |
| GET `/sources/search` | `q` | `[Track]` | | `search_library(q, 50)` (8.5). | KEEP |
| GET `/stream/{id}`, `/stream/{id}/hls.m3u8`, `/stream/{id}/seg` | | audio | | STREAM AGENT. | stream agent |
| GET `/art?u=` | image URL | image bytes | 400 "not an artwork url" | Allowed hosts (suffix match): `googleusercontent.com`, `ggpht.com`, `ytimg.com`, `lastfm.freetls.fastly.net`, `last.fm`; https only; max 5 MiB; must sniff as image (jpeg/png/webp/gif magic); disk cache by `sha256(url)`. | ADAPT: use `URLCache`/Nuke-style image cache directly against the artwork host; no allow-list needed (not an open proxy). Keep the `upscaleThumb` rewrite (2.8). |

### 1.2 Queue (section 5 has the semantics)

All mutate, then persist (`version += 1`), broadcast, then maybe autofill. Response is the whole `Queue {items:[{uid, track, auto}], index, autoplay, version, profile}`.

| Method + path | Body | Behaviour | iOS |
|---|---|---|---|
| GET `/queue` | | current queue | KEEP (`QueueService.state`) |
| POST `/queue/add` | `{tracks:[Track], at?: "next"|"end"|"now"}` default `end` | upsert tracks; `Queue.add` | KEEP |
| POST `/queue/replace` | `{tracks, index?=0}` | `Queue.replace` | KEEP |
| POST `/queue/radio` | `{track}` | upsert; `exclude = last 20 played ids`; `tracks = [track] + recommend.for_track(track, 30, exclude)`; replace index 0; `autoplay = true` | KEEP |
| POST `/queue/index` | `{index}` | 400 "index out of range" if `index >= items.len` | KEEP |
| POST `/queue/move` | `{from, to}` | `Queue.move_item` (no-op if out of range or equal) | KEEP |
| POST `/queue/remove` | `{uid}` | `Queue.remove` | KEEP |
| POST `/queue/clear` | `{all?:false}` | all -> clear everything and index 0; else keep only the current item and earlier (truncate to `index+1`) | KEEP |
| POST `/queue/shuffle` | | shuffle items after current | KEEP |
| POST `/queue/autoplay` | `{enabled}` | set flag; when turning off, drop `auto` items after the current one | KEEP |
| POST `/player/claim` | `{deviceId}` | multi-device "who plays" | DROP |
| GET `/events` | SSE | stream of `ServerEvent` | DROP (replace with observation) |

### 1.3 Saved playlists (playlists.rs)

| Method + path | Request | Response | Behaviour | iOS |
|---|---|---|---|---|
| GET `/playlists` | | `[{id:Int, name, count, updatedAt, thumbnail?}]` | ordered by `updated_at DESC`; count and thumbnail (first item's track thumbnail) via subqueries (4.3) | KEEP |
| POST `/playlists` | `{name, tracks?:[Track]}` | `{id, name, tracks}` | 400 "name required" if blank after trim; upsert tracks; insert playlist and items at pos 0..n in a transaction | KEEP |
| GET `/playlists/{id}` | | `{id, name, tracks}` | 404; tracks via inner join with `tracks` ordered by pos (items whose track row is missing are silently omitted) | KEEP |
| PUT `/playlists/{id}` | `{name?, tracks?, append?}` | `{id,name,tracks}` | rename if non-empty; `tracks` = delete all items and reinsert; `append` = insert at `MAX(pos)+1...`; always `updated_at=now`; returns GET result | KEEP |
| DELETE `/playlists/{id}` | | `{ok:true}` | cascade delete items | KEEP |
| GET `/linked-playlists` | | `[{id, title, subtitle?, thumbnail?, addedAt}]` | `ORDER BY added_at DESC` | KEEP |
| POST `/linked-playlists` | `{id, title, subtitle?, thumbnail?}` | the saved row | 400 "invalid playlist id" if empty, >128, or chars outside `[A-Za-z0-9_-]`; blank title -> "Playlist"; `added_at = now`; upsert (keeps old `added_at`) | KEEP |
| DELETE `/linked-playlists/{id}` | | `{ok}` | | KEEP |
| GET `/spotify-playlists` | | `[{id,name,owner?,thumbnail?,count,syncedAt}]` | by `added_at DESC` | KEEP (7.8) |
| POST `/spotify-playlists` | `{url}` | `SpotifyPlaylist` | 400 "That isn't a Spotify playlist link (open.spotify.com/playlist/...)" | KEEP |
| GET `/spotify-playlists/{id}` | `refresh?` | `SpotifyPlaylist` | 404; resync if `now - syncedAt >= 3600` or `refresh` | KEEP |
| DELETE `/spotify-playlists/{id}` | | `{ok}` | | KEEP |
| POST `/spotify-playlists/{id}/export` | `{csv}` (body limit 32 MiB) | `SpotifyPlaylist` | 400 messages in 7.8 | ADAPT: document picker supplies the CSV |
| PUT `/spotify/export-dir` | `{dir}` | | Downloads-folder watcher | DROP |

### 1.4 Library, imports

| Method + path | Request | Response | Behaviour | iOS |
|---|---|---|---|---|
| GET `/library/liked` | `provider?`, `status?`, `q?` | `[{id, provider, title, artist, album?, status, track?}]` | SQL in 4.3: filter provider, status (`unmatched` also matches `error`), `title LIKE %q% OR artist LIKE %q%`; `ORDER BY added_at DESC, id DESC LIMIT 5000`; LEFT JOIN `tracks` for `track` | KEEP |
| POST `/library/liked` | `{track}` | `{ok}` | `add_to_library`: upsert track; insert `liked(provider='local', provider_id=videoId, video_id=videoId, status='matched')` ON CONFLICT DO NOTHING | KEEP |
| DELETE `/library/liked/{id}` | numeric row id | `{ok}` | | KEEP |
| POST `/library/liked/{id}/match` | `{track}` | `{ok}` | upsert track; `liked.video_id = track.videoId, status='manual'`; then `resolver.remember(artist, title, videoId)`; 404 if row missing | KEEP |
| GET `/library/ids` | | `[videoId]` | `SELECT DISTINCT video_id FROM liked WHERE video_id IS NOT NULL` | KEEP |
| POST `/library/rematch` | | `{jobId}` | 7.9 | KEEP |
| POST `/import/lastfm` | | `{jobId}` | 412 if Last.fm not connected; one-way loves -> library (9.6) | KEEP |
| POST `/library/sync-lastfm` | | `{jobId}` | two-way (9.6) | KEEP |
| GET `/tracks/{video_id}/liked` | | `{inLibrary, lastfmLoved?, liked}` | `liked = inLibrary || lastfmLoved == true`; `lastfmLoved` from `track.getInfo` userloved (null if unknown) | KEEP |
| PUT `/tracks/{video_id}/liked` | `{liked, track}` | same | add/remove from library; if Last.fm session exists AND pref `prefs.love_on_lastfm` (default on) AND active profile is main: love/unlove (failure logged, not an error) | KEEP |
| GET `/import/jobs` | | last 20 jobs `[{id, provider, status, total, done, matched, error?, note?, startedAt, finishedAt?}]` | `ORDER BY id DESC LIMIT 20` | KEEP |
| POST `/import/ytmusic` | | `{jobId}` | 412 YouTube off; 412 "Add your YouTube Music cookie in Settings first" | 7.1 | KEEP |
| POST `/import/deezer` | `{userId, accessToken?}` | `{jobId}` | 400 "Deezer user id required" | 7.3 | KEEP |
| POST `/import/text` | `{content, provider?="file", lazy?=false}` | `{jobId}` | 400 "No tracks found. Use a CSV export or 'Artist - Title' lines." | 7.2 | ADAPT (document picker -> read text) |
| POST `/import/file` | raw bytes body (limit 128 MiB); query `provider?`, `name?`, `lazy?` | `{jobId}` | 400 with parse error | 7.4 | ADAPT (document picker -> `Data`) |

### 1.5 Settings / connections (settings.rs)

| Method + path | Request | Response | iOS |
|---|---|---|---|
| GET `/status` | | big status object (see below) | ADAPT: a local `SettingsStore`/`ConnectionsViewModel` built from the same facts |
| PUT `/prefs` | `Prefs` | `Prefs` | KEEP as `SettingsStore.update(prefs)` with the same validation (6.2) |
| POST `/ytdlp/update` | | | DROP |
| GET/DELETE `/logs/youtube`, GET `/logs/youtube/file` | | | DROP (optional in-app debug log) |
| PUT `/ytmusic/cookie` | `{cookie}` | `{ok, account}` | ADAPT: called by the WKWebView login with the harvested cookie header (section 3). Keep the validation: strip a leading `Cookie:`/`cookie:`; require substring `SAPISID`; verify with `account/account_menu` before saving, restore the previous cookie on failure. 400 messages: "Cookie must contain SAPISID / __Secure-3PAPISID (...)", "YouTube didn't accept this sign-in: <err>", "This sign-in has expired or was signed out - YouTube treats it as a logged-out visitor." |
| DELETE `/ytmusic/cookie` | | `{ok}` | KEEP (sign out: delete cookie secrets + `ytmusic.cookie*` settings; reset session state; also clear WKWebsiteDataStore) |
| POST `/ytmusic/import-browser`, POST `/ytmusic/sync` | | | DROP (Firefox/Chrome cookie import via yt-dlp). Replaced by 3.3 "refresh from the web view". |
| PUT `/lastfm/keys` | `{apiKey, apiSecret}` | `{ok}` | KEEP (Keychain) |
| GET `/lastfm/login` | `callback` | `{url}` (412 if keys missing) | ADAPT (9.2) |
| POST `/lastfm/session` | `{token}` | `{ok, username}` | KEEP (`auth.getSession`) |
| DELETE `/lastfm` | | `{ok}` | KEEP |
| POST `/plex/pin` | | `{id, code, authUrl}` | KEEP (8.1) |
| GET `/plex/pin/{id}` | | `{authorized}` | KEEP |
| GET `/plex/servers` | | `[{name, clientIdentifier, accessToken, owned, connections:[{uri,local,relay}]}]` | KEEP |
| PUT `/plex/server` | `{url, token}` | `{ok, machineIdentifier}` | KEEP |
| DELETE `/plex` | | `{ok}` | KEEP |
| GET `/plex/search` | `q` | `[Track]` (ids `plex_...`) | KEEP; 412 when not connected |
| GET `/plex/matches/{video_id}` | | `{mode:"auto"|"picked"|"off", current?, candidates:[{track, score, live}]}` | KEEP (8.2) |
| PUT `/plex/matches/{video_id}` | `{ratingKey}` | `PlexTrack {ratingKey, partKey, codec?, title, artist}` | KEEP; 400 "that song is already a Plex track"; clears missing |
| DELETE `/plex/matches/{video_id}` | `mode?` = `off`/`auto` | `{ok}` | KEEP; 400 unknown mode |
| GET `/plex/art` | `path` | image | ADAPT (8.4) |
| PUT `/jellyfin/server` | `{url, username, password}` | `JellyfinInfo {connected, url?, serverName?, user?}` | KEEP (8.6) |
| DELETE `/jellyfin` | | `{ok}` | KEEP |
| GET `/jellyfin/search` | `q` | `[Track]` (`jf_...`) | KEEP |
| GET/PUT/DELETE `/jellyfin/matches/{video_id}` | PUT `{itemId}` | like Plex; PUT returns `JellyfinTrack {itemId, codec?, title, artist}` | KEEP |
| GET `/jellyfin/art` | `id` | image | ADAPT |
| GET `/profile` | | `{active, freshPlays, freshStartedAt?}` | KEEP (6.4) |
| PUT `/profile` | `{active: "main"|"fresh"}` | `ProfileInfo` | KEEP; 400 'profile must be "main" or "fresh"' |
| POST `/profile/fresh/reset` | | `ProfileInfo` | KEEP |
| POST `/auth/login`, GET `/auth/check` | | | DROP (shared-secret gate) |

`GET /status` fields, and their iOS equivalent:

```
ytdlp {path, version}                    DROP
ytmusic {authenticated, activeNow, source, account, syncedAt, syncError, expiredSince, signinBrowserUrl}
        authenticated = saved cookie contains SAPISID; activeNow = authenticated AND profile is main
        source "manual"|"browser:<name>" -> iOS: "webview"; syncedAt = ytmusic.cookie_synced_at;
        expiredSince = ytmusic.session_expired; signinBrowserUrl DROP
plex {connected, enabled, url, loggedIn}  enabled = connected AND plex in the sources order list
lastfm {configured, keysFromEnv, connected, username}   keysFromEnv DROP
spotify {exportDirs, exportDirSet}        DROP
deezer {userId}
jellyfin JellyfinInfo
prefs Prefs, audioCache Stats (stream agent), tailscale DROP, publicUrl DROP, version (commit/build info: use Bundle version)
```

### 1.6 Server-only items (DROP list)

Tailscale (`services/tailscale.rs`, `tsnet-ffi`, README sections, `TS_*` env), the access token gate (`YTP_ACCESS_TOKEN`, `/auth/*`), SSE `/events` and `ServerEvent`s, `/player/claim`, `/ytdlp/update`, yt-dlp binary management (`ytdlp.rs`; stream agent decides what replaces it), ffmpeg/MP3 audio cache (stream agent), `/logs/youtube*` + `ytlog` file, `/ytmusic/import-browser` and `/ytmusic/sync` (browser cookie jar via yt-dlp), `spotify::spawn_export_watcher` + `/spotify/export-dir` (Downloads folder pickup), the Firefox sign-in container and `YTP_SIGNIN_BROWSER_URL`, SPA static serving (`YTP_WEB_DIR`), `base_url` for OAuth callbacks (replaced by a custom URL scheme), `docker-compose.yml`, `GET /status.version` build.rs git info.

Env/config values mapping (config.rs): `YTP_DATA_DIR` -> Application Support dir; `LASTFM_API_KEY/SECRET` -> user-entered, stored in Keychain; everything else DROP.

---

## 2. YouTube Music InnerTube (ytmusic.rs): exhaustive spec

This section is what to port first. Everything below is what the server actually sends today. Section 2.12 lists calls the server does NOT make that a native app might want; those are unverified suggestions.

### 2.1 Transport, client context, headers, auth

Base: `POST https://music.youtube.com/youtubei/v1/<endpoint>?alt=json&prettyPrint=false`. No `key=` query parameter is used (auth is by cookie or none).

Body is JSON; the client sets `body["context"]` for every call (overwriting any existing `context`):

```json
"context": {
  "client": {
    "clientName": "WEB_REMIX",
    "clientVersion": "1.YYYYMMDD.01.00",
    "hl": "en",
    "gl": "US",
    "visitorData": "<only when set, see below>"
  },
  "user": {}
}
```

`clientVersion` is computed at call time as the date of YESTERDAY (UTC) formatted `1.%Y%m%d.01.00` (e.g. on 2026-11-30: `1.20261129.01.00`). Formula: `days = floor(now / 86400) - 1`; convert to civil date with Howard Hinnant's algorithm (`civil_from_days`, tests: day 0 -> 1970-01-01, day 20397 -> 2025-11-05). In Swift just use a UTC `Calendar`.

Headers (all calls):
```
user-agent: Mozilla/5.0 (X11; Linux x86_64; rv:132.0) Gecko/20100101 Firefox/132.0
accept: */*
origin: https://music.youtube.com
x-origin: https://music.youtube.com
referer: https://music.youtube.com/
x-goog-authuser: 0
content-type: application/json
```
Timeout 20 s per request; `Accept-Encoding: gzip` (URLSession does this by default).

iOS note on the user agent: the server uses a Firefox/Linux UA for all InnerTube calls. Keep that for parity (it is known to work), or use the exact same UA string that the login WKWebView used (section 3.2) if testing shows a session is bound to the UA. Make it a single constant `InnerTube.userAgent`.

Credentials, per call (`Creds`):

1. `Cookie(String)`: signed in (profile `main` and a saved cookie). Adds
   - `authorization: SAPISIDHASH <ts>_<sha1hex>` (below), only if a SAPISID is found,
   - `cookie: <saved cookie header>`.
2. `Anonymous`: profile `main` without a cookie, or any call made with `auth=false`: no cookie, no authorization.
3. `Visitor(Option<String>)`: profile `fresh` (section 6.4): the saved id from setting `profile.fresh.visitor`. With `Some(v)`: header `x-goog-visitor-id: v` and `context.client.visitorData = v`. With `None`: nothing is sent; after the first successful response store `responseContext.visitorData` into `profile.fresh.visitor`.

If the body already carries `context.client.visitorData` (continuations: see 2.4) it is kept and also sent as header `x-goog-visitor-id` (unless the creds were `Visitor(Some)`, which wins).

All calls made through `post(endpoint, body, auth: true)` resolve creds from the active profile as above; `auth:false` is never used by the server today (every call passes `true`; the "Anonymous" case arises when no cookie is saved). Treat "has cookie" as the only switch.

SAPISID extraction: parse the cookie header `name=value; name=value`; use `__Secure-3PAPISID` if present, else `SAPISID`; none -> no authorization header (and the cookie does not count as signed in: `is_authenticated` = a SAPISID is found).

SAPISIDHASH:
```
ts   = unix seconds now
hash = lowercase hex( SHA1( "\(ts) \(sapisid) https://music.youtube.com" ) )
Authorization: SAPISIDHASH \(ts)_\(hash)
```
Test vector (fake sid): `SHA1("1700000000 FAKESAPISID https://music.youtube.com")` = `97a906f02d5c2584de0ad180632e8ecfda911172` so the header would be `SAPISIDHASH 1700000000_97a906f02d5c2584de0ad180632e8ecfda911172`. (The origin in the hash is always `https://music.youtube.com`, also for the history ping.)

Session expiry detection: YouTube does not reject a bad cookie; it answers as signed out. For every response received with `Cookie` creds: read `responseContext.serviceTrackingParams[*].params[*]` where `key == "logged_in"`, value `"1"` = signed in, anything else = signed out. Keep an in-memory tri-state (unknown/in/out). On change to "out" and no `ytmusic.session_expired` setting: save `ytmusic.session_expired = <unix seconds>` and log a warning. On change to "in": delete that setting. A newly saved cookie resets the tri-state to unknown and deletes the setting. The Settings screen shows "expired since" when the setting exists, and the app should prompt re-login.

Account check (`account_name`, used to verify a cookie): `POST account/account_menu` with body `{}` always with the SAVED cookie (even in the fresh profile). Find the first `activeAccountHeaderRenderer` anywhere in the response; account label = `text(accountName)` and `text(channelHandle)`: both -> `"Name (@handle)"`, name only, handle only, else `"your Google account"`. If no `activeAccountHeaderRenderer` -> signed out (treat as "expired or signed out").

### 2.2 Failure handling, retries, rate limiting, pacing

`send_once` outcomes:
- Network error / timeout / body-read error -> `Retryable`.
- HTTP 429, or HTTP 403 whose body contains the text `Sorry` -> `RateLimited` ("YouTube is temporarily rate-limiting this server (<status>); try again in a few minutes").
- Other non-2xx: 5xx -> `Retryable`, else `Fatal` (`"youtube music <endpoint> failed: <status> <first 300 chars>"`).

`post_with` loop. Request kind: "interactive" = made while a UI call waits for the answer; "background" = imports, sync, retries, autofill, cookie sync (everything spawned). Pace setting `prefs.import_pace`: `original|normal|slow|very_slow` (default `slow`); base gap ms = 0 / 3000 / 6000 / 12000.

- `original = !interactive && pace == original`: no waiting, no retries (max 0/0).
- `max_blocked = original ? 0 : interactive ? 1 : 4`; `max_retries` the same numbers.
- Each attempt: if not original, wait for global cooldown; if background and not original, wait for the pacer.
- On success: reset `strikes = 0`, `adjust_pace(refused: false)`, and for `Visitor(None)` store the visitor id.
- `RateLimited` and `attempt < max_blocked`: `n = strikes++`, `adjust_pace(true)`, `secs = [3,15,60,120,300][min(n,4)]`, start global cooldown for `secs` (extend only if later than the current one), attempt++, loop. Interactive requests never wait on a cooldown longer than 5 s.
- `RateLimited` otherwise: if not original `strikes++` and `adjust_pace(true)`; return the error.
- `Retryable` and `attempt < max_retries`: sleep `1000 * 3^attempt` ms, attempt++. Otherwise return the error.
- `Fatal`: return.

Pacer (background only, serialized behind one lock): `next = max(next, now)`; after waiting set `next = now + (base + base*0.6*random()) * paceFactor`. `adjust_pace`: refused -> `factor = min(factor*2, 4)`; success -> `factor = max(factor*0.97, 1)`. Import loops call `song_gap()` = 120 ms only at `original` pace.

Swift: one `actor InnerTubeClient` holding cooldown/strikes/pacer/factor; `func post(_ endpoint:, body:, priority: .interactive | .background)`.

### 2.3 Server-side response cache (SQLite `api_cache`) and in-flight dedupe

Key prefix: `yt:{profile}:{signedIn 0|1}:{kind}:{arg}` where `profile` = `main|fresh`, `signedIn` = whether a SAPISID cookie is used right now (0 in the fresh profile). Entry = `(key, value JSON text, expires_at)`.

`cached(key, ttl, refresh, fetch)`:
1. Wait for any in-flight fetch of the same key (per-key mutex); if we had to wait, a `refresh` request is downgraded to normal (the answer is seconds old).
2. Fresh entry and not refresh -> return it (decode failure falls through).
3. Else fetch; on success write the value with `expires_at = now + ttl` and return.
4. On fetch failure, if any (stale or refresh-bypassed) entry decodes, return it (log "serving cached"), else rethrow.
5. Hourly purge: `DELETE FROM api_cache WHERE expires_at < now - 7*86400` (stale entries are kept a week as the error fallback).

TTLs: search songs 6 h; search_all 6 h; search videos 6 h; watch/radio 6 h; home page 20 min; home-more 20 min per SHA1(token) hex; playlist 12 h (`LM` 10 min; `MPRE...` albums 7 days); podcast 1 h; podcast-more 1 h; playlist-info 12 h; song info key `yt:song:{videoId}` 30 days (no profile in key); artist 12 h; grid 1 day; discover (key `yt:{profile}:{lastfm 0|1}:discover:{lastPlayedVideoId}`) 1 h; Last.fm similar 7 days; Last.fm top tracks 6 h.

Swift: `ResponseCache` actor with `func cached<T: Codable>(key:ttl:refresh:_ fetch)`; use an `[String: Task]` map for in-flight dedupe.

### 2.4 Home feed

Call 1: `POST browse` body `{"browseId":"FEmusic_home"}`.
- `visitor = responseContext.visitorData`.
- `shelves = parseShelves(response)`.
- `continuation = homeContinuation(response, visitor)`.
- `feedToken = feedContinuation(response)`; if present, immediately fetch page 2 (failures are only logged): `shelves += parseShelves(more)`, `continuation = homeContinuation(more, visitor)`.

Continuation call: `POST browse` body `{"continuation": "<token>", "context": {"client": {"visitorData": "<visitor>"}}}` (the visitor goes in the body so it is kept, and also as the `x-goog-visitor-id` header). YouTube ties the token to the session that got it: without the first page's visitor id the answer is empty unless signed in.

Opaque client token: `"<visitorData>|<continuationToken>"` (visitor may be empty). `home_more(token)`: split on the first `|`; empty visitor -> none.

`feedContinuation(v)`: `list = firstDeep(v, "sectionListContinuation") ?? firstDeep(v, "sectionListRenderer")`; token = `list.continuations[0].nextContinuationData.continuation`. (On the first page it is on `sectionListRenderer`, on later pages on `sectionListContinuation`; do NOT use a shelf's own continuation.)

`parseShelves(v)`: every `musicCarouselShelfRenderer` found anywhere (deep walk, document order). For each: `title = text(header.musicCarouselShelfBasicHeaderRenderer.title)` (empty -> `"For you"`); items from `contents[]`: an entry with `musicTwoRowItemRenderer` -> `parseTwoRow`; with `musicResponsiveListItemRenderer` -> `parseResponsive`, wrapped as a `song` HomeItem (`title=track.title, subtitle=track.artist, thumbnail, videoId, track`). Shelves with no items are dropped. Home items with `track` are upserted into `tracks`.

### 2.5 Search, artist, grid, song lookups

Filter params constants (note: the `%3D%3D` ones are URL-encoded; the server percent-decodes `SONGS_FILTER` and `VIDEOS_FILTER` before putting them in JSON, while `ARTISTS_FILTER`/`ALBUMS_FILTER` have no `%` and are sent as is):

```
SONGS    = "EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"  -> decoded "EgWKAQIIAWoKEAkQBRAKEAMQBA=="
VIDEOS   = "EgWKAQIQAWoKEAkQBRAKEAMQBA%3D%3D"  -> decoded "EgWKAQIQAWoKEAkQBRAKEAMQBA=="
ARTISTS  = "EgWKAQIgAWoSEAUQCRAKEAMQEBAEEBUQDhAR"
ALBUMS   = "EgWKAQIYAWoSEAUQCRAKEAMQEBAEEBUQDhAR"
```

**Search songs** (`/search`): `POST search` `{"query": q, "params": SONGS_decoded}` -> `parseResponsiveItems(response)` (all `musicResponsiveListItemRenderer`, parsed + deduped by videoId), truncated to `limit`. Cache key `search:{limit}:{lowercased trimmed q}`.

**Search videos**: same with `VIDEOS_decoded`, `search-videos` key, truncated to `limit`.

**Search all** (`search_all(q, filter)`): `POST search` `{"query": q}` plus `"params": ARTISTS|ALBUMS` for `filter=artists|albums`; no params for `None`. (`filter=songs` goes to Search songs instead.) Parse with `parseSearch`.

`parseSearch(v) -> SearchResults`:
1. `card = firstDeep(v, "musicCardShelfRenderer")` (the "top result" card). Take `run = card.title.runs[0]`, `nav = run.navigationEndpoint`, `title = text(card.title)`, `subtitle = text(card.subtitle)`, `thumbnail = lastThumbnail(card.thumbnail)`.
   - If `nav.browseEndpoint` exists: `kind` by `nav.browseEndpoint.browseEndpointContextSupportedConfigs.browseEndpointContextMusicConfig.pageType`: `MUSIC_PAGE_TYPE_ARTIST` -> artist, `..._ALBUM` -> album, `..._PLAYLIST` -> playlist, else no top result. Top = HomeItem{kind, title, subtitle with a leading `"Artist • "` removed, thumbnail, browseId, playlistId (playlist: browseId with leading `VL` stripped)}.
   - Else if `nav.watchEndpoint.videoId`: song top: byline from `card.subtitle.runs` via `splitByline`; `HomeItem{kind:"song", videoId, track}`.
2. All `musicResponsiveListItemRenderer` in the response, each classified by `classifyRow`:
   - `cols = flexColumns`; `title = text(cols[0] text)`, `subtitle = text(cols[1] text)`; `kindWord` = subtitle split on `" • "` first element, `rest` = remaining joined by `" • "`.
   - If the row's `navigationEndpoint.browseEndpoint` exists: by pageType: ARTIST -> artist HomeItem (subtitle = `rest` if `kindWord == "Artist"` else the whole subtitle); ALBUM -> album (subtitle whole); PLAYLIST -> playlist (playlistId = browseId minus `VL`); any other type (profile `MUSIC_PAGE_TYPE_USER_CHANNEL`, podcast...) -> skipped.
   - Else `parseResponsive(row)`; `kindWord == "Video"` -> video; `"Episode"|"Podcast"` -> skipped; anything else (incl. `"Song"` or no prefix in filtered results) -> song.
3. If top is an artist, songs with empty artist get `artist = top.title`.
4. Dedupe songs and videos by videoId. Remove from `artists`/`albums` any item whose `browseId` equals the top result's browseId.

**Artist page**: `POST browse` `{"browseId": id}` -> `parseArtist(v, id)` (fails with "not an artist page" if no header):
- Header `h = firstDeep(v.header, "musicImmersiveHeaderRenderer") ?? firstDeep(v.header, "musicVisualHeaderRenderer")`.
- `name = text(h.title)`; `stats = text(h.monthlyListenerCount)` if non-empty else `text(h.subscriptionButton.subscribeButtonRenderer.subscriberCountText) + " subscribers"` if non-empty.
- `radioPlaylistId = h.startRadioButton.buttonRenderer.navigationEndpoint.watchEndpoint.playlistId ?? ...watchPlaylistEndpoint.playlistId`.
- `thumbnail = lastThumbnail(h.thumbnail)`; `description = text(h.description)` (nil if empty).
- `sections = firstDeep(v.contents, "sectionListRenderer").contents[]`. For each section:
  - `musicShelfRenderer` (top songs): collect all `musicResponsiveListItemRenderer` within -> `parseResponsive` -> `topSongs`; `songsPlaylistId` = `browseRef(shelf.bottomEndpoint) ?? browseRef(shelf.title.runs[0].navigationEndpoint)` browseId with leading `VL` stripped (last shelf wins).
  - `musicCarouselShelfRenderer`: `title = text(header.musicCarouselShelfBasicHeaderRenderer.title)`; items = `contents[].musicTwoRowItemRenderer` -> `parseTwoRow`; skip if empty; `more = browseRef(hh.moreContentButton.buttonRenderer.navigationEndpoint) ?? browseRef(hh.title.runs[0].navigationEndpoint)`, kept only when its browseId starts with `MPAD` (discography grid) or `VL` (playlist).
- Dedupe topSongs.

**Grid** (`/browse/grid`): `POST browse` `{"browseId": id, "params": percentDecode(params)}` (params omitted if none; the server URL-decodes the client's value, falling back to the raw string). Items = every `musicTwoRowItemRenderer` in the response -> `parseTwoRow`; `title = headerInfo(v).title`.

**`artist_id_for(name)`**: `search_all(name, "artists")`; candidates = `top` and `artists` where kind == artist and browseId present; pick the first whose `normalize(title) == normalize(name)`, else the first.

### 2.6 Watch playlist / radio, playlist & album tracks, header info

**Watch playlist** (`next`), `fetch_watch_playlist(videoId?, playlistId?, limit)`. Body base:
```json
{"enablePersistentPlaylistPanel": true, "isAudioOnly": true, "tunerSettingValue": "AUTOMIX_SETTING_NORMAL"}
```
- videoId + playlistId: set both.
- videoId only: `videoId = v`, `playlistId = "RDAMVM" + v`, and
  `"watchEndpointMusicSupportedConfigs": {"watchEndpointMusicConfig": {"hasPersistentPlaylistPanel": true, "musicVideoType": "MUSIC_VIDEO_TYPE_ATV"}}`.
- playlistId only: `playlistId = p`.
- neither: error "video_id or playlist_id required".
`POST next`. `tracks = parsePanelItems(v)`. Continuations: `token = findContinuation(v)`; while `tracks.count < limit && pages < 5`: `POST next` `{"continuation": token, "enablePersistentPlaylistPanel": true, "isAudioOnly": true}`; stop if no new tracks; append; `token = findContinuation(next)`. Finally dedupe, truncate to `limit`. Radio uses `limit = 50` (`/radio`), recommendations `limit+10`.

`findContinuation(v)`: first deep `nextContinuationData.continuation`, else first deep `nextRadioContinuationData.continuation`, else first deep `continuationCommand.token`.

`parsePanelItems(v)`: every `playlistPanelVideoRenderer`: `videoId`, `title = text(title)`, `longBylineText.runs` -> `splitByline` (artists joined `", "`, album), `duration = parseDuration(text(lengthText))`, `thumbnail = lastThumbnail(thumbnail)`. Items without `videoId` skipped. (Not deduped inside `parsePanel`; the caller dedupes.)

**Playlist/album tracks** (`playlist_tracks(id, limit)`, `/playlist/{id}` uses limit 500; liked songs 10000):
- id starting `RD` -> `fetch_watch_playlist(nil, id, limit)`.
- `browseId = id` if it starts with `VL`, `MPRE` or `FE`, else `"VL" + id`.
- `POST browse` `{"browseId": browseId}`; `header = headerInfo(v)`; `tracks = parseResponsiveItems(v)`; `token = listContinuation(v)`; while `tracks.count < limit && pages < 200`: `POST browse` `{"continuation": token}`; parse; stop if empty; append; `token = listContinuation(next)`.
- Fill gaps from the header: empty `artist` -> `header.artist`; nil thumbnail -> `header.thumbnail`; nil album when `browseId` starts with `MPRE` -> `header.title`. Dedupe, truncate.
- `listContinuation(v)`: first deep `continuationItemRenderer` -> `continuationEndpoint.continuationCommand.token`; else for each key in `[musicPlaylistShelfRenderer, musicPlaylistShelfContinuation, musicShelfRenderer, musicShelfContinuation]` first deep match -> `continuations[0].nextContinuationData.continuation`. (Do not use the first token on the page: it may belong to the suggestions list under the playlist.)
- TTL: liked songs `LM` 10 min, albums 7 days, others 12 h.

**Liked songs** (`liked_songs`): requires a signed-in cookie (else error "Liked songs need your YouTube Music sign-in (...)"); = `playlist_tracks("LM", limit)` i.e. `browseId: "VLLM"`.

**Header info** (`playlist_info(id)`): `browseId = id` for `MPSP...` (podcast), else the playlist rule above. `POST browse`. `headerInfo(v)`: for key in `[musicResponsiveHeaderRenderer, musicDetailHeaderRenderer, musicImmersiveHeaderRenderer]` first deep match `h`: `artist` = from `h.straplineTextOne.runs ?? h.subtitle.runs`: the first run whose pageType is ARTIST or USER_CHANNEL, else the first run, its `text`; `title = text(h.title)` (nil if empty); `thumbnail = lastThumbnail(h.thumbnail)`. No match -> all nil.

### 2.7 Podcasts

- `podcast_episodes(id)`: `pl = id` with a leading `MPSP` removed; `POST browse` `{"browseId": "VL" + pl}`; `trackPage(v)` = `parseResponsiveItems(v)` (deduped) + `listContinuation(v)`. TTL 1 h.
- `episodes_more(token)`: `POST browse` `{"continuation": token}`; `trackPage`. Cache key SHA1(token) hex.
- A route `/playlist/{id}` with `MPSP` prefix returns just the first page's tracks.

### 2.8 Row/renderer parsers (port these exactly)

Generic helpers:
- `findAll(v, key)`: depth-first walk over objects and arrays collecting values of property `key` wherever it appears; when a key matches, its subtree is NOT searched further for the same key. Order: object property iteration then array order. (Rust uses `serde_json::Map`, which is a BTreeMap without `preserve_order`: object keys iterate in SORTED order. This only affects ordering when the same renderer key occurs in multiple sibling properties; use sorted-key iteration in Swift to match exactly. Arrays keep document order.)
- `firstDeep(v, key)`: same walk, returns the first match: for objects check `v[key]` first (direct), then recurse into values in sorted-key order; arrays in order.
- `text(v)`: `v.simpleText` if string, else concatenation of `v.runs[*].text`, else `""`.
- `lastThumbnail(v)`: `findAll(v, "thumbnails")`; take the first match that is a non-empty array; its LAST element's `url`; then `upscaleThumb`.
- `upscaleThumb(url)`: if url contains `googleusercontent.com` or `ggpht.com` and contains `=w` (rightmost occurrence): `url[..<idx] + "=w544-h544-l90-rj"`; else unchanged.
- `pageType(run)` = `run.navigationEndpoint.browseEndpoint.browseEndpointContextSupportedConfigs.browseEndpointContextMusicConfig.pageType`.
- `parseDuration("3:45") = 225`, `"1:02:03" = 3723`; the string must be non-empty, all digits or `:`; otherwise nil.
- `dedupe(tracks)`: keep first occurrence per videoId.

`splitByline(runs) -> (artists:[String], album:String?, duration:Int?)`: for each run, `t = run.text ?? ""`; skip if blank (after trim) or exactly `" • "`, `" & "`, `", "`. By `pageType(run)`: `MUSIC_PAGE_TYPE_ARTIST` or `MUSIC_PAGE_TYPE_USER_CHANNEL` -> artist; `MUSIC_PAGE_TYPE_ALBUM` -> album; otherwise: if `parseDuration(t)` -> duration; else add to `plain` unless `t` is one of `Song, Video, Episode, Single, EP, Album`, or ends with `" views"` or `" plays"`, or is a 4-digit year. If no artists found, use the first plain string.

`parseResponsive(item)` (a `musicResponsiveListItemRenderer`) -> Track? :
- `videoId = item.playlistItemData.videoId ?? firstDeep(item, "watchEndpoint").videoId`; none -> nil.
- `cols = item.flexColumns` (required); `title = text(cols[0].musicResponsiveListItemFlexColumnRenderer.text)` non-empty else nil.
- byline runs = concatenated `cols[1...].musicResponsiveListItemFlexColumnRenderer.text.runs`; `splitByline`.
- duration missing -> `parseDuration(text(item.fixedColumns[0].musicResponsiveListItemFixedColumnRenderer.text))`.
- Track{videoId, title, artist: artists.joined(", "), album, duration, thumbnail: lastThumbnail(item.thumbnail)}.

`parseTwoRow(item)` (a `musicTwoRowItemRenderer`) -> HomeItem? :
- `title = text(item.title)`, `subtitle = text(item.subtitle)`, `subtitleRuns = item.subtitle.runs`, `thumbnail = lastThumbnail(item.thumbnailRenderer)`, `nav = item.navigationEndpoint`.
- `nav.watchEndpoint`: `videoId = .videoId`, `playlistId = .playlistId`. With a videoId: kind `song`, `track = Track{videoId, title, artist/album/duration from splitByline(subtitleRuns), thumbnail}`; without: kind `playlist`.
- else `nav.watchPlaylistEndpoint`: kind `playlist`, `playlistId`.
- else `nav.browseEndpoint` required (else nil): `browseId`; kind by pageType: `MUSIC_PAGE_TYPE_ALBUM`/`MUSIC_PAGE_TYPE_AUDIOBOOK` -> album; `..._ARTIST`/`..._USER_CHANNEL` -> artist; anything else -> playlist with `playlistId = browseId` minus leading `VL`.

`browseRef(nav)`: `nav.browseEndpoint` -> `{browseId, params?}`; nil if absent.

### 2.9 Player endpoint (song metadata + history reporting)

Body (`player_body`):
```json
{
  "videoId": "<id>",
  "playbackContext": {"contentPlaybackContext": {"html5Preference": "HTML5_PREF_WANTS", "signatureTimestamp": <sts>}},
  "contentCheckOk": true,
  "racyCheckOk": true
}
```
`POST player`.

`signatureTimestamp` (`sts`): the player endpoint answers "UNPLAYABLE: Video unavailable" and omits the playback tracking URLs unless the request carries the timestamp of the live player script. Procedure: `GET https://music.youtube.com/` (UA header, 20 s) -> regex `"jsUrl":"([^"]+)"` -> `GET https://music.youtube.com<jsUrl>` -> regex `(?:signatureTimestamp|sts)\s*:\s*(\d{5})` -> integer. Cache in memory: 12 h when found; when the fetch failed keep the last known value, or 0 and retry after 10 min. Invalidate (set to none) when a history ping finds no URL. The stream agent needs the same value if it calls `player`.

Song info (`song_info(id)`, `track_or_fetch` for unknown YouTube ids; TTL 30 days): `POST player`; `videoDetails.title` required (else error "no videoDetails for <id>"); Track{videoId, title, artist: `videoDetails.author` with trailing `" - Topic"` removed, album nil, duration `Int(videoDetails.lengthSeconds)`, thumbnail `lastThumbnail(videoDetails.thumbnail)`}.

iOS risk note: the `player` endpoint with the WEB_REMIX client may start requiring a PO token or return UNPLAYABLE for metadata-only use. Mitigation to build in: if `player` fails, fall back to `POST next` `{"videoId": id, "isAudioOnly": true, "enablePersistentPlaylistPanel": true}` and read the first `playlistPanelVideoRenderer` (same parser as radio). Add a live test (section 11).

**History reporting** (`add_history(videoId)`): requires `Cookie` creds (profile main + SAPISID); else error "YouTube history needs your YouTube Music sign-in".
1. `POST player` as above with the cookie creds.
2. `url = playbackTracking.videostatsPlaybackUrl.baseUrl`. If absent: raise error `"YouTube's player response has no history URL (<playabilityStatus.status>: <reason>)"` and reset the cached sts.
3. `cpn` = 16 random chars from `ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_`.
4. `GET <url>` with query items appended: `ver=2`, `c=WEB_REMIX`, `cpn=<cpn>`; headers `user-agent` (same UA), `origin: https://music.youtube.com`, `cookie`, `authorization: SAPISIDHASH ...`; timeout 20 s. Non-2xx -> error "history ping failed: <status>".
Called when a play is "recorded" (5.5) and retried (10.2). Only one ping per play; there is no watchtime ping.

### 2.10 Parsing summary: renderer names used

`musicCarouselShelfRenderer` (home/artist shelves), `musicCarouselShelfBasicHeaderRenderer` (title, `moreContentButton`), `musicTwoRowItemRenderer`, `musicResponsiveListItemRenderer` (+ `musicResponsiveListItemFlexColumnRenderer`, `musicResponsiveListItemFixedColumnRenderer`, `playlistItemData.videoId`), `playlistPanelVideoRenderer`, `musicCardShelfRenderer` (top result), `musicShelfRenderer` (artist top songs: `bottomEndpoint`), `sectionListRenderer`/`sectionListContinuation`, `musicImmersiveHeaderRenderer`/`musicVisualHeaderRenderer` (artist header), `musicResponsiveHeaderRenderer`/`musicDetailHeaderRenderer` (playlist/album header), `nextContinuationData`, `nextRadioContinuationData`, `continuationCommand`, `continuationItemRenderer`, `musicPlaylistShelfRenderer`/`musicPlaylistShelfContinuation`/`musicShelfContinuation`, `activeAccountHeaderRenderer`, `responseContext.serviceTrackingParams` (`logged_in`), `responseContext.visitorData`, `playbackTracking.videostatsPlaybackUrl.baseUrl`, `videoDetails`, `playabilityStatus`.

### 2.11 Server tests to port (golden)

From `ytmusic.rs` tests: `playlist_browse_ids` (`PLabc`->`VLPLabc`, `MPREb_x` unchanged, `VLPLabc` unchanged), `civil_from_days`, `search_rows_by_kind` (the JSON fixture builds a card + rows of artist/album/profile/song/video/episode/playlist and asserts classification, de-duplication of the top artist, profile skipped, episode skipped), `parses_panel`, `sapisid_from_cookie` (`"a=1; SAPISID=xyz; __Secure-3PAPISID=abc"` -> `abc`). See section 11.

### 2.12 What the server does NOT call (not needed for parity; unverified sketches)

The server has NO implementation of: search suggestions, lyrics, like/unlike (rating) of songs on YouTube Music, playlist create/edit on YouTube, library listings other than `LM`, YouTube history listing. The app's "liked" library is local (`liked` table) and never writes back to YouTube. If product wants them later, the publicly known InnerTube shapes (from the ytmusicapi project; verify with a live call before relying) are:
- Suggestions: `POST music/get_search_suggestions` `{"input": q}`; read `searchSuggestionRenderer.suggestion.runs[*].text` joined, and `historySuggestionRenderer` the same way.
- Rating: `POST like/like` / `like/removelike` / `like/dislike` with `{"target": {"videoId": id}}` (empty `{}` response on success; needs auth).
- Lyrics: `POST next` `{"videoId": id}`, find tab whose `endpoint.browseEndpoint.browseId` starts `MPLY`; `POST browse` `{"browseId": thatId}`; text in `musicDescriptionShelfRenderer.description`.
- Playlist edit: `POST browse/edit_playlist` `{"playlistId": id, "actions": [{"action":"ACTION_ADD_VIDEO","addedVideoId": vid}]}`; create: `POST playlist/create` `{"title":..., "videoIds":[...], "privacyStatus":"PRIVATE"}`.
Mark all of these "optional, not in web app".

---

## 3. Authentication / sign-in

### 3.1 How the server gets cookies today

1. Primary: `ytauth::find_session`: read the cookie jar of a browser on the server machine (yt-dlp `--cookies-from-browser`; tries Firefox, Chrome, Chromium, Brave, Edge, Vivaldi, Opera in order). In Docker this is the `jlesage/firefox` container's profile mounted read-only.
2. `cookie_header(jar)`: keep cookies whose domain (leading dot removed) is exactly `music.youtube.com` (specificity 2) or `youtube.com` (specificity 1); for the same cookie name the more specific domain wins; other domains (`google.com`...) are ignored. Header = `name=value; name=value`, order of first appearance. Valid only if a SAPISID (`__Secure-3PAPISID` or `SAPISID`) is present.
3. `verify(cookie)`: temporarily save, call `account_menu` (2.1); if not signed in, restore the previous value; error text as in section 1.5.
4. Manual: `PUT /ytmusic/cookie` accepts a pasted `cookie:` header (needs `SAPISID` substring).
5. "Keep in sync": every 6 h (first run 60 s after start) re-read the same browser; only replaces the cookie if it differs AND verifies as signed in; records `ytmusic.cookie_synced_at` (and `ytmusic.cookie_sync_error` on failure). Skipped while YouTube is off.
6. Stored in settings keys: `ytmusic.cookie` (full header), `ytmusic.cookie_source` (`manual` or `browser:<name>`), `ytmusic.cookie_synced_at`, `ytmusic.cookie_account` (label), `ytmusic.cookie_sync_error`, `ytmusic.session_expired`. Sign-out deletes all keys with prefix `ytmusic.cookie` (note: `delete_settings` is a prefix delete, which also removes `ytmusic.cookie_source`, `_synced_at`, `_account`, `_sync_error`; `ytmusic.session_expired` is deleted by `reset_session_state`).

### 3.2 Cookies needed

Required: `__Secure-3PAPISID` (preferred) or `SAPISID` (for the SAPISIDHASH). To be recognised by YouTube as a signed-in session send the whole `.youtube.com` jar (do not cherry-pick): in practice `SID, HSID, SSID, APISID, SAPISID, __Secure-1PAPISID, __Secure-3PAPISID, __Secure-1PSID, __Secure-3PSID, __Secure-1PSIDTS, __Secure-3PSIDTS, LOGIN_INFO, SIDCC, __Secure-1PSIDCC, __Secure-3PSIDCC, VISITOR_INFO1_LIVE, YSC, PREF`. Never log or copy values.

### 3.3 Proposed iOS flow (WKWebView login)

1. `LoginView` wraps a `WKWebView` with a NON-persistent or app-specific `WKWebsiteDataStore` (use `.default()` so the session survives; call `removeData` on sign-out). Load `https://music.youtube.com`; the page redirects to Google sign-in when "Sign in" is tapped (or load `https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F`).
2. Google blocks sign-in in embedded web views that identify as such ("disallowed_useragent"). Set `webView.customUserAgent` to a full mobile-Safari UA string (e.g. `Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1`). This is a RISK to validate on a device early; fallback options, in order: (a) switch the login web view to a desktop Safari UA; (b) offer "paste cookie header" (the existing manual flow); (c) not possible: `ASWebAuthenticationSession`/`SFSafariViewController` cannot expose cookies to the app.
3. Detect completion: implement `WKNavigationDelegate.didFinish` and whenever `webView.url?.host` ends with `music.youtube.com`, read `await webView.configuration.websiteDataStore.httpCookieStore.allCookies()`. Success when the cookie list contains `SAPISID` or `__Secure-3PAPISID` for a `youtube.com` domain.
4. Build the header exactly like `cookie_header`: keep cookies whose `domain` with leading `.` stripped is `music.youtube.com` (priority 2) or `youtube.com` (priority 1); name collisions -> higher priority wins; join `name=value; ...`. Reject if no SAPISID.
5. Verify (`account/account_menu`) before saving; show the account label; on failure show the server's messages. Then save the header to the Keychain (3.4), store `ytmusic.cookie_account`, `ytmusic.cookie_synced_at`, source `webview`. Dismiss the web view.
6. Keeping the sign-in fresh (replaces the 6 h browser sync, section 10): the server never applied `Set-Cookie` from responses, so a static cookie only lasts as long as Google allows. On iOS (a) after each app launch, and at most every 6 h, create a hidden `WKWebView` on the same data store, load `https://music.youtube.com`, wait for `didFinish`, re-read the cookie store, rebuild the header, and replace the saved cookie only if it differs AND verifies as signed in (same rule as `sync_from_browser`); (b) optionally also apply `Set-Cookie` headers of InnerTube responses with a per-session `HTTPCookieStorage` merged into the header. Keep `ytmusic.cookie_sync_error`.
7. Detect expiry from `logged_in != "1"` (2.1) and surface "Sign in again".
8. Sign-out: delete Keychain items, delete `ytmusic.*` settings, `websiteDataStore.removeData(ofTypes: allWebsiteDataTypes, modifiedSince: .distantPast)`.

### 3.4 Keychain use

Store as generic-password items (service `com.ytp`, accessibility `kSecAttrAccessibleAfterFirstUnlock` so background refresh works): `ytmusic.cookie`, `plex.token`, `plex.account_token`, `jellyfin.token`, `lastfm.session_key`, `lastfm.api_secret`, `lastfm.api_key`. Non-secret values (usernames, URLs, flags) stay in SQLite `settings`. Implement `SecretStore` over `SecItem*`; tests use an in-memory fake. `SecretStore` is the only thing that differs between Apple and Linux.

Profile gating (6.4): the cookie is only used while the active profile is `main`.

---

## 4. SQLite schema, migrations, queries, Swift data layer

### 4.1 Schema (db.rs `SCHEMA`, executed on every open; all `IF NOT EXISTS`)

Pragmas: `PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;`

```sql
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);

CREATE TABLE IF NOT EXISTS tracks (
  video_id TEXT PRIMARY KEY, title TEXT NOT NULL, artist TEXT NOT NULL,
  album TEXT, duration INTEGER, thumbnail TEXT, updated_at INTEGER NOT NULL);

CREATE TABLE IF NOT EXISTS plex_matches (
  video_id TEXT PRIMARY KEY, matched INTEGER NOT NULL, rating_key TEXT, part_key TEXT,
  codec TEXT, title TEXT, artist TEXT, checked_at INTEGER NOT NULL
  /* + migration columns: manual INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 0 */);

CREATE TABLE IF NOT EXISTS source_matches (       -- non-Plex libraries; source = 'jellyfin'
  source TEXT NOT NULL, video_id TEXT NOT NULL, matched INTEGER NOT NULL, item_id TEXT,
  codec TEXT, title TEXT, artist TEXT, checked_at INTEGER NOT NULL,
  manual INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1,
  PRIMARY KEY (source, video_id));

CREATE TABLE IF NOT EXISTS history (
  id INTEGER PRIMARY KEY AUTOINCREMENT, video_id TEXT NOT NULL, played_at INTEGER NOT NULL,
  source TEXT NOT NULL, scrobbled INTEGER NOT NULL DEFAULT 0, yt_reported INTEGER NOT NULL DEFAULT 0
  /* + migration: profile TEXT NOT NULL DEFAULT 'main' */);
CREATE INDEX IF NOT EXISTS history_played_at ON history(played_at DESC);
/* migration also: CREATE INDEX IF NOT EXISTS history_profile ON history(profile, played_at DESC); */

CREATE TABLE IF NOT EXISTS playlists (
  id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);

CREATE TABLE IF NOT EXISTS playlist_items (
  playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
  pos INTEGER NOT NULL, video_id TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS playlist_items_pl ON playlist_items(playlist_id, pos);

CREATE TABLE IF NOT EXISTS linked_playlists (
  id TEXT PRIMARY KEY, title TEXT NOT NULL, subtitle TEXT, thumbnail TEXT, added_at INTEGER NOT NULL);

CREATE TABLE IF NOT EXISTS spotify_playlists (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, owner TEXT, thumbnail TEXT, count INTEGER NOT NULL,
  data TEXT NOT NULL /* JSON of SpotifyPlaylist */, synced_at INTEGER NOT NULL, added_at INTEGER NOT NULL);

CREATE TABLE IF NOT EXISTS missing_audio (video_id TEXT PRIMARY KEY, reason TEXT NOT NULL, at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS video_overrides (video_id TEXT PRIMARY KEY, target_id TEXT NOT NULL, at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS spotify_art (track_id TEXT PRIMARY KEY, url TEXT NOT NULL);

CREATE TABLE IF NOT EXISTS liked (
  id INTEGER PRIMARY KEY AUTOINCREMENT, provider TEXT NOT NULL, provider_id TEXT NOT NULL,
  title TEXT NOT NULL, artist TEXT NOT NULL, album TEXT, duration INTEGER, video_id TEXT,
  status TEXT NOT NULL, added_at INTEGER NOT NULL, UNIQUE(provider, provider_id));

CREATE TABLE IF NOT EXISTS import_jobs (
  id INTEGER PRIMARY KEY AUTOINCREMENT, provider TEXT NOT NULL, status TEXT NOT NULL,
  total INTEGER NOT NULL DEFAULT 0, done INTEGER NOT NULL DEFAULT 0, matched INTEGER NOT NULL DEFAULT 0,
  error TEXT, started_at INTEGER NOT NULL, finished_at INTEGER
  /* + migration: note TEXT */);

CREATE TABLE IF NOT EXISTS lastfm_sync (key TEXT PRIMARY KEY, lf_seen INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS api_cache (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS lookup_cache (key TEXT PRIMARY KEY, video_id TEXT, created_at INTEGER NOT NULL);
```

For a fresh iOS install create everything at final shape with GRDB `DatabaseMigrator` (single migration `v1` with the migration columns inline: `history.profile`, `history` indexes, `import_jobs.note`, `plex_matches.manual/version`). Add `history_profile` index. There is no Rust data to migrate (standalone), so the Rust-era `ALTER TABLE` migrations need not be replayed; keep the table/column names so a future "import from server DB" tool is possible.

Rust migrations, for completeness: (1) add `history.profile` (default `'main'`) + index; (2) add `import_jobs.note`; (3) add `plex_matches.manual`, `plex_matches.version` (default 0); (4) `resolver.version`: if setting `resolver.version != '2'`: `DELETE FROM lookup_cache WHERE video_id IS NULL` and set `resolver.version='2'` (give songs that found nothing another look once; videos now searched too). Not needed on a fresh DB: just write `resolver.version = '2'`; (5) delete settings `spotifyapp.%` and `spotify.%` (removed feature; not needed); (6) at startup `UPDATE import_jobs SET status='failed', error='server restarted', finished_at=now WHERE status='running'` (iOS: error text "app was closed", see 7.10).

Semantics of columns:
- `liked.provider`: `local` (heart), `ytmusic`, `deezer`, `lastfm`, `file` (default for file/text imports), any `provider` string passed by the client (`demus`, ...). `provider_id`: provider's id, or `"artist|title"` lowercased when none; for ytmusic it is the videoId.
- `liked.status`: `matched`, `unmatched` (searched, nothing found), `error` (lookup failed, retried by rematch), `deferred` (a `song_` id, matched on first play), `manual` (picked by hand; never overwritten).
- `history.scrobbled` / `history.yt_reported`: `0` = pending (retry), `1` = done, `2` = not applicable (never retry).
- `tracks.updated_at`: unix seconds.
- `plex_matches.matched`: 1 if a Plex track is known; with `manual=1` and `matched=0` it means "never use Plex" (block). `version` = matcher version when stored.
- `lookup_cache.key = primaryArtist(artist) + "|" + normalize(title)`; `video_id NULL` = negative result.
- `api_cache.value` = JSON text.

### 4.2 Settings keys (the `settings` table), all values TEXT

| Key | Type / values | Default | Used by |
|---|---|---|---|
| `prefs.scrobble` | bool `"1"|"0"` (also reads `"true"`) | 1 | scrobble + now playing |
| `prefs.report_youtube` | bool | 1 | YouTube history pings |
| `prefs.love_on_lastfm` | bool | 1 | heart also loves on Last.fm |
| `prefs.lastfm_sync_mode` | `off|pull|both` | `off` (legacy `prefs.lastfm_sync_loves`=1 -> `pull`) | daily loves sync |
| `prefs.import_pace` | `original|normal|slow|very_slow` | `slow` | InnerTube pacing |
| `prefs.sources` | JSON `[{"id":"plex|jellyfin|local|youtube","on":bool}]` | all four on in order plex, jellyfin, local, youtube (legacy `prefs.prefer_plex`=`0|false` -> youtube first) | audio source order |
| `prefs.audio_cache_hours` | int; 0 off, -1 forever, max 720 | 3 | stream agent |
| `prefs.log_youtube` | bool | 0 | DROP |
| `prefs.deezer` | bool | true iff `deezer.user_id` exists | shows Deezer import UI |
| `deezer.user_id` | string | | remembered id |
| `ytmusic.cookie` (Keychain on iOS), `ytmusic.cookie_source`, `ytmusic.cookie_synced_at`, `ytmusic.cookie_account`, `ytmusic.cookie_sync_error`, `ytmusic.session_expired` | | | 3 |
| `profile.active` | `main|fresh` | main | 6.4 |
| `profile.fresh.visitor`, `profile.fresh.started` | string / unix s | | 6.4 |
| `queue.state` (main), `queue.state.fresh` | JSON Queue | empty queue, autoplay true | 5 |
| `lastfm.api_key`, `lastfm.api_secret`, `lastfm.session_key`, `lastfm.username` | | | 9 |
| `plex.client_id` (uuid, generated once), `plex.url`, `plex.token`, `plex.account_token` | | | 8 |
| `jellyfin.url`, `.token`, `.user_id`, `.user`, `.server_name`, `.device_id` (uuid simple, generated once) | | | 8 |
| `resolver.version` | `"2"` | | resolver cache migration |
| `exportify.dir`, `exportify.seen_mtime` | | | DROP |

### 4.3 Queries to port (verbatim)

```sql
-- settings
SELECT value FROM settings WHERE key=?1;
INSERT INTO settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value;
DELETE FROM settings WHERE key LIKE ?1;           -- prefix delete: pass 'prefix%'

-- tracks upsert (single transaction for a batch; empty batch is a no-op)
INSERT INTO tracks(video_id,title,artist,album,duration,thumbnail,updated_at) VALUES(?1,?2,?3,?4,?5,?6,?7)
ON CONFLICT(video_id) DO UPDATE SET
  title=excluded.title,
  artist=CASE WHEN excluded.artist<>'' THEN excluded.artist ELSE tracks.artist END,
  album=COALESCE(excluded.album, tracks.album),
  duration=COALESCE(excluded.duration, tracks.duration),
  thumbnail=COALESCE(excluded.thumbnail, tracks.thumbnail),
  updated_at=excluded.updated_at;
SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE video_id=?1;

-- recent plays of the active profile (exclusion lists; limit 20/30/50)
SELECT video_id FROM history WHERE profile=?1 ORDER BY played_at DESC LIMIT ?2;

-- history screen
SELECT h.played_at, h.source, h.scrobbled, t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
FROM history h JOIN tracks t ON t.video_id = h.video_id WHERE h.profile = ?1
ORDER BY h.played_at DESC LIMIT 200;

-- record a play
INSERT INTO history(video_id, played_at, source, scrobbled, yt_reported, profile) VALUES(?,?,?,?,?,?);
UPDATE history SET scrobbled=1 WHERE id=?1;   UPDATE history SET yt_reported=1 WHERE id=?1;

-- retry queues
SELECT id, video_id FROM history WHERE yt_reported=0 AND played_at>?1 AND profile=?2 ORDER BY played_at LIMIT 10;
SELECT id, video_id, played_at FROM history WHERE scrobbled=0 AND played_at>?1 ORDER BY played_at LIMIT 50;

-- playlists
SELECT p.id, p.name, p.updated_at,
  (SELECT COUNT(*) FROM playlist_items i WHERE i.playlist_id=p.id),
  (SELECT t.thumbnail FROM playlist_items i JOIN tracks t ON t.video_id=i.video_id WHERE i.playlist_id=p.id ORDER BY i.pos LIMIT 1)
FROM playlists p ORDER BY p.updated_at DESC;
SELECT t.video_id,t.title,t.artist,t.album,t.duration,t.thumbnail FROM playlist_items i JOIN tracks t ON t.video_id=i.video_id WHERE i.playlist_id=?1 ORDER BY i.pos;
INSERT INTO playlists(name, created_at, updated_at) VALUES(?1,?2,?2);
INSERT INTO playlist_items(playlist_id,pos,video_id) VALUES(?1,?2,?3);
SELECT COALESCE(MAX(pos)+1,0) FROM playlist_items WHERE playlist_id=?1;
UPDATE playlists SET name=?1 WHERE id=?2;  UPDATE playlists SET updated_at=?1 WHERE id=?2;
DELETE FROM playlist_items WHERE playlist_id=?1;  DELETE FROM playlists WHERE id=?1;

-- linked playlists
SELECT id, title, subtitle, thumbnail, added_at FROM linked_playlists ORDER BY added_at DESC;
INSERT INTO linked_playlists(id, title, subtitle, thumbnail, added_at) VALUES(?1,?2,?3,?4,?5)
 ON CONFLICT(id) DO UPDATE SET title=excluded.title, subtitle=excluded.subtitle, thumbnail=excluded.thumbnail;

-- library
SELECT l.id, l.provider, l.title, l.artist, l.album, l.status, t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail
FROM liked l LEFT JOIN tracks t ON t.video_id = l.video_id
WHERE (?1 IS NULL OR l.provider = ?1)
  AND (?2 IS NULL OR l.status = ?2 OR (?2 = 'unmatched' AND l.status = 'error'))
  AND (l.title LIKE ?3 OR l.artist LIKE ?3)           -- ?3 = '%q%' (trimmed) or '%'
ORDER BY l.added_at DESC, l.id DESC LIMIT 5000;
SELECT DISTINCT video_id FROM liked WHERE video_id IS NOT NULL;
INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at)
 VALUES('local',?1,?2,?3,?4,?5,?1,'matched',?6) ON CONFLICT(provider,provider_id) DO NOTHING;
DELETE FROM liked WHERE video_id=?1;   DELETE FROM liked WHERE id=?1;
UPDATE liked SET video_id=?1, status='manual' WHERE id=?2;
SELECT EXISTS(SELECT 1 FROM liked WHERE video_id=?1);

-- import job rows and the import upsert: see 7.9

-- resolver
INSERT OR REPLACE INTO lookup_cache(key, video_id, created_at) VALUES(?1,?2,?3);
SELECT video_id, created_at FROM lookup_cache WHERE key=?1;
SELECT target_id FROM video_overrides WHERE video_id=?1;
INSERT OR REPLACE INTO video_overrides(video_id, target_id, at) VALUES(?1,?2,?3);   -- or DELETE when clearing

-- missing audio
SELECT video_id FROM missing_audio;
INSERT OR REPLACE INTO missing_audio(video_id, reason, at) VALUES(?1,?2,?3);  -- reason truncated to 300 chars
DELETE FROM missing_audio WHERE video_id=?1;

-- profile reset / info
SELECT COUNT(*) FROM history WHERE profile='fresh';  DELETE FROM history WHERE profile='fresh';

-- library home shelves ("Recently played", "Your library")
SELECT t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail FROM history h JOIN tracks t ON t.video_id = h.video_id
 WHERE h.profile = ?1 GROUP BY h.video_id ORDER BY MAX(h.played_at) DESC LIMIT 20;
SELECT t.video_id, t.title, t.artist, t.album, t.duration, t.thumbnail FROM liked l JOIN tracks t ON t.video_id = l.video_id
 GROUP BY t.video_id ORDER BY MAX(l.added_at) DESC LIMIT 20;
-- random songs of a library source
SELECT video_id,title,artist,album,duration,thumbnail FROM tracks WHERE substr(video_id,1,length(?1)) = ?1 ORDER BY RANDOM() LIMIT ?2;  -- ?1 = 'plex_' or 'jf_'

-- Plex/Jellyfin match tables: 8.2, 8.6
-- lastfm_sync: DELETE all then INSERT ... ON CONFLICT(key) DO UPDATE SET lf_seen = MAX(lf_seen, excluded.lf_seen)
-- api_cache: SELECT value, expires_at FROM api_cache WHERE key=?1; upsert ON CONFLICT(key); purge DELETE WHERE expires_at < now-7d
```

### 4.4 Swift data layer (GRDB.swift)

- `DatabasePool` (WAL) opened at `Application Support/ytp.sqlite3`, `foreignKeysEnabled` true; one `DatabaseMigrator` with migration `"v1"`.
- Record types: `TrackRecord: Codable, FetchableRecord, PersistableRecord` (`databaseTableName = "tracks"`, snake_case column coding via `CodingKeys`). Use raw SQL for the upsert (conflict rules above) and for the joined queries; GRDB `Row` -> `Track`.
- Services take a `DatabaseWriter` and are `actor`s or `Sendable` structs; all UI-facing observation via `ValueObservation` (e.g. liked ids, queue, missing list) replaces SSE.
- Keep timestamps as unix seconds (Int64).
- If dependencies are a problem: a thin `SQLite` wrapper over `sqlite3_prepare_v2/step/bind` with a serial queue gives the same API for these ~50 statements. Everything in 4.3 is portable SQL (no JSON1, no window functions). `ON CONFLICT ... DO UPDATE` needs SQLite >= 3.24 (iOS 13+ ships 3.28+).
- Concurrency: the Rust connection is a single mutex-guarded connection; GRDB's pool is fine. Hold no write transaction across network calls (imports write per item).

---

## 5. Queue semantics (routes/queue.rs, services/queue.rs)

### 5.1 Model

```
QueueItem { uid: String(12 hex chars = first 12 of a UUIDv4 simple string), track: Track, auto: Bool (added by autoplay/radio) }
Queue { items: [QueueItem], index: Int, autoplay: Bool = true, version: UInt64, profile: String ("main"|"fresh") }
```
JSON (camelCase) persisted at settings key `queue.state` (main) or `queue.state.<profile>` (fresh), by `queue_key(profile)`. `version` is incremented on every save. Load: decode or fall back to the default (empty items, index 0, autoplay true); `profile` is set to the profile name being loaded. `remaining = max(0, items.count - (index + 1))`.

### 5.2 Mutations (pure functions on the value type)

- `add(tracks, at)`; empty tracks -> no-op; each new item `auto=false` with a new uid. If the queue is empty: items = new, index 0 (regardless of `at`). Otherwise:
  - `.next`: insert at `min(index+1, count)`.
  - `.now`: insert at `min(index+1, count)` and set `index` to that position (play immediately; the previously playing item stays right before it).
  - `.end` (default): insert before the trailing run of `auto` items: `pos = count; while pos > index+1 && items[pos-1].auto { pos -= 1 }` and insert at `pos` (user-added tracks go before the auto-generated tail).
- `replace(tracks, index)`: items = all new non-auto items; `index = min(index, max(count-1, 0))`.
- `appendAuto(tracks)`: append items with `auto=true`, skipping tracks whose videoId is already in the queue.
- `moveItem(from, to)`: no-op if either index out of range or `from == to`; remove and reinsert; fix `index` so the playing item keeps playing: `if index == from: index = to; elif from < index && to >= index: index -= 1; elif from > index && to <= index: index += 1`.
- `remove(uid)`: not found -> no-op; remove; if `pos < index` then `index -= 1`; clamp `index` to `max(count-1,0)`.
- `clearUpcoming()`: truncate items to `index+1`.
- `clear()`: items empty, index 0.
- `shuffleUpcoming()`: shuffle `items[min(index+1,count)...]` uniformly.
- `setIndex(i)`: error if `i >= count`.
- `setAutoplay(false)`: also drops all `auto` items positioned after the current one (keep items with position `< index+1` or `auto == false`).
- `radio(track)`: tracks = `[track] + recommend.for_track(track, limit 30, exclude: last 20 plays)`; `replace(tracks, 0)`; `autoplay = true`.

Tests to port (queue.rs): `insert_positions` (`[a,b]` + auto `[r1,r2]` + end `c` -> `[a,b,c,r1,r2]`; `next n` -> `[a,n,b,c,r1,r2]`; `now` -> current is the new one) and `move_keeps_current` (`[a,b,c]`, index 1, move 2->0 gives `[c,a,b]` with current still `b`).

### 5.3 Autoplay top-up

After every mutation (persist then notify): `maybeAutofill`: skip if `!autoplay || items.isEmpty || remaining >= 3`. Else (background task): `seed = items.last.track`; `exclude = all queued videoIds + last 30 plays`; `recs = recommend.for_track(seed, limit 15, exclude)`; if empty or failure (logged) stop. Re-lock the queue and re-check `autoplay && remaining < 3` (the queue may have changed); `appendAuto(recs)`; save; notify.

### 5.4 Saving the queue as a playlist

There is no server route: the web client builds it with `POST /playlists {name, tracks: queue tracks}`. iOS: `PlaylistService.create(name:, tracks: queue.items.map(\.track))`.

### 5.5 Persistence and playback reporting

- Persist on every mutation (write the JSON blob to `settings`). On launch: `Queue.load(activeProfile)`.
- Switching profile (6.4): save the current queue, set `profile.active`, load the other queue, `version = max(next.version, current.version) + 1`.
- Spotify art on play updates thumbnails of matching queue items and bumps `version` (7.8).

Playback reporting (`services/playback.rs`; called from the audio engine):
```
PlaybackEvent {sessionId, track, event: start|progress|end, position(s), duration?, source?}   (client sends progress periodically)
session = sessions[sessionId] ?? new {track, source: ev.source ?? "youtube", startedAt: now, lastPos: ev.position, listened: 0, recorded: false}
prune sessions older than 6 h
if new session or event == start: (async) if profile==main && Last.fm connected && prefs.scrobble: lastfm.updateNowPlaying(track)
delta = ev.position - lastPos; if 0 < delta < 20: listened += delta; lastPos = position   (seeking never counts)
duration = ev.duration if finite and > 0 else track.duration
threshold = duration >= 30 ? min(duration/2, 240) : none
if !recorded && threshold && listened >= threshold: recorded = true; recordPlay(session)
if event == end: drop session
```
`recordPlay`: upsert track; `profile = active`; `fresh = profile == fresh`.
- `wantScrobble = !fresh && Last.fm session && prefs.scrobble`.
- `wantYT = !fresh && !isLibraryId && !isDeferredId && youtubeEnabled && signedInNow && prefs.report_youtube`.
- Insert `history(video_id, played_at = session.startedAt, source, scrobbled = want ? 0 : 2, yt_reported = want ? 0 : 2, profile)`.
- If wantScrobble: `track.scrobble(track, startedAt)`; success -> `scrobbled=1`; failure -> stays 0 (retried).
- If wantYT: `add_history(videoId)` (2.9); success -> `yt_reported=1`; failure stays 0.
- Emit "scrobbled(videoId)" (so the UI updates the history).
`source` values in history: whatever the client reports (`youtube`, `cache`, `plex`, `jellyfin`, `local`).

---

## 6. Library, playlists, profiles, settings, recommendations

### 6.1 Library ("liked")

The heart (`PUT /tracks/{id}/liked`): see 1.4. Library is local only: `liked` rows with `provider='local'`; imported rows have other providers; "liked" in the UI = `video_id IN (SELECT DISTINCT video_id FROM liked)`. Removing by video id deletes ALL rows with that `video_id` (any provider). `/library/liked/{id}` deletes one row. Matching/rematch in 7.9.

### 6.2 Settings (Prefs object) validation (`PUT /prefs`)

```
Prefs { sources?: [{id, on}], scrobble: Bool, reportYoutube: Bool, loveOnLastfm: Bool = true,
        lastfmSync: "off"|"pull"|"both" = "off", logYoutube: Bool = false,
        importPace: "original"|"normal"|"slow"|"very_slow" = "slow",
        audioCacheHours: Int = 3, deezer: Bool = false }
```
Validation (400): `importPace` must be a known pace ("importPace must be original, normal, slow or very_slow"); `audioCacheHours` must be -1 or 0...720; `sources`, if present, must list each of `plex, jellyfin, local, youtube` exactly once ("sources lists X twice" / "sources must list every source (X is missing)"); `lastfmSync` must be `off|pull|both`. Effects: stored under the keys of 4.2; `importPace` also applies immediately to the pacer; `audioCacheHours` to the cache (stream agent); `logYoutube` toggles the log (DROP). `deezer` only toggles whether the Deezer import UI is shown. `sources` order and `on` flags define audio source priority (section 8.3). `scrobble`: master switch for now-playing + scrobbles; `reportYoutube`: YouTube history pings; `loveOnLastfm`: heart also loves/unloves on Last.fm; `lastfmSync`: daily loves sync mode (7.7/9.6).

Source list normalization (`sources::parse`): stored list entries unknown to this version are skipped; each source kept once (first wins); missing sources appended on; garbage JSON -> default. `youtubeEnabled = youtube in the on-list`. When YouTube is off: no yt-dlp; YouTube-only endpoints fail with 412; home/search/radio/recommendations use only library sources.

### 6.3 Sources order and "local" source

`local` = the music folder of the device (web app scans it with the File System API). On iOS this slot is available for an "On this iPhone" library (Files/Music import); the server never played it. Keep the enum value so the settings list stays compatible; implementation optional.

### 6.4 Profiles (routes/profile.rs, services/profile.rs)

Two listener profiles: `main` and `fresh`. Fresh: talks to YouTube as an anonymous visitor with its own `visitorData` (never the Google cookie), keeps its own history and queue, never scrobbles to Last.fm or pings YouTube history, hides Last.fm picks in discover; library, playlists, Plex and settings are shared.
- `GET /profile` -> `{active, freshPlays = COUNT(history WHERE profile='fresh'), freshStartedAt = int(profile.fresh.started)}`.
- Switch: if different from the current queue profile: save current queue; set `profile.active`; first switch to fresh also sets `profile.fresh.started = now`; load the other profile's queue (version bump); emit queue.
- Reset fresh: delete fresh history; delete settings with prefix `queue.state.fresh` and `profile.fresh.visitor`; `profile.fresh.started = now`; if the live queue is fresh, reload it empty with version+1.
- Cookie usage: `cookie()` returns none in fresh. `signed_in_now` false in fresh. Cache keys include profile and signed-in flag.

### 6.5 Recommendations (services/recommend.rs)

`youtube_seed(seed) -> videoId?`: none when YouTube is off. Deferred id -> `Resolver.deferredYouTubeId`. YouTube id (not library) -> itself. Library id (`plex_`/`jf_`) -> `search_songs("<primaryArtist> <title>", 5)`, score each with `matching.score(...)`, keep `>= 0.6`, best.

`for_track(seed, limit, exclude)`:
- YouTube off -> `library_for_track`.
- `yt = watch_playlist(videoId: youtubeSeed, limit+10)` concurrently with `lf = lastfm_similar(seed, limit/3 + 2)`; failures of YouTube radio are logged and treated as empty.
- `lastfm_similar(seed, n)`: needs Last.fm API keys (not session) and non-empty `seed.artist`; `similar_tracks(artist,title, n*2)` take `n`; each resolved to a YouTube track via `resolver.resolve(artist,title,nil)` (4 concurrently, failures dropped).
- Interleave 2 radio : 1 Last.fm: loop with `turn`: `turn % 3 == 2 ? (lf.next ?? yt.next) : (yt.next ?? lf.next)`; stop when both empty or `out.count == limit`; skip tracks whose videoId is in `exclude`, is the seed, or whose `name_key` was seen (`name_key = primaryArtist(artist) + "|" + normalize(title)`; the seed's name_key is pre-seen). Upsert and return.

`library_for_track` (YouTube off): `similar` (Last.fm similar mapped through `sources.best_match` into library tracks, 4 concurrent), `byArtist` (library search for the primary artist, keep exact `primaryArtist` matches, shuffled), take: all `similar` first, then at most `ceil(limit/2)` more from same artist (`artistCap = out.count + ceil(limit/2)`), then random library songs (`(limit - out.count) * 2` candidates) until `limit`; same de-dup rules.

### 6.6 Library home (YouTube off) (`library_home`)

Shelves, only non-empty: "Recently played" (SQL in 4.3), "Your library" (SQL in 4.3), `"More by <first artist>"` (library songs by the last-played artist, max 20; first artist = text before `,;/` or `" & "`), then per library source on: `"From your music folder"` for local or `"From <Plex|Jellyfin>"` with 20 random songs. Items are `kind: "song"` HomeItems.

### 6.7 Discover (`recommend::discover`)

`recent = last 50 plays`; cache key `yt:{profile}:{lastfm 0|1}:discover:{recent.first ?? ""}`, TTL 1 h. Shelves: (1) `"Because you played <title>"` = `for_track(lastPlayedTrack, 20, exclude = recent)` if non-empty. (2) Only if profile main and Last.fm connected: top tracks (6, period 1month), for each `similar_tracks(artist,title, 8)` take 4, resolve all to YouTube tracks, drop ones in `recent`, dedupe by videoId; shelf `"Last.fm picks for you"`.

### 6.8 Resolver, remembered matches, missing audio

`Resolver.resolve(artist, title, duration?, force=false)` (services/resolver.rs):
1. `key = primaryArtist(artist) + "|" + normalize(title)`; look in `lookup_cache`: found with videoId and the track row exists -> return it. Negative (`video_id NULL`) and `!force` and age < 7 days -> nil.
2. YouTube off -> error "YouTube is turned off in Settings -> Audio sources".
3. `best = pick(search_songs("<artist> <title>", 8))` where `pick` = best `matching.score(title, artist, duration, cand...)` with `score >= 0.62`.
4. If none: second try with `simple = primaryArtist(artist) + " " + normalize(title)` if it differs from `lowercased "<artist> <title>"`.
5. If none: `search_videos("<artist> <title>", 10)`, best `score >= 0.8`.
6. Upsert the found track; store `lookup_cache(key, videoId or NULL, now)`.
`remember(artist,title,videoId)` stores a manual choice in `lookup_cache`. `remembered(...)` returns `nil` (never looked up), `.some(nil)` (negative), `.some(id)`.
`resolve_song(artist,title,album,duration,force)` (used by imports): YouTube on -> `resolve_opts`; off -> `sources.best_match` of `Track{videoId: song_id(...), ...}` among library sources.
`deferred_youtube_id(videoId)`: YouTube off -> nil; load track (error "unknown song"); `resolve(...)`; for `song_`/`local_` ids with a found video: copy its thumbnail into the track if the track has none, and `UPDATE liked SET status='matched' WHERE video_id=? AND status='deferred'`.
`video overrides` (`set_video_override(videoId, target?)`): target nil or equal to videoId deletes the row.

Missing audio (`services/missing.rs`): an in-memory set mirrors `missing_audio`. `mark(id, reason)` (inserts if new, log, notify), `clear(id)` (removes if present, notify), `list()`. Helpers on error strings (lowercased): `rate_limited` if it contains any of `try again later`, `429`, `too many requests`, `rate-limit`, `rate limit`, `sign in to confirm`; `video_gone(error)` (the stream agent's call): false when `rate_limited(error)`; otherwise true if the lowercased error contains any of: `video unavailable`, `private video`, `this video is not available`, `has been removed`, `account associated with this video has been terminated`, `copyright claim`, `not available in your country`, `members-only`, `join this channel`, `this video has been removed`, `no longer available`, `video is unavailable`, `is not a valid url`, `incomplete youtube id`. Tests in missing.rs (`gone_errors`).

### 6.9 Matching (services/matching.rs): port verbatim

```
BRACKETS  = (?i)[\(\[][^\)\]]*(official|video|audio|lyric|lyrics|visuali[sz]er|remaster(ed)?|explicit|clean|hd|hq|4k|mv|m/v|feat\.?|ft\.?|with |prod\.?|from |version|edit)[^\)\]]*[\)\]]
FEAT      = (?i)\s+(feat\.?|ft\.?|featuring)\s+.*$
DASH_SUFFIX = (?i)\s+-\s+(\d{4}\s+)?remaster(ed)?.*$|\s+-\s+(radio|single|album) (edit|version).*$
NON_ALNUM = [^\p{L}\p{N}]+
normalize(s): s = BRACKETS.replaceAll(" "); s = FEAT.replaceFirst(""); s = DASH_SUFFIX.replaceFirst("");
   s = lowercase(s).replace("&"," and ").replace(" - topic",""); s = NON_ALNUM.replaceAll(" "); collapse whitespace (split on whitespace, join " ")
primaryArtist(s): first = s split on any of [',',';','/'] first part; then split " & " first; then " x " first; return normalize(first)
similarity(a,b) (inputs already normalized): if a or b empty -> 0; a==b -> 1;
   if one contains the other -> 0.7 + 0.25 * (shorter.len / longer.len)   (len = UTF-8 byte length in Rust; use utf8.count)
   else Jaccard over space-separated token sets (0 if union empty)
scoreUnclamped(wantTitle, wantArtist, wantDur, candTitle, candArtist, candDur):
   wt=normalize(wantTitle); ct=normalize(candTitle); title=similarity(wt,ct)
   wa=primaryArtist(wantArtist); caFull=normalize(candArtist)
   artist = (wa nonEmpty && caFull.contains(wa)) ? 1.0 : max(similarity(wa, primaryArtist(candArtist)), (wa nonEmpty && ct.contains(wa)) ? 0.8 : 0.0)
   s = title*0.6 + artist*0.4
   if both durations: diff=|a-b|; if diff<=3: s+=0.1 elif diff>20: s-=0.25; then s -= min(diff,30)*0.002
score = clamp(scoreUnclamped, 0, 1)
LIVE_WORDS = (?i)\b(live|concert|tour|festival|session|sessions|unplugged|bootleg|in concert|acoustic)\b|\b\d{4}[.\-/]\d{2}[.\-/]\d{2}\b|\b\d{2}[.\-/]\d{2}[.\-/]\d{4}\b
looksLive(title, album?) = LIVE_WORDS matches title or album
```
Use `NSRegularExpression` (supports `\p{L}`, `\b`, `(?i)` via option). Port the Rust unit tests: `normalizes` ("Blinding Lights (Official Video)" -> "blinding lights"; "Song Name feat. Someone" -> "song name"; "Hey Jude - Remastered 2015" -> "hey jude"; `primaryArtist("Daft Punk, Pharrell Williams")` = "daft punk"), `scores`, `ranks_closer_duration_first` (exact 355 vs 361), `spots_live_recordings`.

---

## 7. Imports

All importers produce `ImportItem {providerId, title, artist, album?, duration?, videoId?}` and go through one job runner. On iOS the file-based ones come from `UIDocumentPickerViewController` (`UTType`s: `.commaSeparatedText`, `.json`, `.plainText`, `.propertyList`, `.zip`, `.data`, `.item` as the catch-all) with security-scoped URLs; read `Data`, pass to the parser with the filename.

### 7.1 YouTube Music liked songs

Requires YouTube on and a cookie (412 messages in 1.4). Fetch `liked_songs(10000)` (2.6, `VLLM`), upsert tracks, items with `providerId = videoId`, `videoId = videoId`, full metadata. Provider tag `ytmusic`. No lookups needed (video ids known). If `title`/`artist` empty and YouTube on, `ensure_track` calls `song_info`.

### 7.2 Text/CSV (`importers::parse_text`)

Sniff: `first = first line lowercased`; CSV if `first.contains(",") && (first.contains("title") || first.contains("track") || first.contains("name"))`.
- Not CSV: each non-empty trimmed line split on the first `" - "` (or `" – "` en dash) into artist, title; lines without a separator ignored. `providerId = "<artist lc>|<title lc>"`.
- CSV (RFC 4180, flexible record length, header trimmed + lowercased), column aliases in priority order of the alias list (first header equal to any alias, scanned in header order; note: `find` returns the first HEADER that matches ANY alias):
  - title: `track name, title, track, name, song, track title` (required, error "no title column in CSV")
  - artist: `artist name(s), artist name, artist, artists, artist(s)` (required, "no artist column in CSV")
  - album: `album name, album, album title`
  - duration ms: `duration (ms), duration_ms, track duration (ms)` -> `ms / 1000`
  - duration s: `duration, length` -> `parseDuration` ("3:45") else integer seconds
  - id: `track uri, spotify - id, isrc, id, track id`
  - rows missing title or artist skipped; `artist` has `;` replaced by `", "`; `providerId` = id column or `"<artist lc>|<title lc>"`.
Test: Exportify row `spotify:track:1,Get Lucky,"Daft Punk;Pharrell Williams",RAM,248000` -> artist `"Daft Punk, Pharrell Williams"`, duration 248; lines `"Daft Punk - Get Lucky\n\nEminem - Lose Yourself"` -> 2 items.
Covers Exportify, TuneMyMusic, Soundiiz (they emit CSV with these headers), Deezer exports. Provider tag: `body.provider` default `file`.

### 7.3 Deezer favourites

`userId` input handling: trim; strip a leading `https://www.deezer.com/`; take the substring after the last `/` (note: a trailing query like `?x=1` is not stripped by the server; strip it on iOS). Save `deezer.user_id`. Fetch `GET https://api.deezer.com/user/<urlencoded id>/tracks?limit=100` (+ `access_token=<t>` if given), follow `next` until absent. If the response has `error`: fail with `"deezer: <error.message>"`. Item: `providerId = String(id)`, `title`, `artist = artist.name`, `album = album.title`, `duration` (seconds). Tracks matched to YouTube (7.9). Needs public profile or token. Provider tag `deezer`.

### 7.4 Arbitrary export files (`fileimport.rs`): format sniffing

`parse(bytes, filename)`: `collect` recursively (depth <= 4), then `dedupe` by `providerId`; zero items -> error `"No tracks found in <filename>. Supported: Demus exports, JSON, plist, SQLite, zip, M3U, CSV, or 'Artist - Title' lines."`
Order of detection:
1. Zip (magic `PK\x03\x04`): for every non-directory entry not starting with `__MACOSX`, read up to 256 MiB and recurse with the entry name (errors per entry swallowed).
2. Gzip (`1f 8b`): inflate (max 256 MiB), recurse with name minus `.gz`.
3. SQLite (`SQLite format 3\0`): copy to a temp file, open read-only, for every table (not `sqlite_%`) dump up to 100000 rows into JSON objects, column names with a leading `Z` stripped when the rest is non-empty and the name does not start `Z_` (Core Data `ZTITLE` -> `TITLE`); BLOB cells starting `bplist` are plist-decoded (+ NSKeyedArchiver unarchive), other BLOBs parsed as JSON else null; then walk. Output is `{tableName: [rows...]}`.
4. Binary/XML plist (`bplist` magic, name ends `.plist`, or first 512 bytes contain `<plist` / `PropertyList-1.0.dtd`): parse, convert to JSON (dict->object, array, bool, int, real, string; date -> ISO string; data starting `bplist` -> nested plist decode+unarchive; data that is valid JSON -> the JSON; other data -> null; UID -> `{"$uid": n}`), unarchive NSKeyedArchiver, walk.
5. Text: strip BOM, trim. If it starts with `{` or `[` -> JSON (whole document), else JSON Lines (each line that parses; if any parsed -> done), then walk.
6. M3U: `#EXTM3U` first line or name ends `.m3u`/`.m3u8` -> `parseM3u`.
7. YouTube link lists: lines matching `YT_URL` yield `ImportItem(providerId=id, title="", artist="", videoId=id)`; used only if links * 2 >= number of non-empty lines.
8. Else `parse_text` (7.2).

`YT_URL` = `(?:youtube\.com/(?:watch\?(?:.*&)?v=|embed/|shorts/|v/)|youtu\.be/|music\.youtube\.com/watch\?(?:.*&)?v=)([A-Za-z0-9_-]{11})`; `YT_ID` = `^[A-Za-z0-9_-]{11}$`.

NSKeyedArchiver unarchive (`unarchive`): only when the root has `$objects` array and `$archiver == "NSKeyedArchiver"`; root = `$top.root` or the first `$top` value. `resolve(v)`: a `{"$uid": n}` -> `objects[n]` (string `"$null"` -> null) resolved recursively (max depth 64); object with `NS.keys` + `NS.objects` arrays -> dictionary (keys must resolve to strings); with `NS.objects` only -> array; `NS.string` or `NS.relative` -> that; `NS.time` -> value; otherwise object with `$class` removed and values resolved; arrays element-wise. (Apple: `PropertyListSerialization` yields UIDs as `CFKeyedArchiverUID`, an opaque type; to get UIDs, parse the binary plist yourself or use the Rust-style path: decode with a small bplist reader. Plain `NSKeyedUnarchiver` cannot be used without the app's classes. Plan a minimal bplist parser that preserves UIDs: object marker `0x8n` = UID of n+1 bytes.)

Track-shaped object walk (`walk(v, depth)`, max depth 64): for an object: if `trackFrom(object)` yields an item, add it and do NOT descend; else descend into every value. Arrays: descend into each element. Strings longer than 20 chars starting with `{` or `[` that parse as JSON are walked (embedded JSON).

`trackFrom(m)` (keys matched case-insensitively, first listed key with a non-null value wins):
- title: `title, trackName, songName, trackTitle, songTitle, name, song, track` via `asText`.
- artist: `artist, artistName, artists, artistNames, author, creator, channel, channelTitle, channelName, uploader, subtitle, performer` via `asText`, then trailing `" - Topic"` removed.
- album: `album, albumName, albumTitle, collectionName`; duration: `duration, durationSeconds, lengthSeconds, length, durationMs, duration_ms, durationInSeconds` via `durationSecs`.
- videoId via `findVideoId`.
- Accept only if (title && artist) or (title && videoId) or (videoId). Reject container objects: when there is no videoId and some value is an array of more than 1 element that are ALL objects.
- If artist empty and title contains `" - "`: split into artist/title at the first one.
- `providerId = videoId ?? "<artist lc>|<title lc>"`.
`asText(v)`: string trimmed non-empty; array -> non-empty texts joined `", "`; object -> `asText` of its first present key of `name, title, text, displayName`; else nil.
`findVideoId(m)`: for keys `videoId, youtubeId, youtubeVideoId, ytId, ytVideoId, video_id, youtube_id, sourceId, externalId` (case-insens): a string that matches `YT_ID` or contains a `YT_URL` -> that id; else any string value containing a `YT_URL`; else key `id`/`identifier` as `YT_ID` when the object has any key containing `youtube`, `channel`, `thumbnail` or `video`.
`durationSecs(v)`: number: <= 0 -> nil; > 36000 -> milliseconds (divide by 1000); string: `parseDuration` else float string truncated.
`parseM3u`: `#EXTINF:<secs>,<name>` followed by a non-comment line `L`: `duration` if > 0, `name`; `videoId` from `YT_URL` in `L`; if no name, display = URL-decoded file name without extension; split `display` at first `" - "` into artist/title (else artist empty, title = display); skip when title empty and no videoId; `providerId = videoId ?? "<artist lc>|<title lc>"`.
Provider tag: `q.provider` default `file` (the web UI sends `demus` for Demus). The Demus export format is undocumented; the sniffing above is the importer.
Tests to port (fileimport.rs): JSON with YouTube ids (nested `artist: {name}`, `artists: [..]`, URL in `url`), NSKeyedArchiver plist graph, zipped JSON + M3U, SQLite Core Data (`ZSONG`).

### 7.5 Matching to YouTube while importing

`process_items(jobId, provider, items, done0, matched0, lazy)`, per item in order:
1. `existing = SELECT video_id FROM liked WHERE provider=? AND provider_id=?`; keep it unless it is a `song_` id and this run is not lazy (full imports resolve what quick ones deferred).
2. Decide `videoId`:
   - item has `videoId` -> `ensure_track` (see below), use it.
   - else existing -> use it.
   - else `lazy`: `remembered(artist,title)`: `.some(id)` -> id; otherwise create a deferred `song_` id (`deferred_song`: upsert `Track{videoId: song_id(...)...}` if not present).
   - else resolve: `resolve_song(artist,title,album,duration,false)`; sleep `song_gap()`; success -> its videoId or nil; failure -> log, `status="error"`.
3. `status`: `deferred` if videoId is a `song_` id (and `deferred += 1`), `matched` if videoId (and `matched += 1`), else `unmatched` (or `error`).
4. Upsert:
```sql
INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES(?...,now)
ON CONFLICT(provider,provider_id) DO UPDATE SET
  title=excluded.title, artist=excluded.artist, album=excluded.album, duration=excluded.duration,
  video_id=CASE WHEN liked.status='manual' THEN liked.video_id ELSE excluded.video_id END,
  status=CASE WHEN liked.status='manual' THEN 'manual' ELSE excluded.status END;
UPDATE import_jobs SET done=?, matched=? WHERE id=?;
```
   (`added_at` is kept on update, so re-imports do not reorder.) Emit progress every 10 items.
`ensure_track(videoId, item)`: skip if track row exists, or the id is a library/deferred id, or (incomplete metadata and YouTube off). If title and artist are both present: store `Track{videoId, title, artist, album, duration, thumbnail: "https://i.ytimg.com/vi/<id>/hqdefault.jpg"}`; else sleep 100 ms and `song_info(videoId)` (errors ignored).

### 7.6 Retry unmatched (rematch)

Job provider `rematch`. Rows `SELECT id, artist, title, album, duration FROM liked WHERE status IN ('unmatched','error')`. For each: `resolve_song(..., force=true)`: found -> `matched`; none -> `unmatched`; failure -> `error`; `UPDATE liked SET video_id=?, status=? WHERE id=? AND status<>'manual'`; update job progress; sleep `song_gap()`.

### 7.7 Last.fm loved tracks import and sync: see 9.6

### 7.8 Spotify playlists (services/spotify.rs)

Not an importer into `liked`: playlists are stored whole in `spotify_playlists.data` (JSON) and songs get `spotify_<trackId>` ids (matched to audio only when played).
- Link parsing `playlist_id(input)`: trimmed; a bare 22-char alphanumeric id; `spotify:playlist:<id>`; otherwise substring after `"/playlist/"` taking the leading alphanumeric run (handles `intl-xx/`, `?si=`, `embed/`); must be exactly 22 base62 chars.
- Fetch (embed page): `GET https://open.spotify.com/embed/playlist/<id>` headers `user-agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:133.0) Gecko/20100101 Firefox/133.0`, `accept-language: en`, timeout 20 s. HTTP error -> "Spotify didn't find that playlist (is it public?)". Take the text between `<script id="__NEXT_DATA__" type="application/json">` and `</script>`, parse JSON; entity = `props.pageProps.state.data.entity` (null -> "Spotify didn't return that playlist (is it public?)"). `thumbnail` = the `coverArt.sources` entry with the largest `width`. `name = entity.name ?? entity.title ?? "Spotify playlist"`; `owner = entity.subtitle` (non-empty). Tracks from `entity.trackList[]`: need `uri` with prefix `spotify:track:`; `Track{videoId: "spotify_"+id, title, artist: subtitle with U+00A0 replaced by space, album nil, duration ms/1000, thumbnail = playlist cover}`. If `tracks.count >= 100` add the note "Spotify's public page only lists the first 100 songs..." (adapt the wording: on iOS suggest importing an Exportify/Chosic CSV via the document picker). `source = "embed"`.
- Resync: `open(id, refresh)`: not stored -> nil; fresh (< 3600 s and !refresh) -> stored; else refetch, keep export songs (`with_export`: if the stored copy came from an export, the first 100 follow Spotify and the extra songs after them are kept), apply known art (`spotify_art` table + art found in the old copy that differs from the cover), store; on failure return the stored copy with note "Couldn't resync with Spotify (<err>); showing the list from the last sync.".
- Store: upsert all tracks, `INSERT INTO spotify_playlists ... ON CONFLICT(id) DO UPDATE SET name, owner, thumbnail, count, data, synced_at` (keeps `added_at`).
- Album art on first play (`art_on_play`): once per track id per process: `GET https://open.spotify.com/oembed?url=https://open.spotify.com/track/<tid>` (8 s, same UA) -> `thumbnail_url`; save `spotify_art(track_id,url)`; update the track row, stored playlists containing it (rewrite `data`), and queue items (bump version, save).
- Export CSV (Exportify/Chosic) `parse_exportify(csv)`: BOM stripped; header aliases (lowercased): id column among `track uri, spotify track uri, uri, spotify uri, spotify track id, spotify id, track id, id, spotify track url, track url, spotify url, url, link` (must have a Spotify track id in the first 20 rows, else the column in which at least half of the first 20 rows hold ids), title `track name, song, song name, name, title, track, track title` (required: "no song title column"), artist `artist name(s), artist names, artist name, artists, artist, artist(s)`, album `album name, album, album title`, duration ms `track duration (ms), duration (ms), duration_ms, duration ms`, duration text `time, duration, length, track duration`, art `album image url, spotify track img, spotify track image, track image, album image, album art url, album art, image url, image, cover, artwork`. Cell id extraction (`cell_track_id`): `spotify:track:<id>`, a `open.spotify.com/track/<id>` URL (up to `?`, `/`, `#`), or a bare 22-char id. Local files (`spotify:local:...`) skipped; duplicates by id skipped; `artist` has `;` -> `", "` and `\,` -> `,`; `thumbnail` kept only if it starts `https://`. Error "This doesn't look like a Spotify playlist export (no Spotify track ids in it)" / "No Spotify songs in that file".
- `add_export(id, csv)`: playlist must exist ("Import the playlist's link first"); the export must share at least one song with the stored list (else "That file is from a different playlist (none of its songs are in "<name>")"); art cells saved into `spotify_art`; songs without art get the playlist cover; stored with `source="export"`, `exportAt=now`, note nil.
Tests: playlist link parsing cases and the Exportify CSV in `spotify.rs` tests.

### 7.9 Import job runner (state machine)

`start(provider, lazy, fetch)`: `INSERT INTO import_jobs(provider,status,started_at) VALUES(?, 'running', now)` -> `jobId`; spawn background work: `items = fetch()`; `UPDATE import_jobs SET total=?`; `process_items(...)`; if `deferred > 0` set note `"1 song is matched when it first plays"` / `"N songs are matched when they first play"` (via `UPDATE import_jobs SET done=total, matched=?, note=?`); finally `UPDATE import_jobs SET status='done'|'failed', error=?, finished_at=now`. Progress events -> UI. `status` values: `running`, `done`, `failed`. Job providers: `ytmusic`, `deezer`, `file` (or client-provided), `lastfm`, `lastfm-sync`, `rematch`.

### 7.10 iOS specifics for imports

- Runs in-process. Long imports need `UIApplication.beginBackgroundTask` (about 30 s) and a `BGProcessingTaskRequest` to continue; make the job resumable: on launch convert `status='running'` rows to `failed` with error "app was closed" (as the server does) but ALSO persist the parsed `[ImportItem]` of the job in a staging table (suggested addition: `import_pending(job_id, idx, json)`) so "Resume" can continue at `done`. Without staging, re-running the same file is already idempotent: matched rows (`liked` unique `(provider, provider_id)`) are reused via step 1 of 7.5, so only unmatched items cost network calls.
- Rate limiting: imports use `.background` priority (2.2): 1 request per ~6-12 s at default pace; a 2000-song import is hours. Defaults to `slow` (6 s base + jitter): UI should offer "Match when played" (`lazy = true`) as the fast path.

---

## 8. Plex and Jellyfin; source selection

### 8.1 Plex API calls (services/plex.rs)

Constants: `PRODUCT = "ytp"`; `MATCH_THRESHOLD = 0.82`; `MATCHER_VERSION = 2`; `NEGATIVE_TTL = 3 days`; `MATCH_SEARCH_LIMIT = 50`.
- Client id: `plex.client_id` (random UUID string created once).
- plex.tv calls: headers `accept: application/json`, `X-Plex-Product: ytp`, `X-Plex-Client-Identifier: <client id>`, optional `X-Plex-Token`. Non-2xx = error.
- Start PIN: `POST https://plex.tv/api/v2/pins?strong=true` -> `{id, code}`; `authUrl = https://app.plex.tv/auth#?clientID=<enc cid>&code=<enc code>&context%5Bdevice%5D%5Bproduct%5D=ytp`. iOS: open `authUrl` in `ASWebAuthenticationSession` (no callback: user finishes in the page; or `SFSafariViewController`) and poll.
- Check PIN: `GET https://plex.tv/api/v2/pins/<id>` -> when `authToken` is a non-empty string save it as `plex.account_token` and return true; else false (poll every ~1-2 s).
- Servers: `GET https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1` with `X-Plex-Token: <account token>`; keep resources whose `provides` string contains `server`; map `{name, clientIdentifier, accessToken (default account token), owned, connections:[{uri, local, relay}]}`. Not logged in -> error "not logged in to plex.tv". The client picks a connection (prefer `local` then non-relay https), then `set_server`.
- Set server(url, token): `GET <url>/identity` (`accept: application/json`, `X-Plex-Token`, timeout 8 s); error "could not reach plex server"; `machineIdentifier` = `MediaContainer.machineIdentifier`; save `plex.url` (trailing `/` trimmed), `plex.token`; `DELETE FROM plex_matches`.
- Disconnect: delete `plex.url`, `plex.token`, `plex.account_token`; clear `plex_matches`.
- `enabled` = server configured AND plex is in the on-list of `prefs.sources`.
- Search(query, limit): `GET <url>/hubs/search?query=<q>&limit=<n>&includeCollections=0` (header `X-Plex-Token`, accept json, 8 s). For every `MediaContainer.Hub[]` with `type == "track"`, each `Metadata[]` parsed by `PlexHit.parse`.
- Track by key: `GET <url>/library/metadata/<enc key>`: 404 -> nil; `MediaContainer.Metadata[0]`.
- `PlexHit.parse(m)`: requires `m.Media[0].Part[0].key`; `ratingKey = m.ratingKey`; `partKey`; `codec = Media[0].audioCodec`; `title = m.title`; `albumArtist = m.grandparentTitle ?? ""`; `artist = m.originalTitle ?? albumArtist`; `duration = m.duration/1000`; `album = m.parentTitle` (non-empty); `thumb = m.thumb ?? m.parentThumb`. `to_track()`: `videoId = "plex_" + ratingKey`, thumbnail = Plex art reference (8.4).
- Stream URL (`stream_url(track, budgetKbps?)` returns `(url, kbps)`): codec lowercased; `direct` = codec is nil or in `mp3, aac, flac, opus, vorbis, pcm, wav`; assumed original bitrate = 1000 for `flac, alac, pcm, wav` else 320. If `direct` and (no budget or budget >= original): `<url><partKey>?X-Plex-Token=<enc token>`, kbps = original. Otherwise transcode: `rate = plexBitrate(budget)` = first of `[320,256,192,128,96,64]` that is `<= budget` (320 if no budget; 64 if none fit); URL `<url>/music/:/transcode/universal/start.mp3?path=<enc "/library/metadata/<ratingKey>">&mediaIndex=0&partIndex=0&protocol=http&directPlay=0&directStream=0&musicBitrate=<rate>&X-Plex-Product=ytp&X-Plex-Platform=Chrome&X-Plex-Client-Identifier=<cid>&X-Plex-Token=<enc token>`. For iOS pass `X-Plex-Platform: iOS` is fine but keep `Chrome` for parity unless tested. AVPlayer plays the direct file (flac OK on iOS 11+, opus not natively: transcode `opus`/`vorbis` to MP3 on iOS; this is the stream agent's decision, expose `directPlayCodecs` as a parameter).
- iOS networking caveats: Plex servers on LAN are usually `http://192.168.x.x:32400` -> ATS blocks cleartext; set `NSAppTransportSecurity` / `NSAllowsLocalNetworking = YES` (and `NSAllowsArbitraryLoadsForMedia` for AVPlayer if needed), add `NSLocalNetworkUsageDescription` (local network permission prompt), and prefer `*.plex.direct` https connections.

### 8.2 Matching tracks to Plex

`rank(want, hit) -> (score, rank)`:
```
s(artist) = scoreUnclamped(want.title, want.artist, want.duration, hit.title, artist, hit.duration)
base = max(s(hit.track.artist), s(hit.albumArtist))
r = base
if both albums: r += 0.15 * similarity(normalize(wantAlbum), normalize(hitAlbum))
if looksLive(hit.title, hit.album) && !looksLive(want.title, want.album): r -= 0.2
return (clamp(base,0,1), r)
```
`candidates(track)`: `titleQ = normalize(track.title)`; `hits = search(titleQ, 50)`; if empty: `search("<primaryArtist> <titleQ>", 50)`; sort by rank descending; return `(hit, score)`.
`find_match(track)` (what plays a YouTube song from Plex): Plex-only id -> `track_for_id`. Cached row `c`: if `c.manual || (c.matched && c.version >= 2)` -> return its track (nil if manual-blocked); if `!c.matched && now - c.checked_at < 3 days` -> nil. Otherwise take the first candidate with `score >= 0.82`, `store(videoId, track, manual: false)`.
`track_for_id(plex_id)`: cached matched row -> its track; else `track_by_key`, and store with `manual=1`.
`pin(videoId, ratingKey)`: `track_by_key` (error "that track is no longer on the Plex server"), store manual. `block(videoId)`: store manual with no track. `forget(videoId)`: `DELETE FROM plex_matches WHERE video_id=?`.
`choice(videoId) -> (mode, track?)`: row manual: `(picked if matched else off, track)`; row auto: `(auto, track if version >= 2)`; none: `(auto, nil)`.
`GET /plex/matches/{id}`: `current` = nil if mode off; stored track's ratingKey if present; else (auto, not yet matched) the best candidate with score >= 0.82. `candidates` = those with `score >= 0.5`, first 30, with `live = looksLive(...)`.
Store: `INSERT OR REPLACE INTO plex_matches(video_id,matched,rating_key,part_key,codec,title,artist,checked_at,manual,version) VALUES(...,now,manual,2)`.
`/plex/search` Track results use `plex_` ids with `thumbnail` as in 8.4.

### 8.3 Audio source planning (services/sources.rs)

`Source = plex | jellyfin | local | youtube`; default order (all on): plex, jellyfin, local, youtube.
`plan(own, order, ready)`: `out = [own]` if the id is source-only (plex_/jf_), then for each source `s` in the on-list: usable if `s == youtube` or `s in ready`; skip if already in `out`; skip YouTube if `own` is set (source-only songs never go to YouTube). `ready` = Plex connected and Jellyfin connected (never `local`, played by the app). `libraries` = plan(nil...) minus youtube. A source-only song tries its own library first even when that library is switched off.
`find_item(source, videoId, track)`: source-only id for that source -> `track_for_id`; else `find_match(track)` (tags). `not_found_message(tried)`: `"No audio source is on. Turn one on in Settings -> Audio sources."` when none, else `"Not found in A"`, `"A or B"`, `"A, B or C"` with labels `Plex, Jellyfin, the music folder, YouTube`.
Tests to port: `defaults_and_migration`, `stored_lists_are_completed`, `validation`, `play_order`, `source_only_ids`, `messages` in sources.rs.

### 8.4 Artwork of Plex/Jellyfin tracks on iOS

The server proxied art so browsers need no token. On iOS build the absolute URL and let the image loader fetch it:
- Plex: `<plex.url>/photo/:/transcode?width=400&height=400&minSize=1&upscale=1&url=<enc thumbPath>&X-Plex-Token=<token>` where `thumbPath` must start `/library/metadata/` and not contain `..` (server validation).
- Jellyfin: `<jf.url>/Items/<id>/Images/Primary?maxWidth=400&maxHeight=400&quality=90&api_key=<token>`; if 404, fetch the item (`GET /Items/<id>?userId=<uid>`, fallback `/Users/<uid>/Items/<id>`) and use its `AlbumId`'s Primary image.
Store a stable pseudo-URL in `tracks.thumbnail` (e.g. `ytp-plex://<thumbPath>` / `ytp-jf://<id>`) and resolve at display time, so tokens/URLs are not baked into the DB. (The web DB stores `/api/plex/art?path=...`.)

### 8.5 Searching libraries

`search_library(query, limit)`: `words = normalize(query).split`; empty -> []. For each library (Plex search 15; Jellyfin search 25) concurrently; failures logged per source. Keep a hit only if every word is contained in `normalize(artist + " " + albumArtist + " " + title + " " + album)`; dedupe by `name_key` across sources (first source in priority order wins); truncate to `limit`; upsert tracks.
`best_match(want)`: for each library in order: candidates, first with `score >= 0.82`; upsert and return the library track.
`random_tracks(source, n)`: DB-only query in 4.3.

### 8.6 Jellyfin (services/jellyfin.rs, routes/jellyfin.rs)

Constants: `CLIENT = "ytp"`, `DEVICE = "ytp server"` (use "ytp ios"), `MATCH_THRESHOLD 0.82`, `MATCHER_VERSION 1`, `NEGATIVE_TTL 3 d`, `MATCH_SEARCH_LIMIT 50`, timeout 8 s, art timeout 15 s. Device id: `jellyfin.device_id` (UUID simple, generated once).
- Auth header value: `MediaBrowser Client="ytp", Device="<device>", DeviceId="<device id>", Version="<app version>"` + `, Token="<token>"` when known. Authenticated requests send `Authorization`, `X-Emby-Authorization` (same value) and `X-Emby-Token: <token>`, `accept: application/json`.
- Connect(url, username, password): normalize url (trim; empty -> "Enter the Jellyfin server address"; add `http://` if no scheme; must be http/https with a host else "That isn't a valid server address"; drop query/fragment; trim trailing `/`); username required ("Enter your Jellyfin user name"). `GET <url>/System/Info/Public` (8 s): error -> "Couldn't reach a server at <url>" (+ " (it didn't answer in time)" on timeout); non-2xx or no `Id` -> "That address doesn't look like a Jellyfin server"; `serverName = ServerName ?? "Jellyfin"`. `POST <url>/Users/AuthenticateByName` JSON `{"Username": u, "Pw": password}` with the unauthenticated auth header: 401/403 -> "Wrong user name or password"; other non-2xx -> "The Jellyfin server refused the sign-in (HTTP n)"; `AccessToken` and `User.Id` (normalized: dashes removed, lowercase, 32 hex) required. Save `jellyfin.url/.token/.user_id/.user/.server_name`; `DELETE FROM source_matches WHERE source='jellyfin'`.
- Disconnect: best-effort `POST /Sessions/Logout` (3 s); delete the five `jellyfin.*` connection keys; clear match cache.
- Items search: `GET <url>/Items?IncludeItemTypes=Audio&Recursive=true&Fields=MediaSources,Path&searchTerm=<q>&Limit=<n>&userId=<uid>`; on 404 retry `GET /Users/<uid>/Items?...` without `userId`; 401 -> "Jellyfin sign-in expired: sign in again in Settings". `Items[]` -> `JellyfinHit.parse`. By id: same with `Ids=<id>`.
- `JellyfinHit.parse(m)`: `itemId = normalize(m.Id)` (required); `title = m.Name`; `albumArtist = m.AlbumArtist ?? ""`; `artist` = `m.Artists` joined `", "` (trimmed non-empty) else albumArtist; `source = m.MediaSources[0]`; stream codec = first `MediaStreams[]` with `Type == "Audio"` -> `Codec`; `container = source.Container ?? m.Container`; `codec = pickCodec(container, streamCodec)`: container lowercased; if the container (comma-split) is among `mp3,m4a,mp4,m4b,aac,flac,ogg,oga,opus,webm,wav` (or unknown) prefer the stream codec else container; otherwise the container. `duration = RunTimeTicks / 10_000_000` (> 0); `album = m.Album`; `hasArt = m.ImageTags.Primary non-empty || m.AlbumPrimaryImageTag non-empty`. `to_track`: `jf_<itemId>`.
- `rank` and `candidates`: like Plex, plus a title fallback: search `titleQ`; if empty and the raw title differs, search the raw title; if still empty `"<primaryArtist> <titleQ>"`.
- `find_match`: not configured -> nil; source-only -> `track_for_id`; cached row: `manual || (matched && version >= 1)` -> its track; `!matched && version >= 1 && age < 3 days` -> nil; else best candidate `>= 0.82`; `store(manual: false)`. Stored in `source_matches(source='jellyfin', video_id, matched, item_id, codec, title, artist, checked_at, manual, version=1)` via `INSERT OR REPLACE`.
- `pin(videoId, itemId)`: `normalize_item_id` must succeed ("not a Jellyfin item id"); item must still exist ("That track is no longer on the Jellyfin server"). `PUT /jellyfin/matches` accepts `itemId` either bare or with the `jf_` prefix; clears missing.
- Stream URL: `lossless` codecs `flac, alac, wav, ape, wv, wavpack, aiff, pcm*, dsd*` -> original 1000 else 320; `browserFriendly` codecs `mp3, aac, m4a, flac, opus, vorbis, ogg, oga, wav, pcm_s16le, pcm_s24le` (or none). Direct when friendly and (no budget or budget >= original): `<url>/Audio/<id>/stream?static=true&api_key=<enc token>` (kbps = original). Else `<url>/Audio/<id>/stream.mp3?audioCodec=mp3&audioBitRate=<rate*1000>&deviceId=<enc device>&api_key=<enc token>` with `rate = plexBitrate(budget)`.
- Tests: `ids`, `parses_items`, `codecs`, stream URL cases in jellyfin.rs tests.

---

## 9. Last.fm (services/lastfm.rs)

### 9.1 API basics

Base `https://ws.audioscrobbler.com/2.0/`; user-agent `ytp/0.1`; timeout 20 s; response format JSON (`format=json`). Error: JSON with numeric `error` -> throw `"last.fm <method> error <code>: <message>"`.
Keys: API key + shared secret (settings `lastfm.api_key`, `lastfm.api_secret`, or env). iOS: user enters them in Settings (Keychain); `configured = keys exist` (needed for similar-tracks even without a session). Session: `lastfm.session_key` + `lastfm.username`.

### 9.2 Signing algorithm and request shape

For every call build a dictionary of string params: the call's params + `method` + `api_key` (+ `sk` when the call needs the session). If `signed`: sort ALL params by key (byte-wise ascending, i.e. `BTreeMap` order), concatenate `key1value1key2value2...` using the raw (non-URL-encoded) UTF-8 values, append the shared secret, `api_sig = lowercase hex(MD5(thatString))`, add `api_sig`. THEN add `format=json` (never part of the signature; `callback` also excluded by Last.fm's rule). Signed calls are `POST` with `application/x-www-form-urlencoded` body of all params; unsigned calls are `GET` with the params as the query string.
Test vector: params `method=track.love, api_key=abc, sk=xyz, artist=Cher, track=Believe`, secret `shh` -> base string `api_keyabcartistCheremethodtrack.loveskxyztrackBelieveshh` -> MD5 `64f04c6aec23b2eea80b7e2ced2aee4c`.

### 9.3 Auth flow

Server: `GET /lastfm/login?callback=<url>` returns `https://www.last.fm/api/auth/?api_key=<enc key>&cb=<enc callback>`; Last.fm redirects to `<callback>?token=<token>`; `POST /lastfm/session {token}` -> `auth.getSession` (signed, POST, params `token`): `session.key` and `session.name` saved. 
iOS: `ASWebAuthenticationSession(url: authURL, callbackURLScheme: "ytp")` with `cb = ytp://lastfm` (register the scheme in Info.plist; Last.fm accepts any `cb` URL). On callback read `token` query item and call `auth.getSession`. Fallback if the custom scheme is rejected: `auth.getMobileSession` (signed POST: `username`, `password`; returns `session.key`/`session.name`) via an in-app username/password form (do not store the password). Disconnect: delete `lastfm.session_key` and `lastfm.username` (prefix deletes).

### 9.4 Calls

| Purpose | method | signed | session | params | Result |
|---|---|---|---|---|---|
| Now playing | `track.updateNowPlaying` | yes (POST) | yes | `artist` (first artist), `track`, `album?`, `duration?` | |
| Scrobble | `track.scrobble` | yes (POST) | yes | same + `timestamp` (unix seconds the play STARTED) | if `scrobbles.@attr.ignored > 0` log `scrobbles.scrobble.ignoredMessage.#text` (still counts as success) |
| Love / unlove | `track.love` / `track.unlove` | yes | yes | `artist` (first artist), `track` | |
| Is loved | `track.getInfo` | no (GET) | no | `artist` (first), `track` = `normalize(title)`, `username`, `autocorrect=1` | `track.userloved == "1"`; any error -> unknown (nil) |
| Loved list | `user.getLovedTracks` | no | no | `user`, `limit=1000`, `page` | page loop until empty or `page >= lovedtracks.@attr.totalPages`; items `(track.artist.name, track.name)` |
| Similar | `track.getSimilar` | no | no | `artist` (first), `track` = `normalize(title)`, `autocorrect=1`, `limit` | `similartracks.track[]` -> `(artist.name, name, match as float)`; cached 7 days under `lastfm:similar:<limit>:<primaryArtist>|<normalize title>` |
| Top tracks | `user.getTopTracks` | no | no | `user`, `period=1month`, `limit` | `(artist.name, name, score 1.0)`; cached 6 h `lastfm:top:<user>:<limit>` |
| Session | `auth.getSession` | yes | no | `token` | |

`first_artist(s)` = text before the first `", "`, trimmed (artists are stored comma-joined, so this takes the first artist; note `track_params` uses this while `similar` uses `first_artist` too).

### 9.5 Now playing, scrobble rules, offline retry

Rules in 5.5: scrobble only when profile is main, session exists, `prefs.scrobble`, track >= 30 s, listened >= `min(duration/2, 240 s)` of REAL forward listening (deltas of 0 to 20 s between progress events; seeks do not count). Timestamp = session start time. Offline retry: the `history.scrobbled` column (0 pending, 1 done, 2 never); a retry loop (10.2) scans `scrobbled=0 AND played_at > now - 13 days` (Last.fm rejects older than 14 days) oldest first, max 50 per round, stops at the first failure. Play reports are written to `history` BEFORE the network call so nothing is lost offline.

### 9.6 Loves sync (library <-> Last.fm), `importers.rs`

`loveKey(artist,title) = primaryArtist(artist) + "|" + normalize(title)`.
- One-way pull (`mode=pull`, `POST /import/lastfm`): `loved = loved_tracks()`; skip loves whose key already exists in `liked` under a provider other than `lastfm`; items `providerId = "<artist lc>|<title lc>"`, provider tag `lastfm`; remove `liked` rows of provider `lastfm` whose providerId is no longer in the loved set; then normal import matching (7.5).
- Two-way (`mode=both`, `POST /library/sync-lastfm`, provider `lastfm-sync`): `plan_sync(lib, loved, prev)`; `prev` = `lastfm_sync(key -> lf_seen)`.
  - Build `libKeys` (key -> row ids, artist, title) and `lfKeys` (key -> artist,title).
  - Fuzzy pair: library-only keys grouped by title; for each Last.fm-only key with the same title, find a library-only candidate whose artist has `similarity >= 0.5` or whose first 4 characters match (artist length >= 4); pair them, push both keys to `both`.
  - For each unpaired library key: in Last.fm -> `both`; else by `prev`: `lf_seen=1` -> remove locally (it was un-loved on Last.fm); `lf_seen=0` -> `pending` (we loved it but never saw it listed); not in prev -> `love` (new local like).
  - For each unpaired Last.fm key not in library: in prev -> `unlove` (it was removed locally); else `add` (new love).
  - Safety: if `remove + unlove > 25` and `(remove+unlove)*4 > prev.count` abort with "stopped: this sync would remove N songs ... Nothing was changed."
  - Execute: loves paced 250 ms (abort after 10 consecutive failures, saving state first), unloves, then delete removed library rows, save `lastfm_sync` (rows: `both` -> 1, `pending` -> 0, loved ok -> 0), then import the `add` items through the normal matcher, save again with adds as 1. Progress note `"♥ N on Last.fm · +M to library [· un-loved K][· removed R][· F failed]"`.
  - Tests to port: `two_way_plan`, `parses_*` in importers.rs.
- Daily trigger (10.3).

---

## 10. Background jobs and timers

| Server job | Cadence | Does | iOS equivalent |
|---|---|---|---|
| `playback::spawn_retry_loop` | every 600 s | `retry_youtube` (history `yt_reported=0`, last 24 h, same profile, max 10 per round, requires YouTube on, signed in now, `prefs.report_youtube`, profile != fresh; stops at first error) then scrobble retry (9.5) | `BGAppRefreshTask` (id `com.ytp.retry`) + also on app launch, on `scenePhase == .active`, on network reachability regained (`NWPathMonitor`), and right after each recorded play. Keep the 24 h/13 day windows. |
| `ytauth::spawn_sync_loop` | first after 60 s then every 6 h | refresh cookie from browser | drop; replaced by 3.3 step 6 (hidden WKWebView refresh at launch/foreground, max once per 6 h, only if YouTube on). |
| `importers::spawn_lastfm_sync` | 120 s after start then every 24 h | start pull/two-way sync per `prefs.lastfm_sync_mode` when Last.fm connected | `BGProcessingTask` (id `com.ytp.lastfm-sync`, requires network) scheduled with `earliestBeginDate` 24 h, plus an on-foreground check: run when `now - lastRun > 24 h` (store `lastfm.sync_last_run` setting, new key). |
| `cache::spawn_purge_loop` | hourly | `DELETE FROM api_cache WHERE expires_at < now - 7d` | run at launch and at most hourly while foreground; cheap. |
| `spotify::spawn_export_watcher` | every 3 s | Downloads folder pickup | DROP. |
| `audiocache` purge/load | | | stream agent. |
| `ytdlp.version()` at start | | | DROP. |
| Fresh-profile/other | none | | |
| Spotify playlist resync | on open when > 1 h old | | on open (unchanged) |
| Session-expiry detection | per response | | unchanged |
| Autoplay top-up | per queue mutation | | unchanged, in-process |
| Import jobs | on demand | | in-process Task with `beginBackgroundTask`; BGProcessingTask to resume (7.10). |

BGTaskScheduler notes: register identifiers in `Info.plist` (`BGTaskSchedulerPermittedIdentifiers`) and call `register` in `application(_:didFinishLaunching)`; iOS decides when tasks actually run, so correctness must not depend on them: all queues are persisted in SQLite (`history` flags, `import_jobs`), and every launch/foreground does a quick "catch-up" pass: retry queue, cache purge, Last.fm daily check, cookie refresh. Audio playing in the background keeps the process alive, so retries also run opportunistically after each scrobble.

---

## 11. Test plan

Goal: nearly all of `YTPCore` builds and tests with `swift test` on Linux (this machine has Swift via swiftly). No UIKit/WebKit/Security in `YTPCore`; `SecretStore`, `HTTPTransport`, `Clock` injected.

### 11.1 Pure-logic unit tests (offline, deterministic)

1. SAPISIDHASH: with fixed clock `1700000000`, sapisid `FAKESAPISID`: `Authorization == "SAPISIDHASH 1700000000_97a906f02d5c2584de0ad180632e8ecfda911172"`. SAPISID extraction precedence (`a=1; SAPISID=xyz; __Secure-3PAPISID=abc` -> `abc`; only SAPISID -> `xyz`; neither -> nil).
2. Cookie header builder from a cookie list (domains `.youtube.com`, `music.youtube.com`, `.google.com`): domain precedence, ignoring google.com, rejection without SAPISID (port the `header_from_browser_jar` test with structured cookies; the Netscape-file parser is DROPPED).
3. `clientVersion(for: date)`: 2026-11-30 -> `1.20261129.01.00`; civil conversion cases (day 0, 20397).
4. Last.fm signer: the test vector in 9.2; parameter ordering with unicode values; `format` excluded from signature.
5. Matching: all tests in 6.9 plus extra goldens (accents, `feat.`, brackets, `Artist - Topic`, titles with `&`).
6. `parseDuration`; `firstArtist`; `upscaleThumb`; `playlistBrowseId`; id predicates (`plex_`, `jf_`, `song_`, `spotify_`, `local_`); `song_id` determinism (`sha256("daft punk|get lucky")` first 8 bytes).
7. InnerTube parsers against JSON fixtures stored in `Tests/Fixtures/*.json` (hand-trimmed responses; no personal data): `parseSearch` (the synthetic fixture from `search_rows_by_kind`), `parsePanel`, `parseShelves`, `parseArtist`, `headerInfo`, `listContinuation` vs `feedContinuation` (token on suggestions must not be picked), `findContinuation`, `splitByline` (years, views, "Song"), `parseTwoRow` kinds, sorted-key iteration order.
8. Response cache semantics (fresh/stale/refresh/error fallback/in-flight dedupe) with a fake clock and fake fetch.
9. InnerTube client with a fake `HTTPTransport`: header set, context JSON (clientName, hl, gl, visitorData handling), SAPISIDHASH only with cookie, retry/cooldown schedule `[3,15,60,120,300]`, retries `1,3,9,27` s with injectable sleeper, 429 and 403+"Sorry" classification, `logged_in` session tracking and `ytmusic.session_expired` setting, fresh-profile visitor id capture.
10. Queue: tests of 5.2 plus move/remove/shuffle invariants (property-style: current track identity preserved across `moveItem`/`remove` of other items).
11. Import parsers: CSV/Exportify/TuneMyMusic/Soundiiz header variants and quoting, `parse_text` sniffing, Deezer JSON paging with a fake transport, file importer cases of 7.4 (JSON, JSON lines, zip with nested JSON and M3U, gzip, binary plist with NSKeyedArchiver graph and UIDs, XML plist, SQLite Core Data `ZSONG` table, YouTube link lists, M3U with YouTube URLs). Build binary plist/zip fixtures programmatically or commit tiny files.
12. Spotify: link parsing, `parse_exportify`, embed `__NEXT_DATA__` extraction from a saved HTML fixture, `merge_export` semantics.
13. Last.fm sync planner (`two_way_plan`, first-sync-removes-nothing, safety abort).
14. Plex/Jellyfin parse + stream URL builders + `plexBitrate` + `rank`, source `plan` tests.
15. Playback reporter: scripted events (seek jumps > 20 s ignored; threshold `min(d/2, 240)`; tracks < 30 s never recorded; `recorded` only once; fresh profile writes `scrobbled=2, yt_reported=2`; library ids `yt_reported=2`).
16. DB: migration creates the schema; upsert-track COALESCE rules; liked upsert never overwrites `manual`; playlist append positions; queue persistence round trip; settings prefix delete; `history` retry queries respect windows and `profile`.

### 11.2 Live InnerTube checks (Linux, network, unauthenticated; run manually or in an opt-in CI job, `YTP_LIVE=1`)

All use the real `InnerTubeClient` with no cookie (Creds anonymous):
- `search` songs for a stable query (e.g. "Daft Punk One More Time"): non-empty, first result has an 11-char videoId, non-empty title/artist, duration plausible.
- `search_all` (no filter, `artists`, `albums`): `top` present for a famous artist; `artists`/`albums` non-empty.
- `browse` an artist page (e.g. Daft Punk: find id via `artist_id_for` then `artist(id)`): name, topSongs non-empty, at least one shelf; `browse_grid` through a shelf's `more` where `MPAD...`.
- `browse` an album (`MPRE...` from an album search hit) and a public playlist (e.g. a well-known `PL`/`RDCLAK` id found via search): track count > 0, continuation paging works for a large playlist (> 100 tracks) using `listContinuation`.
- `next` radio from a known videoId: >= 20 tracks, no duplicate ids, seed first.
- Home feed anonymous: `browse FEmusic_home` returns shelves; `home_more` with the returned `visitor|token` returns more shelves.
- Signature timestamp fetch: `sts` is a 5-digit integer.
- `player` for a known song (metadata only): `videoDetails.title` non-empty; if it fails, the `next`-based fallback (2.9) returns the same title. This test tells you early whether `player` still works with `WEB_REMIX`.
- Rate-limit sanity: sequential calls with 1 s spacing do not hit 429 (log if they do).
These tests must tolerate YouTube layout drift: assert on counts and field shapes, not exact titles. Record each live response (scrubbed) into `Fixtures` when a parser breaks so the offline test captures the regression.
- Authenticated checks (liked songs `VLLM`, `account_menu`, history ping) are manual only: they require a real cookie provided through an environment variable `YTP_TEST_COOKIE` in the developer's shell; never commit or log it.

### 11.3 Other external checks (opt-in)

Deezer: `GET https://api.deezer.com/user/2529/tracks?limit=5` (public sample id, unauthenticated, if the profile is public) for the paging format. Spotify embed fetch of a well-known public playlist. Last.fm unsigned calls (`track.getSimilar`) with a test API key from `YTP_TEST_LASTFM_KEY`. Plex/Jellyfin: against local test servers only through a recorded-HTTP fake.

### 11.4 Linux/Apple portability checklist

- `import FoundationNetworking` for `URLSession` on Linux; regex via `NSRegularExpression` (Foundation) behaves like ICU on both.
- Use `Crypto` (swift-crypto) in `YTPCore`; app target may also use CryptoKit.
- SQLite: GRDB on Linux needs `libsqlite3-dev`; set the SwiftPM `systemLibrary` as GRDB documents.
- `PropertyListSerialization` on Linux decodes binary plists but drops UID information; for NSKeyedArchiver support write the small bplist reader mentioned in 7.4 (also needed on Apple) and test it with the Rust test's graph.
- Time: always inject `Clock`; random: inject `RandomSource` (uid generation, jitter, cpn, shuffle).
