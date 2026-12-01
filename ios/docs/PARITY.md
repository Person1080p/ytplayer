# YTP Music iOS: parity audit

Audit of the native app (`ios/`) against the web app (`web/src`, the ground truth) and the 100-item checklist in
`spec-ui.md` §8. Every item was traced in code from the control, through the service call, to the real implementation.
Paths are relative to `ios/Sources/YTP/` unless they start with `Sources/`. Line numbers are from the audited tree
after the fixes.

Status: **PASS** = matches the web (or the spec's ADAPT); **PARTIAL** = present but differs in behaviour or copy;
**MISSING** = absent; **N/A** = out of scope by product decision.

| | Before fixes | After fixes |
|---|---|---|
| Checklist PASS | 83 | 98 |
| Checklist PARTIAL | 15 | 0 |
| Checklist MISSING | 0 | 0 |
| Checklist N/A (scope) | 2 (12, 91) | 2 |
| Extra items found (E1–E20) | 10 bugs/gaps, 10 OK or N/A | 1 gap left (E11, optional), 4 N/A |

`./scripts/check.sh --ios` passes: guard check, `swift build`, 257 tests (5 test targets), IPA build with zero warnings.

---

## 1. Checklist

### App shell and navigation
| # | Status | Where | Notes |
|---|---|---|---|
| 1 | PASS | App/YTPApp.swift:14, UI/Theme.swift, Info.plist `UIUserInterfaceStyle=Dark` | Token palette 1:1, status bar light. |
| 2 | PASS | UI/RootView.swift:13 | Native tab bar (49 pt rather than 58), dark 0.96 background, accent tint. |
| 3 | PASS | UI/Library/LibraryView.swift:114, App/DeepLinks.swift:68 | "Playlists" pill in the Library header; `ytp://playlists[/id]`. |
| 4 | PASS | UI/RootView.swift:39, 45 | One `NavigationStack` per tab; re-tapping the tab pops to root. |
| 5 | PASS | App/DeepLinks.swift:31 | collection, artist (id/name), browse, playlist, spotify, `library?import=1`, settings anchors, `lastfm` result. |
| 6 | PASS | UI/Search/SearchView.swift:257, App/DeepLinks.swift:31 | Typed/pasted links parsed; non-video links open after 400 ms. A share sheet for links needs a Share Extension (E11). |
| 7 | PASS | UI/RootView.swift:50 | Mini player through `safeAreaInset`, so scroll content clears it. |
| 8 | PASS | UI/Player/MiniPlayer.swift:11 | |
| 9 | PASS | UI/AppModel.swift:148, UI/RootView.swift:55 | 2.8 s, replace semantics, pill, above the mini player. |
| 10 | PASS | UI/RootView.swift:51 | `.id(profileGeneration)` remounts every tab; paths reset. |
| 11 | PASS | native | No page zoom or bounce natively. |
| 12 | N/A | | iPhone portrait only (scope). iPad orientations are declared in Info.plist but no iPad layout. |
| 13 | PASS | | Login screen and connection banner absent. |

### Home
| # | Status | Where | Notes |
|---|---|---|---|
| 14 | PASS | UI/Home/HomeView.swift:21 | `music.home`; with YouTube off it is built from the libraries (`Sources/YTPData/Catalog/MusicCatalog.swift:45`). |
| 15 | PASS | UI/Home/HomeView.swift:95 | `discover()` only when YouTube is on. |
| 16 | PASS | UI/Home/HomeView.swift:69 | 20 random rows, picked again when the count changes. |
| 17 | PASS | UI/Home/HomeView.swift:49, 104 | Loads when the last 2 shelves appear; an empty page ends the feed; "Couldn't load more. Try again"; no retry loop. |
| 18 | PASS | UI/Home/HomeView.swift:144 | Generation counter drops stale pages; pull-to-refresh as well. |
| 19 | PASS | UI/Home/HomeView.swift:91, 134 | |
| 20 | PASS | UI/Home/HomeView.swift:137 | ADAPT: the tap opens the in-app sign-in sheet. |
| 21 | PASS | UI/Home/HomeView.swift:174, 184 | Tip shown only while not signed in (a small improvement on the web's condition), ADAPT copy. |
| 22 | PASS | UI/Home/HomeView.swift:155 | Offline gives the calm text; other errors are red. |
| 23 | PARTIAL → PASS | UI/Components/Cards.swift:58 | Was: "Play all" counted only `kind == song`, so shelves with videos lost it. Now any item with a track counts, as on the web. |
| 24 | PARTIAL → PASS | UI/Components/Cards.swift:88 | Same fix (quick-picks style play applies to song+video shelves). |
| 25 | PASS | UI/Components/Cards.swift:29, UI/Components/TrackRow.swift:7 | |

### Search
| # | Status | Where | Notes |
|---|---|---|---|
| 26 | PASS | UI/Search/SearchView.swift:69 | Autofocus when empty; placeholders for YouTube on/off. |
| 27 | PASS | UI/Search/SearchView.swift:238 | `.task(id:)` cancels the previous request; 350 ms debounce. |
| 28 | PASS | UI/Search/SearchView.swift:42 | A stored tab that no longer exists falls back to All. |
| 29 | PASS | UI/Search/SearchView.swift:133 | |
| 30 | PASS | UI/Search/SearchView.swift:198 | |
| 31 | PASS | UI/Search/SearchView.swift:163, 207 | |
| 32 | PASS | UI/Search/SearchView.swift:219 | |
| 33 | PASS | UI/Search/SearchView.swift:112 | |
| 34 | PARTIAL → PASS | UI/Search/SearchView.swift:154 | Was: "No results." shown above a Videos shelf when only videos matched. |
| 35 | PARTIAL → PASS | UI/Search/SearchView.swift:118 | Was: a small row; now the big "From the link" top-result card (Enter or tap plays with radio), plus the web's "Couldn't load that video: …" error. |

### Library
| # | Status | Where | Notes |
|---|---|---|---|
| 36 | PASS | UI/Library/LibraryView.swift:139 | |
| 37 | PARTIAL → PASS | UI/Library/LibraryView.swift:59, 119 | "Last.fm two-way sync" was missing from the provider filter. |
| 38 | PASS | UI/Library/LibraryView.swift:184 | Shown on iPad only (hidden on phone widths, as on the web). |
| 39 | PARTIAL → PASS | UI/Library/MatchSheet.swift:6 | Was: "Folder"/"the music folder" in copy and toasts; now "Music folder" like `SOURCE_LABELS`. |
| 40 | PASS | UI/Library/LibraryView.swift:153 | |
| 41 | PASS | UI/Library/LibraryView.swift:202 | |
| 42 | PASS | UI/Library/ImportPanel.swift:6 | Speed picker, YouTube Music, Last.fm import + "Sync both ways" confirmation + daily picker, Deezer, file/paste, Complete import. |
| 43 | PASS | UI/Library/LibraryView.swift:24, 217 | 3 s poll; progress events every 10 items also refresh. |
| 44 | PASS | UI/Library/ImportPanel.swift:144 | Any file; parsers in `Sources/YTPData/Imports` (tested). |
| 45 | PASS | UI/Library/LibraryView.swift:81 | Swipe Remove / Change match, plus X on unmatched rows. |

### Collection / Artist / Browse
| # | Status | Where | Notes |
|---|---|---|---|
| 46 | PASS | UI/Collection/CollectionView.swift:62 | |
| 47 | PASS | UI/Collection/CollectionView.swift:78 | Link/unlink toasts match the web. |
| 48 | PASS | UI/Collection/CollectionView.swift:111 | |
| 49 | PASS | UI/Artist/ArtistView.swift:6 | |
| 50 | PASS | UI/Artist/ArtistView.swift:99 | |
| 51 | PASS | UI/Artist/ArtistView.swift:134 | |
| 52 | PASS | UI/Sheets/TrackMenuSheet.swift:65, UI/Player/NowPlayingView.swift:88 | |

### Playlists
| # | Status | Where | Notes |
|---|---|---|---|
| 53 | PASS | UI/Playlists/PlaylistsView.swift:47 | |
| 54 | PASS | UI/Playlists/PlaylistsView.swift:24 | |
| 55 | PASS | UI/Playlists/PlaylistsView.swift:59 | |
| 56 | PASS | UI/Playlists/PlaylistsView.swift:85, UI/Playlists/SpotifyPlaylistView.swift:7 | |
| 57 | PARTIAL → PASS | UI/Playlists/SpotifyPlaylistView.swift:92, UI/AppModel.swift:209, Info.plist `CFBundleDocumentTypes` | Was: the copy promised "Share → YTP", but the app declared no document types and ignored file URLs. Now a CSV opened with YTP while a playlist waits for its Chosic export fills that playlist in. |
| 58 | PASS | UI/Playlists/PlaylistDetailView.swift:6 | Native drag reorder and swipe; inline rename; delete confirmation. |

### Queue
| # | Status | Where | Notes |
|---|---|---|---|
| 59 | PASS | UI/Queue/QueueView.swift:22 | |
| 60 | PARTIAL → PASS | UI/Queue/QueueView.swift:42 | Shuffle used to need 3 songs after the current one; the web needs 3 counting the current one. |
| 61 | PASS | UI/Queue/QueueView.swift:61 | |
| 62 | PASS | UI/Queue/QueueView.swift:64 | |
| 63 | PASS | UI/Queue/QueueView.swift:81 | Native `.onMove` (the spec's ADAPT). |
| 64 | PASS | UI/Queue/QueueView.swift:91 | |
| 65 | PARTIAL → PASS | Playback/PlayerEngine.swift:498, `Sources/YTPPlayback/Engine/PlayerStateMachine.swift:198` | Was: the queue persisted but the position didn't. Now `uid|seconds` is saved per profile every 5 s while playing, on pause and on backgrounding; at launch the first play starts there. Tested. |

### Track menu and sheets
| # | Status | Where | Notes |
|---|---|---|---|
| 66 | PASS | UI/Components/TrackRow.swift:7 | 0.5 s / 10 pt, haptic; the tap doesn't fire after the menu opens. |
| 67 | PASS | UI/Sheets/TrackMenuSheet.swift:37 | |
| 68 | PASS | UI/Sheets/TrackMenuSheet.swift:92 | |
| 69 | PARTIAL → PASS | UI/Sheets/AudioSourceSheet.swift:6 | Three fixes: tapping a result row now applies it, as on the web, instead of starting a preview radio. "Go back to the song's own video" saved the song as a pick of itself, so the sheet kept showing "picked"; it now clears the pick (`retryYouTubeMatch`). Results are labelled Song/Video. "Music folder" naming throughout. |
| 70 | PASS (was PARTIAL) | UI/Components/CoverView.swift:31 | Added the explanation ("No audio found for this song. Pick one with ⋯ → Change audio source.") as the accessibility hint. |

### Player
| # | Status | Where | Notes |
|---|---|---|---|
| 71 | PASS | UI/Player/MiniPlayer.swift:6 | Swipe gestures added (optional). |
| 72 | PASS | UI/Player/NowPlayingView.swift:6 | |
| 73 | PASS | UI/Components/PlayerParts.swift:139 | |
| 74 | PARTIAL → PASS | UI/Components/PlayerParts.swift:220, Playback/QueuePlayerBackend.swift:185, Playback/PlayerEngine.swift:301 | Was: a seek made before the item was ready (or while it was still resolving) never reported completion, so the bar stayed **frozen** at the tapped spot for the rest of the song (and crossfade never started). Fixed in the backends and the engine. |
| 75 | PASS | UI/Components/PlayerParts.swift:6 | |
| 76 | PASS | UI/Components/PlayerParts.swift:75 | |
| 77 | PASS | UI/Player/NowPlayingView.swift:88 | |
| 78 | PARTIAL → PASS | Playback/NowPlayingCenter.swift:32, Playback/RemoteCommands.swift:25 | Was: rate 0 was pushed while a song loaded and never re-pushed when it began playing, so the elapsed time on the lock screen and CarPlay stayed frozen until the next pause or seek. |
| 79 | PASS | Playback/CrossfadeBackend.swift:12 | Foreground only by design; in the background it falls back to the gapless queue player. |
| 80 | PASS | | |

### Settings
| # | Status | Where | Notes |
|---|---|---|---|
| 81 | PASS | UI/Settings/SettingsView.swift:48 | |
| 82 | PASS | UI/Settings/SettingsAccounts.swift:7, Platform/GoogleSignInView.swift:32 | |
| 83 | PASS | UI/Settings/SettingsAccounts.swift:84 | |
| 84 | PASS | UI/Settings/SettingsAccounts.swift:188 | |
| 85 | PASS | UI/Settings/SettingsDevice.swift:8 | |
| 86 | PASS | UI/Settings/SettingsAccounts.swift:235 | Callback `ytp://lastfm` is shown verbatim. |
| 87 | PARTIAL → PASS | UI/Settings/SettingsView.swift:131 | The copy repeated "download the CSV" twice; fixed. |
| 88 | PASS | UI/Settings/SettingsView.swift:139 | |
| 89 | PASS | UI/Settings/SettingsView.swift:149 | |
| 90 | PASS | UI/Settings/SettingsDevice.swift:65 | Stall copy corrected (see E12). |
| 91 | N/A | | yt-dlp management dropped (scope). |
| 92 | PASS | UI/Settings/SettingsView.swift:201 | Minimal in-memory list (optional item). No stat tiles or download. |
| 93 | PASS | UI/Settings/SettingsView.swift:179 | Commit and build date show only if `YTPCommit`/`YTPBuiltAt` are added to Info.plist. |
| 94 | PASS | | Absent by design. |

### Cross-cutting
| # | Status | Where | Notes |
|---|---|---|---|
| 95 | PASS | `Sources/YTPData/Queue/QueueManager.swift:154`, `Sources/YTPData/Playback/PlaybackReporter.swift:92`, `Sources/YTPYouTube/InnerTube/InnerTubeClient.swift:94` | Separate queue/history, no scrobble or YouTube report, anonymous visitor. |
| 96 | PASS | Search, Home, TrackMenu, Now Playing, Playlists, Settings, ImportPanel | |
| 97 | PARTIAL → PASS | Playback/PlayerEngine.swift:222 | Was: Play next and Add to queue showed no toast, and Queue all used non-web copy. Now one place has the web's copy ("Playing next" / "N tracks will play next" / "Added to queue" / "Added N tracks to queue"). |
| 98 | PASS | Platform/ImageCache.swift:7, UI/Components/CoverView.swift | |
| 99 | PASS | UI/Components/PlayerParts.swift (high-priority seek drag), UI/Player/NowPlayingView.swift (dismiss drag on the artwork area only) | Edit-mode lists: see test plan T11. |
| 100 | PASS | | Calm offline states; cached, local and library songs play offline. |

---

## 2. Extra items (beyond the checklist)

| # | Item | Before → after | Where | Notes |
|---|---|---|---|---|
| E1 | Next/jump to a song that must resolve: the **old song kept playing** until the new one was ready (the web stops at once) | Bug → PASS | Playback/PlayerEngine.swift:397 | Paused at load start unless crossfading. |
| E2 | Seek while the next song is still resolving was sent to the old item | Bug → PASS | Playback/PlayerEngine.swift:301 | The load now starts at the new spot; target ≤ 0.5 s completes at once. |
| E3 | Lock screen / CarPlay clock frozen after every load or stall | Bug → PASS | Playback/NowPlayingCenter.swift:18 | Covers item 78. |
| E4 | After a phone call or Siri, the audio session was never re-activated (`active` stayed true) | Bug → PASS | Playback/AudioSessionController.swift:37 | |
| E5 | Media services reset kept the dead AVPlayers (Apple requires new ones) | Bug → PASS | Playback/PlayerEngine.swift:578 | Both backends rebuilt; the stale-event guard now captures the emitting backend. |
| E6 | A stream could re-resolve an expired URL only once per item; a second expiry (long pause) failed the song | Bug → PASS | Playback/ChunkDownloader.swift (`rejections = 0` after a good chunk, `trustExpiry`) | Guarded against re-resolve loops when the device clock is wrong. |
| E7 | A seek completion from the previous item could unpin or confuse the new item's seek chaser | Bug → PASS | Playback/PlaybackBackend.swift:105 | Epoch per item. |
| E8 | CarPlay: the playing-marker list kept every row ever built (it grew on each reload) | Bug → PASS | CarPlay/CarPlayTemplates.swift:23 | Weak references. |
| E9 | CarPlay: the error alert checked right after starting the load, so it never fired | Bug → PASS | CarPlay/CarPlayTemplates.swift:359 | Alert on the transition to `.failed` (e.g. "No audio source is on…", three failures in a row). |
| E10 | Open/Share import files with YTP (CSV, JSON, M3U, plist, zip) | MISSING → PASS | Info.plist, UI/AppModel.swift:209 | Anything not awaited by a Spotify playlist becomes a Library import ("{name} import started"). |
| E11 | Share a YouTube link to the app from the share sheet | MISSING (optional) | | Needs a Share Extension target, which xtool's single-app build doesn't produce. Links work typed, pasted or via `ytp://`. |
| E12 | Switch quality mid-song on a stall (web `switchQuality`) | N/A | UI/Settings/SettingsDevice.swift | The spec marks it optional; the web on iPhone (no Opus) also only lowers the next song. The Settings copy now says that. |
| E13 | Toasts after enqueueing | → PASS | | See 97. |
| E14 | "Couldn't load “X”: …" on a failed load | PASS | `Sources/YTPPlayback/Engine/PlayerStateMachine.swift` | The engine spec's recovery ladder plus "Couldn't play “X”, skipping" (same as the web's error path). |
| E15 | Desktop-only: volume slider, keyboard shortcuts, hover seek, sidebar | N/A | | iPhone scope. |
| E16 | "Playing on another device" / player claim | N/A | | No cross-device sync (scope). |
| E17 | Native extras: lock-screen like/repeat/shuffle, mini-player swipes, pull-to-refresh, swipe actions | PASS | Playback/RemoteCommands.swift, CarPlay/CarPlayNowPlaying.swift | |
| E18 | Audio source "plays from" sentence (web asks the server, `GET /tracks/:id/source`) | PASS | UI/Sheets/AudioSourceSheet.swift:57 | Walks the enabled libraries in order with `findItem` (honours never/picked), then cache, then YouTube. |
| E19 | Library entries that have a track but status `unmatched`/`error` | PASS (minor) | UI/Library/LibraryView.swift:159 | Shown as unmatched rows (the web shows a TrackRow). Harmless. |
| E20 | Cold CarPlay start with the phone app never opened | PASS | App/AppDelegate.swift:12, CarPlay/CarPlaySceneDelegate.swift:15 | See §3. |

---

## 3. CarPlay verification

- **Scene delegate name:** Info.plist `UISceneDelegateClassName = YTP.CarPlaySceneDelegate`. The module is `YTP` (Package target `YTP`) and the class is `CarPlaySceneDelegate: UIResponder` (Objective-C visible), so the lookup resolves. `AppDelegate.application(_:configurationForConnecting:)` also sets `delegateClass` as a second path.
- **Templates from real data:** Home = `data.music.home` shelves plus the music-folder shelf. Library = `data.library.liked` with Play all and Shuffle. Playlists = local + linked + Spotify, each pushing a track list. Queue = `player.queue` (Now playing / Up next / Autoplay). It refreshes on `.queue`, `.liked`, `.playlists*`, `.prefs`, `.profile` and `.folder`, and the playing marker is polled every second.
- **Now Playing:** `CPNowPlayingTemplate.shared` with shuffle-upcoming, repeat, heart and Start radio, and Up Next opens the queue. Transport comes from `MPRemoteCommandCenter` and metadata from `MPNowPlayingInfoCenter` (shared with the lock screen; elapsed-time fix E3).
- **Independent of the phone UI:** `didFinishLaunching` runs on every launch, CarPlay-initiated ones too, and calls `AppEnvironment.shared.start()`. That builds the data stack, restores the queue paused, installs remote commands, configures the audio session and attaches `AppModel`. The CarPlay delegate calls the same idempotent `start()`. Playback started from a CarPlay row activates the session (`PlayerEngine.play(tracks:)`). Keychain items use `AfterFirstUnlock`, so a locked phone that has been unlocked once since boot works.
- **Signing caveat:** the `com.apple.developer.carplay-audio` entitlement must survive KravaSign's re-signing. If YTP doesn't appear on the head unit, the cause is the signing profile, not the code.

---

## 4. Fixes made in this audit

1. `Sources/YTPPlayback/Engine/PlayerStateMachine.swift`: new `restorePosition(_:uid:)`. Tests in `Tests/YTPPlaybackTests/StateMachineTests.swift` (`restoredPositionIsWhereTheFirstPlayStarts`, `restoredPositionNeverMovesALoadedItem`).
2. `Playback/PlayerEngine.swift`:
   - resume position, saved and restored;
   - the old song pauses when a non-crossfade load starts resolving;
   - a seek made during resolve becomes the load's start (and completes the pin);
   - backends are rebuilt on a media-services reset;
   - the enqueue toasts use the web's copy.
3. `Playback/QueuePlayerBackend.swift`, `Playback/CrossfadeBackend.swift`: a deferred (not-ready) seek reports `seekCompleted`.
4. `Playback/PlaybackBackend.swift`: `SeekChaser` epoch, so stale completions are ignored.
5. `Playback/AudioSessionController.swift`: re-activates the session after an interruption.
6. `Playback/NowPlayingCenter.swift`: pushes when playback starts or stops rolling (rate 0 ↔ 1).
7. `Playback/ChunkDownloader.swift`: rejections reset after a good chunk; expiry isn't trusted when a fresh URL already looks expired.
8. `CarPlay/CarPlayTemplates.swift`: weak track-row refs; failure alert on the transition to `.failed`.
9. `UI/Sheets/AudioSourceSheet.swift`: row tap applies the choice; Song/Video labels; own-video reset through `retryYouTubeMatch`; "Music folder" naming; the picked sentence includes the artist. Also adds a `LibrarySourceId.name` extension.
10. `UI/Library/MatchSheet.swift`: "Music folder" naming in the explanation, the empty text and the toasts.
11. `UI/Search/SearchView.swift`: the "From the link" top-result card, the link error copy, and the empty state now accounts for videos.
12. `UI/Components/Cards.swift`: Play all and quick-picks count any item with a track.
13. `UI/Library/LibraryView.swift`, `UI/Artist/ArtistView.swift`, `UI/Search/SearchView.swift`, `UI/Components/Cards.swift`: duplicate non-web queue toasts removed. The Library provider filter gains "Last.fm two-way sync".
14. `UI/Queue/QueueView.swift`: the Shuffle threshold matches the web.
15. `UI/Settings/SettingsView.swift`: the Spotify copy is fixed. `UI/Settings/SettingsDevice.swift`: the stall copy now says what iOS does.
16. `UI/Components/CoverView.swift`: missing-audio explanation.
17. `UI/AppModel.swift`, `UI/Playlists/SpotifyPlaylistView.swift`, `Info.plist`: Open in / Share → YTP for exports (`CFBundleDocumentTypes`, `LSSupportsOpeningDocumentsInPlace = false`).

## 5. Remaining gaps

- **E11 Share Extension for YouTube links:** optional in the spec. xtool builds a single app target, so there is no extension.
- **12 iPad / landscape** and **91 yt-dlp:** out of scope.
- **E12 mid-song quality switch:** optional. The next song gets the lower budget.
- **92 request log:** minimal (no stats tiles, breakdowns or "Download log"). Optional diagnostics.
- **93 version line:** add `YTPCommit` / `YTPBuiltAt` to Info.plist at build time if you want the commit shown.
- AVFoundation, CarPlay and background behaviour can't run on Linux. Everything in §6 needs a device.

---

## 6. On-device test plan (highest risk first)

| # | Test | Expect |
|---|---|---|
| T1 | **CarPlay cold start:** force-quit YTP and lock the phone, connect to the car, open YTP on the head unit, browse Home / Library / Playlists, tap a song | Lists fill; Now Playing opens; audio plays without unlocking the phone; shuffle, repeat, heart, radio and Up Next work; the elapsed time moves. If YTP is missing from CarPlay, check the entitlement in the signed IPA. |
| T2 | **Background gapless:** queue 5+ YouTube songs, lock the phone | Advances with no gap or stall; lock-screen elapsed time runs from the first second of each song. |
| T3 | **Seek while loading:** tap Next, then tap the seek bar at 1:30 before audio starts; also scrub fast mid-song | The bar stays at 1:30, playback starts there, then it follows normally (no frozen bar, no jump back). |
| T4 | **Next stops the old song:** Next to a song that isn't preloaded (just after the previous one started) | The old song stops at once; the new one starts after loading. |
| T5 | **Interruptions:** take a phone call, then Siri, then a second call; unplug headphones / disconnect Bluetooth | Pauses and resumes each time (also the second); unplugging pauses. |
| T6 | **Resume after kill:** play to 1:30 and pause; kill and relaunch. Repeat while playing in the background | The mini player shows the song at 1:30; Play starts at 1:30. |
| T7 | **Long pause:** pause a YouTube song for more than 6 h (overnight), then play; then seek far ahead | Continues at the same spot (URL re-resolved); later seeks work. |
| T8 | **Crossfade 6 s:** foreground, then background | It fades in the foreground; the background stays gapless; no double audio after a call interruption. |
| T9 | **Audio source sheet:** on the playing song pick another YouTube video, then "Go back to the song's own video"; pick a Plex copy; "Never use Plex" | Each switches now with a toast; after the go-back, the sheet shows the song's own video as current (not "picked"). |
| T10 | **Share → YTP:** Spotify playlist with ≥100 songs → Sync now → Chosic → download the CSV → Share → YTP Music. Also share a CSV with no playlist waiting | The playlist fills ("Loaded all N songs from the export"); otherwise a Library import starts. |
| T11 | **Edit-mode lists:** Queue and a local playlist: tap rows, drag handles, swipe to remove, long-press menu | A tap plays or jumps; drag reorders; swipe removes; the long press opens the menu. |
| T12 | **Sign-ins:** Google (WKWebView), Plex PIN, Jellyfin, Last.fm (`ytp://lastfm`) | Toasts with the account name; status dots go green; the Token Expired pill opens sign-in. |
| T13 | **Music folder / offline:** pick an iCloud Drive folder, rescan, play a local song; airplane mode with cached songs | Local and cached songs play offline; Home and Search show calm offline text. |
| T14 | **Enqueue toasts:** Play next / Add to queue from the ⋯ menu and Queue all | "Playing next", "Added to queue", "Added N tracks to queue". |
| T15 | **Fresh start:** toggle on, play, check History and Last.fm | Separate queue and history, no scrobbles, Home remounts. |

---

## 7. Round 2 (2026-12-01)

New: embedded yt-dlp (resolver ladder: yt-dlp first, InnerTube fallback), `Mp4HeaderFix` length fix, YouTube governor (pacing, cache, dedupe, backoff), Home continuation at the bottom only, server sync (library, likes, playlists, history, settings, credentials, audio cache), reachability auto-detect, `ytp.sqlite3` importer. Linux verified: unit tests, real-server e2e, live YouTube tests, packed yt-dlp check. Needs a device:

| # | Test | Expect |
|---|------|--------|
| R1 | **Length:** play a 4 min song and a 1 h mix, seek to the middle and near the end | Duration is correct (no 2x), no silent second half, seeking works. |
| R2 | **yt-dlp on device:** play a song with a fresh install, airplane mode off; check Settings / diagnostics for the client used | Plays via embedded yt-dlp; if it fails, the InnerTube fallback plays. |
| R3 | **Home scroll:** scroll to the bottom of Home several times | More shelves load only at the bottom; none when idle. |
| R4 | **No rate limit:** 20 min of normal browsing and playing | No bot-check or 429 notice; if one appears the app rests, then recovers. |
| R5 | **Server connect:** enter the URL (and token), toggle Wi-Fi/mobile, leave and resume | Auto-detects the server, syncs, and works standalone when it is unreachable. iOS asks for Local Network access once. |
| R6 | **Import:** pick the server's `ytp.sqlite3` (and `-wal`) | Library, likes, playlists, history imported with no duplicates; a second import and syncs add nothing. |
| R7 | **Two-way sync:** like/edit a playlist on the phone and on the web app | Both show the change within a sync; history does not re-scrobble. |
| R8 | **Credentials:** sync on a fresh install | Plex and Last.fm sign in without prompts (kept in the Keychain). |
| R9 | **Audio cache sync:** on Wi-Fi with a cap set | Server songs download for offline play; phone-only songs upload; nothing on cellular. |
| R10 | **Background sync:** leave the app in the background for hours | `com.ytp.sync` runs; the library is up to date on opening. |
