# YTP Music for iOS: architecture

Native SwiftUI port of the YTP web app with full CarPlay, **standalone** (no server). The phone does what the Rust server did: YouTube Music InnerTube, on-device stream resolution, the audio cache, SQLite library/playlists/queue/history/settings, imports, Plex, Jellyfin, Last.fm and YouTube history reporting. Built on Linux with xtool, exported as an unsigned `.ipa`, sideloaded with KravaSign. iOS 17+.

Read with: `spec-ui.md` (screens and the 100-item parity checklist), `spec-playback.md` (engine, quality, resolution, cache, matching, models), `spec-server.md` (InnerTube, auth, schema, queue, imports, Plex/Jellyfin/Last.fm), `toolchain.md` (xtool facts), `WORKPLAN.md` (who builds what).

Dropped by product decision: Tailscale, cross-device SSE sync and the player claim, the access token, yt-dlp management, Spotify Downloads-folder pickup, the server's Firefox sign-in (replaced by an in-app WKWebView Google login).

---

## 1. Module layout

```
ios/
  Package.swift            swift-tools-version 6.0 (Swift 6 language mode = strict concurrency), iOS 17 / macOS 14
  xtool.yml                bundleID com.ytp.music, product YTP, Info.plist, entitlements, icon
  Info.plist               display name, background modes, scene manifest (phone + CarPlay), ATS, URL scheme
  App.entitlements         com.apple.developer.carplay-audio
  Resources/AppIcon.png    1024x1024 full-bleed (iOS masks the corners)
  scripts/check.sh         guard check + swift build + swift test (+ --ios: xtool IPA)
  Sources/
    CSQLite/               system-library shim for libsqlite3 (Linux only; iOS imports the SDK's SQLite3)
    YTPCore/               FROZEN contracts: Models/, Contracts/, Platform/, Util/            (architect)
    YTPYouTube/            InnerTube/, Parsers/, Auth/, Stream/, Links/                      (agent A)
    YTPData/               Store/, Queue/, Catalog/, Library/, Imports/, Sources/, LastFm/,
                           Matching/, Playback/                                              (agent C)
    YTPPlayback/           Engine/, Quality/, Cache/, Resolve/                               (agent B)
    YTP/                   the app (every file wrapped in #if os(iOS))
      App/                 @main, AppDelegate, AppEnvironment (composition root), deep links, BG tasks (D; AppEnvironment frozen)
      Platform/            Keychain, WKWebView sign-in, web auth sessions, image cache, pickers (D)
      Playback/            AVFoundation engine, resource loader, audio session, Now Playing, remote commands, folder scanner (B)
      CarPlay/             CPTemplate scene (B)
      UI/                  every SwiftUI screen, component and sheet (D)
  Tests/
    YTPCoreTests  YTPYouTubeTests  YTPDataTests  YTPPlaybackTests   (Swift Testing; Fixtures/ dirs excluded from targets)
```

Dependency graph (arrows = "imports"):

```
            YTPCore  (models, protocols, platform abstractions, utils; Foundation only)
           ↗   ↑   ↖
   YTPYouTube YTPData YTPPlayback      ← all Foundation-only, built and tested on Linux
           ↖   ↑   ↗
               YTP  (iOS app: SwiftUI, AVFoundation, MediaPlayer, CarPlay, WebKit, AuthenticationServices, Security)
```

**Why four Foundation-only targets instead of one `YTPCore`:** the user asked for one Linux-testable core. It is still that, split by owner so four agents working in parallel can't break each other's builds: `swift test --filter YTPDataTests` compiles only YTPCore + YTPData. The three feature targets never import each other; they meet only through protocols in YTPCore, wired in `AppEnvironment`. Everything in the "YTPCore" list of the brief lives in these targets: models, protocols and utils in YTPCore; InnerTube client, parsers, stream resolver, format selection, SAPISIDHASH and link parsing in YTPYouTube; queue logic, matching, importers, Last.fm signing, recommendations, Plex/Jellyfin HTTP clients and persistence in YTPData; quality budget, cache retention, byte ranges, MP4 index, source walk and the player state machine in YTPPlayback.

The app target holds only code that needs Apple frameworks: SwiftUI views, the AVFoundation engine and its resource loader, MPNowPlayingInfoCenter/MPRemoteCommandCenter, CarPlay templates, the WKWebView login, ASWebAuthenticationSession, Keychain, BGTaskScheduler, document pickers and the AVFoundation tag reader for the music folder.

