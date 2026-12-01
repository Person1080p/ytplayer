# YouTube request budget (ROUND2 item 3)

Problem on device: in normal use the app made too many YouTube calls, too close together, and YouTube blocked it
(bot checks, 429). Goal: as few YouTube calls as possible, spaced out, and calm degradation instead of hammering.

## 1. Inventory: every code path that reaches YouTube

| # | Path | Trigger | Endpoint(s) | Before | After |
|---|---|---|---|---|---|
| 1 | `MusicCatalog.home` → `YouTubeMusicClient.home` | Home `.task` (twice at launch: the id changes when the status arrives), pull to refresh, CarPlay Home tab | `browse FEmusic_home` **+ page 2 prefetch** (`browse continuation`) | 2 requests per load, TTL 20 min | 1 request; page 2 only when the user scrolls (`homeMore`); 30 min fresh, then shown stale for up to 12 h while 1 background request refreshes it |
| 2 | `homeMore` | Home bottom sentinel (HomeView, other agent) | `browse continuation` | cached 20 min | cached 30 min, lazy only |
| 3 | `MusicCatalog.discover` → `Recommender.forTrack(lastPlayed, 20)` | every Home load (cache key = last played song, so new after every song) | `next` (+ `next` continuation for 30 tracks), then **Last.fm similar → up to 8 deferred resolves** (1-3 `search` each), **Last.fm picks → up to 24 deferred resolves** | up to ~35 searches in a burst | 1 `next` page; Last.fm songs: remembered matches free, at most 2 new lookups per shelf; not recomputed more than every 30 min |
| 4 | `QueueManager.startRadio` → `Recommender.forTrack(seed, 30)` | tapping a song card (Home, CarPlay) | `next` + continuation (40 tracks), Last.fm similar → up to 12 deferred resolves | 2 + up to 36 | 1 `next` page (~25 songs), ≤ 2 new Last.fm lookups |
| 5 | `QueueManager` autofill | each queue commit while < 3 left; retried on every commit after an empty result | as 4, 15 recs, background | ditto | only when ≤ 1 song is left after the current one; an empty top-up isn't retried for 2 min; background lane |
| 6 | `MusicCatalog.radio` (player "Start radio", deep link) | user | `next` + pages up to 50 | per limit cache key | one cache entry per seed (`watch2`), any limit it covers is free |
| 7 | `MusicCatalog.searchAll/searchSongs/searchVideos` | Search as you type (350 ms debounce, any length), MatchSheet, AudioSourceSheet (songs + videos) | `search` | 6 h cache | 500 ms debounce in SearchView, < 2 characters searches only the libraries, 24 h cache, superseded queries cancelled while queued |
| 8 | `artist`, `artistID(forName:)`, `browseGrid` | Artist / ArtistByName / discography screens | `browse`, `search` (artists filter) | 12 h / 1 day | same TTLs + stale-while-revalidate 7 days |
| 9 | `playlist` + `playlistInfo` | CollectionView loads both together | 2 identical `browse MPRE…/VL…` | 2 requests per album | 1: identical in-flight bodies share one call, and the tracks fetch stores the header |
| 10 | `podcast` / `podcastMore` | podcast screens | `browse` | 1 h | 1 h + SWR 1 day |
| 11 | `songInfo` (`trackOrFetch`) | deep links, pasted links, imports with id-only rows | `player` (WEB_REMIX), fallback `next` | 30 days | unchanged (30 days) |
| 12 | `likedSongs` | YouTube Music import | `browse VLLM` + continuations | background, pace setting | background lane (governor) |
| 13 | `DeferredResolver.resolve` | first play of a deferred song (Spotify/CSV/Last.fm import), imports (non-lazy), rematch, Last.fm recs | 1-3 `search` | lookup_cache forever / negative 7 days | unchanged logic; callers capped (3-5); imports/rematch on the background lane |
| 14 | `ImportManager` (process, rematch, ensureTrack) | imports | `search`, `player` | pacer of InnerTubeClient (slow: 6-9.6 s) | governor background lane: ≥ 8 s apart (or the slower import pace), only while > 3 tokens are left, paused during cooldowns |
| 15 | `PlaybackReporter.recordPlay` → `addToHistory` | a play passes half its length (max 4 min) | `player` (WEB_REMIX, signed in) + `GET /api/stats/playback` | 2 per recorded play | unchanged (the server does the same), background lane; a second "recorded play" of the same video within 90 s is not pinged again |
| 16 | `PlaybackReporter.retryPending` | launch, every foreground, BG refresh | up to 10 × 15 | stops at the first failure | additionally at most once per 15 min |
| 17 | `InnerTubeClient.signatureTimestamp` | before every `player` body | `GET music.youtube.com/` + player JS | 12 h cache | unchanged, through the governor |
| 18 | `YouTubeAuthManager.verify` | sign-in, cookie refresh (only when the jar changed, ≤ every 6 h) | `account/account_menu` | — | through the governor |
| 19 | Stream resolve: `PlaybackSourceResolver.youtubeLeg` → `YouTubeStreamResolver` | engine load, **warm-up 8 s in (next song)**, **preload 30 s before the end (next song)**, recovery steps 1-2 (bypass cache), `ChunkDownloader` 403/410 re-resolve, audio-source sheet change | InnerTube ladder `POST www.youtube.com/youtubei/v1/player` (VISIONOS → IOS_PRODUCER → ANDROID_VR, + visitor retry, + 1-byte googlevideo probe) **or yt-dlp** (embedded, other agent) | resolve cache 4 h per `video|level|client`, single flight per key, RateGate 30 s/2 min/10 min | `GovernedStreamResolver` around the whole chain: cache until 5 min before the URL's real expiry margin, persisted in `api_cache` (relaunch doesn't re-resolve the restored song), one resolve per video at a time (any level), negative cache (gone/age-gated 30 min, unplayable 2 min), ≤ 4 network resolves per video per 10 min, every ladder step takes a governor slot, a refusal trips the global cooldown |
| 20 | ListeningSession reports (start / progress 15 s / end) | engine | local only (history row, Last.fm) | — | not YouTube; YouTube only via 15 |

