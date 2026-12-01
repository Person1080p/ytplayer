# YTP Music iOS: work plan for 4 parallel agents

Read `ARCHITECTURE.md` first. Specs: `spec-ui.md` (UI), `spec-playback.md` (PB), `spec-server.md` (SV). The skeleton compiles. `swift build`, `swift test` and `xtool dev build --ipa -c release` all pass at the start. Every agent keeps it that way.

## Ground rules

1. **Ownership is by directory.** Edit only your own directories (table below). Moving or adding files inside them is fine.
2. **Frozen (architect/coordinator only):** `Package.swift`, `xtool.yml`, `Info.plist`, `App.entitlements`, `Sources/YTPCore/**`, `Sources/YTP/App/AppEnvironment.swift`, `scripts/`, `docs/ARCHITECTURE.md`. If you need a new model field, protocol method, dependency in the composition root or plist key, send the coordinator an exact diff. Changes are additive: new fields get defaults, and new protocol methods ship with a stub in the provider's skeleton class.
3. **Concrete class names and initializers created in `AppEnvironment` / `DataServices` / `YouTubeStack` are contracts.** Replace stub bodies; don't rename or change the init signatures (C may change `DataServices` internals as long as its public init and property names stay).
4. Swift 6 strict concurrency, zero warnings. No third-party packages. No `fatalError`/`try!` in shipping paths (the one `try!` for the in-memory DB fallback is the exception).
5. App-target files (`Sources/YTP/**`) start with `#if os(iOS)` and end with `#endif` (checked by `scripts/check.sh`).
6. User-visible strings are the exact copy from the specs (or the ADAPT copy). They go through `YTPError.message` or toasts.
7. Before handing back: `./scripts/check.sh` (Linux), plus `./scripts/check.sh --ios` if you touched `Sources/YTP`.
8. Tests use Swift Testing, deterministic `ManualClock`/`SeededRandom`, fake `HTTPTransport`, `InMemorySecretStore`, `DataStore(url: nil)`. Fixtures go in your test target's `Fixtures/` and load with `Fixture.data(...)`. Live tests only run under `YTP_LIVE=1`.

| Agent | Owns |
|---|---|
| A | `Sources/YTPYouTube/**`, `Tests/YTPYouTubeTests/**` |
| B | `Sources/YTPPlayback/**`, `Tests/YTPPlaybackTests/**`, `Sources/YTP/Playback/**`, `Sources/YTP/CarPlay/**` |
| C | `Sources/YTPData/**`, `Tests/YTPDataTests/**` |
| D | `Sources/YTP/UI/**`, `Sources/YTP/App/**` (except `AppEnvironment.swift`), `Sources/YTP/Platform/**` |

---

## Agent A: YouTube / InnerTube, stream resolver, auth (YTPYouTube)

**Provides** (YTPCore protocols): `YouTubeMusicAPI` (`YouTubeMusicClient`), `YouTubeAuthService` (`YouTubeAuthManager`), `YouTubeStreamResolver` (`InnerTubeStreamResolver`), via `YouTubeStack`. It also provides the public pure helpers `InnerTubeParsers`, `SAPISIDHash`, `FormatPicker`, `YouTubeLinks` (link parser for D) and `YouTubeRequestLog` (optional diagnostics, checklist 92).

**Consumes:** `HTTPTransport`, `KeyValueStore` (`profile.active`, `profile.fresh.visitor`, `prefs.import_pace`, `ytmusic.*`, `device.allow_heaac`), `ResponseCacheStore` (the `api_cache` table, implemented by C), `SecretStore` (`ytmusic.cookie`), `Clock`, `RandomSource`, `ChangeBroadcaster` (publish `.youtubeAuth`), `RequestContext` task-locals.

**Files** (all under `Sources/YTPYouTube/`):