**Linux rule:** every file in `Sources/YTP` starts with `#if os(iOS)` and ends with `#endif` (enforced by `scripts/check.sh`). So plain `swift build` / `swift test` work on Linux, and `xtool dev build --ipa -c release` builds everything for arm64-apple-ios.

### Composition root

`AppEnvironment.shared` (app target, `@MainActor`) builds the graph once, in dependency order:

1. `DataStore(url: paths.database)`: SQLite open + schema; exposes `settings: KeyValueStore`, `responseCache: ResponseCacheStore`, `tracks: TrackStore`.
2. `YouTubeStack(http, settings, secrets, cache, clock, random, changes)` → `api: YouTubeMusicAPI`, `auth: YouTubeAuthService`, `streams: YouTubeStreamResolver`.
3. `AudioCacheStore(directory: paths.audioCache, settings)` → `AudioCacheService`.
4. `DataServices(store, youtube.api, youtube.auth, audioCache, http, secrets, …)` → every YTPData service.
5. `FolderAccessManager(index: data.folder, …)` → `FolderAccess`.
6. `PlaybackSourceResolver(planner, libraries, folder, cache, youtube.streams, deferred, missing)`, then `PlayerEngine(...)`.
7. `AppModel` (UI state) gets the environment; `start()` runs the launch sequence (spec-ui 1.8) and catch-up jobs.

The **concrete class names** created there (`YouTubeMusicClient`, `QueueManager`, `PlexClient`, `AudioCacheStore`, `PlayerEngine`, …) are part of the skeleton contract. Agents replace stub bodies, never names or initializer signatures, so the root doesn't change. A new dependency goes through the coordinator, who edits `AppEnvironment` once.

---

## 2. Contracts (YTPCore)

All in `Sources/YTPCore`, frozen after the skeleton. Changes are additive (new fields with defaults, new protocol methods) and go through the coordinator.

| File | Contents |
|---|---|
| `Models/Track.swift` | `Track`, `QueueItem`, `Queue` (+ native `repeatMode`, tolerant decoder), `InsertAt`, `RepeatMode`, `ListenerProfile` |
| `Models/Browse.swift` | `HomeItem`, `Shelf`, `HomeFeed`, `TrackPage`, `BrowseRef`, `ArtistShelf`, `ArtistPage`, `GridPage`, `HeaderInfo`, `SearchFilter`, `SearchResults` |
| `Models/Library.swift` | `PlaylistSummary`, `Playlist`, `LinkedPlaylist`, `SpotifyPlaylist`, `SpotifySummary`, `LikedEntry`, `LikedFilter`, `ImportProvider` (tags + display names), `ImportJob`, `ImportItem`, `LikedState`, `HistoryEntry`, `ProfileInfo`, `LastFmTrackRef` |
| `Models/Sources.swift` | `AudioSource` (+badge label), `SourceId`, `LibrarySourceId`, `SourcePref`, `LibraryItem`, `LibraryStream`, `SourceInfo`, `LibraryChoice`, `YoutubeMatch`, `PlexServer`, `PlexPin`, `PlexInfo`, `JellyfinInfo`, `LastFmInfo` |
| `Models/Prefs.swift` | `Prefs` (server defaults, `importPace` default `slow`), `QualityPref`, `AudioLevel`, `DevicePrefs` (quality, crossfade, HE-AAC flag) |
| `Models/Status.swift` | `BrowserCookie`, `YouTubeAuthState`, `BuildVersion`, `AudioCacheStats`, `AppStatus` (assembled on device) |
| `Models/Playback.swift` | `InnerTubeClientKind`, `ResolvedAudio`, `ResolveOptions`, `PlaybackPhase`, `PlayerSnapshot`, `PlaybackEvent` |
| `Models/Folder.swift` | `FolderFileRow`, `FolderPick`, `FolderState` |
| `Models/DataChange.swift` | `DataChange` (replaces SSE), `YtLogEntry` |
| `Platform/Errors.swift` | `YTPError` (see §5) |
| `Platform/HTTP.swift` | `HTTPRequest`, `HTTPResponse`, `HTTPTransport`, `URLSessionTransport` (FoundationNetworking on Linux), `URLEncoding` |
| `Platform/Platform.swift` | `SecretStore` + `SecretKey` + `InMemorySecretStore`; `Clock` + `SystemClock` + `ManualClock`; `RandomSource` + `SystemRandom` + `SeededRandom`; `RequestPriority`/`RequestContext` task-locals; `UserNotifying`; `AppPaths`; `Log` |
| `Util/` | `MediaID` (id predicates), `Format` (times, ago, bytes, firstArtist), `Digest` (pure-Swift SHA-1/MD5/SHA-256/FNV-1a), `JSONValue` (Sendable JSON tree with sorted-key walk), `ChangeBroadcaster`, `SettingsKey` |
| `Contracts/YouTubeContracts.swift` | `YouTubeMusicAPI`, `YouTubeAuthService`, `YouTubeStreamResolver` (provided by A) |
| `Contracts/DataContracts.swift` | `KeyValueStore`, `ResponseCacheStore`, `TrackStore`, `MusicService`, `QueueService`, `LibraryService`, `ImportService`, `PlaylistService`, `HistoryService`, `ProfileService`, `SettingsService`, `LibrarySource`, `PlexService`, `JellyfinService`, `ArtworkResolving`, `LastFmService`, `SourcePlanning`, `DeferredResolving`, `YouTubeMatchService`, `MissingAudioStore`, `PlaybackReporting`, `FolderIndexStore` (provided by C) |
| `Contracts/PlaybackContracts.swift` | `AudioCacheService`, `FolderAccess`, `PlayerControlling` (provided by B) |