**Not API calls** (listed for completeness, not governed): thumbnails from `lh3.googleusercontent.com`, `yt3.ggpht.com`
and `i.ytimg.com` (CoverView, CarPlay artwork, Now Playing artwork; own 30-day disk cache), and the audio bytes from
`*.googlevideo.com` (ChunkDownloader ranges, the ANDROID_VR probe).

UI-level triggers checked: Home `.task` (+ the status-change reload), Home paging sentinel, Search `.task(id:)`,
ArtistView/ArtistByName/Grid `.task(id:)`, CollectionView `.task(id:)`, MatchSheet and AudioSourceSheet searches,
CarPlay Home tab (`home(refresh: false)`, a cache hit) and pushed lists (on tap only), Library rows (local only:
`youtubeMatch` reads SQLite). No screen prefetches artists or albums.

## 2. Simulation

`Tests/YTPIntegrationTests/YouTubeBudgetSimulationTests.swift` runs the real stack (`YouTubeStack` + `DataServices`
+ `PlaybackSourceResolver`) against `SimYouTube`, a fake `HTTPTransport` that answers with synthetic InnerTube /
player / history / Last.fm responses and records every request with its (ManualClock) time. The engine and the
Search field are app-only, so their behaviour is replayed: the engine resolves song 1 on load, warms the next song
8 s in, preloads it 30 s before the end, adopts the preloaded item (no resolve), reports start/progress/end; the
Search field fires per its debounce policy over a fixed typing model (170 ms between keys, 700 ms after the first
word, 400 ms after later words).