| File | Content (spec) |
|---|---|
| `YouTubeStack.swift` | exists; keep the init signature |
| `InnerTube/InnerTubeClient.swift` | actor: endpoint URL, WEB_REMIX context (yesterday's `clientVersion`), headers, creds (cookie + SAPISIDHASH / anonymous / fresh visitor), `post` loop with `send_once` classification, retries `1·3^n` s, cooldown `[3,15,60,120,300]`, interactive ≤ 5 s wait (SV 2.1-2.2) |
| `InnerTube/Pacer.swift` | background pacer + `adjust_pace` factor (SV 2.2) |
| `InnerTube/SessionTracker.swift` | `logged_in` tri-state → `ytmusic.session_expired` (SV 2.1) |
| `InnerTube/ResponseCache.swift` | exists as stub: cached/TTL/refresh/stale-on-error/in-flight dedupe, keys `yt:{profile}:{signedIn}:{kind}:{arg}`, TTL table (SV 2.3) |
| `InnerTube/YouTubeMusicClient.swift` | every `YouTubeMusicAPI` method (SV 2.4-2.7, 2.9), home page-2 prefetch, opaque `visitor|token`, `liked_songs`, history ping with cpn |
| `InnerTube/SignatureTimestamp.swift` | `jsUrl` → `sts` fetch, 12 h cache / 10 min retry (SV 2.9) |
| `InnerTube/RequestLog.swift` | ring buffer of `YtLogEntry` + stats (optional, item 92) |
| `Parsers/JSONWalk.swift` | `findAll`, `firstDeep` (sorted keys), `text`, `lastThumbnail`, `upscaleThumb`, `pageType`, `parseDuration`, `dedupe` (SV 2.8) |
| `Parsers/RowParsers.swift` | `splitByline`, `parseResponsive`, `parseTwoRow`, `browseRef` |
| `Parsers/PageParsers.swift` | `parseShelves`, `parseSearch`/`classifyRow`, `parseArtist`, `parsePanelItems`, `headerInfo`, `feedContinuation`, `listContinuation`, `findContinuation`, `account_menu` label |
| `Parsers/InnerTubeParsers.swift` | exists: public facade over the above |
| `Auth/SAPISIDHash.swift` | exists as stub (SV 2.1) |
| `Auth/CookieHeader.swift` | `BrowserCookie` jar → header, domain precedence, SAPISID requirement (SV 3.1-3.3) |
| `Auth/YouTubeAuthManager.swift` | verify/save/refresh/sign-out, state (SV 1.5 `/ytmusic/cookie`, 3.3) |
| `Stream/PlayerClients.swift` | ANDROID_VR / IOS / VISIONOS / TV-embedded / ANDROID_MUSIC contexts, UAs, header ids; copy current values from yt-dlp `_base.py` (PB 3.2.1-3.2.2) |
| `Stream/FormatPicker.swift` | exists as stub (PB 2.2) |
| `Stream/PlayabilityClassifier.swift` | `playabilityStatus` + error strings → `videoGone`/`rateLimited`/`loginRequired`/…; port the `missing.rs` phrase lists (PB 3.2.4, SV 6.8) |
| `Stream/RateGate.swift` | 30 s / 2 min / 10 min pauses on consecutive blocks (PB 3.2.2) |
| `Stream/ResolveCache.swift` | `videoId|level|client`, TTL `min(4 h, expire-5 min)`, single-flight (PB 3.2.7) |
| `Stream/InnerTubeStreamResolver.swift` | the ladder, last-working client first (`ytmusic.resolver_client`), `startAfter`, expiry from `expire=`, livestream HLS (PB 3.2) |
| `Links/YouTubeLinks.swift` | `parse(_ text:) -> YouTubeLink?` (video/list/album/artist/playlist rules of spec-ui 1.3) |

**Acceptance tests** (`Tests/YTPYouTubeTests/`):

- SAPISIDHASH vector `1700000000_97a906f0…1172`; SAPISID precedence (`abc` from `a=1; SAPISID=xyz; __Secure-3PAPISID=abc`).
- Cookie header from a structured jar: domain precedence, google.com ignored, rejected without SAPISID.
- `clientVersion` 2026-11-30 → `1.20261129.01.00`; civil-date cases (day 0, 20397).
- Parsers against trimmed fixtures:
  - `search_rows_by_kind` synthetic fixture (artist/album/profile/song/video/episode/playlist classification, top-artist dedupe);
  - `parses_panel`, `parseShelves`, `parseArtist`, `headerInfo`;
  - `listContinuation` vs `feedContinuation` (the suggestions token must not be picked), `findContinuation`;
  - `splitByline` (years, views, "Song"), `parseTwoRow` kinds, sorted-key order;
  - `playlist_browse_ids`, `upscaleThumb`, `parseDuration`.
- InnerTubeClient with a fake transport:
  - exact header set and context JSON (visitorData rules), SAPISIDHASH only with a cookie;
  - 429 and 403+"Sorry" → rate limited; cooldown and retry schedules via `ManualClock.sleeps`;
  - background pacing gap; `logged_in` → `ytmusic.session_expired` set and cleared;
  - fresh-profile visitor capture.
- ResponseCache: fresh / stale / refresh / error fallback / in-flight dedupe.
- FormatPicker table (PB 8.1.1): 140 for nil/128/192/320; 141 only when present and budget nil or ≥ 256; 139 only with `allowHEAAC`; never webm/video; cipher-only ignored; itag 18 last resort; `contentLength` as string.
- Classifier: every phrase, plus "Video unavailable. This content isn't available, try again later." → rate limited.
- Resolver ladder with a fake transport: client order, stop on videoGone/rateLimited, `startAfter`, cache hit/expiry, single-flight (one request for two concurrent resolves), rate gate.
- Link parser table (all spec-ui 1.3 cases, mixes `RD…` dropped, whitespace → not a link).
- `YTP_LIVE=1` (SV 11.2, PB 8.3.1-8.3.3): search, search_all, artist + grid, album and large playlist paging, radio ≥ 20, home + home_more, sts, player metadata (+ `next` fallback), resolve 3 ids and HEAD/range-check the URL, throughput not throttled, client matrix.

---

## Agent B: playback engine, Now Playing, remote commands, CarPlay (YTPPlayback + app Playback/CarPlay)

**Provides:**
- `PlayerControlling` (`PlayerEngine`, `@Observable`; the UI reads `snapshot`/`queue`);
- `AudioCacheService` (`AudioCacheStore` actor);
- `FolderAccess` (`FolderAccessManager`);
- the CarPlay scene;
- for D: `snapshot.source`/`streamKbps`/`qualityBudget`/`netKbps`/`buffered` for badges and the seek bar, and `AudioCacheStore.stats/clear`.

**Consumes:**
- from C: `QueueService` (all queue mutations go through it; the engine follows `.queue` changes), `SourcePlanning`, `LibrarySource`s, `DeferredResolving`, `MissingAudioStore`, `PlaybackReporting`, `SettingsService` (device prefs: quality, crossfade, HE-AAC), `LibraryService` (like command), `FolderIndexStore` (scanner writes), `MusicService`/`PlaylistService` (CarPlay lists);
- from A: `YouTubeStreamResolver`;
- shared: `UserNotifying` (toasts), `ChangeBroadcaster`.

**Files:**

| File | Content (spec) |
|---|---|
| `YTPPlayback/Engine/PlayerStateMachine.swift` | exists as stub: states, generations, recoveries, `failedInARow`, quiet 4 s, watchdog 2 s/5 s, seek-target pinning, 4 s previous, end of queue, repeat, preload triggers, report cadence (PB 1.2-1.8) |
| `YTPPlayback/Engine/ListeningSession.swift` | session ids, start/progress(15 s)/end events → `PlaybackEvent` |
| `YTPPlayback/Quality/QualityController.swift` | exists as stub (PB 2.3-2.5) |
| `YTPPlayback/Cache/AudioCacheStore.swift` | exists as stub: index scan, fresh/peek, tee writer, retention + grace + part idle, purge, 200 MiB guard, protected ids, stats (PB 3.4) |
| `YTPPlayback/Cache/CachePart.swift` | exists as stub: `Part.add`, `CacheNaming` |
| `YTPPlayback/Resolve/ByteRanges.swift` | exists as stub: `simpleRange`, `chunks`, `contentRange`, `Mp4Index` + playlist (PB 3.1.4-3.1.5, 3.3 C) |
| `YTPPlayback/Resolve/PlaybackSourceResolver.swift` | exists as stub: the plan walk + messages + missing mark/clear (PB 3.1.2, SV 8.3) |
| `YTPPlayback/Resolve/ChunkScheduler.swift` | pure planning for the downloader: which ranges to fetch for a loading request given the part's ranges; 2 in flight |
| `YTP/Playback/PlayerEngine.swift` | exists as stub: glue between the state machine, backends, queue service, reporter, Now Playing |
| `YTP/Playback/QueuePlayerBackend.swift` | AVQueuePlayer, ≤ 2 items, KVO/periodic observer → `BackendEvent` |
| `YTP/Playback/CrossfadeBackend.swift` | two AVPlayers, equal-power fade, active-player guard |
| `YTP/Playback/CachingResourceLoader.swift` | `AVAssetResourceLoaderDelegate` on `ytpaudio://` |
| `YTP/Playback/ChunkDownloader.swift` | URLSession ≤ 8 MiB ranges, 2 in flight, speed metering → `QualityController`, re-resolve on 403/410, writes `.part` |
| `YTP/Playback/AudioSessionController.swift` | category, activation, interruptions, route changes, media-services reset |
| `YTP/Playback/NowPlayingCenter.swift` | `MPNowPlayingInfoCenter` (+ async artwork) |
| `YTP/Playback/RemoteCommands.swift` | `MPRemoteCommandCenter` wiring |
| `YTP/Playback/NetworkMonitor.swift` | `NWPathMonitor` → interface/constrained → quality |
| `YTP/Playback/FolderAccessManager.swift` | exists as stub: bookmark save/resolve/stale, access scope, state |
| `YTP/Playback/FolderScanner.swift` | enumerate, `(size, mtime)` incremental, AVFoundation tags + `fromPath` fallback (helpers from C's `Matching`), cover files, embedded art extraction, progress, iCloud evicted files (PB 4.2) |
| `YTP/CarPlay/CarPlaySceneDelegate.swift` | exists as stub |
| `YTP/CarPlay/CarPlayTemplates.swift` | tab bar Home/Library/Playlists/Queue, list builders, limits, refresh on changes |
| `YTP/CarPlay/CarPlayNowPlaying.swift` | `CPNowPlayingTemplate` buttons (shuffle, repeat, like, radio), Up Next |

**Acceptance tests:**
- Linux (`Tests/YTPPlaybackTests/`), all of PB 8.1.1 quality, 8.1.3 cache, 8.1.5 player state machine, 8.1.6 plan walk, 8.1.8 parsers:
  - `computeBudget` table, EMA vectors (700/650), `reportStall(130)` → 91, 30-min expiry, interface reset;
  - `Part.add` (out-of-order, single full, gap, once), retention with grace, parts 1 h, forever, protected ids, `normalize(9999) = 720`, `file_stem`/`safe_name`/150-byte truncation, `cached_id` with brackets, `cache_ok`;
  - `Mp4Index` fixture (`init_len 132`, segments `[(188,5000,10.0),(5188,4000,9.5)]`, truncated → nil, WebM → nil), playlist text;
  - `simpleRange`/`chunks` tables (`bytes=-500`, multi-range, `9-3` → nil);
  - state machine: previous 4 s, end of queue toast only for user next, 3 failures stop, resets, recovery order, a paused player never skips, stale generations ignored, seek-target pinning until `seekCompleted`, stall thresholds and quiet window, preload triggers, preload not redone for the same key, repeat one/all;
  - plan walk with fakes: own library first, YouTube after libraries, cache hit at the YouTube position, missing marked on all-NotThere and cleared on success, not-found and "No audio source is on" copy.
- iOS: `xtool dev build` clean.
- Device (PB 8.4/8.5):
  - cold start < 3 s on Wi-Fi; gapless between cached tracks; background auto-advance through 5 tracks locked;
  - lock screen/Control Center/CarPlay transport and scrub; interruption resume; unplug pauses; seek shows the tapped position;
  - expired URL resumes at the same position; the cache file equals `contentLength` and plays in airplane mode;
  - 139 duration canary; a 1 h mix starts < 5 s; crossfade 6 s works in the foreground;
  - CarPlay (simulator or car) shows all four tabs and Now Playing with working buttons.

---

## Agent C: data layer, queue, library, imports, sources, Last.fm, matching (YTPData)

**Provides** (via `DataServices`):
- `KeyValueStore`, `ResponseCacheStore`, `TrackStore` (`DataStore`; implemented, extend as needed);
- `MusicService` (`MusicCatalog`), `QueueService` (`QueueManager`), `LibraryService`, `ImportService`, `PlaylistService`, `HistoryService`, `ProfileService`, `SettingsService`;
- `LibrarySource` + `PlexService` (`PlexClient`), `LibrarySource` + `JellyfinService` (`JellyfinClient`), `LibrarySource` + `FolderIndexStore` (`FolderLibrary`);
- `ArtworkResolving`, `LastFmService`, `SourcePlanning`, `DeferredResolving`, `YouTubeMatchService`, `MissingAudioStore`, `PlaybackReporting`;
- public pure helpers `Matching`, `ImportParsers`, `LastFmSigner`, `Queue` mutations, `Recommender`.

**Consumes:** `YouTubeMusicAPI` + `YouTubeAuthService` (A), `AudioCacheService` (B, `freshVideoIDs` for offline search), `HTTPTransport`, `SecretStore`, `Clock`, `RandomSource`, `ChangeBroadcaster`, `UserNotifying`.

**Files** (under `Sources/YTPData/`; the existing stubs keep their class names):

| File | Content (spec) |
|---|---|
| `Store/SQLiteDatabase.swift`, `Store/Schema.swift`, `Store/Repositories.swift`, `Store/DataStore.swift` | exist (implemented); extend |
| `Store/Managers.swift` | `SettingsManager` (Prefs codec + validation SV 6.2, legacy keys, source list `complete()`), `ProfileManager` (SV 6.4), `HistoryRepository`, `MissingAudioRepository` (persisted) |
| `Queue/Queue+Mutations.swift` | exists as stub (SV 5.2, PB 1.9) |
| `Queue/QueueManager.swift` | exists as stub: persistence per profile, autofill, radio, repeat, art updates, profile swap hook |
| `Catalog/MusicCatalog.swift` | YouTube-on/off routing, upserts, offline search fallback (+ folder songs merged first, deduped by `primaryArtist|normalizedTitle`) (SV 1.1) |
| `Catalog/LibraryHome.swift` | `library_home` shelves (SV 6.6) |
| `Catalog/Discover.swift` | discover shelves + cache key (SV 6.7) |
| `Catalog/Recommender.swift` | move `Recommender` here: `for_track`, `youtube_seed`, `library_for_track` (SV 6.5) |
| `Library/LibraryManager.swift` | liked, heart + Last.fm love, entries, manual match (SV 1.4, 6.1) |
| `Library/PlaylistManager.swift` | local + linked playlists (SV 1.3) |
| `Library/Spotify.swift` | link parsing, embed `__NEXT_DATA__`, resync, `parse_exportify`, `add_export`, art on play (SV 7.8) |
| `Imports/ImportManager.swift` | job runner, `process_items`, rematch, lazy `song_` ids, `import_pending` staging, notes (SV 7.5-7.10) |
| `Imports/TextImport.swift`, `Imports/CSV.swift` | `parse_text`, RFC 4180 (SV 7.2) |
| `Imports/FileImport.swift` | sniffing order, walk, `trackFrom`, `findVideoId`, M3U, YouTube link lists (SV 7.4) |
| `Imports/Inflate.swift`, `Imports/Zip.swift`, `Imports/BinaryPlist.swift`, `Imports/KeyedUnarchiver.swift` | pure-Swift zip/gzip, bplist with UIDs, NSKeyedArchiver graph |
| `Imports/SQLiteImport.swift` | Core Data / SQLite dump (SV 7.4 step 3) |
| `Imports/Deezer.swift` | user id parsing, paging (SV 7.3) |
| `Imports/LastFmSync.swift` | pull and two-way `plan_sync`, safety abort, paced loves (SV 9.6) |
| `Sources/PlexClient.swift`, `Sources/JellyfinClient.swift`, `Sources/FolderLibrary.swift`, `Sources/SourcePlanner.swift`, `Sources/ArtworkResolver.swift` | split `LibraryClients.swift` (SV 8, PB 2.2 iOS direct list, 4.2 folder matching/search/random) |
| `Sources/LibrarySearch.swift` | `search_library`, `best_match` (SV 8.5) |
| `LastFm/LastFmClient.swift`, `LastFm/LastFmSigner.swift` | SV 9.1-9.5 |
| `Matching/Matching.swift` | normalize, primaryArtist, similarity (UTF-16), score, rank, looksLive, nameKey, `songId` (SHA-256), `localId` (FNV), folder `fromPath`/`cleanAlbum`, candidate pre-filter (SV 6.9, PB 4.2, 5) |
| `Playback/PlaybackReporter.swift`, `Playback/DeferredResolver.swift`, `Playback/YouTubeMatchManager.swift` | split `PlaybackSupport.swift` (SV 5.5, 6.8, 9.5, 10) |

**Acceptance tests** (`Tests/YTPDataTests/`, SV 11.1 items 4-6, 8, 10-16 plus PB 8.1.2/8.1.4/8.1.6):
- DB: schema, track COALESCE upsert, liked upsert never overwrites `manual`, playlist append positions, queue persistence round trip, settings prefix delete, history retry windows per profile.
- Prefs validation messages; source list completion and legacy `prefer_plex`.
- Queue: `insert_positions`, `move_keeps_current`, remove before/at/after/last, clearUpcoming, shuffle permutes only upcoming (seeded), appendAuto dedupe, autoplay-off drops pending autos, autofill trigger table, radio `[track] + 30`.
- Recommender 2:1 interleave with exclusions and `name_key` dedupe; YouTube-off library fallback.
- Matching: every SV 6.9 / PB 8.1.2 case, including non-Latin text, emoji length pinned, `looksLive` cases, `songId`/`localId` golden values.
- Imports:
  - CSV variants and Exportify row; "Artist - Title" lines; Deezer paging with a fake transport;
  - every file-import case: JSON, JSONL, zip (JSON + M3U), gzip, binary plist with an NSKeyedArchiver graph, XML plist, SQLite `ZSONG`, YouTube link list, M3U with YouTube URLs;
  - job runner states and notes; rematch; interrupted jobs → failed "app was closed".
- Spotify link parsing, `parse_exportify`, `__NEXT_DATA__` fixture, `merge_export`.
- Last.fm signer vector `64f04c6a…`, unicode values, `format` excluded; `two_way_plan`, first sync removes nothing, safety abort.
- Plex/Jellyfin hit parsing, `plexBitrate` table, stream URL builders (iOS direct list: opus/vorbis → transcode), `rank`, match caching (manual, negative TTL, matcher version).
- Source plan tests (`defaults_and_migration`, `stored_lists_are_completed`, `validation`, `play_order`, `source_only_ids`, `messages`).
- Reporter: seek jumps ignored, threshold `min(d/2, 240)`, < 30 s never, recorded once, fresh → `scrobbled=2, yt_reported=2`, library ids `yt_reported=2`.
- Deferred resolver thresholds 0.62/0.8, negative cache 7 days, `force`.
- `YTP_LIVE=1`: Deezer sample, Spotify embed, Last.fm `getSimilar` with `YTP_TEST_LASTFM_KEY`.

---

## Agent D: SwiftUI screens, app shell, platform glue (app UI/App/Platform)

**Provides:**
- every screen and sheet of spec-ui;
- `AppModel` (global UI state, toasts, liked/missing ids, `AppStatus` assembly from the services);
- deep links (`ytp://`, `onOpenURL`);
- the BG task registration and catch-up pass;
- `KeychainSecretStore`, `GoogleSignInView` (WKWebView) + hidden refresh web view, the `ASWebAuthenticationSession` helper (Last.fm, Plex), `SFSafariViewController` wrapper, document pickers (folder, files, CSV);
- `ImageCache` + `CoverView` (artwork policy, pseudo URLs via `ArtworkResolving`).

**Consumes:** every YTPData service via `AppEnvironment.shared.data`, `PlayerEngine` (`PlayerControlling`, observed), `YouTubeAuthService` (sign-in), `YouTubeLinks` (A), `AudioCacheStore` (stats/clear), `FolderAccess` (B), `ChangeBroadcaster`.

**Files** (under `Sources/YTP/`; suggested split, D may refine inside its directories):

| File | Content (spec-ui) |
|---|---|
| `App/YTPApp.swift`, `App/AppDelegate.swift` | exist; add BG task registration, `onOpenURL` |
| `App/DeepLinks.swift` | `Route` enum, `ytp://` parsing, settings anchors (1.3) |
| `App/BackgroundTasks.swift` | retry / lastfm-sync / cache-purge tasks + foreground catch-up (SV 10) |
| `Platform/KeychainSecretStore.swift` | exists (implemented) |
| `Platform/GoogleSignInView.swift`, `Platform/CookieRefresher.swift` | WKWebView sign-in + hidden 6 h refresh (ARCHITECTURE §9) |
| `Platform/WebAuth.swift`, `Platform/SafariView.swift`, `Platform/DocumentPickers.swift` | auth sessions, Safari sheet, pickers |
| `Platform/ImageCache.swift` | disk + memory, 30 d / ~800 items (2.5) |
| `UI/Theme.swift` | exists (tokens) + typography/spacing helpers (2.2-2.3) |
| `UI/AppModel.swift` | exists as stub: toast, sheets, liked ids (`setLiked` optimistic), missing, status, profile generation, change subscriptions |
| `UI/RootView.swift` | tab shell, per-tab `NavigationStack`, re-tap pops to root, mini player via `safeAreaInset`, Now Playing cover, sheets, toast (1.2-1.5) |
| `UI/Components/` | `CoverView`, `TrackRow`, `TrackList`, `PressMenuModifier`, `Card`, `ShelfView`, `Buttons`, `SwitchRow`, `HeartButton`, `SourceBadge`, `SeekBar`, `PlayPauseButton`, `Spinner`, `SegmentedTabs`, `Panel` (3.x, 5.3) |
| `UI/Home/HomeView.swift` (+ model) | 4.1 |
| `UI/Search/SearchView.swift` (+ model) | 4.2 |
| `UI/Library/LibraryView.swift`, `ImportPanel.swift`, `MatchSheet.swift` | 4.3 |
| `UI/Collection/CollectionView.swift`, `UI/Artist/ArtistView.swift`, `ArtistByNameView.swift`, `BrowseGridView.swift` | 4.4-4.5 |
| `UI/Playlists/PlaylistsView.swift`, `PlaylistDetailView.swift`, `SpotifyPlaylistView.swift` | 4.6 |
| `UI/Queue/QueueView.swift` | 4.7 |
| `UI/Settings/SettingsView.swift` + one file per panel | 4.8 |
| `UI/Sheets/TrackMenuSheet.swift`, `PlaylistPickerSheet.swift`, `AudioSourceSheet.swift` | 4.10 |
| `UI/Player/MiniPlayer.swift`, `NowPlayingView.swift` | 5.1-5.2 |

**Acceptance tests:**
- `./scripts/check.sh --ios` clean.
- Swift Testing isn't run for the app target. Keep logic out of views: anything non-trivial (link routing, route parsing, filters, ago text) belongs in A/C helpers or YTPCore and is tested there.
- Device walk-through of every checklist item D owns (below), with fake-backed previews where practical.
- Screens must render sensible empty/offline states against the skeleton stubs before A/C land.

---

## Integration milestones

- **M0 (now):** skeleton builds on Linux and iOS; contracts frozen.
- **M1:**
  - A: search, home, playlist, radio, `songInfo`, resolve (ANDROID_VR + FormatPicker).
  - C: settings/prefs, queue (mutations + persistence), `MusicCatalog` routing, tracks.
  - B: download-then-play (strategy B) with the state machine, Now Playing, remote commands.
  - D: shell, Home, Search, mini player, Now Playing, track menu, queue screen.
  - Result: search a song, play it with radio, lock screen works.
- **M2:**
  - A: auth and sign-in, full ladder, rate gate.
  - C: library/heart, playlists, history and reporter, Last.fm, profiles.
  - B: caching resource loader + audio cache, quality, preload/gapless.
  - D: Library, Playlists, Settings (sources, YouTube, Last.fm, playback), sign-in sheet.
- **M3:**
  - C: Plex, Jellyfin, folder library, imports, Spotify, discover/library home.
  - B: folder scanner, CarPlay, crossfade, recovery ladder on device.
  - D: Collection/Artist/Browse, audio source sheet, match sheet, import panel, BG tasks, deep links.
- **M4:** parity pass over the 100-item checklist, device acceptance gates (PB 8.5), polish.

---

## Parity checklist ownership (spec-ui §8)

Owner = the agent accountable for the item passing. "+X" = depends on X's services (X's acceptance tests cover that part).

| # | Item (short) | Owner |
|---|---|---|
| 1 | Dark theme, tokens, light status bar | D |
| 2 | Five-tab bar styling | D |
| 3 | Playlists reachable on iPhone + deep link | D |
| 4 | Per-tab stacks, re-tap pops to root | D |
| 5 | Route map incl. settings anchors | D |
| 6 | YouTube links parsed and routed | D (+A `YouTubeLinks`) |
| 7 | Safe areas, insets | D |
| 8 | Mini player hidden when queue empty | D (+B queue) |
| 9 | Global toast | D |
| 10 | Refetch on profile change | D (+C `.profile`) |
| 11 | No pinch zoom / bounce / horizontal scroll | D |
| 12 | (Optional) iPad sidebar, landscape | D |
| 13 | No token login / connection banner (N/A) | D |
| 14 | Listen now feed | D (+A home, +C routing) |
| 15 | Discover shelves | D (+C discover) |
| 16 | Music-folder shelf (20 random) | D (+C `randomRows`, +B scanner) |
| 17 | Infinite scroll + retry | D (+A continuation) |
| 18 | Refresh button + stale guard | D |
| 19 | Fresh start note + compact toggle | D (+C profiles) |
| 20 | Token Expired pill | D (+A `expiredSince`) |
| 21 | Empty/tip texts | D |
| 22 | Offline/error states | D |
| 23 | Play all / See all | D |
| 24 | Song card play semantics | D (+B `play(tracks:)`/`playRadio`) |
| 25 | Long-press track menu on cards | D |
| 26 | Search box, autofocus, placeholders | D |
| 27 | 350 ms debounce, cancel, state | D |
| 28 | Tabs (reduced with YouTube off) | D |
| 29 | All tab layout | D (+A `searchAll`) |
| 30 | Songs tab "Add all to queue", grids | D |
| 31 | Song tap = radio; top-result routing | D |
| 32 | Folder songs merged first, dedupe; folder-only fallback | C (`MusicCatalog.searchAll`) |
| 33 | YouTube-off / fallback notices | D (+C `fallback`) |
| 34 | Empty states, hint text | D |
| 35 | Video link result, "Open the playlist…" | D (+A links) |
| 36 | Liked list, Play N / Shuffle / Queue all | D (+C library) |
| 37 | Filters (200 ms, provider, unmatched) | D (+C `LikedFilter`) |
| 38 | Provider tag variants (hidden on phone) | D |
| 39 | Change-match sheet | D (+C sources, `matchEntry`) |
| 40 | Unmatched rows | D |
| 41 | Retry unmatched (N) | D (+C `rematch`) |
| 42 | Import panel (all rows, pace picker, sync confirm) | D (+C imports) |
| 43 | Jobs strip, 3 s polling, 10 min | D (+C `jobs`) |
| 44 | Demus/CSV/JSON/M3U/plist/zip/text imports | C (`ImportParsers`) |
| 45 | Remove by swipe/X | D |
| 46 | Collection header | D |
| 47 | Play/Shuffle/Queue all/Save a copy/Link | D (+C playlists) |
| 48 | Podcast paging | D (+A podcast) |
| 49 | Artist page | D (+A artist) |
| 50 | ArtistByName fallback | D |
| 51 | BrowseGrid | D |
| 52 | "Go to artist" hidden with YouTube off | D |
| 53 | Create playlist, Save current queue | D (+C) |
| 54 | Playlist grid, empty text | D |
| 55 | Linked playlists section | D (+C) |
| 56 | Spotify import, detail, Sync now, Open in Spotify | D (+C `Spotify`) |
| 57 | Chosic long-list flow (adapted) | D (+C `applySpotifyExport`) |
| 58 | Local playlist detail (rename, reorder, delete) | D (+C) |
| 59 | Up next / History tabs | D |
| 60 | Autoplay switch, Shuffle, Save as playlist, Clear upcoming | D (+C queue) |
| 61 | Past dimmed, current highlighted, tap jumps, remove | D |
| 62 | Separators | D |
| 63 | Drag-to-reorder | D (+C `move`) |
| 64 | Empty text, history rows | D (+C history) |
| 65 | Queue and position persist | C (queue persistence; B restores paused) |
| 66 | Long-press semantics everywhere | D |
| 67 | Track sheet rows | D (+B enqueue, +C setLiked) |
| 68 | Playlist picker | D (+C) |
| 69 | Audio source sheet | D (+C `LibrarySource`/`YouTubeMatchService`, +B `reloadSource`) |
| 70 | Missing badge | D (+C `MissingAudioStore`) |
| 71 | Mini player layout, ring, progress, buffered | D (+B snapshot) |
| 72 | Now Playing layout | D |
| 73 | Seek bar interaction and accessibility | D |
| 74 | Seek pinned at the tapped position | B (state machine + engine) |
| 75 | Source/quality badge | D (+B `source`/`streamKbps`/`qualityBudget`) |
| 76 | Heart reflects library or Last.fm, toggles both | D (+C `likedState`/`setLiked`) |
| 77 | Artist link in Now Playing (YouTube on) | D |
| 78 | Lock screen / Control Center metadata and commands | B |
| 79 | Crossfade 0-12 s | B (+D slider) |
| 80 | No volume slider | D |
| 81 | Audio sources panel | D (+C prefs/sources) |
| 82 | YouTube Music panel + WKWebView sign-in | D (+A auth) |
| 83 | Plex panel (PIN, servers, manual) | D (+C `PlexService`) |
| 84 | Jellyfin panel | D (+C `JellyfinService`) |
| 85 | Music folder panel | D (+B `FolderAccess`) |
| 86 | Last.fm panel | D (+C `LastFmService`) |
| 87 | Spotify playlists section (adapted) | D |
| 88 | Deezer toggle | D (+C prefs) |
| 89 | Fresh start panel | D (+C profiles) |
| 90 | Playback panel (scrobble, report, love, sync, cache, quality, crossfade) | D (+C prefs, +B cache stats/quality text) |
| 91 | Playback engine / yt-dlp section | D. **Decision: dropped in v1** (no remotely updatable extractor; client versions ship with the app). Shows as deliberately dropped. |
| 92 | YouTube request log (optional, low priority) | A (`RequestLog`) (+D panel) |
| 93 | Version/build line | D |
| 94 | Tailscale / This device / token login absent (N/A) | D |
| 95 | Fresh start as a separate profile | C (profiles, queue, reporter) (+A anonymous visitor) |
| 96 | YouTube-off mode across screens | D (+C routing) |
| 97 | All toasts/errors with spec copy | D (each agent owns the copy it emits) |
| 98 | Artwork caching and placeholder | D |
| 99 | Gestures don't conflict with scrolling | D |
| 100 | Offline behaviour | D (+C cached data, +B cached/local playback) |

CarPlay isn't in the web checklist. Its acceptance is in agent B's section.