The UI talks only to `MusicService` and the other YTPData services plus `PlayerControlling`, never to YTPYouTube directly. The exceptions are `YouTubeAuthService` for the sign-in sheet and the pure link parser. YouTube-off fallbacks, track upserts and offline search therefore live in one place, `MusicCatalog`.

---

## 3. Dependency choices

**No third-party packages.** Every dependency here would add a network fetch to every clean build, a Swift 6 strict-concurrency risk, and an xtool cross-compile risk. The pieces we would have imported are small and fully specified.

| Need | Choice | Why |
|---|---|---|
| SQLite | **Raw `sqlite3` C API behind `SQLiteDatabase`** (≈200 lines, in YTPData/Store). iOS: `import SQLite3` from the SDK. Linux: system-library target `CSQLite` (`libsqlite3-dev`, installed). | GRDB is excellent, but here: (1) on Linux it needs the same system SQLite plus its own shims, and Linux is a secondary platform for it; (2) it is a large package for ~50 hand-written statements (spec-server 4.3 is plain SQL, no JSON1 or window functions); (3) GRDB's `ValueObservation` would replace our `ChangeBroadcaster` but couples UI observation to the DB, which we don't want (queue and player state aren't DB-driven); (4) one less Swift 6 concurrency surface. The wrapper is `@unchecked Sendable` with a recursive lock, has typed binds (`SQLBindable`), `query`/`execute`/`transaction`, and is already tested. |
| YouTube stream resolution | **Custom InnerTube resolver** (`InnerTubeStreamResolver`) behind `YouTubeStreamResolver`. **Not YouTubeKit in v1.** | Our primary clients (ANDROID_VR, IOS, VISIONOS) return plain URLs, so no signature/`n` decipher is needed, which is the main value YouTubeKit adds. YouTubeKit's decipher uses JavaScriptCore, which doesn't exist on Linux, so that part can't be tested there. Its `.remote` method leaks video ids to a third-party service. Its release cadence is outside our control while YouTube breaks clients monthly. With our own ladder we can patch client versions the same day, and the fixtures and classifier stay ours. The protocol leaves room for a YouTubeKit-backed resolver in the app target later, as a fallback, if the ladder ever needs the JS player (TV/web clients). |
| SHA-1 / MD5 / SHA-256 | **Pure-Swift `Digest`** in YTPCore (tested against the SAPISIDHASH, Last.fm and NIST vectors) | CryptoKit isn't on Linux. swift-crypto pulls BoringSSL (a slow C build on every clean build). We only need to match what Google, Last.fm and the server compute. |
| zip / gzip / binary plist with UIDs | **Pure Swift in YTPData/Imports** (inflate RFC 1951, zip central directory, bplist reader) | `PropertyListSerialization` loses NSKeyedArchiver UIDs on Linux and Apple alike (spec-server 7.4). zlib/Compression differ between platforms. ~600 lines in total, all unit-testable. |
| CSV | Own RFC 4180 parser | Spec-server 7.2 |
| Images | Own small disk + memory image cache (app target) keyed by SHA-256 of the URL, 30 days / ~800 items | Spec-ui 2.5; no Nuke/Kingfisher needed |
| Tests | Swift Testing (`import Testing`) | Ships with the toolchain on Linux and Apple |

---

## 4. Concurrency model (Swift 6 strict concurrency)

The package uses Swift 6 language mode, so data-race safety is checked at compile time. Rules:

- **Models are value types, `Sendable`, `Codable`, `Hashable`.** No classes in YTPCore models.
- **Services are `Sendable`.** Pick the form by state:
  - Stateless or only-immutable-dependency services: `final class …: Sendable` with `let` properties (e.g. `MusicCatalog`, `PlexClient`, `YouTubeMusicClient`).
  - Services with mutable in-memory state: **`actor`** (`InnerTubeClient` holds cooldown/strikes/pacer/session tri-state; `QueueManager` holds the live queue; `AudioCacheStore` holds part records; `ResponseCache` holds in-flight tasks; the resolve cache and rate gate in A).
  - Tiny lock-protected caches where `await` would be awkward (sync APIs like `MissingAudioStore.all()`, `ChangeBroadcaster`, `SQLiteDatabase`): `final class …: @unchecked Sendable` with `NSLock` / `NSRecursiveLock`. `Synchronization.Mutex` can't be used here because it is iOS 18+. Every `@unchecked Sendable` must keep its state private and behind the lock.
- **SQLite is synchronous** behind its lock. Calls are short; never hold a transaction across an `await` or a network call. Imports write per item.
- **UI state is `@MainActor @Observable`**: `AppModel` (toast, sheets, liked/missing ids, status, profile generation), per-screen view models, and `PlayerEngine` (also `PlayerControlling`, `@MainActor`). SwiftUI observes them directly.
- **AVFoundation** runs on the main actor (KVO, periodic time observer, remote commands). The resource loader delegate runs on its own serial `DispatchQueue` and hands work to an actor-owned downloader. Its callbacks must not touch main-actor state directly.
- **Change propagation** replaces SSE. Services publish `DataChange` to the shared `ChangeBroadcaster`. UI stores consume `changes()` (an `AsyncStream`) in a `Task` tied to their lifetime and refetch or apply. Example: `QueueManager` publishes `.queue(newQueue)`, and the engine and Queue screen apply it, ignoring older `version`s.
- **Cancellation:** screens run loads in `.task(id:)` so leaving a screen cancels them. Search cancels the in-flight request on each new (query, tab). Home keeps a generation counter for stale pages (spec-ui 7). `URLSessionTransport` maps cancellation to `YTPError.cancelled`, and the UI ignores that error silently.
- **Request priority** is a task-local (`RequestContext.$priority.withValue(.background) { … }`), set once by import jobs, autofill and retries. The InnerTube client reads it to pick interactive vs background retry and pacing (spec-server 2.2). `RequestContext.origin` labels the request log.
- **Time and randomness are injected** (`Clock`, `RandomSource`) everywhere: backoff, pacing, TTLs, uids, shuffles, session ids and cpn are deterministic in tests (`ManualClock` advances on `sleep`).
- **Background work** is plain `Task`s owned by the service that started them (autofill, import jobs, purge, retries). Long imports also take a `UIApplication.beginBackgroundTask` from the app target and are resumable (spec-server 7.10).

---

## 5. Error handling

- One error type crosses module boundaries: **`YTPError`**. Its `message` is user-visible copy taken verbatim from the specs:
  - `badRequest`, `notFound`, `notConfigured` mirror the server's 400/404/412.
  - `rateLimited`: YouTube 429, "Sorry", "sign in to confirm". Trips the rate gate and is never retried with another client.
  - `videoGone`: marks the song missing.
  - `loginRequired`: age-gate.
  - `urlRejected`: googlevideo 403/410. Leads to a re-resolve or the next client.
  - `network`: offline or timeout, shown as a calm empty state.
  - `http`, `decoding`, `unavailable`, `cancelled`.
- `YTPError.wrap(_:)` converts URLError, CancellationError, DecodingError and anything else. Services wrap at their boundary, so no other error types reach the UI.
- UI patterns (spec-ui 7): a failed **action** shows a toast with `message`. A failed **load** shows red text in place. `error.isOffline` shows the quiet offline copy instead. `.cancelled` is ignored.
- The player turns errors into the recovery ladder (spec-playback 1.6): step 0 re-resolves at the same position, step 1 re-resolves with the next client, then it skips with "Couldn't play “X”, skipping". Three failures in a row stop playback with the "limiting requests from this device" toast.
- Skeleton stubs throw `YTPError.notImplemented("…")` (an `.unavailable` with a readable message) for single-object calls and return empty values for collections. No `fatalError`.

---

## 6. Persistence

| What | Where | Owner |
|---|---|---|
| Library, playlists, linked and Spotify playlists, history, import jobs, matches, lookup and api caches, missing set, overrides, music-folder index and picks, settings | **SQLite** `Application Support/YTP/ytp.sqlite3` (WAL, foreign keys). Schema in `YTPData/Store/Schema.swift`: spec-server 4.1 at its final shape, plus `import_pending`, `folder_files`, `folder_picks`, `liked_video` index; versioned by `PRAGMA user_version` | C |
| Prefs (`prefs.*`), device prefs (`device.*`: quality, crossfade, speed estimate), queue per profile (`queue.state`, `queue.state.fresh`), profile, non-secret account fields | SQLite `settings` table via `KeyValueStore`; keys in `SettingsKey` | C (A reads/writes `ytmusic.*` and `profile.fresh.visitor`) |
| Secrets: YouTube cookie, Plex tokens, Jellyfin token, Last.fm key/secret/session | **Keychain**, generic passwords, service `com.ytp`, `kSecAttrAccessibleAfterFirstUnlock` (background refresh/retries) via `SecretStore`; in-memory in tests | D (Keychain impl), consumers A/C |
| Audio cache | `Application Support/YTP/audio-cache/` (`isExcludedFromBackup`), original AAC m4a `Artist - Title [id].m4a`, `.part` sparse files. Not `Caches/`, because retention is user-set and iOS would purge silently | B |
| Folder art | `Application Support/YTP/folder-art/<hash>.jpg` (≤ 600 px) | B |
| Remote artwork | `Application Support/YTP/art/` disk cache + `NSCache` | D |
| Music-folder access | security-scoped bookmark (base64) in `settings` (`folder.bookmark`) | B |
| Sign-in web data | `WKWebsiteDataStore.default()`, cleared on sign-out | D |

There is a single persistence mechanism for non-secrets, so everything except the Keychain is testable on Linux. The "this device only" prefs of the web are ordinary settings here, because the app *is* the device.

---

## 7. Playback, background audio and the audio session

(Spec-playback 1-4. Built by B: Foundation-only logic in YTPPlayback, AVFoundation in `YTP/Playback`.)

- **Engine:** `PlayerEngine` (`@MainActor @Observable`, `PlayerControlling`) owns a pluggable backend:
  - `QueuePlayerBackend` (default): `AVQueuePlayer` with at most two items (current + preloaded next). Gapless, and keeps advancing while the app is backgrounded. Preload starts when the current file is fully downloaded or less than 30 s (+crossfade) remain. The next track's URL is resolved (warmed) 8 s after the current one starts.
  - `CrossfadeBackend` (opt-in, 1-12 s): two `AVPlayer`s with equal-power fades every 50 ms, plus the "only the active player may play" guard. It falls back to the queue backend while the app is in the background, if a background test shows it is unreliable.
  - `PlayerStateMachine` (YTPPlayback) is the pure brain: states, `loadToken` generations (stale KVO ignored), recoveries, `failedInARow`, quiet window, stall watchdog, seek-target pinning (commit 9b385f7), the 4 s previous rule, repeat modes. It is unit-tested with scripted `BackendEvent`s.
- **Source walk:** `PlaybackSourceResolver` follows `SourcePlanning.plan`: own library → libraries by priority → music folder → (at the YouTube position) a fresh cached copy, then YouTube via `DeferredResolving` + `YouTubeStreamResolver`. Every miss marks missing; any success clears it.
- **YouTube bytes:** an `AVURLAsset` on `ytpaudio://<id>.m4a` with an `AVAssetResourceLoaderDelegate`. It sends the content-info answer, then a chunked downloader: ≤ 8 MiB ranges, two in flight, never open-ended, client User-Agent, `Accept-Encoding: identity`, and a re-resolve on 403/410. Bytes are teed into the `.part` file, so the cache completes as a by-product of playing. Strategy B (download-then-play) comes first as the safety net, then A. Local HLS from `sidx` (C) is built only if device tests require it.
- **Quality:** `QualityController` (EMA speed estimate from chunk throughput, stall feedback, NWPathMonitor interface changes) gives a budget → `AudioLevel` → itag 141/140/(139 if allowed). Plex and Jellyfin use direct play with the iOS codec list, else an MP3 (or HLS) transcode at the budget.
- **Audio session:** category `.playback`, mode `.default`, activated on first play. `UIBackgroundModes: audio` is in Info.plist. The engine handles:
  - interruptions: pause on begin, resume on end only with `.shouldResume`;
  - route changes: pause on `.oldDeviceUnavailable`;
  - `mediaServicesWereReset`: rebuild the player and reload at the same position.
- **Now Playing / remote commands:** `MPNowPlayingInfoCenter` is updated on track selection, play/pause and seek, not every tick (elapsed time = seek target while seeking). The engine supplies artwork asynchronously. Remote commands: play, pause, toggle, next (no "End of queue" toast), previous (4 s rule), changePlaybackPosition, like, changeRepeatMode, changeShuffleMode (= shuffle upcoming). Skip ±10 s is off so prev/next show.
- **Reporting:** the engine sends `PlaybackEvent` start / progress every 15 s / end to `PlaybackReporting` (C). C applies the `listened` rules, history, scrobbles and the YouTube history ping.
- **Launch:** the queue is restored paused. The first `AVPlayerItem` is created lazily on the first play, so launch doesn't trigger a resolve.

---

## 8. CarPlay scene design

- Info.plist `UIApplicationSceneManifest` declares two roles:
  - `UIWindowSceneSessionRoleApplication`, configuration name only, so SwiftUI's `WindowGroup` supplies the delegate;
  - `CPTemplateApplicationSceneSessionRoleApplication` with `UISceneClassName = CPTemplateApplicationScene` and the **literal** `UISceneDelegateClassName = YTP.CarPlaySceneDelegate` (xtool doesn't expand `$(PRODUCT_MODULE_NAME)`).
- `AppDelegate.application(_:configurationForConnecting:options:)` also returns the CarPlay configuration with `delegateClass = CarPlaySceneDelegate.self`, a second path that doesn't depend on class-name lookup. Entitlement: `com.apple.developer.carplay-audio` (App.entitlements). The xtool build embeds it in the ad-hoc signature, but whether it survives KravaSign's re-signing depends on the certificate/profile used. This is a signing limit, not a code one.
- `CarPlaySceneDelegate` (B) talks only to `AppEnvironment.shared` (`player`, `data.music`, `data.library`, `data.playlists`, `data.queue`). Templates:
  - **Root `CPTabBarTemplate`** (max 4 tabs plus the system Now Playing button):
    1. **Home**: `CPListTemplate` of shelf sections (quick picks, mixes, "From your music folder"); song rows play the shelf, playlist/album rows push a track list.
    2. **Library**: liked songs (Play all / Shuffle rows at the top, then songs).
    3. **Playlists**: local playlists, linked YouTube playlists, Spotify playlists → track lists.
    4. **Queue**: up next + autoplay items; tap = jump.
  - **`CPNowPlayingTemplate.shared`** with custom buttons: shuffle-upcoming, repeat (`CPNowPlayingRepeatButton`), like (heart), "Start radio". Up Next is enabled and opens the Queue tab.
  - Lists respect `CPListTemplate.maximumItemCount`/`maximumSectionCount` and load artwork asynchronously through the shared image cache. `CPListItem.isPlaying` marks the current track. Refresh happens on `DataChange.queue`/`.liked`/`.playlists`.
  - Errors show as a `CPAlertTemplate` (e.g. "No audio source is on").
  - Search (voice/keyboard) isn't offered in v1: audio apps can't use `CPSearchTemplate`. Siri `INPlayMediaIntent` support is a v2 option.
- CarPlay uses the same `MPNowPlayingInfoCenter`/`MPRemoteCommandCenter` as the lock screen, so transport works without extra code.

---

## 9. Google sign-in flow (YouTube Music)

(Spec-server 3.3, spec-ui 4.8.2. Built by D for the UI/WebKit part and A for the logic.)

1. Settings → YouTube Music → "Sign in with Google" opens a full-screen sheet with a `WKWebView` (D, `Platform/GoogleSignInView`):
   - It loads `https://accounts.google.com/ServiceLogin?service=youtube&passive=true&continue=https%3A%2F%2Fmusic.youtube.com%2F`.
   - It uses `WKWebsiteDataStore.default()`.
   - `customUserAgent` is a mobile-Safari UA. Google blocks embedded UAs; fallbacks in order: desktop Safari UA, then the cookie-paste disclosure.
2. In `webView(_:didFinish:)`, when the host ends with `music.youtube.com`, D reads `httpCookieStore.allCookies()`, maps each `HTTPCookie` to `BrowserCookie`, and calls `youtube.auth.signIn(cookies:)`.
3. A (`YouTubeAuthManager`):
   - builds the header: `music.youtube.com` beats `youtube.com`, other domains are dropped, and the header requires `__Secure-3PAPISID` or `SAPISID`;
   - verifies it with `account/account_menu`, using the candidate cookie and restoring the previous one on failure;
   - saves the header to the Keychain (`SecretKey.ytmusicCookie`);
   - writes `ytmusic.cookie_account`, `_source = webview` and `_synced_at`, resets the session tri-state, and publishes `.youtubeAuth`.
   The sheet dismisses with the toast "Signed in as {account}".
4. Every InnerTube call with cookie credentials sends `Cookie` + `Authorization: SAPISIDHASH <ts>_<sha1>` + `X-Goog-AuthUser: 0` (main profile only; the fresh profile uses its own anonymous visitor id). `responseContext…logged_in` tracking sets or clears `ytmusic.session_expired`. That drives the Home "Token Expired" pill, whose tap reopens the sheet.
5. **Keeping it fresh:** at launch and on foreground (at most every 6 h, only when YouTube is on), D loads `music.youtube.com` in a hidden `WKWebView` on the same data store, re-reads the cookies and calls `auth.refresh(cookies:)`. That replaces the saved header only if it differs **and** verifies. Settings' "Refresh sign-in" does the same on demand.
6. **Sign out:** `auth.signOut()` (Keychain + `ytmusic.cookie*` settings + session state), then D clears `WKWebsiteDataStore` (`removeData(ofTypes: allWebsiteDataTypes, modifiedSince: .distantPast)`).
7. Audio resolution never sends these cookies: the anonymous mobile clients don't accept them. It escalates to a signed-in client only for `LOGIN_REQUIRED`/age-gated videos.

Other web-auth flows (D, `ASWebAuthenticationSession`):
- **Last.fm:** callback scheme `ytp`, `cb = ytp://lastfm`; the `token` goes to `lastfm.completeAuth`.
- **Plex PIN:** open `authUrl` without a callback, poll `checkPin` every 2 s.

Spotify/Chosic open in `SFSafariViewController`. The `ytp://` URL scheme also carries deep links (spec-ui 1.3).

---

## 10. Background tasks

`BGTaskSchedulerPermittedIdentifiers`: `com.ytp.retry` (refresh: scrobble and YouTube-history retries), `com.ytp.lastfm-sync` (processing, daily loves sync), `com.ytp.cache-purge`. Registered by D in `AppDelegate`; the bodies call C/B services. Correctness never depends on them running. Every launch and foreground runs the catch-up pass: fail interrupted imports, purge the audio and api caches, retry pending reports, the Last.fm daily check, and the cookie refresh. Audio playback keeps the process alive, so retries also run after each recorded play.

---

## 11. Build and test

```
export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"
cd ios
swift build && swift test            # Linux: YTPCore, YTPYouTube, YTPData, YTPPlayback (+ the guarded, empty app target)
swift test --filter YTPDataTests     # one agent's tests
./scripts/check.sh                   # guard check + build + tests
./scripts/check.sh --ios             # + xtool dev build --ipa -c release → xtool/YTP.ipa
```

- Never `xtool setup` or `--sign`. After any toolchain change run `rm -rf .build xtool` (stale `ld.lld -version_details` error).
- Live-network tests are opt-in with `YTP_LIVE=1` (InnerTube anonymous checks, resolver ladder, throughput). Signed-in checks need `YTP_TEST_COOKIE` in the shell and are never committed.
- Fixtures go in `Tests/<Target>/Fixtures/` and load with the `Fixture.data("name.json")` helper (`#filePath`-relative, so no resource bundle is needed).
- Device-only acceptance (AVFoundation, CarPlay, background) follows spec-playback 8.4/8.5 on a sideloaded build.