Session: launch (retry pending reports) → Home (discover + feed, loaded twice) → tap the first quick pick (radio)
→ 10 songs of 210 s autoplay → open 3 albums → 5 typed searches → CarPlay connects (Home tab). Signed in; a
returning user (one earlier play). Run with and without Last.fm connected (the server sync hands Last.fm over, so
"with" is the user's real setup).

### Before (code at the start of this round)

| endpoint | no Last.fm | with Last.fm |
|---|---|---|
| browse:home | 2 | 2 |
| browse:continuation (page-2 prefetch) | 2 | 2 |
| browse:album (header + tracks) | 6 | 6 |
| next | 2 | 2 |
| next:continuation | 2 | 2 |
| search | 12 | **56** |
| player:resolve | 11 | 11 |
| player:history | 10 | 10 |
| history:stats-ping | 10 | 10 |
| sts:page + sts:script | 2 | 2 |
| **total** | **59** | **103** |
| most in any 10 s | 7 | **51** |
| most in any 60 s | 10 | 52 |

The 51-in-10-s burst is Home + discover + radio resolving ~44 Last.fm songs with 4 searches in parallel: exactly the
pattern YouTube answers with a bot check.

### After

| endpoint | no Last.fm | with Last.fm |
|---|---|---|
| browse:home | 2 (launch + 1 background revalidation at the CarPlay visit 35 min later) | 2 |
| browse:continuation | 0 | 0 |
| browse:album | 3 | 3 |
| next | 2 | 2 |
| next:continuation | 0 | 0 |
| search | 11 | 17 |
| player:resolve | 11 | 11 |
| player:history | 10 | 10 |
| history:stats-ping | 10 | 10 |
| sts:page + sts:script | 2 | 2 |
| **total** | **51** | **57** |
| most in any 10 s | 4 | 6 |
| most in any 60 s | 9 | 11 |
| min gap between requests | 1.2 s | 1.2 s |

Reduction: 103 → 57 with Last.fm (1.8x in total, **2.8x on everything except the per-song floor**: 72 → 26 calls; 28 → 20 without Last.fm),
59 → 51 without; peak burst 51 → 6 per 10 s (**8.5x**), and no two requests closer than 1.2 s. The per-song floor is
3 calls (1 stream resolve + the 2-call YouTube history report the server also makes) = 31 of the 51/57; it can only
go down by turning off "Report plays to YouTube" or by playing cached songs. So the 3-5x total reduction target is
not reachable while keeping playback and history reporting: what is left above the floor (26 calls in a 45-minute
session with Last.fm, 20 without) is one request per screen opened or query typed. The burst target (no bursts over
the governor limits) is met by a wide margin, and that burst is what YouTube was blocking.

### Blocked mid-session (`blockedMidSession`)

YouTube starts answering 429 / bot checks after 2 songs. The next song (preloaded) still plays; the next resolve
runs the ladder once (3 `/player` calls, each spaced), the governor trips (60 s), and for the rest of the minute
every song, 3 searches, an album and a pull-to-refresh of Home cost **0 requests** (Home from the cache, the
others a calm "YouTube is resting" error and one toast). After the cooldown YouTube is asked again (the next trip
would last 5 min, then 15, 30, 60). Before, every screen request retried once 3 s after a 429, background work
retried up to 4 times, and nothing paused the history pings or the Last.fm lookups.

## 3. The governor

`Sources/YTPYouTube/Governor/YouTubeGovernor.swift`, one actor per app (`YouTubeStack.governor`). Every YouTube
request takes a slot first:
- `InnerTubeClient.post` (all metadata, `account_menu`) and `InnerTubeClient.get` (history ping, sts page/script);
- every stream resolve: `YouTubeStack.governed(_:)` wraps the resolver chain at the composition root
  (`AppEnvironment`: `youtube.governed(YtDlpComposition.streams(…))`, so yt-dlp is gated too), and the InnerTube
  ladder's HTTP goes through `GovernedTransport`, so every ladder step beyond the first takes its own slot.

| Limit | Value |
|---|---|
| Token bucket | burst 6, refill 1 token / 4 s (≤ 15/min sustained) |
| Min spacing between any two requests | 1.2 s + 0-50 % jitter |
| Lanes | foreground (a screen waits) > playback (stream resolves of the current/next song) > background (autofill, imports, matching, revalidation, history pings); within a lane FIFO; a queued shared flight is promoted when a higher lane joins |
| Background | ≥ 8 s apart (or the import pace when slower: very slow = 12 s) + jitter, only while > 3 tokens are left |
| Cooldown | on bot check, 429, 403 "Sorry", "try again later", or 5 failures in a row: 60 s, 5 min, 15 min, 30 min, 60 min; strikes forgotten after 30 quiet min; persisted (`ytgov.*` settings) across launches |
| During a cooldown | background waits (paused); foreground/playback get `.rateLimited` at once (wait only if ≤ 5 s / 15 s remain); `ResponseCache` serves any stored entry (even stale, even for refresh) without asking; the resolver serves a cached URL of another quality; one toast "YouTube asked us to slow down…" per trip, at most one more per 2 min |
| Coalescing | identical in-flight InnerTube requests (endpoint + credentials + body) share one call (cancelled when every caller left); one stream resolve per video at a time |

Caching changes (`ResponseCache`, `YouTubeMusicClient`): stale-while-revalidate for home (12 h), artist, grid,
playlist, playlist info (7 days), podcast (1 day); search 6 h → 24 h; watch/radio 6 h → 12 h per seed; "not found"
answers remembered 5 min; stream resolves until 5 min before the URL's expiry margin, persisted.

Tests: `GovernorTests` (spacing + burst + refill, priorities, background reserve, promotion, cancellation, cooldown
escalation/denial/background pause, short cooldown wait, persistence across a relaunch), `GovernedResolverTests`
(single flight, expiry + persistence, negative cache, refusal → cooldown → cache fallback, per-video budget, nested
wrappers), `InnerTubeClientTests` (refusal trips and screens don't retry, background retries/cooldown waits, pace
gap, coalescing), `MusicClientTests.homeIsOnePageAndPagesLazily`, and the simulation above.
