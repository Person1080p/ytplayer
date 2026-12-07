# YTP Music iOS: playback, streaming, caching and client data layer

Scope: everything between "the user taps a track" and "audio comes out", plus the client-side
data layer (`api.ts` replacement). Standalone iOS app, no `ytp-server`. Source of truth for
behaviour is the web client (`web/src/lib/*.ts`) and the Rust server (`server/src/**`); line
references below are to the repo at commit `d8530fd`.

Conventions: "web" = the React PWA, "server" = the Rust server, "device" = the iOS app.
Times are seconds unless suffixed `ms`. Unix timestamps are `Int` seconds.

Contents
1. Player engine
2. Quality selection
3. Stream resolution (server behaviour, then the on-device design) and the audio cache
4. Local folder playback
5. Matching and library logic
6. `api.ts` client and its on-device replacement
7. Data models (Swift)
8. Test plan

Verification status legend used below: **[code]** = read in the repo; **[external]** = my
knowledge of YouTube/Apple behaviour that is NOT in the repo and must be verified against live
traffic or current yt-dlp / Apple docs before relying on it (client versions drift monthly).

---

## 1. Player engine

### 1.1 Architecture in the web app (what is being ported)

- Queue state is owned by the server (`services/queue.rs`) and shared by all devices over SSE.
  `player.ts` owns the audio elements on one device, *follows* `queue.items[queue.index]`, and
  reports listening progress. On the device the queue is local (see 1.9); the SSE/claim machinery
  disappears.
- Two `<audio>` elements (`els[0]`, `els[1]`), `audio` = active, `spareEl()` = the other. `dual =
  crossfadeSupported` (true when `el.volume` is settable, i.e. everywhere except iOS). On iOS
  web a single element is used, with only a server-side warm-up of the next stream
  (`scheduleWarmNext`). The native app can do better than either: **AVQueuePlayer with the next
  item pre-inserted** (see 1.4).
- Global flags worth mirroring: `loadToken` (monotonic counter; every async continuation checks
  `token === loadToken` before touching the player), `pending` (a new track is on its way; events
  from the element, which still holds the previous track, are ignored), `loadedUid`
  (queue-item uid whose audio is in the player), `activeVideoId`, `recoveries` (0..2),
  `failedInARow` (cap 3), `quietUntil` (4 s grace after load/seek).

### 1.2 State machine

The web store exposes: `playing`, `buffering`, `position`, `duration`, `source`
(`AudioSource | null`), `buffered: [start,end][]`, `streamKbps`, `qualityBudget`, `netKbps`,
`volume`. Derive the Swift state machine from them:

```
                          setSrc(track, autoplay)
            ┌────────────────────────────────────────────────┐
            ▼                                                │
 idle ──(queue gets item)──► loading ──(item ready)──► paused ◄─┐
  ▲   (no current item)        │ intent: playing|paused   │ ▲   │ pause()/other-device/
  │                            │ buffering=true           │ │   │ end of queue
  │                            ▼                          ▼ │   │
  │                         failed ◄────(error)──── playing ┘───┘
  │                     (recovery 0,1,2 → skip)       │  ▲
  │                                                    ▼  │ (canplay / playing)
  └────────────(queue cleared)─────────────────────── stalled (buffering=true)
                                  playing ──(ended)──► advancing → loading(next) | paused (end of queue)
```

State definitions (Swift enum + associated data):

| State | Web equivalent | Notes |
|---|---|---|
| `idle` | `queue.items[index]` undefined, `loadedUid == null` | `follow()` with no item: pause, drop src, `report("end")`, `set({playing:false, position:0, duration:0, source:null, buffered:[], streamKbps:null})` |
| `loading(intent)` | `pending = true`, `buffering = true`, `playing = intent` | `setSrc()` sets `playing` to what it *will* do so the button shows play/pause with a loading ring. Metadata shown at once (`updateMediaSession` is called in `setSrc`). `position=0`, `duration = track.duration ?? 0`. |
| `paused` | element paused, `playing=false` | Also the state after `initPlayer`: the saved current track is loaded paused, never autoplayed. |
| `playing` | `playing` event: `playing=true, buffering=false`, `claimPlayer()`, `report("start")` if `lastReportAt==0` | |
| `stalled` | `waiting` event or watchdog → `buffering=true` | `canplay` clears it |
| `failed(step)` | element `error` event with `wantsPlay` | see 1.6 |
| `advancing` | `ended` event | `failedInARow=0; report("end"); sessionTrack=null; next(auto=true)` |

Event handling rules (all from `player.ts`):

- Only the **active** element's events drive UI/queue, and only when `!pending` and the element
  is not the silent unlock clip. Native equivalent: ignore KVO/notifications whose
  `AVPlayerItem` is not the current one (compare item identity to `loadToken`-tagged item).
- `playing` → `playing=true, buffering=false`; `pause` → `playing=false`; `waiting` →
  `buffering=true`; `canplay` → `buffering=false`; `durationchange` → `duration = el.duration`
  when finite; `timeupdate` → `position = shownTime()`, `failedInARow=0` once `currentTime >= 30`,
  progress report every 15 s (`Date.now() - lastReportAt > 15000`), `maybePreload()`,
  `checkCrossfade()`, update Media Session position state.
- `play()` when the player holds no audio for the current uid (`it.uid !== loadedUid`, silent
  clip, no src, or `audio.error`): `loadedUid = it.uid; beginSession(track); setSrc(track, true)`.
  Else `audio.play()`. Both reset `failedInARow = 0`.
- `pause()`: `endFade()` then pause **every** element (not only the active one).
- `toggle()`: `audio.paused ? play() : pause()`.

### 1.3 Track transitions: `prime`, `follow`, `setSrc`

- `prime(track, fadeSeconds, auto)` is called synchronously in the user gesture (iOS needs the
  gesture to start audio): `if (!auto) failedInARow = 0; pendingVideoId = track.videoId;
  beginSession(track); setSrc(track, true, fade)`. Then the queue mutation is sent to the server;
  when its answer arrives `follow()` sees `pendingVideoId` equals the new item and does nothing
  (audio is already loading). On the device there is no round trip, so `prime` collapses into
  "mutate local queue, then `load(current, autoplay: true)`".
- `follow(queue)`: if the current item's uid differs from `loadedUid` (queue edited from
  elsewhere), `wasPlaying = !audio.paused`, `beginSession`, `setSrc(track, wasPlaying)`. A
  **profile switch** (`q.profile` changed) pauses first and loads paused (do not jump into the
  other profile's track). Profile = `main | fresh` listener profile (see data layer, `ProfileInfo`).
- `setSrc(track, autoplay, fade)`: `recoveries = 0; cancelSwap(); token = ++loadToken; pending =
  true; set(...loading state...); updateMediaSession(track); scheduleWarmNext(); quiet();` then
  decide local vs server source (`needsDecision` → `prepareLocal(track)`), then `loadSrc`.
- `beginSession(track)`: if a session is open, `report("end")` first; new random
  `sessionId` (16 chars base36), `lastReportAt = 0`. A session = one play of one track (used for
  Last.fm/YouTube history and the 'listened' accumulator, see 1.7).

### 1.4 Dual-element preloading / gapless strategy and the native equivalent

Web behaviour **[code]** (`maybePreload`, `currentLoaded`, `setSrcDual`, `activate`):

1. Triggered from `progress`, `timeupdate`, and every queue change (the "next" item may have
   changed), and after a fade ends.
2. Preconditions: `dual`, not fading, no quality swap running, the playing element holds the
   current queue item (`cur.uid === loadedUid && cur.track.videoId === activeVideoId`), not the
   silent clip, and a next item exists.
3. `currentLoaded()` gate: tailnet → true; otherwise duration finite and either
   `buffered.end(last) >= duration - 1` (fully downloaded) **or** `duration - currentTime < 30 +
   crossfade` (browser stopped buffering ahead; start preloading anyway when under 30 s remain).
   So the next song's *request* is only issued after the current song has fully loaded, so it
   never competes for bandwidth.
4. If the next song is eligible for the local music folder it is decided first (`prepareLocal`).
5. Safari: the URL depends on the source (HLS vs plain), so the source is asked first
   (`sourceFirst`) and preload re-run once known.
6. Spare is loaded: `el.src = key; el.load(); entry.ready = true`; `spare = {el, videoId, key,
   ready, source}`. `key` = the URL, which embeds the quality budget. If already preloaded, redo
   only if the budget changed (`spare.key !== key`) **and** it is `ready` **and** not already fully
   loaded.
7. On track change `setSrcDual` uses the spare if `spare.videoId === track.videoId && spare.ready
   && !el.error && (local || spare.key === playUrl(track))`: `activate(el, ...)` makes it the
   active element: `old.pause(); resetEl(old)` (remove src + `load()` to free it), set
   `volume`, `play()`. Result: no request to wait for, near-gapless.
8. `activate()` also resets `lastReportAt = 0`, calls `quiet()`, publishes `streamKbps`/buffered,
   and resumes: `autoplay ? el.play() : set({playing:false,buffering:false})`.
9. `scheduleWarmNext` (single-element mode only): 8 s after a load (3 s on tailnet) resolve the
   next song's stream on the server by `GET /stream/:id` with `Range: bytes=0-1` and cancel the
   body, so yt-dlp runs early. Native equivalent: resolve the next track's URL (InnerTube call)
   8 s after the current one starts; see below.

**Native design (required):**

- Use `AVQueuePlayer`. Keep **at most 2** items in the queue: current + next (`player.insert(next,
  after: current)`). When the current item ends AVQueuePlayer advances with no gap and **keeps
  advancing in the background** (this is what the web could not do on iOS).
- Trigger "prepare next" when either (a) the current track's audio is fully on disk/in cache
  (download complete), or (b) `duration - currentTime < 60` (+ crossfade, `preloadWindow`), whichever is first,
  or (c) at once when up next changes under the playing song (radio, play next). "Prepare" is the whole source
  walk (Plex/Jellyfin lookup + stream URL, folder file opened and copied into the app's storage, YouTube resolve)
  and the `AVPlayerItem` inserted after the current item, so the queue player advances natively at the boundary.
  Also re-run when the queue's next item changes (remove the stale queue item, insert the new
  one) and when the quality budget changed and the pre-inserted item isn't fully cached yet.
- Device boundary rules (2026-12, background YouTube → Plex / Plex → folder stops): a prepared item that fails
  while it waits is reported (`preloadFailed`) and prepared again from the next source at once; a Plex/Jellyfin or
  folder copy that fails, or a library item that is silent 12 s after it was due, falls back to the next source
  for that song (`skipSources` / `skipLocal`), never "skip the song"; failures of the item the queue player just
  advanced to count even before the queue hop arrives; a background task is held from 15 s before the end until
  the next song is audibly playing. Folder files outside the app are probed by opening them (data protection,
  iCloud placeholders) and staged into Caches/folder-staging when prepared. Every step goes to the playback
  diagnostics ring buffer (Settings → Advanced → Playback diagnostics, Share log).
- Resolve the next track's stream URL at `T+8 s` after the current track starts (warm), cache the
  `ResolvedAudio` (URL, headers, expiry, kbps), and create the `AVURLAsset` only at the preload
  trigger.
- Always `item.preferredForwardBufferDuration = 0` (system default) for the current item; for the
  pre-inserted item rely on `AVPlayerItem` preroll. Set `player.automaticallyWaitsToMinimizeStalling
  = true`.
- Crossfade (optional, parity with non-iOS web, 0..12 s): AVQueuePlayer cannot crossfade; use two
  `AVPlayer`s and the exact web algorithm: start the next track when `remaining <= crossfade &&
  remaining > 0.2` and `duration >= crossfade*2 + 5` and a next item exists; fade clock starts once
  the new player has `currentTime > 0` and is playing; every 50 ms `new.volume = vol *
  sin(t*pi/2)`, `old.volume = vol * cos(t*pi/2)` (equal power), end at `t>=1` or old ended: pause old,
  reset volumes, drop old item. When crossfade is on, the AVQueuePlayer path is bypassed. Default 0.
- Guard (web `el.addEventListener("play")`): "only the active element (or one fading out) may
  play". iOS resumed a preloaded spare by itself after an audio interruption. With two AVPlayers
  keep that guard (observe `timeControlStatus`, pause any player that is not current/fading).
  With a single AVQueuePlayer it is unnecessary.

### 1.5 Seeking

Web `seek(t)`:
```
if !isFinite(t) return
endFade(); quiet()
to = clamp(t, 0, isFinite(duration) ? duration - 0.5 : t)
audio.currentTime = to
seekTarget = {el: audio, t: to}
set({position: to})
```
`shownTime()`: while `audio.seeking` and `seekTarget.el === audio`, the UI position is `seekTarget.t`
(Safari reports the old position until the new spot has loaded, and the bar jumping back looked like
the tap had not worked; commit `9b385f7`). After seeking finishes `seekTarget = null`.
`previous()`: if `currentTime > 4` **or** `index === 0` → `seek(0)`; else go to previous item.
Media Session `seekbackward`/`seekforward` use `seekOffset ?? 10`. Seeks mid-quality-switch:
`endFade()` first.

Native: `player.seek(to: CMTime(seconds: to), toleranceBefore: .zero, toleranceAfter: .zero)`; keep a
`seekTarget` and show it in the scrubber/Now Playing until the completion handler fires (the
`elapsedPlaybackTime` you push to `MPNowPlayingInfoCenter` must also be `to`, not the old time).
Clamp to `duration - 0.5`. Rapid scrubbing: coalesce (use "chase time" pattern), cancel pending seek.
A seek into a not-yet-downloaded region makes AVFoundation issue a new `AVAssetResourceLoadingRequest`
for a byte range (see 3.3); `quiet()` (4 s grace) before stall detection applies.

### 1.6 Error recovery, retries, stall handling

**Watchdog (web)**: 500 ms poll. Reset when paused/ended/no src/silent/tailnet. Track
`watchTime = currentTime` and `watchSince`. If `now < quietUntil` skip. `started = currentTime >= 1`.
If not started, only count from the moment audio began arriving (`meter.start`), i.e. waiting for
the server's own lookup is not a stall. Stall if `now - since > (started ? 2000 : 5000)` ms; count
each stall once (`watchSince = now`). Native: use `AVPlayerItemPlaybackStalled`,
`playbackBufferEmpty`, `timeControlStatus == .waitingToPlayAtSpecifiedRate` with
`reasonForWaitingToPlay == .toMinimizeStalls`; apply the same 4 s `quiet` window after
load/seek and the same 2 s / 5 s thresholds on a timer, because system stall notifications are
too eager during startup.

**onStall**: `lower = reportStall(streamKbps)` (see 2.5). Without Opus on YouTube the web does
nothing else (the single AAC file is the only one that plays right). Otherwise, if `lower` and
`>20 s` since last quality reload, `switchQuality()` and toast "Slow connection to the server:
switching to lower quality". On the device, "server" is the CDN/Plex/Jellyfin; the toast wording
should say "Slow connection".

**switchQuality (web)**: move the playing song to the new (lower) budget without losing the place.
Dual: load the new URL in the spare element, align it to `old.currentTime` (within 2 s; at most 3
seek attempts and only if `seekable` covers the target; 30 s timeout → `failSwap`), then
`activate(el, videoId, !old.paused)` at the same position, **keeping `lastReportAt`** so no second
"start" report is sent. Streams that cannot seek (Plex/Jellyfin transcode, yt-dlp pipe) are
dropped (`swapFailedFor = loadToken`, not retried for that song). Single element: only if
`currentTime <= 10` (reload at position); otherwise the *next* song gets the new budget.
Native: for YouTube, swap to the lower-bitrate itag (see 2.2) via `replaceCurrentItem` + seek to
the old position, only if the new asset reports seekable; same 20 s cooldown, same `currentTime`
rules. Optional; default behaviour may simply be "next song gets the new budget".

**Element `error` handler (web, in order)** — only acts when the song was playing or about to
(`wantsPlay = !paused || store.playing`). A paused device whose copy failed in the background must
stay quiet and not skip the shared queue:
1. Music-folder file failed (`localUrl == audio.src`): `skipLocal(videoId)` (remember "server plays
   it"), `setSrc(track, true)` (now resolves via the other sources).
2. HLS playlist failed (`src` contains `/hls`): `hlsFailed.add(videoId)`, switch same element to the
   plain stream, resume at the same `currentTime` (set on `loadedmetadata`), `play()`.
   Native: n/a unless the local-HLS fallback in 3.3 is used; same idea (fall back to the other
   delivery strategy at the same position).
3. `recoveries < 2`:
   - tailnet: reload via yt-dlp pipe (n/a on device).
   - direct: `detectConnection(true)`; if now on tailnet, `setSrc` again (n/a on device).
     Otherwise `step 0`: same stream URL again, **from the same spot** (an expired YouTube link or
     dropped connection resumes; the server re-resolves). `step 1`: `via=pipe` (yt-dlp stdout, can't
     seek, song restarts). `recoveries++` each time.
   - **Native mapping**: step 0 = re-resolve the YouTube URL (invalidate the `ResolvedAudio` cache
     entry) and reload at the same position (`replaceCurrentItem`, seek). Step 1 = re-resolve with a
     **different InnerTube client** and/or different itag (3.2.5) and restart from the beginning if
     the new asset cannot seek. Both steps `quiet()`.
4. After 2 recoveries: `failedInARow += 1`; if `>= MAX_FAILED_IN_A_ROW (3)`: `failedInARow = 0`,
   pause, `playing=false, buffering=false`, toast "Several songs in a row couldn't play, so
   playback stopped. YouTube may be blocking the server for a while." (device wording: "...YouTube
   may be limiting requests from this device for a while."). Reason: songs failing back-to-back
   means the link to YouTube is blocked or rate-limited, and skipping the whole queue keeps the block
   going. Otherwise toast `Couldn't play "<title>", skipping` and `next(auto: true)`.
5. `failedInARow` resets: on `ended`, on `currentTime >= 30`, on any non-auto `prime`, on `play()`.

**Source-resolve failures** (server `Song::nothing_plays`, see 3.1): "Not found in A, B or C" (marks
the song **missing**; UI greys it, `missing` set from `/missing` and SSE `missing` events); "No audio
source is on. Turn one on in Settings → Audio sources." (does not mark missing); a library that has
the song but can't play it: "Plex can't play this song right now" / "This song is only in Plex, which
can't play it right now". YouTube-specific: video gone (`video_gone`) → mark missing, message "This
video isn't available on YouTube any more. Pick another with ⋯ → Change audio source."; rate
limited (`rate_limited`) → "YouTube is limiting this server right now; try again in a while" and
**no pipe fallback**. Error-string classifiers (port them, they match yt-dlp's text; on device match
the InnerTube `playabilityStatus` instead, see 3.2.4):
`video_gone`: contains any of "video unavailable", "private video", "this video is not available",
"has been removed", "account associated with this video has been terminated", "copyright claim",
"not available in your country" (list continues in `services/missing.rs:78-98`) **unless**
rate-limited; `rate_limited`: contains "try again later", "429", "too many requests", "rate-limit",
"rate limit", "sign in to confirm".

**No state needs a relaunch (iOS, device report on 1.0.53).** A user play (in-app, lock screen, headphones'
togglePlayPause, CarPlay) on a player that is wedged, halted, failed, empty, or shows the play intent without the
position moving for 8 s rebuilds the pipeline from scratch (fresh `AVQueuePlayer`, nothing prepared reused, a new
item through the source walk) for the current queue item at the last known spot (`LoadRequest.rebuild`); toggle on
such a player plays instead of pausing. Watchdog: play intent on, no position progress and nothing genuinely under
way (a load within its 30 s timeout, a network wait, a remote stall within its 20 s reload, halt nudges) for 15 s
(6 s after a play handed to a loaded player) → the same rebuild; a stuck queue hop is advanced again once first; after
2 silent rebuilds the song is skipped. A dead `AVPlayer` (`status == .failed`) is reported as an item failure and
replaced on the reload. A `.cancelled` that wasn't a newer load replacing this one is a failure (resolver legs, the
engine's load), never swallowed; a Plex/Jellyfin leg that doesn't answer in 12 s moves the walk on. Every transition
goes to the in-app request log (kind `player`).

### 1.7 Reporting (history, scrobble) — port as local services

`report(event: start|progress|end)`: body `{sessionId, track, event, position, duration?, source}`.
Sent on `playing` (start, only if `lastReportAt == 0`), every 15 s while playing, and on `end`
(from `beginSession`, `ended`, `follow` to no item). Server-side rule to replicate locally
(`services/playback.rs`): `listened += delta` only when `0 < delta < 20` (so seeks don't count); play
is "recorded" when `listened >= min(duration/2, 240)` and `duration >= 30`. On record: insert history
row `(video_id, played_at=started_at, source, scrobbled, yt_reported, profile)`; Last.fm scrobble if
connected, `prefs.scrobble` on, profile `main`; YouTube history ping if signed in, `prefs.reportYoutube`
on, not a library/deferred id, YouTube source on, profile `main`. Last.fm *now playing* on `start`
(main profile). The `fresh` profile only writes local history (drives its own recommendations) and
never touches Last.fm/YouTube history. Sessions older than 6 h are dropped.

### 1.8 What happens at track end

1. `ended` → `failedInARow = 0; report("end"); sessionTrack = null; next(true)`.
2. `next(auto, fadeSeconds)`: if there is no `items[index+1]`: if `!auto` toast "End of queue"; then
   `audio.pause()` and **stop** (queue index unchanged, position at the end). Otherwise
   `prime(next.track, fade, auto)` and `queue.setIndex(index+1)`.
3. Autoplay top-up keeps the tail non-empty: see 1.9. There is **no repeat** in the web app.
   Native adds repeat (below) because CarPlay/lock screen expose it.

**Native repeat (new, not in web):** `RepeatMode { off, all, one }`. `ended` + `one` → seek 0 and
play (also new session, new `sessionId`, counts as a new play); `ended` + `all` at last item →
`index = 0` and load; `off` = web behaviour. Explicit `next` button with `one` goes to the next track
(like every player). Expose through `MPRemoteCommandCenter.changeRepeatModeCommand`. Persist with the
queue. With AVQueuePlayer repeat-all means re-seeding the queue array, not `actionAtItemEnd`.

### 1.9 Queue model, shuffle, autoplay / radio top-up

Port `services/queue.rs` verbatim into a Swift `QueueStore` (persist as JSON in the SQLite
`settings` table keyed per profile: `queue:main`, `queue:fresh`; bump `version` on every save).

- `QueueItem { uid: String(12 hex chars from UUID), track, auto: Bool }`; `Queue { items, index,
  autoplay (default true), version, profile }`.
- `remaining() = max(0, items.count - (index+1))`.
- `add(tracks, at)`: empty list → no-op; empty queue → `items = new; index = 0` (ignores `at`);
  `.next`: insert at `min(index+1, count)`; `.now`: insert at `min(index+1,count)` **and** set `index`
  to that position (starts playing the first added); `.end`: insert before the auto-generated tail
  (walk back from the end while `items[pos-1].auto && pos > index+1`). `InsertAt` default `.end`.
- `replace(tracks, index)`: all items non-auto, `index = min(index, count-1)` (0 if empty).
- `append_auto(tracks)`: drop any whose `videoId` is already in the queue, append as `auto: true`.
- `move(from,to)`: ignore out-of-range or equal; remove then insert; keep the playing track playing:
  if `index == from` → `index = to`; else if `from < index && to >= index` → `index -= 1`; else if
  `from > index && to <= index` → `index += 1`.
- `remove(uid)`: no-op if not found; if `pos < index` → `index -= 1`; if `index >= count` → `index =
  max(0, count-1)`. (Removing the *current* item leaves `index` pointing at what was next; the
  player `follow()`s to it.)
- `clear_upcoming()`: truncate to `index+1`. `clear()`: empty, `index = 0`.
- `shuffle_upcoming()`: Fisher-Yates over `items[index+1...]` only; current and history untouched.
  It is an action, not a persistent mode, in the web. Native: keep this as the "Shuffle" button
  (and CarPlay shuffle). Optional extension: a persistent shuffle toggle that remembers the original
  order of the tail; not parity.
- `setIndex(i)`: error "index out of range" if `i >= count`.
- Queue add also upserts the tracks into the local `tracks` table (`upsert_tracks`).
- **Autoplay** (`autoplay` flag, default true): `autoplay(false)` also removes **pending auto
  items after the current one**: keep items where `i < index+1 || !auto`.
- **Autofill** (`maybe_autofill`, after every mutation): if `autoplay && items non-empty &&
  remaining < 3 (AUTOFILL_WHEN_REMAINING)`: seed = **last item's track**; `exclude` = every videoId
  in the queue + `recent_video_ids(30)` from history; `recs = recommend.for_track(seed, 15, exclude)`;
  if empty or error, stop silently; re-check the condition (`autoplay && remaining < 3`) under the
  lock (queue may have changed); `append_auto(recs)`; save; publish. Runs in the background; never
  blocks playback.
- **Radio** (`playRadio(track)` → `POST /queue/radio`): `exclude = recent_video_ids(20)`; `tracks =
  [track] + for_track(track, 30, exclude)`; `replace(tracks, 0)`; `autoplay = true`. **iOS:** when the seed is
  the current song, the current queue item (same uid) and what came before stay and only up next is replaced
  (`Queue.replaceUpcoming`), so the song keeps playing untouched; an empty or failed fetch changes nothing (toast
  "Couldn't start the radio right now"). The player isn't touched while the radio is fetched.
- `recommend.for_track(seed, limit, exclude)` (YouTube on): `youtube_seed` (the seed's own video;
  for a library-only song, search YT Music for `"<primaryArtist> <title>"` limit 5 and accept the best
  `matching.score >= 0.6`; for deferred ids the matched video), then run **in parallel**: YT Music
  *watch playlist* (radio) for that video with `limit + 10`, and Last.fm similar tracks (n = `limit/3 +
  2`, each resolved to a YouTube song with `resolver.resolve`, concurrency 4). **Interleave 2 radio : 1
  Last.fm** (turn counter: `turn % 3 == 2` → take Last.fm else radio, falling back to the other when
  empty), skipping any `videoId` in `exclude` or already taken, and any `name_key` already taken
  (`name_key = primaryArtist(artist) + "|" + normalize(title)`; the seed's name_key is seeded in the
  set). Stop at `limit`. Upsert results to `tracks`. With YouTube off use `library_for_track`:
  Last.fm similar that exist in libraries, then the same artist's songs (shuffled; at most
  `ceil(limit/2)` more than found so far), then random library songs; never asks YouTube.
- On the device: radio = InnerTube `next` endpoint (see the browse spec; `watch_playlist`), Last.fm
  `track.getSimilar` with the user's key from Keychain.

### 1.10 Media Session → Now Playing / Remote Commands

Web (`updateMediaSession`, called from `setSrc`, i.e. as soon as a track is *selected*, before audio
is ready): `title`, `artist`, `album` (`""` if none), `artwork: [{src: track.thumbnail, sizes:
"544x544", type: "image/jpeg"}]` (one entry, none if no thumbnail). Handlers: `play`, `pause`,
`previoustrack` → `previous()`, `nexttrack` → `next(true)`, `seekto` → `seek(seekTime)`,
`seekbackward` → `seek(currentTime - (seekOffset ?? 10))`, `seekforward` likewise. On every
`timeupdate` with finite `duration > 0`: `setPositionState({duration, position: min(currentTime,
duration), playbackRate})`.

Native:
- `AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio?)`
  (use `.default` mode, no `.longFormAudio` unless you also want AirPlay 2 long-form routing;
  spoken-word mode is not appropriate). Enable *Audio, AirPlay and Picture in Picture* background
  mode. Activate on first play. Handle `AVAudioSession.interruptionNotification` (pause on begin;
  resume on end only if `shouldResume`), `routeChangeNotification` (pause when the old device is
  unavailable, i.e. headphones unplugged: `.oldDeviceUnavailable`), `mediaServicesWereResetNotification`
  (rebuild player + reload current item at the same position).
- `MPNowPlayingInfoCenter.default().nowPlayingInfo` keys: `MPMediaItemPropertyTitle/Artist/
  AlbumTitle`, `MPMediaItemPropertyPlaybackDuration` (use `track.duration` until the item reports
  one, as the web falls back to `track.duration`), `MPNowPlayingInfoPropertyElapsedPlaybackTime`,
  `MPNowPlayingInfoPropertyPlaybackRate` (1.0 playing, 0.0 paused), `MPNowPlayingInfoPropertyDefaultPlaybackRate = 1`,
  `MPNowPlayingInfoPropertyPlaybackQueueIndex/Count`, `MPNowPlayingInfoPropertyIsLiveStream`
  (livestreams), `MPNowPlayingInfoPropertyMediaType = .audio`, `MPMediaItemPropertyArtwork` via
  `MPMediaItemArtwork(boundsSize: CGSize(544,544))` returning the cached image (artwork loaded
  asynchronously, then update the dictionary again; keep old artwork until new arrives or show none, as web does).
  Update immediately on track selection (pre-load) and on play/pause/seek, **not** every tick (iOS
  extrapolates from elapsed+rate; push on state changes and after seeks).
- `MPRemoteCommandCenter`: enable `playCommand`, `pauseCommand`, `togglePlayPauseCommand`,
  `nextTrackCommand` (→ `next(auto:false)`... note the web's lock-screen next calls `next(true)`, which
  silences the "End of queue" toast; keep that: no toast from remote commands), `previousTrackCommand`
  (the 4 s rule), `changePlaybackPositionCommand` (→ `seek`), `likeCommand` (→ love/unlove track,
  `setLiked`), `changeRepeatModeCommand`, `changeShuffleModeCommand` (→ `shuffleUpcoming()`).
  `skipForward/BackwardCommand` with `preferredIntervals = [10]` exist in web (`seekbackward/forward`) but
  on iOS enabling both pairs shows only one pair; default **off** so prev/next show. Disable next
  when no `items[index+1]` and autoplay is off.
- Keeping the headphone / car play button on YTP (iOS routes it to the most recent Now Playing app): the commands
  are registered at launch (`didFinishLaunching` → `AppEnvironment.start` → `PlayerEngine.start`) and play / pause /
  toggle / previous are never disabled; Now Playing info is never cleared (a pause, stop or queue end keeps the last
  song at rate 0) and is published paused as soon as the restored queue is back; the audio session is never
  deactivated by the app. A play command that arrives before the queue is restored (iOS cold-launching YTP in the
  background) plays once it is.
- CarPlay uses the same `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` (+ `CPNowPlayingTemplate`);
  see the CarPlay spec.
- Livestreams: `isLiveStream = true`, no scrubbing, no duration.

### 1.11 Every iOS quirk the web code works around, and whether it applies to native

| # | Quirk (code ref) | Why | Native AVPlayer/AVQueuePlayer |
|---|---|---|---|
| 1 | Autoplay unlock: play a silent WAV in a tap (`unlockAudio`, `silent()`, tailnet only) | WebKit blocks `play()` outside a gesture | **N/A.** Audio session + background mode instead |
| 2 | `el.volume` ignored on iOS → `crossfadeSupported=false`, no volume slider (`volumeAdjustable`) | WebKit | **N/A**: AVPlayer.volume works. Crossfade possible with two AVPlayers (opt-in). System volume buttons / `MPVolumeView`; no in-app slider (parity: phones have none) |
| 3 | Only an element that already played may auto-advance in the background → single element on iOS | WebKit audio session | **N/A** with AVQueuePlayer (advances in background natively). **Applies** to the two-AVPlayer crossfade path: next player must be started via a pre-created `AVPlayer` already in `.playback` category; test background crossfade, it may not be reliable: prefer disabling crossfade when app is backgrounded |
| 4 | Spare element started by iOS itself after an interruption → pause any non-active element (`play` listener, commit `b4f7cfd`) | WebKit | **Applies only to the two-AVPlayer path**; N/A for AVQueuePlayer |
| 5 | Safari HLS for YouTube songs (`hlsWanted`; server builds playlist from the file's `sidx`) | Safari reads fragmented MP4 only after visiting every fragment (Range per fragment: minutes for an hour mix) and misjudges length (2x, rest silence) | **Probably N/A**: AVFoundation parses `moov`/`sidx` from a progressive fMP4 correctly in practice **[external]**; must be **verified on device** with a 1 h mix and a 4 min song (see test 8.4). Fallback: local HLS (3.3.C) **UPDATE (Round 2): device testing showed the 2x length bug on AVPlayer too; fixed by `Mp4HeaderFix` (see Sources/YTPPlayback), not local HLS.** |
| 6 | Never HE-AAC (itag 139) | Safari shows double length for 139 | Probably fine in AVPlayer **[external]**; **verify** duration of a 139 asset before using it for Low/Medium; default to 140 for everything if wrong |
| 7 | `opus=0`: iOS WebKit claims `audio/webm; codecs="opus"` but fails YouTube WebM mid-song (`opusOk`) | WebKit | **Applies, stronger**: AVPlayer cannot open WebM at all. Never select itag 249/250/251 or any `webm` format |
| 8 | Seek bar stays at tapped target while the new spot loads (`seekTarget`, `shownTime`) | Safari reports old time during seek | **Applies**: `currentTime()` lags during seek; show the target until the seek completion handler fires |
| 9 | Waiting right after load/seek is normal: 4 s `quiet()` before stall counting; watchdog 2 s/5 s | Browsers differ | **Applies**: use the same windows on top of `AVPlayerItem` stall signals |
| 10 | Ignore events from the previous song while a new one loads (`pending`, `loadToken`) | The element still holds the old track | **Applies**: tag every async callback and KVO with the load generation |
| 11 | Pause means pause **every** element | Spare could be playing | N/A for single AVQueuePlayer; applies to two-player path |
| 12 | iOS drops the SSE connection in the background → player claim echoed via `/playback` response (`report().then`) | WebKit suspends | **N/A** (no server, single device) |
| 13 | Safari HLS may not send the page cookie → token in HLS URL (`hlsUrl`) | WebKit | N/A (no server auth) |
| 14 | Safari mistimes fragmented MP4 over tailnet → server remuxes via ffmpeg `+faststart` (`remux=1`) | WebKit | N/A. Similar "repack" fallback is unnecessary; AVFoundation reads fMP4. **UPDATE (Round 2): wrong, AVPlayer misreports length too; `Mp4HeaderFix` rewrites the header (mehd from sidx) on the fly.** |
| 15 | `Cache-Control: no-store` on YouTube/cache streams; `private, max-age=3600` for libraries; `rev=` URL param to bust browser cache after a source change (`bumpSourceRev`) | Browser HTTP cache would replay stale or splice ranges of different files | **Applies in spirit**: set `URLRequest.cachePolicy = .reloadIgnoringLocalCacheData` for googlevideo; invalidate `ResolvedAudio` and any AVURLAsset/cache entry when the source changes (`reloadSource(videoId)`) |
| 16 | `iOS startup tone` experiment removed (`74a9d13`) | iOS blocks sound before a tap | N/A |
| 17 | "Now Playing opens the first-installed PWA" | iOS | N/A |
| 18 | googlevideo throttles open-ended / large ranges to ~2x bitrate (`YT_CHUNK = 8 MB`, `proxy_youtube`) | CDN behaviour, not iOS | **Applies fully** to AVPlayer, which asks `bytes=0-1` then `bytes=0-` (open ended): see 3.3, never forward an open-ended range, fetch in <=8 MB pieces, two in flight |
| 19 | URLs from YouTube expire (server caches resolve 4 h: `URL_TTL`) | CDN `expire=` param | **Applies**: cache `ResolvedAudio` for min(4 h, expire-5 min); on HTTP 403/410 re-resolve |
| 20 | Safari `position` clamp: `min(currentTime, duration)` in `setPositionState` | WebKit throws on position > duration | Applies to `MPNowPlayingInfo` elapsed time: clamp to `[0, duration]` |
| 21 | Position: don't autoplay on app load, load paused (`initPlayer`) | UX | Applies: restore queue + show Now Playing paused. Lazily create the AVPlayerItem on first play to avoid a resolve at launch |

---

## 2. Quality selection (`quality.ts`)

### 2.1 Options, default, persistence

`QualityPref = "auto" | "high" | "normal" | "low"`, stored per device (`localStorage "ytp.quality"`),
default **`auto`**. Budgets in **kbps**, `null` = no limit.

| Pref | Budget | Meaning |
|---|---|---|
| `high` | `null` | no limit |
| `normal` | 96 | |
| `low` | 48 | |
| `auto` | computed from measured speed (2.3) | |

### 2.2 Budget → format mapping (server `AudioLevel`) and the iOS map

Server (`ytdlp.rs`): `AudioLevel::for_budget(b)`: `None` or `>=128` → High; `>=64` → Medium; else
Low. Formats (yt-dlp selectors) by `(level, opus)`:

| Level | opus=true (non-Safari) | opus=false (Safari, **all iOS**) | nominal kbps |
|---|---|---|---|
| High | `bestaudio[ext=m4a]/bestaudio[acodec=opus]/bestaudio/best` (AAC 140 first) | `140/bestaudio[ext=m4a][format_id!=139]/bestaudio[ext=m4a]/bestaudio/best` | 130 |
| Medium | `250/249/bestaudio[acodec=opus]/bestaudio[ext=m4a][format_id!=139]/...` (Opus 250, ~66 kbps) | same as above = AAC 140 | 66 (opus) / 130 |
| Low | `249/250/...` (Opus 249, ~50 kbps) | AAC 140 | 50 (opus) / 130 |

So **for iOS web every level plays itag 140**: HE-AAC 139 is excluded and Opus is excluded. The
bitrate budget only matters for Plex/Jellyfin transcodes there. The native app has no such
restriction on 139 *if* AVPlayer handles it (quirk 6) so it can do better:

**iOS native YouTube itag preference by level** (AVPlayer-playable only; `mimeType` must start with `audio/mp4`,
codec `mp4a.*`):

| Level (budget) | Preferred | Then | Never |
|---|---|---|---|
| High (`nil` or `>=128`) | **140** (AAC-LC 128 kbps, 44.1 kHz stereo; actual ~129-131) | **141** is *higher*: if present (AAC-LC 256 kbps; usually only on Premium/Music-authenticated responses) **and** budget is `nil` (`high` pref) or `>= 256`, prefer 141 over 140. Else 140. Then any `audio/mp4` AAC by highest `bitrate` | 249/250/251 (Opus WebM), any `video/*`, `audio/webm` |
| Medium (`64..127`) | **139** (HE-AACv1, ~48-50 kbps) **if device test passes** (quirk 6), else 140 | 140 | same |
| Low (`<64`) | 139 (same condition) | 140 | same |
| Fallback of last resort (no `audio/mp4` adaptive format returned) | itag **18** (progressive MP4, H.264 360p + AAC 96 kbps; wasteful: it carries video) or the HLS manifest audio renditions | | |

Format record to carry: `itag`, `mimeType`, `bitrate`/`averageBitrate`, `audioSampleRate`,
`contentLength`, `approxDurationMs`, `url`, `initRange`/`indexRange` (for 3.3.C), `audioQuality`
(`AUDIO_QUALITY_MEDIUM` = 140, `HIGH` = 141, `LOW` = 139/249), `loudnessDb`.
Livestream: no adaptive formats; `streamingData.hlsManifestUrl` (AVPlayer plays the HLS manifest directly; with
`itag 233/234` audio-only renditions, see `live_segment` which labels 233/234 as `audio/aac`; the HLS master playlist also contains
video renditions, so pick audio via `AVMediaSelection`, or parse the master and pick the lowest-bandwidth variant, or prefer the
audio-only media playlist).

Plex (`plex::stream_url`) and Jellyfin (`build_stream_url`) mapping, both identical in logic:

- `original = 1000` if codec in `{flac, alac, pcm, wav, (jellyfin also: ape, wv, wavpack, aiff, pcm*, dsd*)}`, else `320`
  (the match cache doesn't store bitrate, so these are assumed).
- Direct play when `codec_is_direct && (budget == nil || budget >= original)`; `kbps = original`.
  Plex direct list (server): `None | mp3 | aac | flac | opus | vorbis | pcm | wav`. Jellyfin: `None | mp3 | aac | m4a | flac | opus | vorbis |
  ogg | oga | wav | pcm_s16le | pcm_s24le`.
  **iOS change**: AVPlayer plays `mp3, aac (m4a), alac (m4a), flac (iOS 11+), wav/aiff/caf`, but **not** `opus`, `vorbis`/`ogg`, `wma`, `ape`,
  `wv`, `dsd`. So the iOS direct list = `{none?, mp3, aac, m4a, alac, flac, wav, aiff, pcm*}`. `None` (unknown codec): try direct,
  fall back to transcode on `AVPlayerItem.failed`.
- Otherwise transcode to MP3 at `rate = first of [320,256,192,128,96,64] that is <= budget (default 320 when nil; 64 if below all)`:
  - Plex: `GET {url}/music/:/transcode/universal/start.mp3?path=%2Flibrary%2Fmetadata%2F{ratingKey}&mediaIndex=0&partIndex=0&protocol=http&directPlay=0&directStream=0&musicBitrate={rate}&X-Plex-Product=ytp&X-Plex-Platform=Chrome&X-Plex-Client-Identifier={cid}&X-Plex-Token={token}`.
    iOS (implemented 2026-12): transcodes use `start.m3u8` with `protocol=hls` and a per-stream `session` (an endless
    MP3 without Content-Length/ranges can't be prerolled as the next queue item and died while idle); the token also
    goes as an `X-Plex-Token` header. A LAN server (private IP, `.local`, private `*.plex.direct`) direct-plays every
    AVPlayer codec whatever the budget (the budget is YouTube's measured speed, meaningless for a LAN server).
    Transcoded next items are created in the last 40 s before the boundary.
  - Jellyfin: `{base}/Audio/{id}/stream.mp3?audioCodec=mp3&audioBitRate={rate*1000}&deviceId={deviceId}&api_key={token}`.
    Direct: `{base}/Audio/{id}/stream?static=true&api_key={token}`. Jellyfin alternative on iOS: `/Audio/{id}/main.m3u8` HLS **[external]**.
  - Plex direct: `{url}{partKey}?X-Plex-Token={token}` where `partKey` comes from the metadata `Media[0].Part[0].key`.
- Transcodes can't seek (the web drops quality switches for them); with HLS they can.

### 2.3 Automatic budget (port exactly)

Constants: `STEPS = [48, 96, 128, 192, 320]`, `UNLIMITED_ABOVE = 640`, `ESTIMATE_MAX_AGE = 30 min`,
`TAILNET_MAX = 128`, `TAILNET_START = 96` (the two tailnet constants are web-specific: tailnet mode
downloads whole files in memory; **drop on device**).

```
func computeBudget() -> Int? {
  if pref != .auto { return MANUAL[pref] }           // high: nil, normal: 96, low: 48
  guard let measured = estimate else { return nil }   // nothing measured: no limit
  let half = measured / 2
  if half >= 640 { return nil }                       // lossless fits
  var b = STEPS[0]; for s in STEPS where s <= half { b = s }   // largest step <= half
  return b
}
```
`estimate` starts as the saved value (`{kbps, at}` if `now - at < 30 min` and `kbps > 0`) or the browser's
network hint: `saveData` or `effectiveType` in `{slow-2g, 2g}` → **100**; `3g` → **250**; else `nil`.
**Native initial estimate**: from `NWPath`: `isConstrained` (Low Data Mode) → 100; `isExpensive` (cellular
hotspot) and cellular tech 3G-class (`CTTelephonyNetworkInfo.serviceCurrentRadioAccessTechnology`) → 250; else `nil`. Use
`NWPathMonitor` to refresh when the interface type changes and *invalidate the estimate when the interface
changes* (the web invalidates when switching direct↔tailnet via `sameConnection`; here: Wi-Fi ↔ cellular).
Persist `{kbps, at, interface}` in `UserDefaults`.

### 2.4 Speed measurement and `reportSpeed`

`reportSpeed(kbps)`: ignore non-finite or `<= 0`; call `sameConnection()`; **EMA**: `estimate = est == nil ? kbps :
(kbps < est ? 0.6*kbps + 0.4*est : 0.3*kbps + 0.7*est)` (drops count fast, rises slowly); save; `publish()` (recompute
budget; store `qualityBudget`, `netKbps = round(estimate)`).

Measurement in the player (`measure`): per element, time from `loadedmetadata` (so the server's lookup isn't counted),
`base = buffered-from-start end`; track `lastEnd/lastT` as buffered end grows. Finish when fully loaded, on `suspend`
(`final=true`), or "enough": `lastEnd - base >= 15 s of audio` **and** `(lastT - start) >= 5 s`. Discard if `audioSecs < 15`
or `wallSecs < 0.3` (too little, or came from cache). `ratio = audioSecs / wallSecs`; speed = `ratio * streamKbps`. A `seeking`
event stops measurement (`meter.done = true`). Whole-blob downloads (tailnet): `bytes*8/1000/secs` if `bytes > 300_000` and
`secs > 0.2`.

**Native**: measure on the chunk downloader (3.3): for each completed chunk response of `>= 300_000` bytes taking `> 0.2 s`
(time from first byte to last, excluding TTFB): `kbps = bytes*8/1000/secs`; `reportSpeed(kbps)`. That measures the real link
(note: googlevideo bursts at full speed only for ranges <= ~10 MB, so chunked requests give an accurate figure, unlike the
throttled open-ended stream). Skip chunks served from cache or when the app is in Low Power Mode throttling.

### 2.5 Stall feedback

`reportStall(streamKbps)`: `kbps = streamKbps ?? 130`; `sameConnection()`; `cap = kbps * 0.7`; `estimate = est == nil ? cap :
min(est, cap)`; save; publish; **return `pref == .auto && budget != nil && budget < kbps`** (i.e. the new budget is below the
stream's bitrate, so a switch is worthwhile). `typicalKbps(source)` when the bitrate is unknown: `cache` → 192 (device: 130,
since the cached file is original AAC); `youtube` → `!opusOk || budget == nil || budget >= 128 ? 130 : budget >= 64 ? 66 : 50`
(device: 130 for 140, ~50 for 139, 256 for 141 — use the real `bitrate` of the chosen format); library → unknown.

`qualityArgs` (`kbps=<budget>` when non-nil; `opus=0` when !opusOk) are server wire args and have no device counterpart.

---

## 3. Stream resolution

### 3.1 Server behaviour (`routes/stream.rs`), exactly

#### 3.1.1 Endpoints

| Endpoint | Purpose |
|---|---|
| `GET /api/stream/{id}` | The audio bytes (with `Range`). Query: `via=youtube|pipe|dash`, `kbps`, `opus`, `remux=1`, `rev` (cache buster, ignored), `token` |
| `GET /api/stream/{id}/hls.m3u8` | HLS playlist for a YouTube file (Safari), or `302 ../{id}?{query}` to the plain stream |
| `GET /api/stream/{id}/seg?u=` | One live-stream segment proxied from googlevideo (host allow-list `googlevideo.com`, https only) |
| `GET /api/tracks/{id}/source?kbps&opus&only=` | Which source would play + stream bitrate (`SourceInfo`), used by the player to show "Cached/Plex/YouTube" and for speed measurement |
| `GET /api/art?u=` | Artwork cache (hosts: `googleusercontent.com`, `ggpht.com`, `ytimg.com`, `lastfm.freetls.fastly.net`, `last.fm`; https; max 5 MB; sniff jpeg/png/webp/gif; stored `data/art/<sha256[0..2]>/<sha256>`; `Cache-Control: public, max-age=31536000, immutable`; 20 s timeout) |
| `GET /api/jellyfin/art?id=` | Jellyfin item primary image, else its album's (`/Items/{id}` → `AlbumId`) |
| `GET /api/plex/art?path=` | Plex thumb via `/photo/:/transcode?width=400&height=400&minSize=1&upscale=1&url=<path>` (path must start `/library/metadata/` and not contain `..`) |

Video id validation (`stream` and `hls`): every char `[A-Za-z0-9_-]`, length `<= 40`, else 400 "invalid video id".
Ids: YouTube 11-char ids; `spotify_<22 alnum>`; `song_<16 hex>` (sha256 of `name_key`, first 8 bytes); `plex_<digits>`;
`jf_<32 hex>`; `local_<16 hex>` (FNV-1a 64).

#### 3.1.2 Source order and plan

Priority list `Prefs.sources: [{id: plex|jellyfin|local|youtube, on: Bool}]`, default order `[plex, jellyfin, local, youtube]`
all on. Stored as JSON under `prefs.sources`; `complete()` dedupes (first wins) and appends missing sources on. Legacy: absent list
and `prefs.prefer_plex` of `"0"/"false"` → `[youtube, plex, jellyfin, local]`. `validate` (when the app saves): each source exactly once.
Plan for a song (`sources::plan(own, order, ready)`):

1. `own = own_source(id)`: Plex for `plex_*`, Jellyfin for `jf_*`, else none.
2. `out = [own]` if any (tried first **even when off**: the only place such a song surely is).
3. For each source in the *on* order: usable if `youtube` or (a library that is **ready** = connected: Plex has a server, Jellyfin
   configured; **`local` is never ready on the server** because the web app plays it itself). Skip duplicates; skip `youtube` when
   `own` is set (library-only songs never go to YouTube).
4. Result is the ordered list to try.

Resolving (`stream`): `if via != nil && plan contains youtube { plan = [youtube] }`. For each source in order:
- `youtube` → `youtube_stream` (3.1.3).
- library → `song.item(lib)`: `sources::find_item` (own id → fetch that item by id; else match by tags `Track`, looked up once via
  `track_or_fetch` only if some library other than `own` is in the plan). Outcomes `Tried::{Played, NotThere, Failed(err)}`.
  `Played(item)` → `library_stream` (proxy of the Plex/Jellyfin URL with the client's `Range`, headers copied:
  `Content-Length, Content-Range, Accept-Ranges, Last-Modified, ETag`; `x-audio-source`, `x-audio-kbps`; `Cache-Control: private,
  max-age=3600`). `NotThere` → next source. `Failed` → remember as `failure`, next source.
- First `Played`: `missing::clear(id)`, return it.
- Nothing played: if `failure` → that error. Else (all said NotThere): if the plan is empty → `NotConfigured("No audio source is on. Turn one on in Settings → Audio sources.")` (does **not** mark missing). Else mark missing (`"Not found in A, B or C"`) and return `"Not found in …. Pick a copy with ⋯ → Change audio source."`.
- `/source` is the same walk but returns `SourceInfo {source, plex?, kbps, item?}` instead of bytes. With `only=` (comma list) it restricts the plan and, if none plays, returns `Failed`/NotFound **without marking missing** (the web app asks about the sources ahead of its own music folder, `prepareLocal`).
- `spotify::art_on_play` fires on first play of a Spotify song to fetch its album art (skipped for `/source?only=`).

YouTube video behind an id (`youtube_video`): not deferred → `video_override(id)` (a video picked by hand instead) or the id itself.
Deferred ids (`spotify_*`, `song_*`, `local_*`) → `deferred_youtube_id` (search match, see section 5.5; `None` when nothing convincing → `NotThere`).

#### 3.1.3 YouTube leg (`youtube_stream`)

Modes (`YoutubeMode`): `Any` (default), `Pipe` (`via=pipe`), `File` (`via=dash`: YouTube's own file only; never cache, never pipe),
`Remux` (`remux=1` and the request starts at byte 0 and mode is Any).

1. `youtube_video(id)`; `None` → NotThere; `Err` → Failed.
2. If not `Pipe`:
   a. Cache: `audio_cache.choose(video, from_start, cache_ok)` where `from_start = range_start == 0` (suffix ranges `bytes=-N` count as mid-file →
      `u64::MAX`), `cache_ok = kbps.is_none() || kbps >= 192`. Skipped in `File` mode. If a file is chosen → `serve_file` (tower `ServeFile`, honours Range) with
      `x-audio-source: cache`, `x-audio-kbps: 192`. If the file vanished: log, continue to YouTube.
   b. **Up to 2 attempts**: `yt-dlp resolve(video, level, opus)` (cached 4 h by `video|format`, 60 s timeout, single-flight so `/stream` and `/source` share one run):
      - On error: if `video_gone` → mark missing, `Failed("This video isn't available on YouTube any more. Pick another with ⋯ → Change audio source.")`.
        If `rate_limited` → `Failed("YouTube is limiting this server right now; try again in a while")`. Else `break` to the pipe.
      - If `resolved.live` (is_live or protocol `m3u8*`): in `Any` mode → `live_follow` (the server follows the HLS playlist and re-emits one endless ADTS AAC stream:
        starts 3 segments back from the live edge, polls the playlist every `clamp(targetDuration*500, 1000, 5000)` ms, strips each segment's leading ID3v2 tag, gives up after 4 consecutive failures, `Content-Type: audio/aac`, `Accept-Ranges: none`). In other modes `break`.
      - Upstream request headers forwarded: only `user-agent, accept-language, referer, origin` from yt-dlp's `http_headers`.
      - Tee into the cache **only at High level** (`level == High`).
      - `Remux` + mime `audio/mp4` → `remux_youtube`: download the full file via `proxy_youtube` to a temp file, `ffmpeg -nostdin -hide_banner -loglevel error -y -i in.mp4 -map 0:a -c copy -movflags +faststart -f mp4 out.mp4` (120 s timeout), serve it (`audio/mp4`).
      - Otherwise `proxy_youtube` (below). Success → `x-audio-source: youtube`, `x-audio-kbps: resolved.kbps`.
      - Proxy failure → log, `ytdlp.invalidate(video)`, loop (attempt 2 re-resolves).
3. `File` mode or (`live` and `Remux`) → `Failed` ("YouTube's audio file isn't reachable right now" / "Livestreams can't play through Tailscale on this device").
4. **Last resort: pipe** `yt-dlp -f <format> -o - --quiet --no-playlist --no-part <watch url>` → stdout as the body. `Accept-Ranges: none`, `audio/mp4` (or `audio/aac` if `live`). No seeking. Child killed on drop. Errors: video-gone → mark missing.

Resolve details (`ytdlp.resolve`): `yt-dlp -f <format> -j --no-playlist --no-warnings --no-progress [--extractor-args youtube:player_client=visionos] https://www.youtube.com/watch?v=<id>`.
Default clients `visionos` (comment in code: with a JS runtime yt-dlp's own pick is the TV client whose audio URLs googlevideo mostly answers with 403); if the
preferred clients fail, retry with yt-dlp's defaults. Output parsed: `url`; `ext` → mime (`m4a|mp4`→`audio/mp4`, `webm`→`audio/webm`, `mp3`→`audio/mpeg`, `ogg|opus`→`audio/ogg`); `http_headers`; `title` (prefers `track`),
`artist` (prefers `artist`, else `uploader` minus " - Topic"), `album`, `duration` (rounded), `thumbnail`, `kbps` (`abr` or `tbr`, rounded), `filesize`/`filesize_approx`, `live`.
**This repo's server uses the `visionos` client for audio URLs**: a hint for the on-device client choice (3.2.2).

#### 3.1.4 Range proxying (`proxy`, `proxy_youtube`, `simple_range`, `chunks`)

- Generic `proxy(url, range, extra headers, mime?, tee?)`: forward `Range` verbatim; accept upstream 2xx **or 416**; copy `Content-Length, Content-Range, Accept-Ranges, Last-Modified, ETag`; content type = override mime or upstream or `application/octet-stream`; add `Accept-Ranges: bytes` if upstream didn't.
- **YouTube-specific `proxy_youtube`**: googlevideo sends a range of up to ~10 MB at full speed, but a larger or open-ended one (`bytes=0-`) at about **twice the audio bitrate**, so a whole song takes most of its own length to download and an hour mix most of an hour. Therefore:
  - `simple_range`: parse `bytes=a-b` or `bytes=a-`; anything else (suffix `-N`, multiple ranges, `b < a`, non-bytes) → pass through unchanged via `proxy`.
  - `YT_CHUNK = 8 MiB`. First piece = `[start, min(asked_end, start + 8MiB - 1)]`. Must come back `206` with a parseable `Content-Range` (`416` → generic proxy; other status → error → re-resolve). `total` from `Content-Range`.
  - `end = asked_end ? min(asked_end, total-1) : total-1`. Response: `200` (no Range asked) or `206` with `Content-Range: bytes start-end/total`, `Content-Length = end-start+1`, `Accept-Ranges: bytes`, `Content-Type: <mime>`, copies `Last-Modified/ETag`.
  - Remaining ranges `chunks(first_end+1, end, 8MiB)` are requested with **`buffered(2)`** (two in flight, the next asked for while the current streams) and concatenated in order. A non-206 piece aborts the stream with an I/O error.
  - tee: `cache.tee(video, start, total, meta)`; every chunk sent to it.
- `range_start`: first byte asked (0 when absent), suffix ranges = `u64::MAX`.
- `body_span(status, headers)`: for 206 parse `Content-Range: bytes a-b/total` → `(a, total)`; for 200 → `(0, Content-Length)`; else None.

#### 3.1.5 The HLS playlist path (Safari) and commit `2684118`

Built from the file's own `sidx` so Safari starts at once and can seek, with every entry a **byte range of `/stream?via=dash`** (same file, nothing re-encoded).

`hls_playlist(video, quality, query)`:
1. Walk the plan: the first source that has the song must be YouTube, else `Err("plays from <lib>")` → handler answers **`302` to `../{id}?{query}`** (plain stream, `Cache-Control: no-store`). Also redirect if YouTube is off, no YouTube video, or a fresh cached MP3 exists (`audio_cache.peek`).
2. Up to 2 attempts: `resolve`. `live` → `live_playlist` (fetch YouTube's playlist fresh each time; rewrite every segment/`URI="…"` to `../{id}/seg?u=<urlencoded abs>{rest}`; `rest` = the query minus `via`). Non-`audio/mp4` mime → redirect.
3. `fetch_index`: `GET Range: bytes=0-65535` (64 KiB), forwarded headers; if the head has a `sidx` ending beyond what was read and `< 4 MiB`, read the rest. Parse (`Mp4Index::parse`): need top-level `moov` and `sidx`; `sidx` v0/v1 (`timescale`, `first_offset`, 12-byte references, ignore if a reference has the high bit set = points at another index); `segments = [(offset, size, seconds)]` with `offset = sidx_end + first_offset + sum(prev sizes)`; `init_len = moov_end`.
4. **Commit `2684118`**: the player never requests the bytes between the header and the first fragment (the index), so a cached copy assembled from what was proxied would never complete. So when `total` is known and level is High, the handler **tees the header+index bytes it read** (`head`, from offset 0) into the cache (`audio_cache.tee(youtube, 0, total, meta)` then `tx.send(head)`), and the later segment fetches (`via=dash`, which tee at their own offsets) fill the rest.
5. Playlist text: `#EXTM3U`, `#EXT-X-VERSION:7`, `#EXT-X-TARGETDURATION:<ceil(max seg secs), >=1>`, `#EXT-X-MEDIA-SEQUENCE:0`, `#EXT-X-PLAYLIST-TYPE:VOD`, `#EXT-X-INDEPENDENT-SEGMENTS`, `#EXT-X-MAP:URI="<seg>",BYTERANGE="<init_len>@0"`, then per segment `#EXTINF:<secs %.3f>,` / `#EXT-X-BYTERANGE:<size>@<offset>` / `<seg>`, `#EXT-X-ENDLIST`. `<seg>` = `../{id}?via=dash` + the query minus `via`. Served `application/vnd.apple.mpegurl`, `no-store`.
6. Every error → log `hls {id}: plain stream instead (why)` and the 302.

This is the model for the native fallback strategy 3.3.C.

#### 3.1.6 Headers, caching, status

`with_source`: `x-audio-source` ∈ `{plex, jellyfin, local, cache, youtube}`; `Cache-Control: no-store` for `cache`/`youtube` (the same URL serves YouTube's file or the MP3 once cached; a browser keeping either would replay without the server seeing the load and could splice ranges of two files), `private, max-age=3600` for libraries. `with_kbps`: `x-audio-kbps`. Other `/source` rules: `cache` is reported when `audio_cache.peek(video, cache_ok)`; `kbps = Some(192)`; otherwise `resolve().kbps` or nominal (`nominal_kbps(level, opus)`: 130 / 66 / 50). A `video_gone` here also marks missing.

### 3.2 On-device YouTube resolution

Goal: `resolve(videoId) -> ResolvedAudio` with a directly playable `https://*.googlevideo.com/videoplayback?...` URL (itag 140/141/139), plus metadata, duration, content length, expiry, and the headers to send. **No server, no yt-dlp, no ffmpeg.**

```swift
struct ResolvedAudio {
  let videoId: String
  let url: URL                   // googlevideo URL (non-ciphered, n-param handled or not needed)
  let itag: Int                  // 140 / 141 / 139 / 18
  let mime: String               // "audio/mp4; codecs=\"mp4a.40.2\""
  let kbps: Int?                 // averageBitrate/1000 or bitrate/1000
  let contentLength: Int64?      // from the format or the first Content-Range
  let durationSeconds: Double?   // approxDurationMs/1000 or videoDetails.lengthSeconds
  let headers: [String: String]  // User-Agent, Origin, Referer etc. required by the chosen client
  let expiresAt: Date            // parsed from the URL `expire=` (unix s) minus 5 min; fallback now+4h
  let client: InnerTubeClient    // for diagnostics and recovery step 1
  let isLive: Bool
  let hlsManifestURL: URL?       // livestream
  let title, artist, album, thumbnail: String?
  let initRange: ClosedRange<Int64>?, indexRange: ClosedRange<Int64>?   // for 3.3.C
}
```

#### 3.2.1 InnerTube `/player` request (`youtubei/v1/player`) **[external; the repo only shows the WEB_REMIX call used for metadata]**

The repo calls `https://music.youtube.com/youtubei/v1/player` with `clientName: WEB_REMIX` only to fetch tracking URLs for history
(`ytmusic.rs player_body`): body `{videoId, playbackContext:{contentPlaybackContext:{html5Preference:"HTML5_PREF_WANTS", signatureTimestamp}}, contentCheckOk:true, racyCheckOk:true}`.
WEB_REMIX responses carry **ciphered** `signatureCipher` and `n`-throttled URLs and (in 2025-26) require a **PO token**, so they are not
usable for audio on device. Use a non-web client:

Request skeleton (all clients): `POST https://www.youtube.com/youtubei/v1/player?prettyPrint=false` (no API key query param is needed for the
mobile clients when `X-Goog-Api-Format-Version`... but some need `?key=<client api key>`; copy from the current yt-dlp `INNERTUBE_CLIENTS`).
Headers: `Content-Type: application/json`, `User-Agent: <client UA>`, `X-YouTube-Client-Name: <numeric id>`, `X-YouTube-Client-Version: <ver>`, `Origin: https://www.youtube.com` where the client uses one,
`X-Goog-Visitor-Id: <visitorData>` (fetch once from any `/player` or `/browse` response `responseContext.visitorData`, or `GET https://www.youtube.com/sw.js_data` and keep it; reuse for the whole session, persist in the Keychain/UserDefaults).
Body:
```json
{
  "context": { "client": { "clientName": "...", "clientVersion": "...", "hl": "en", "gl": "US", "visitorData": "...", ...device fields... },
               "user": { "lockedSafetyMode": false } },
  "videoId": "<id>",
  "playbackContext": { "contentPlaybackContext": { "html5Preference": "HTML5_PREF_WANTS", "signatureTimestamp": <sts, only for clients that use JS player> } },
  "contentCheckOk": true, "racyCheckOk": true
}
```
Response fields consumed: `playabilityStatus.status` (`OK | UNPLAYABLE | LOGIN_REQUIRED | ERROR | LIVE_STREAM_OFFLINE | AGE_VERIFICATION_REQUIRED`) and `.reason`; `streamingData.adaptiveFormats[]` (`itag, url, mimeType, bitrate, averageBitrate, contentLength, audioQuality, audioSampleRate, approxDurationMs, initRange{start,end}, indexRange{start,end}, loudnessDb, signatureCipher?`); `streamingData.hlsManifestUrl` (live; also present for IOS client VOD); `streamingData.expiresInSeconds`; `videoDetails{videoId,title,author,lengthSeconds,isLiveContent,isLive,thumbnail.thumbnails[],musicVideoType}`.

#### 3.2.2 Client contexts to try, in order **[external; copy exact values from current yt-dlp `yt_dlp/extractor/youtube/_base.py` at build time, they rotate]**

The repo's evidence: the server defaults to yt-dlp `player_client=visionos` (`ytdlp.rs:34`), with a fallback to yt-dlp's own defaults. This tells you which
client is working for this project's author right now. Proposed on-device order:

| # | Client | Context hints (values to be re-verified) | Why / caveats |
|---|---|---|---|
| 1 | **`ANDROID_VR`** (Oculus Quest) | `clientName: ANDROID_VR`, `clientVersion: 1.60.19` (changes), `deviceMake: Oculus`, `deviceModel: Quest 3`, `androidSdkVersion: 32`, `osName: Android`, `osVersion: 12L`, `userAgent: com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip`; `X-YouTube-Client-Name: 28` | Returns plain (non-ciphered) `url`s, historically **does not need a PO token** and no JS player. **No cookies/auth supported** (do not send the user's cookies: it breaks). Does not return `hlsManifestUrl` for lives reliably. |
| 2 | **`IOS`** | `clientName: IOS`, `clientVersion: 20.x`, `deviceMake: Apple`, `deviceModel: iPhone16,2`, `osName: iPhone`, `osVersion: 18.x.x.xxxxx`, UA `com.google.ios.youtube/20.x (iPhone16,2; U; CPU iOS 18_x like Mac OS X)`; `X-YouTube-Client-Name: 5` | Non-ciphered URLs; returns `hlsManifestUrl` (lives and many VODs); mid-2025+ often requires a **GVS PO token** for adaptive URLs (403 on playback) — use as fallback and for **livestream HLS**. Never send `Origin`. |
| 3 | **`VISIONOS`** (what yt-dlp's `visionos` is, per repo evidence) | `clientName: VISIONOS`, `clientVersion: 0.1`, `deviceMake: Apple`, `deviceModel: RealityDevice14,1`, `osName: visionOS`, `osVersion: 1.3.21O771`, UA `com.google.ios.youtube/...` style; `X-YouTube-Client-Name: 101` | Works where others 403 per this repo's comment. |
| 4 | **`TVHTML5_SIMPLY_EMBEDDED_PLAYER`** / `TVHTML5` | `clientName: TVHTML5_SIMPLY_EMBEDDED_PLAYER`, `clientVersion: 2.0`, `thirdParty.embedUrl: https://www.google.com/` | Needs `signatureTimestamp` and URLs may be ciphered/`n`-throttled → requires JS player execution (3.2.3). Last resort. |
| 5 | **`ANDROID`** / `ANDROID_MUSIC` | `ANDROID_MUSIC`, version 7.x; the YT Music Android client | Typically PO token required now; try only if 1-3 fail. |

Signed-in extras (optional): the user can sign in (cookies via `WKWebView` on `accounts.google.com` → `music.youtube.com`); authenticated
requests unlock **itag 141 (256k)** for Premium, age-gated content, and region/"sign in to confirm you're not a bot" (`LOGIN_REQUIRED`). Only
`WEB_REMIX`/`WEB`/`TV` clients accept cookies, via `Cookie` + `Authorization: SAPISIDHASH <ts>_<sha1(ts + " " + SAPISID + " " + origin)>` + `X-Goog-AuthUser: 0`
+ `Origin` (`ytmusic.rs:962 sapisid_hash`). For audio resolution prefer the **anonymous** mobile clients and only escalate to a signed-in
web/TV client for `LOGIN_REQUIRED`/age-gate. Keep the music-metadata calls (WEB_REMIX, see the browse spec) separate from audio resolution.

Selection per client response: filter `adaptiveFormats` to `mimeType` starting `audio/mp4` and codecs `mp4a.*`; discard any entry whose only URL source is
`signatureCipher` unless the cipher decoder is available (3.2.3); then apply the itag preference in 2.2. If none: next client. If every client fails with
`LOGIN_REQUIRED` / "Sign in to confirm you're not a bot" → classify as **rate limited** (see 1.6) (message "YouTube is limiting requests from this device").
`UNPLAYABLE` with reason containing the `video_gone` phrases → missing.

Practical rule: run client #1; if `playabilityStatus != OK` or no usable format, run #2, then #3, #4. **Do not** run them in parallel (each call is a request YouTube counts). Remember
which client last worked (per app session, persisted) and try it first; reset after a failure. Rate limit behaviour: the server pauses all YouTube requests
with escalating cool-downs (`BLOCK_PAUSE_SECS`, `ytmusic.rs`) when rate-limited; port a global `YouTubeRateGate` that pauses resolves for 30 s, 2 min, 10 min on consecutive blocks and surfaces the
"limiting" message (and honours the `failedInARow >= 3` stop).

#### 3.2.3 Signature and `n` parameter handling

- **Ciphered formats** (`signatureCipher`/`cipher` = `s=<scrambled>&sp=sig&url=<url>`): need the player JS's decipher function. The IOS/ANDROID_VR/VISIONOS clients return plain `url`s, so **no decipher is needed** for the primary path.
- **`n` throttle parameter**: URLs with `&n=<token>` without the transformed value are **throttled** by googlevideo to a few tens of KB/s after the first few MB. Mobile-client URLs (ANDROID_VR, IOS) historically do not carry a throttling `n` or are not throttled **[external, verify with the throughput test in 8.5]**; web/TV clients do and need the `n` transform from the player JS (`base.js`).
- If you must support web/TV fallbacks: download `https://www.youtube.com/s/player/<hash>/player_ias.vflset/en_US/base.js` (hash from `https://www.youtube.com/iframe_api` or the `jsUrl` of the watch page; the repo extracts `jsUrl` and `signatureTimestamp` with `"jsUrl":"([^"]+)"` and `(?:signatureTimestamp|sts)\s*:\s*(\d{5})`, **re-read every 12 h, retry 10 min after failure** `ytmusic.rs:798-855`), locate the `n` and `sig` functions, evaluate them with **JavaScriptCore** (`JSContext`) — allowed on iOS and no JIT needed. This is brittle (YouTube changes the player weekly); budget it as a *maintenance burden* or skip it. YouTubeKit (3.2.6) already implements it.
- **PO tokens (GVS / player)**: if a client returns formats but googlevideo answers `403` on the first ranged GET, it needs a PO token (`&pot=<token>` param). Generating one requires BotGuard attestation in a `WKWebView` (fragile). Out of scope for v1: treat as "client unusable", try the next.
- `signatureTimestamp` is only required for clients that use the JS player (WEB*, TV*) in `playbackContext.contentPlaybackContext.signatureTimestamp`.

#### 3.2.4 Error classification on device

Map `playabilityStatus` to the app's missing/rate-limited semantic:

| Response | Class | Action |
|---|---|---|
| `status=OK`, formats present | ok | |
| `UNPLAYABLE`/`ERROR` with reason text containing: "video unavailable", "private video", "this video is not available", "has been removed", "account associated with this video has been terminated", "copyright", "not available in your country" | `videoGone` | mark missing, do not retry other clients (the pipe would fail identically) |
| `LOGIN_REQUIRED` with "confirm you're not a bot"/"sign in to confirm" or HTTP 429, or reason containing "try again later" | `rateLimited` | trip the rate gate; no further clients; "YouTube is limiting this device" |
| `LOGIN_REQUIRED` age-gate | `loginRequired` | try signed-in client if the user signed in, else try TV embedded; else show "age-restricted" |
| `LIVE_STREAM_OFFLINE`/`isUpcoming` | `notLive` | error message |
| HTTP 403 on first ranged GET | `urlRejected` | next client (PO-token needed) or re-resolve once |
| network error / timeout | `retryable` | one retry after 1 s (web: 1 retry for interactive requests), then error |

#### 3.2.5 Failure ladder on device (replaces yt-dlp pipe)

`resolve` → client #1 → #2 → #3 → #4. Playback recovery (1.6, step 0/1): re-resolve with `invalidate(videoId)`, then re-resolve starting from the **next client after the one that last played**.
There is no equivalent of yt-dlp's stdout pipe; a client that returns **HLS** (`hlsManifestUrl` from the IOS client) is the closest "different delivery" and AVPlayer plays it natively.

#### 3.2.6 YouTubeKit (Swift package) evaluation **[external; I have not fetched the package, verify before adopting]**

[`alexeichhorn/YouTubeKit`](https://github.com/alexeichhorn/YouTubeKit): pure-Swift port of pytube, `YouTube(videoID:)`, `await youtube.streams` → `Stream` with `url`, `itag`/`mimeType`, `isNativelyPlayable`, `includesAudioTrack/VideoTrack`, `filterAudioOnly()`, `.highestAudioBitrateStream()`. It implements JS player signature/`n` decoding (embedding a JS interpreter? it uses **JavaScriptCore**) and a client fallback list (it historically used the iOS/Android InnerTube clients and now an `.ios`/`.tv`/`.tvEmbed`/`.webEmbed` selection with `YouTube(videoID:, methods: [.local, .remote])` where `.remote` hits a hosted service).

| Aspect | Verdict |
|---|---|
| Time to first playback | Fastest: a day, not weeks |
| Audio selection | `streams.filterAudioOnly().filter { $0.isNativelyPlayable }` gives m4a (140/141/139) and excludes webm |
| Maintenance | Depends on the maintainer's cadence; YouTube breaks clients monthly. Your own implementation breaks at the same rate but you can patch same day |
| Expiry/chunking/caching | Only gives URLs; you still need 3.3 and 3.4 |
| PO tokens | Not handled (as of my knowledge) |
| Risk | A hosted `.remote` method leaks video ids to a third party: **disable it** (`methods: [.local]`) for a privacy-respecting standalone app |
| License/size | MIT; small |

**Recommendation:** define a protocol `StreamResolver { func resolve(_ id: String, level: AudioLevel) async throws -> ResolvedAudio }`; ship **v1 with a thin in-house
InnerTube resolver (client ladder 3.2.2) and YouTubeKit as an alternative implementation behind the same protocol**, selectable in a hidden/developer setting and used as a
fallback when the ladder fails. This gives two independent implementations (different breakage patterns) and keeps the rest of the app untouched. Run both in the live
tests (8.5) to see which survives.

#### 3.2.7 Other on-device resolution rules (parity)

- **Resolve cache**: key `videoId|level|clientHint`, TTL = `min(4 h, expiresAt - now - 5 min)` (server `URL_TTL = 4 h`). Single-flight: concurrent callers share one in-flight task (server `Flight::join`).
- **`/source` equivalent** (`SourceInfo`): the Now Playing "source" badge and the stream kbps come from the resolver result (`source`, `kbps`, `item`). Resolve once, show immediately.
- **Deferred ids** (`spotify_*`, `song_*`, `local_*` not in the local folder): resolve to a YouTube video first (5.5), then as above.
- **`video_override`**: a per-song override table `video_overrides(video_id, target_id, at)`; `setYoutubeMatch` writes it; `retry` clears it (a YouTube song goes back to its own).
- **Missing set**: `missing(video_id, reason, at)` table; `mark` when every source `NotThere` or video gone; `clear` on any successful play; surfaces in the UI as greyed rows.
- **Metadata at resolve**: `videoDetails.title/author/lengthSeconds/thumbnail` fill missing `Track` fields (the audio cache uses them for tags when the track isn't in the DB).
- **Livestreams**: `isLive`/`hlsManifestUrl` → AVPlayer plays HLS directly (no `live_follow` and no `/seg` proxy needed). The server needed the proxy because googlevideo segment URLs work only from the server's address for yt-dlp's chosen client; on device the same client/IP is used for resolution and playback. Show `isLiveStream`, no scrubber.

### 3.3 Playing and caching to disk at the same time

Constraints from the server experience: (a) never issue an open-ended or >~10 MB range to googlevideo (it throttles to ~2x bitrate); use **<= 8 MiB ranges, two in flight**; (b) the URL expires; (c) AVPlayer issues `bytes=0-1` then
`bytes=0-` then random ranges after seeks, and cancels requests liberally; (d) the whole file is small (3.5 min at 130 kbps ≈ 3.4 MB; 1 h mix ≈ 56 MB): the common case is **one or two chunks**.

Three strategies, in the order to implement:

**A. (Recommended primary) `AVAssetResourceLoaderDelegate` over a custom scheme with a chunking, caching downloader.**
1. Create `AVURLAsset(url: URL(string: "ytpaudio://<videoId>.m4a")!)` (custom scheme so AVFoundation delegates). `asset.resourceLoader.setDelegate(loader, queue: loaderQueue)`.
2. **Content information request** (`loadingRequest.contentInformationRequest != nil`): answer with `contentType = "public.mpeg-4-audio"` (UTI; for `audio/mp4` AAC use `AVFileType.m4a.rawValue` = `"com.apple.m4a-audio"`; test both), `isByteRangeAccessSupported = true`, `contentLength` = file total, `isEntireLengthAvailableOnDemand = false`. Total comes from `ResolvedAudio.contentLength` or, if absent, a first `Range: bytes=0-1` GET to googlevideo and `Content-Range: bytes 0-1/<total>`.
3. **Data request** (`requestedOffset`, `requestedLength` (or `requestsAllDataToEndOfResource`)): satisfy from (i) the sparse `.part` file for ranges already downloaded (read them and `dataRequest.respond(with:)`), (ii) otherwise fetch from googlevideo in **<= 8 MiB pieces**, sequentially for the requested region with 2 in flight (`URLSession` data tasks with `Range: bytes=a-b`, delegate-based streaming so bytes are handed to `respond(with:)` as they arrive, and written to the `.part` file at their offsets). Do NOT forward `requestsAllDataToEndOfResource` as an open range: translate it into the 8 MiB pipeline from `requestedOffset` and keep downloading ahead of the player up to the end (background prefetch fills the whole file, because that is also how the cache completes).
4. Cancel handling: `resourceLoader(_:didCancel:)` cancels the data tasks of that request (but **keep** already written bytes; they count toward the cache).
5. Request headers for googlevideo: the client's `User-Agent` (must match the InnerTube client that produced the URL: ANDROID_VR UA etc.), no cookies, `Accept-Encoding: identity` (important so `Content-Length`/`Content-Range` map 1:1 to bytes).
6. 403/410 or `expire` passed: re-resolve once (3.2), rewrite the base URL, retry the same range transparently. After the second failure `loadingRequest.finishLoading(with: error)` → `AVPlayerItem` fails → recovery ladder (1.6).
7. Throughput metering and `reportSpeed` per chunk (2.4).
8. **Tee = the `.part` file itself.** Maintain `ranges: [Range<Int64>]` sorted/merged exactly like server `Part.add` (adjacent or overlapping ranges merge; complete when `ranges == [0..<total]`; returns true once). After each write call `add`. On completion run `finishCacheEntry` (3.4). Out-of-order writes/seeks are fine. Port tests from `audiocache.rs` (`completes_from_out_of_order_overlapping_ranges`, `single_full_response_completes`, `gap_is_not_complete`).
9. If the cache is **off**, still use the `.part` file as a temporary buffer (deleted on item change after a short grace) or an in-memory ring; simplest: always write the `.part` and delete it when the track is no longer current/next and cache is off.
10. `High` level only is cached (as the server does: it only tees at High). `Medium/Low` tracks (139) stream from the loader without writing a cache entry (they are smaller files; optional to cache them under a separate name suffix `[videoId].139.m4a` if you want offline use of low quality; default: no).

**B. Download-then-play (simplest, robust fallback).** Download the full m4a with 8 MiB pieces to a temp file (2 in flight, typically 1-3 s for a song on LTE/Wi-Fi), then `AVURLAsset(url: fileURL)`. Start playing when `ranges` cover the first ~512 KB **only if** the file is fMP4 whose `moov` is at the front (it is: `ftyp`+`moov`+`sidx` first); for a simple implementation wait for the whole file when `contentLength < 12 MB`, else use strategy A. Exactly what the web's tailnet mode does (`loadBlob`). It also yields the cache entry for free. Time-to-first-audio is worse, but there is no resource-loader complexity.

**C. (SUPERSEDED in Round 2: the 2x length bug did occur on device and is fixed by `Mp4HeaderFix`, which patches the moov/mehd header from the `sidx`; local HLS was not built.)** Local HLS from `sidx` (the Safari workaround, only if A shows AVPlayer reading all fragments slowly or misreporting duration on long videos).** Fetch `bytes=0-65535` (extend to `sidx` end, `< 4 MiB`), parse with a Swift port of `Mp4Index.parse`/`top_boxes`/`playlist` (3.1.5 and the table below), serve the playlist **and** the segments through the same `AVAssetResourceLoaderDelegate` (custom scheme for the playlist `ytpaudio-hls://<id>/index.m3u8`; segments use `#EXT-X-BYTERANGE` into one URI `ytpaudio://<id>.m4a`, answered from A's downloader). The server output format to reproduce is `#EXT-X-VERSION:7` fMP4 with `#EXT-X-MAP` byte range — confirm with `mediastreamvalidator`.

`Mp4Index.parse` port notes (all offsets big-endian): `top_boxes`: loop while `off+8 <= len`: `size32 = u32@off`, `kind = [off+4..off+8]`; `size = size32==1 && off+16<=len ? u64@(off+8) : size32==0||size32==1 → stop : size32`; stop if `size < 8`; collect; advance `off += size` if `<= len` else stop. `sidx` body `b = buf[sidx_off+8 ..< sidx_end]`: `version = b[0]`; `timescale = u32@8`; version 0: `first_offset = u32@16`, cursor 20; else `first_offset = u64@20`, cursor 28; `cursor += 2` (reserved); `count = u16@cursor; cursor += 2`; `offset = sidx_end + first_offset`; per ref (12 bytes): `r = u32@i`; high bit set → return nil; `size = r & 0x7fffffff`; `secs = u32@(i+4) / timescale`; `segments.append((offset, size, secs)); offset += size; i += 12`. `init_len = moov_off + moov_size`.

**Which to build first:** B as the safety net (day 1, proves resolution + playback), then A. Measure on device whether A's start latency and seek behaviour are acceptable; build C only if A fails the tests in 8.4.

### 3.4 Audio cache on device

Server parity (`services/audiocache.rs`), changed only where iOS differs.

| Item | Server | Device |
|---|---|---|
| Location | `<data>/audio-cache/` | `Application Support/audio-cache/` with `isExcludedFromBackup = true`. **Not** `Library/Caches` (the OS purges it silently, and retention is user-set). If the user wants "can be cleared by iOS" offer it as an option later |
| Content | MP3 192 kbps transcoded by ffmpeg, tagged (ID3v2.3 + v1), cover embedded | **The original AAC m4a, byte for byte** (no re-encode). Metadata is kept in the SQLite `cache_entries` table; optionally tag with `AVAssetExportSession(preset: .passthrough)` + `AVMutableMetadataItem`s after completion (title, artist, album, album artist, comment `https://music.youtube.com/watch?v=<id>`, artwork) so the Files app shows tags |
| File name | `Artist - Title [videoId].mp3` (`file_stem`) | `Artist - Title [videoId].m4a` — same `file_stem` rules (below) |
| Partial files | `<stem>.<total>.part` | same; `.tmp` for finished-but-not-renamed |
| Cache source | reported as source `cache`, `kbps 192` | source `cache`, `kbps` = the file's real bitrate (130 or 256) |
| `cache_ok(budget)` | `budget == nil || budget >= 192` (mp3 bitrate) | `budget == nil || budget >= file kbps` (so 130-kbps file allowed at `>= 128`; i.e. `High` level) |
| Written when | stream passes through at `High` level | the downloader (3.3 A/B) at High level, itag 140/141 |

**Retention** (`Prefs.audioCacheHours`): `3` default, `0` = off, `-1` = forever, max `720` (`24*30`); clamp via `normalize`.
- `enabled = hours != 0`; `ttl = nil` if forever, else `hours*3600` s.
- **Offered** (`fresh`): `enabled && age(file mtime) < ttl` (forever: always). `peek(video, allowed) = allowed && fresh`.
- **Physically deleted** after `ttl + 30 min` (`GRACE`) so a play that started from the file can still seek if its time runs out mid-song. Forever: never.
- Unfinished `.part`/`.tmp` removed after **1 h** idle (`PART_IDLE`); in-memory part records dropped when untouched >1 h.
- `started` map (what a play started from, so seeks stay on the same bytes): on device AVAsset holds the file/loader state, so it isn't needed; instead **do not purge the file backing the current/next item**.
- **Purge loop**: every 10 min (`Timer`/`BGAppRefreshTask` + on launch + on foreground + when the pref changes: "A shorter time applies to existing copies too"). Deletes `.mp3`/`.m4a` older than `keep` and `.part/.tmp` older than 1 h; updates the index.
- Guards: `MAX_SOURCE_BYTES = 200 MiB` (do not cache anything bigger: a 10-hour mix), `total == 0`, `offset >= total`, already `fresh` → no tee. A different `total` than the existing `.part` (re-resolved to another format) → start a new part (old writer keeps its file; purge removes it).
- Cover for tags: fetch `thumbnail` (https only, <= 5 MiB, jpeg/png as is; webp → convert to JPEG) only if tagging is implemented.
- Cache index: scan the dir at launch; `cached_id(name)` = text between the last `[` and the trailing `].m4a`, validated `[A-Za-z0-9_-]{1,64}`; if two files have the same id keep the newer mtime. Legacy `<id>.mp3` not needed on device.
- **Stats** for Settings: `{available: true, hours, files, bytes}` = count/size of `*.m4a`.

**File naming** (`file_stem(videoId, meta)`):
- `clean(x) = safe_name(x)` non-empty; `label = "A - T"` if both, else artist or title or "".
- `safe_name`: map `/ \ |` → `-`; `:` → ` -`; `"` → `'`; drop `< > ? *` and control chars; collapse whitespace; trim `. ` from both ends.
- Truncate `label` to **150 bytes** at a char boundary; `trim_end_matches(['.', ' '])`.
- `stem = label.isEmpty ? "[id]" : "\(label) [\(id)]"`. Tags (`tags()`): prefer the DB track (title/artist/album/thumbnail non-empty), else the resolver's metadata.
- Meta pairs (if tagging): `title, artist, album, album_artist = artist, comment = "https://music.youtube.com/watch?v=<id>"`.

Part tracking (Swift port of `Part.add`):
```swift
final class Part {
  let total: Int64; var ranges: [Range<Int64>] = []; var done = false; var touched = Date()
  /// true once, for the caller that completed the file
  func add(_ start: Int64, _ end: Int64) -> Bool {
    touched = Date(); guard end > start, !done else { return false }
    ranges.append(start..<end); ranges.sort { $0.lowerBound < $1.lowerBound }
    var merged: [Range<Int64>] = []
    for r in ranges { if let l = merged.last, r.lowerBound <= l.upperBound { merged[merged.count-1] = l.lowerBound..<max(l.upperBound, r.upperBound) } else { merged.append(r) } }
    ranges = merged
    if ranges.first == 0..<total { done = true; return true }
    return false
  }
}
```
`write(part, offset, chunks)`: open for write without truncation, seek to offset, write `min(chunk.count, total - offset)` bytes, flush, call `add`, stop when it returns true or the stream ends.

**Provide the "Cached" UI**: when a play starts from a fresh cache file, `source = .cache` and the badge reads "Cached" (parity with `SOURCE_LABELS.cache`). A cached track plays with **no network** (offline mode): resolution order still applies, cache is only attempted at `youtube` position, i.e. after Plex/Jellyfin/local if those are first and have the song. Optional improvement: when the device is offline, treat a fresh cache hit as playable regardless of source order.

---

## 4. Local folder playback (`localFolder.ts`)

### 4.1 What it does (web)

An audio source handled entirely on the client (the server cannot see the folder): scan the picked folder and all subfolders into an index in
IndexedDB (`ytp-music-folder` v1; stores `meta`, `files` (keyPath `path`), `art`, `picks`), reading each file's tags (`music-metadata`, `duration:false`,
covers on), else guessing from name/folders. Matching only reads the index; a matched song plays straight from the file via an object URL.
Chrome/Edge keep a `FileSystemDirectoryHandle` between visits (`permission`/`repick`/`ready`/`none` states: `FolderState.state`); others pick for the visit only.

### 4.2 Details to port

- **Audio extensions**: `/\.(mp3|m4a|aac|flac|ogg|oga|opus|wav|webm)$/i`. **iOS-playable subset**: `mp3, m4a, aac, flac, wav` (+ `aiff, caf, alac(m4a)`). Index but flag as unplayable: `ogg, oga, opus, webm` (skip with a "can't play on iPhone" badge, or exclude from matching). **Hidden** entries skipped: names starting `.`, `$RECYCLE.BIN`, `System Volume Information`.
- **Cover files**: `/^(cover|folder|front|album|albumart[^.]*)\.(jpe?g|png|webp)$/i` in the same folder; inside a disc folder (`/^(cd|dis[ck])\s*\d+$/i`) fall back to the parent's cover. `cover = embedded art ? "embedded" : cover file path | nil`.
- **`FileRow`** (index row): `path` (relative, `/`), `id` (`local_<16 hex>`), `title`, `artist`, `albumArtist?`, `album?`, `duration?` (round seconds), `codec?` (lowercased), `size`, `mtime` (ms in web; on iOS use seconds+nanoseconds or `contentModificationDate`), `normTitle` (`normalize(title)`), `normArtist` (`primaryArtist(artist)`), `cover`.
- **Tag reading** (`readFile`): start from `fromPath(path)`; `title = tags.title?.trim() || guess`; `artist = tags.artist?.trim() || tags.artists.joined(", ") || tags.albumartist?.trim() || guess.artist || ""`; `album = tags.album?.trim() || guess.album`; `albumArtist = tags.albumartist?.trim()`; `duration = round(format.duration)`; `codec = format.codec`; picture: prefer type matching `/front|cover/i` else first. `artist ||= "Unknown artist"`. **iOS**: `AVURLAsset(url:)` → `asset.load(.commonMetadata, .metadata, .duration)`; `AVMetadataItem.commonKey`: `.commonKeyTitle`, `.commonKeyArtist`, `.commonKeyAlbumName`, `.commonKeyArtwork` (data); album artist: `AVMetadataIdentifier.iTunesMetadataAlbumArtist` (m4a) / `id3MetadataBand` (TPE2) / `commonIdentifierAuthor`? (use `asset.metadata(forFormat: .id3Metadata)` for `TPE2`, `.iTunesMetadata` for `aART`); FLAC Vorbis comments are **not** exposed by AVFoundation: use a small tag reader (e.g. `TagLib` via SPM wrapper) or fall back to `fromPath` for FLAC. Duration via `CMTimeGetSeconds(asset.duration)`; codec via `asset.tracks(withMediaType: .audio).first?.formatDescriptions` (`CMFormatDescription.mediaSubType`).
- **`fromPath`** (no tags): `base = filename sans extension, "_"→" ", trimmed`; `dirs = components minus last`; drop trailing disc dir; `album = cleanAlbum(dirs.last)`; `folderArtist = dirs.count >= 2 ? dirs[count-2] : nil`.
  1. `dash(base)` = `^(.+?)\s+-\s+(.+)$`; if matches and group1 is **not** `^\d{1,3}([-.]\d{1,3})?$` ("50 Cent - X" keeps its number) → `{title: g2.trim, artist: g1.trim, album}`.
  2. Strip a leading track number: `rest = base.replace(^\d{1,3}([-.]\d{1,3})?(\s*-\s*|\.\s*|\s+), "").trim()` (or `base` if that empties it); `dash(rest)` → `{title: g2, artist: g1, album}`.
  3. else `{title: rest, artist: folderArtist, album}`.
  - `cleanAlbum(s)`: remove a trailing `(YYYY)`/`[YYYY]` (`\s*[([]\d{4}[)\]]\s*$`) and a leading `YYYY - ` (`^\d{4}\s*-\s*`); if that empties it use `s`.
- **Song id**: `songId(artist, title) = "local_" + hex16(FNV1a64(utf8(primaryArtist(artist) + "|" + normalize(title))))`; FNV-1a 64: `h = 0xcbf29ce484222325; for b in bytes { h ^= b; h = h &* 0x100000001b3 }` (wrapping), `%016x`. Must be identical to web so ids sync. Server's `song_<16 hex>` uses SHA-256 of the same key, first 8 bytes.
- **Scan** (`scan`): walk all files; per file compare `(size, mtime)` to the index row: unchanged → keep (only update cover if a cover image appeared/disappeared and the row isn't `embedded`), else re-read; batch writes every 100 rows; remove rows for files no longer seen; record `lastScanAt` (unix s); report progress every 25 files; on permission error set `state = permission`. Rescan on launch when permission is granted. After a scan: forget all play decisions and the artwork cache. Switching folder clears the index; "Forget folder" clears index, art, meta, picks.
- **iOS equivalent (picker + bookmark)**: `UIDocumentPickerViewController(forOpeningContentTypes: [.folder])`; on pick: `url.startAccessingSecurityScopedResource()`, `let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)`; persist `data` (Keychain or file; it's not a secret but is app-private). On launch: `URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)`; if `stale` re-create and re-save the bookmark; `startAccessing...`; if resolving or access fails → `FolderState.permission`/`repick` (ask again). Enumerate with `FileManager.enumerator(at:includingPropertiesForKeys: [.isDirectoryKey,.fileSizeKey,.contentModificationDateKey,.ubiquitousItemDownloadingStatusKey])`. For iCloud Drive folders, items may be evicted (`NSFileProviderService`): call `FileManager.startDownloadingUbiquitousItem` and coordinate with `NSFileCoordinator` before reading; treat not-downloaded files as unplayable until downloaded.
  Keep the access open while scanning/playing (scope handle held by an actor); playing uses `AVURLAsset(url: fileURL)` (no object URL step). Bluetooth/CarPlay: playing from a security-scoped URL works while the scope is open.
  States: `none` (no folder), `ready`, `permission` (bookmark stale/denied: needs a tap on "Allow access" → re-present picker), `repick`.
  Limit: a long scan in background needs `BGProcessingTask`; do foreground only, resumable by the `(size,mtime)` check.
- **Play decision** (`prepareLocal`, `localUrl`, `needsDecision`, `folderActive`): `folderActive = state == ready && sourceOn("local")`. For a track (non-`local_` id): get the enabled order, `ahead = sources before "local" that are youtube or connected libraries`; if any `ahead`, ask whether they have the song (the web calls `/source?only=ahead` and treats success as "server has it"); only if none of them has it, look in the folder: `fileFor(want)`; `decisions[videoId] = fileURL | nil` (LRU of 40, revoke after 60 s). On device: `LocalFolderSource.fileFor(track)` is just one more entry in the unified resolver loop (3.1.2) at its position in the priority list. `skipLocal(videoId)` = a file that failed to play is excluded this session and the next source plays it (1.6 step 1). `invalidateLocal` on source/pick changes and when the priority order changes.
- **Matching** (`candidates`, `fileFor`): see 5.4; picks (`Pick = picked(id) | off`) stored in `picks` store keyed by the song's `videoId`; `fileFor`: `local_*` ids → `byId`; `picks.off` → nil; `picks.picked(id)` → `byId[id]`; else best candidate with score `>= 0.82`.
- **`localApi`** (`LibraryApi` for the folder): `search(q)`: words = normalized words; hit if every word is in `normTitle + " " + normalize(artist) + " " + normalize(albumArtist) + " " + normalize(album)`; sort by `score = normTitle==nq ? 3 : startsWith ? 2 : contains ? 1 : 0` desc then `title.localizedCompare`; unique by `id`; **first 30**. `match(videoId)`: want = the folder row (for `local_`) or the track; candidates with score `>= 0.5`, unique by id, first 30, each `{track, score, live: looksLive(title, album)}`; `current` = picked id, or the first candidate with score `>= 0.82` (auto), nil if off. `setMatch` throws "That file isn't in the music folder any more" if the id isn't indexed. `clearMatch(mode)`.
- `randomFolderTracks(n)`: n random rows without repeats (home page).
- **Artwork** (`artFor`): embedded → bytes from the `art` store; else the cover file bytes. On iOS: embedded art extracted at scan time into `Application Support/folder-art/<hash>.jpg` (downscaled to <= 600 px); cover file read from the folder on demand.

---

## 5. Matching and library logic (port to Swift)

### 5.1 `normalize`

Regexes (case-insensitive `i`, Unicode `u`):
```
BRACKETS    = [(\[][^)\]]*(official|video|audio|lyric|lyrics|visuali[sz]er|remaster(ed)?|explicit|clean|hd|hq|4k|mv|m/v|feat\.?|ft\.?|with |prod\.?|from |version|edit)[^)\]]*[)\]]     (global)
FEAT        = \s+(feat\.?|ft\.?|featuring)\s+.*$
DASH_SUFFIX = \s+-\s+(\d{4}\s+)?remaster(ed)?.*$|\s+-\s+(radio|single|album) (edit|version).*$
NON_ALNUM   = [^\p{L}\p{N}]+                     (global)
```
Pipeline: `t = replace(BRACKETS, " ")` → `replace(FEAT, "")` → `replace(DASH_SUFFIX, "")` → `lowercased()` → replace `"&"` with `" and "` → remove `" - topic"` → `replace(NON_ALNUM, " ")` → split on whitespace, drop empties, join with `" "`.
Swift: `NSRegularExpression(pattern:, options: [.caseInsensitive])`. `[^)\]]` inside a character class needs the `]` escaped (as written). The FEAT/DASH_SUFFIX `$` are end-of-string (no `.anchorsMatchLines`).
`primaryArtist(s)`: `first = s.split(on: [",", ";", "/"])[0]`, then split on `" & "` → `[0]`, then split on `" x "` → `[0]`; `normalize(first)`.

### 5.2 `similarity(a, b)` (both already normalized)

`""` either → 0. `a == b` → 1. If one contains the other: `0.7 + 0.25 * (short.length / long.length)` where `(short, long)` by `a.length < b.length` (equal length → `b` is short; harmless). Else token Jaccard on `split(" ")` sets: `|∩| / |∪|` (0 if `|∪| == 0`).
**Length unit**: web uses UTF-16 length, server uses UTF-8 bytes; identical for ASCII; the device client should use **`utf16.count`** (web parity: both clients match the same local folder).

### 5.3 `scoreUnclamped(wantTitle, wantArtist, wantDuration, candTitle, candArtist, candDuration)`

```
wt = normalize(wantTitle);  ct = normalize(candTitle);  title = similarity(wt, ct)
wa = primaryArtist(wantArtist);  caFull = normalize(candArtist)
artist = (wa != "" && caFull.contains(wa)) ? 1.0
       : max( similarity(wa, primaryArtist(candArtist)),  (wa != "" && ct.contains(wa)) ? 0.8 : 0 )
s = title*0.6 + artist*0.4
if both durations present:
    diff = |want - cand|
    if diff <= 3 { s += 0.1 } else if diff > 20 { s -= 0.25 }
    s -= min(diff, 30) * 0.002
```
`score = clamp(s, 0, 1)` (server also has `score`). Constants: weights **0.6 / 0.4**, artist-in-title **0.8**, duration bonus **+0.1** (<=3 s), penalty **-0.25** (>20 s), slope **0.002/s capped at 30 s**.

### 5.4 `rank` and `looksLive`

```
rank(want{title,artist,album?,duration?}, cand{title,artist,albumArtist?,album?,duration?}) -> (score, order)
  s(artist) = scoreUnclamped(want.title, want.artist, want.duration, cand.title, artist, cand.duration)
  base  = max(s(cand.artist), cand.albumArtist != nil ? s(cand.albumArtist) : -inf)
  order = base
  if want.album && cand.album: order += 0.15 * similarity(normalize(want.album), normalize(cand.album))
  if looksLive(cand.title, cand.album) && !looksLive(want.title, want.album): order -= 0.2
  return (clamp(base, 0, 1), order)
```
Sort candidates by `order` desc; **accept an automatic match when `score >= 0.82` (`MATCH_THRESHOLD`)**; candidate list for manual pick keeps `score >= 0.5`, first 30.
`LIVE_WORDS` (case-insensitive): `\b(live|concert|tour|festival|session|sessions|unplugged|bootleg|in concert|acoustic)\b|\b\d{4}[.\-/]\d{2}[.\-/]\d{2}\b|\b\d{2}[.\-/]\d{2}[.\-/]\d{4}\b`. `looksLive = match(title) || (album != nil && match(album))`.

**Folder candidate pre-filter** (`candidates`): `wt = normalize(want.title)`; empty → none; keep rows where `r.normTitle == wt` **or** (`wt.length >= 3 && r.normTitle.length >= 3 && (r.normTitle.contains(wt) || wt.contains(r.normTitle))`); rank; sort by `order` desc.

**Library match thresholds (server libraries; port for Plex/Jellyfin on device)**: Plex `MATCH_THRESHOLD = 0.82`; Jellyfin `0.82`; `MATCH_SEARCH_LIMIT = 50` hits per search; Plex negative-match TTL **3 days** (`NEGATIVE_TTL = 259200`), `MATCHER_VERSION = 2` (matches stored with an older version are redone unless manual). Search order for candidates: search `normalize(title)` first (limit 50); if no hits, search `primaryArtist + " " + normalizedTitle`; Jellyfin additionally tries the raw title if it differs from the normalized one ("Don't" vs "dont"), between the two. Manual picks (`manual = true`) always win and persist; "off" is a stored negative with `manual = true`.
**Resolver thresholds** (artist/title → YouTube): `THRESHOLD = 0.62` (song search, limit 8, query `"<artist> <title>"`); second attempt with `"<primaryArtist> <normalize(title)>"` if it differs; then a **video** search (limit 10) held to `VIDEO_THRESHOLD = 0.8`; remembered in `lookup_cache(key = primaryArtist|normalize(title), video_id, created_at)`; a "no match" is cached **7 days** (`NEGATIVE_TTL = 604800`) unless `force`. Score used here is the clamped `score` with durations.
**`name_key(track) = primaryArtist(artist) + "|" + normalize(title)`** dedupes recommendations and cross-library hits.
**Library search** (`search_library`): words = `normalize(query)` split; keep results whose haystack contains **every** word; dedupe by `name_key`; truncate to `limit`.

### 5.5 Deferred ids (matched when they play)

`spotify_<22>`, `song_<16 hex>`, `local_<16 hex>` (not in this device's folder) have no YouTube video. When first needed (play, radio seed) resolve with the resolver above (`deferred_youtube_id`), remember the result (`lookup_cache`) and on success fill the missing thumbnail and set `liked.status = matched` if it was `deferred`. If YouTube is off the match is searched in the other library sources (`resolve_song` → `sources::best_match`).

### 5.6 `library.ts` logic

State: `ids: Set<String>` of all liked videoIds (drives filled hearts), `loaded`. `loadLibraryIds()` ← `library/ids`. `setLiked(track, liked)`: **optimistic** local set update; call `PUT /tracks/{id}/liked {track, liked}`; response `LikedState {inLibrary, lastfmLoved?, liked}`; set from `inLibrary`; toast "Added to your library"/"Removed from your library"; on error revert and toast the message; return the state or nil. Device: local SQLite `liked` table + (if enabled and connected) Last.fm `track.love/unlove` (`prefs.loveOnLastfm`); `lastfmLoved` nil when not applicable. Library `status`: `matched | unmatched | error | manual | deferred`.

### 5.7 `serverStatus.ts` logic

`fetchStatus` single-flights `/status`; `sourceOn(status, id)` = the `prefs.sources` entry's `on` (true when absent); `youtubeOn`; `sourceConnected(status, id)`: `local` → folder `state == ready`; plex → `status.plex.connected`; jellyfin → `!!status.jellyfin?.connected`. On device `Status` is assembled locally (3.6/6): `prefs` from UserDefaults/SQLite, connectivity from stored credentials.

### 5.8 `transport.ts`, `buildInfo.ts`

Connection modes (`direct`/`tailnet`), probing, token auth and the in-page Tailscale are **web-only** and are dropped. Keep: HTTP timeouts (Plex search 8 s, Plex art 15 s, Jellyfin `TIMEOUT`), retry policy (1 retry for interactive calls). `buildInfo.ts` → `Bundle.main` version/build (`BuildVersion {commit, commitShort, dirty, builtAt}`) injected by a build phase (`git rev-parse`), shown in Settings → Version.

---

## 6. `api.ts`: every function and its on-device replacement

Response shapes are in section 7. "UI" = where the web app calls it (file). Endpoints are relative to `/api`.

### 6.1 Home, browse, search (YouTube Music InnerTube `WEB_REMIX`, see the browse spec)

| Function | Endpoint, request → response | UI | On-device |
|---|---|---|---|
| `home(refresh)` | `GET /home[?refresh=1]` → `HomeFeed {shelves, continuation?}` | Home.tsx | InnerTube `browse` `FEmusic_home`; cache last good copy; `refresh` bypasses cache |
| `homeMore(token)` | `GET /home/more?token=` → `HomeFeed` | Home.tsx | InnerTube `browse` continuation (reuse `visitorData` of the session that issued the token) |
| `podcast(id)` | `GET /podcast/{id}` → `TrackPage` | Collection.tsx | InnerTube `browse` of the show/podcast page (`MPSP…`) |
| `podcastMore(id, token)` | `GET /podcast/{id}/more?token=` → `TrackPage` | Collection.tsx | InnerTube continuation |
| `discover()` | `GET /discover` → `{shelves}` | Home.tsx | InnerTube `browse` `FEmusic_explore` or local blend (recent + recommendations) |
| `search(q, signal)` | `GET /search?q=` → `Track[]` | Library.tsx, Search.tsx, Sheets.tsx | InnerTube `search` songs filter (`EgWKAQIIAWoK...` params), supports cancellation via `Task` |
| `searchVideos(q)` | `GET /search/videos?q=` → `Track[]` | Sheets.tsx | InnerTube `search` videos filter |
| `searchAll(q, filter?, signal)` | `GET /search/all?q=&filter=songs|artists|albums` → `SearchResults` | Search.tsx | InnerTube `search`; when it fails return `fallback` text and songs from libraries + audio cache (`fresh_ids`) |
| `artist(id)` | `GET /artist/{id}` → `ArtistPage` | Artist.tsx | InnerTube `browse` of the channel `UC…` |
| `artistLookup(name)` | `GET /artist-lookup?name=` → `{id?}` | Artist.tsx | InnerTube `search` artist filter, first result `browseId` |
| `browseGrid(id, params?)` | `GET /browse/grid?id=&params=` → `GridPage` | Artist.tsx | InnerTube `browse` with `browseId`+`params` |
| `radio(videoId)` | `GET /radio/{id}` → `Track[]` | (unused by pages; `queue.radio` is used) | InnerTube `next` watch playlist |
| `playlist(id)` | `GET /playlist/{id}` → `Track[]` | Artist.tsx, Collection.tsx | InnerTube `browse` `VL<id>` + continuations |
| `track(videoId)` | `GET /tracks/{id}` → `Track` | localFolder.ts | local SQLite `tracks` row, else InnerTube `player`/`next` (`song_info`: title, author, `lengthSeconds`, thumbnail) |
| `playlistInfo(id)` | `GET /playlist/{id}/info` → `{title?, artist?, thumbnail?}` | Collection.tsx | InnerTube `browse` header |
| `recommendations(videoId)` | `GET /recommendations/{id}` → `Track[]` | (not called by UI in this snapshot; autoplay uses it server-side) | `Recommender.forTrack(...)` 1.9 |

### 6.2 Playback and sources

| Function | Endpoint → response | UI | On-device |
|---|---|---|---|
| `source(videoId, {only?})` | `GET /tracks/{id}/source?kbps&opus&only=` → `SourceInfo {source, kbps?, item?}` | player.ts, localFolder.ts, Sheets.tsx | `SourceResolver.plan` + resolve without fetching audio; returns `ResolvedAudio` summary |
| `streamUrl`, `hlsUrl`, `fetchAudio` (helpers, `/stream/{id}` and `/stream/{id}/hls.m3u8`) | audio bytes | player.ts | `AVURLAsset` on the resource-loader URL / file URL (3.3) |
| `playback(ev)` | `POST /playback {sessionId, track, event, position, duration?, source?}` → `{ok, player?}` | player.ts | `PlayHistoryService.report(...)` (local SQLite + Last.fm + YouTube history ping); `player` is dropped |
| `claimPlayer(deviceId)` | `POST /player/claim {deviceId}` → `{ok}` | player.ts | **Removed** (single device). If iCloud-synced queue is added later, reintroduce |
| `missing()` | `GET /missing` → `string[]` | player.ts | local SQLite `missing` table |
| `history()` | `GET /history` → `HistoryEntry[]` | QueuePage.tsx | local SQLite `history` join `tracks` (order `played_at` desc) |
| `liked(videoId)` | `GET /tracks/{id}/liked` → `LikedState` | Player.tsx | local `liked` + Last.fm `track.getInfo userloved` (cached) |
| `setLiked(track, liked)` | `PUT /tracks/{id}/liked {track, liked}` → `LikedState` | library.ts | local upsert + Last.fm love/unlove |

### 6.3 Queue (`api.queue.*`)

All return `Queue`; all UI in QueuePage.tsx and player.ts. On device: **local `QueueStore` methods** (1.9), persisted in SQLite.

| Function | Endpoint, body | On-device |
|---|---|---|
| `get()` | `GET /queue` | `QueueStore.current` |
| `add(tracks, at)` | `POST /queue/add {tracks, at: next|end|now}` | `add(tracks, at)` |
| `replace(tracks, index)` | `POST /queue/replace` | `replace` |
| `radio(track)` | `POST /queue/radio {track}` | `startRadio(track)` (1.9) |
| `setIndex(index)` | `POST /queue/index {index}` | `setIndex` (error if out of range) |
| `move(from, to)` | `POST /queue/move` | `move` |
| `remove(uid)` | `POST /queue/remove` | `remove` |
| `clear(all)` | `POST /queue/clear {all}` | `all ? clear() : clearUpcoming()` |
| `shuffle()` | `POST /queue/shuffle` | `shuffleUpcoming()` |
| `autoplay(enabled)` | `POST /queue/autoplay {enabled}` | `setAutoplay` (drops pending auto items when off) |
| SSE `/events` (`apiFetch("/events")`) types `queue`, `import`, `profile`, `player`, `missing` | event stream | **Removed**: local publishers (Combine/`AsyncStream`) |

### 6.4 Playlists and library

| Function | Endpoint → response | UI | On-device |
|---|---|---|---|
| `playlists.list()` | `GET /playlists` → `PlaylistSummary[]` | Playlists.tsx, Sheets.tsx | SQLite |
| `playlists.get(id)` | `GET /playlists/{id}` → `Playlist` | Collection.tsx | SQLite |
| `playlists.create(name, tracks)` | `POST /playlists` → `Playlist` | Collection.tsx, Sheets.tsx | SQLite insert |
| `playlists.update(id, {name?, tracks?, append?})` | `PUT /playlists/{id}` → `Playlist` | Collection.tsx, Sheets.tsx | SQLite update |
| `playlists.remove(id)` | `DELETE /playlists/{id}` → `{ok}` | Collection.tsx | SQLite delete |
| `playlists.linked()` | `GET /linked-playlists` → `LinkedPlaylist[]` | Playlists.tsx | SQLite `linked_playlists` |
| `playlists.link(p)` | `POST /linked-playlists` → `LinkedPlaylist` | Collection.tsx | SQLite insert (`addedAt = now`) |
| `playlists.unlink(id)` | `DELETE /linked-playlists/{id}` → `{ok}` | Playlists.tsx | SQLite delete |
| `playlists.spotify()` | `GET /spotify-playlists` → `SpotifySummary[]` | Playlists.tsx, Settings.tsx | SQLite |
| `playlists.spotifyImport(url)` | `POST /spotify-playlists {url}` → `SpotifyPlaylist` | Playlists.tsx | `URLSession` read of Spotify's public embed page (first 100 songs) → local rows |
| `playlists.spotifyGet(id, refresh)` | `GET /spotify-playlists/{id}[?refresh=1]` → `SpotifyPlaylist` | Playlists.tsx | local row, re-sync when stale or `refresh` |
| `playlists.spotifyRemove(id)` | `DELETE` → `{ok}` | Playlists.tsx | SQLite delete |
| `playlists.spotifyExport(id, csv)` | `POST /spotify-playlists/{id}/export {csv}` → `SpotifyPlaylist` | Playlists.tsx, Settings.tsx | parse CSV locally (Exportify), user picks the file with the document picker |
| `playlists.spotifyExportDir(dir)` | `PUT /spotify/export-dir {dir}` → `{ok}` | Settings.tsx | **Removed** (no Downloads pickup on iOS; replace with document picker) |
| `library.liked({provider?, status?, q?})` | `GET /library/liked?...` → `LikedEntry[]` | Library.tsx | SQLite query |
| `library.jobs()` | `GET /import/jobs` → `ImportJob[]` | Library.tsx | local `import_jobs` table, updated by the importer task |
| `library.ids()` | `GET /library/ids` → `string[]` | library.ts | SQLite `select video_id from liked` |
| `library.add(track)` | `POST /library/liked {track}` → `{ok}` | (UI uses `setLiked`) | SQLite upsert |
| `library.remove(id)` | `DELETE /library/liked/{id}` → `{ok}` | Library.tsx | SQLite delete |
| `library.match(id, track)` | `POST /library/liked/{id}/match {track}` → `{ok}` | Library.tsx | SQLite update `status = manual`; `resolver.remember(artist, title, videoId)` |
| `library.rematch()` | `POST /library/rematch` → `{jobId}` | Library.tsx | background `Task` re-running the resolver on `unmatched` rows with `force = true` |
| `library.importLastfm()` | `POST /import/lastfm` → `{jobId}` | Library.tsx | Last.fm `user.getLovedTracks` paging + resolver |
| `library.syncLastfm()` | `POST /library/sync-lastfm` → `{jobId}` | Library.tsx | same, modes `pull`/`both` |
| `library.importYtMusic()` | `POST /import/ytmusic` → `{jobId}` | Library.tsx | InnerTube `browse` `FEmusic_liked_videos` (needs signed-in cookies) |
| `library.importFile(file, provider, {lazy?})` | `POST /import/file?provider=&name=&lazy=` raw body → `{jobId}` | Library.tsx | document picker + local parser (CSV/JSON/M3U/plist/zip); `lazy` creates `song_<hash>` rows with `status = deferred` |
| `library.importDeezer(userId, token?)` | `POST /import/deezer` → `{jobId}` | Library.tsx | Deezer public API `user/{id}/tracks` |
| `library.importText(content, {provider?, lazy?})` | `POST /import/text` → `{jobId}` | Library.tsx | local parser |
| `profile.get/set/resetFresh` | `GET/PUT /profile`, `POST /profile/fresh/reset` → `ProfileInfo` | profile.ts | UserDefaults + per-profile queue/history tables; `resetFresh` clears the fresh profile's history/queue and YouTube visitor id |

### 6.5 Status, settings, accounts

| Function | Endpoint → response | UI | On-device |
|---|---|---|---|
| `status()` | `GET /status` → `Status` | serverStatus.ts, App/Home/Library/Settings | `StatusProvider.snapshot()` built locally |
| `setPrefs(p)` | `PUT /prefs {Prefs}` → `Prefs` | Library.tsx, Settings.tsx | UserDefaults/SQLite; validate `sources` (each source once); changing `audioCacheHours` triggers purge (3.4) |
| `youtubeLog()`, `clearYoutubeLog()`, `youtubeLogFile()` | `GET/DELETE /logs/youtube`, `GET /logs/youtube/file` → `YtLog` / blob | Settings.tsx | local ring buffer of YouTube requests (`YtLogEntry`), exported with `ShareLink` |
| `updateYtdlp()` | `POST /ytdlp/update` → `{output, version?}` | Settings.tsx | **Removed**; replace with "Check for resolver updates" (remote config of InnerTube client versions) |
| `setYtCookie(cookie)` | `PUT /ytmusic/cookie {cookie}` → `{ok, account?}` | Settings.tsx | store cookie in Keychain after verifying via InnerTube `account/account_menu` |
| `importYtFromBrowser(keepInSync, browser?)` | `POST /ytmusic/import-browser` → `{ok, browser, account}` | Settings.tsx | `WKWebView` sign-in to `accounts.google.com`, read cookies from `WKHTTPCookieStore`; "keep in sync" = refresh on launch/6 h |
| `syncYt()` | `POST /ytmusic/sync` → `{ok, synced}` | Settings.tsx | re-read `WKWebView` cookies |
| `deleteYtCookie()` | `DELETE /ytmusic/cookie` | Settings.tsx | delete Keychain item |
| `setLastfmKeys(apiKey, apiSecret)` | `PUT /lastfm/keys` → `{ok}` | Settings.tsx | Keychain |
| `lastfmLogin(callback)` | `GET /lastfm/login?callback=` → `{url}` | Settings.tsx | build `https://www.last.fm/api/auth/?api_key=&cb=` with `ASWebAuthenticationSession` and callback scheme `ytp://lastfm` |
| `lastfmSession(token)` | `POST /lastfm/session {token}` → `{ok, username}` | OAuthReturn.tsx | Last.fm `auth.getSession` (md5-signed) |
| `lastfmDisconnect()` | `DELETE /lastfm` | Settings.tsx | delete Keychain items |
| `plexPin()` | `POST /plex/pin` → `{id, code, authUrl}` | Settings.tsx | `POST https://plex.tv/api/v2/pins?strong=true` (headers `X-Plex-Product: ytp`, `X-Plex-Client-Identifier: <uuid>`, `Accept: application/json`); `authUrl = https://app.plex.tv/auth#?clientID=<cid>&code=<code>&context[device][product]=ytp` opened in `ASWebAuthenticationSession` |
| `plexPinCheck(id)` | `GET /plex/pin/{id}` → `{authorized}` | Settings.tsx | `GET plex.tv/api/v2/pins/{id}`; `authToken` non-empty → store account token in Keychain |
| `plexServers()` | `GET /plex/servers` → `PlexServer[]` | Settings.tsx | `GET plex.tv/api/v2/resources?includeHttps=1&includeRelay=1` with account token; filter `provides` contains `server`; map `connections{uri, local, relay}`, `accessToken`, `owned`, `clientIdentifier`, `name` |
| `plexSetServer(url, token)` | `PUT /plex/server {url, token}` → `{ok}` | Settings.tsx | Keychain + UserDefaults; test with `GET {url}/identity` |
| `plexDisconnect()` | `DELETE /plex` | Settings.tsx | delete credentials + clear `plex_matches` |
| `plexSearch(q)` | `GET /plex/search?q=` → `Track[]` | Sheets.tsx via `libraryApi` | `GET {url}/hubs/search?query=&limit=15&includeCollections=0` (`Accept: application/json`, `X-Plex-Token`, 8 s); take hubs with `type == "track"`; map metadata → `Track(videoId: "plex_<ratingKey>", thumbnail: art url)` |
| `plexMatch(videoId)` | `GET /plex/matches/{id}` → `PlexChoice` | Sheets.tsx | `PlexSource.choice(track)` from SQLite `plex_matches` + `candidates` (5.4) |
| `plexSetMatch(videoId, ratingKey)` | `PUT /plex/matches/{id} {ratingKey}` → `{ratingKey}` | Sheets.tsx | `GET {url}/library/metadata/{ratingKey}`; store as manual match; clear missing |
| `plexClearMatch(videoId, mode)` | `DELETE /plex/matches/{id}?mode=off|auto` → `{ok}` | Sheets.tsx | `off`: store negative with `manual`; `auto`: delete row |
| `jellyfin.connect(url, user, pw)` | `PUT /jellyfin/server` → `JellyfinInfo` | Settings.tsx | `GET {url}/System/Info/Public` (verify `Id`), `POST {url}/Users/AuthenticateByName {Username, Pw}` with header `Authorization: MediaBrowser Client="ytp", Device="iPhone", DeviceId="<uuid>", Version="<app>"` (also `X-Emby-Authorization`); store `AccessToken`, `User.Id`, `ServerName`; `normalize_url`: trim, add `http://` if no scheme, strip trailing `/`, reject non-http(s) |
| `jellyfin.disconnect()` | `DELETE /jellyfin` | Settings.tsx | delete credentials and matches |
| `jellyfin.search(q)` | `GET /jellyfin/search?q=` → `Track[]` (`jf_<id>`) | Sheets.tsx | `GET {url}/Users/{userId}/Items?searchTerm=&Limit=25&IncludeItemTypes=Audio&Recursive=true&Fields=...` **[external params; the server's `items()` helper builds them]**; headers `X-Emby-Token`/`Authorization` |
| `jellyfin.match(videoId)` | `GET /jellyfin/matches/{id}` → `LibraryChoice` | Sheets.tsx | `JellyfinSource.choice` (`mode`, `current`, candidates `score >= 0.5`, first 30) |
| `jellyfin.setMatch(videoId, itemId)` | `PUT /jellyfin/matches/{id} {itemId}` | Sheets.tsx | accept `jf_` prefix or bare 32-hex id; verify it exists; store manual |
| `jellyfin.clearMatch(videoId, mode)` | `DELETE /jellyfin/matches/{id}?mode=` | Sheets.tsx | as Plex |
| `librarySearch(q)` | `GET /sources/search?q=` → `Track[]` | (not called by UI at this commit) | `search_library` across Plex+Jellyfin(+local), word filter, dedupe by `name_key` |
| `youtubeMatch(videoId)` | `GET /tracks/{id}/youtube` → `YoutubeMatch` | Sheets.tsx | local: `self | picked | matched | none | unknown | plex | library` from `video_overrides`/`lookup_cache` |
| `setYoutubeMatch(videoId, track)` | `PUT /tracks/{id}/youtube {track}` → `YoutubeMatch` | Sheets.tsx | `set_video_override` + `resolver.remember` |
| `retryYoutubeMatch(videoId)` | `POST /tracks/{id}/youtube/retry` → `YoutubeMatch` | Sheets.tsx | clear override and negative `lookup_cache`; re-run resolver with `force` |
| `authCheck()`, `login(token)` | `GET /auth/check`, `POST /auth/login` | App.tsx, tailnet.ts | **Removed** (no server access token) |
| `libraryApi(source)` | returns `LibraryApi {search, match, setMatch, clearMatch}` for `plex|jellyfin|local` | Library.tsx, Sheets.tsx | Swift `protocol LibrarySource { search, choice, setMatch, clearMatch }` with three implementations |
| Art: `/api/art?u=`, `/api/plex/art`, `/api/jellyfin/art` | image | everywhere | `ImageCache` (`URLCache` + disk store keyed by sha256 of the URL, same host allow-list for google/ytimg/last.fm images, <= 5 MB, sniff type); Plex art: `{url}/photo/:/transcode?width=400&height=400&minSize=1&upscale=1&url=<path>&X-Plex-Token=` (path must start `/library/metadata/` and not contain `..`); Jellyfin art: `{url}/Items/{id}/Images/Primary` (fallback `/Items/{id}` → `AlbumId` image) |

### 6.6 Helper functions in `api.ts`

`isPlexId` `/^plex_\d+$/`; `isJellyfinId` `/^jf_[0-9a-f]{32}$/`; `isLocalId` `/^local_[0-9a-f]{16}$/`; `isLibraryOnlyId = plex || jellyfin`; `isSpotifyId` `/^spotify_[A-Za-z0-9]{22}$/`; `isSongId` `/^song_[0-9a-f]{16}$/`; `isDeferredId = spotify || song`
(**note**: web `isDeferredId` excludes `local_`; server `is_deferred_id` includes it: use the **server** definition on device); `libraryItem(videoId)` → `{source, itemId}` stripping `plex_`/`jf_`/`local_`; `fmtTime(sec)`: nil/non-finite → `"–:––"`, else `h:mm:ss` or `m:ss` (floor, zero-padded); `randomId()` 16 base36 chars (use `UUID().uuidString.prefix`). `bumpSourceRev`/`sourceRevs` (cache buster kept 2 h) → `invalidate(videoId)` in the resolve + asset caches.

---

## 7. Data models (Swift, `Codable`)

JSON keys are camelCase exactly as the web/server use them, so exports/imports and any future sync stay compatible. Use `JSONDecoder` default keys.

```swift
import Foundation

// ---- tracks and queue ----
struct Track: Codable, Hashable, Identifiable {
    var videoId: String
    var title: String
    var artist: String
    var album: String?
    var duration: Int?          // seconds
    var thumbnail: String?
    var id: String { videoId }
}

struct QueueItem: Codable, Hashable, Identifiable {
    var uid: String             // 12 hex chars
    var track: Track
    var auto: Bool              // added by autoplay/radio
    var id: String { uid }
}

struct Queue: Codable {
    var items: [QueueItem] = []
    var index: Int = 0
    var autoplay: Bool = true
    var version: Int = 0
    var profile: String? = "main"
}

enum InsertAt: String, Codable { case next, end, now }

enum RepeatMode: String, Codable { case off, all, one }      // native-only

// ---- browse (YouTube Music) ----
struct HomeItem: Codable, Hashable {
    enum Kind: String, Codable { case song, video, playlist, album, artist }
    var kind: Kind
    var title: String
    var subtitle: String
    var thumbnail: String?
    var videoId: String?
    var playlistId: String?
    var browseId: String?
    var track: Track?
}
struct Shelf: Codable { var title: String; var items: [HomeItem] }
struct HomeFeed: Codable { var shelves: [Shelf]; var continuation: String? }
struct TrackPage: Codable { var tracks: [Track]; var continuation: String? }
struct BrowseRef: Codable, Hashable { var browseId: String; var params: String? }
struct ArtistShelf: Codable { var title: String; var items: [HomeItem]; var more: BrowseRef? }
struct ArtistPage: Codable {
    var id: String; var name: String
    var thumbnail: String?; var description: String?; var stats: String?
    var radioPlaylistId: String?
    var topSongs: [Track]
    var songsPlaylistId: String?
    var shelves: [ArtistShelf]
}
struct GridPage: Codable { var title: String; var items: [HomeItem] }
struct SearchResults: Codable {
    var top: HomeItem?
    var songs: [Track]; var artists: [HomeItem]; var albums: [HomeItem]
    var playlists: [HomeItem]; var videos: [Track]
    var fallback: String?        // YouTube search failed: results from libraries/cache
}
enum SearchFilter: String, Codable { case songs, artists, albums }

// ---- playlists, library, imports ----
struct PlaylistSummary: Codable, Identifiable {
    var id: Int; var name: String; var count: Int; var updatedAt: Int; var thumbnail: String?
}
struct Playlist: Codable, Identifiable { var id: Int; var name: String; var tracks: [Track] }
struct LinkedPlaylist: Codable, Identifiable {
    var id: String; var title: String; var subtitle: String?; var thumbnail: String?; var addedAt: Int
}
struct SpotifyPlaylist: Codable, Identifiable {
    enum Origin: String, Codable { case embed, export }       // JSON key "source"
    var id: String; var name: String; var owner: String?; var thumbnail: String?
    var tracks: [Track]
    var source: Origin
    var exportAt: Int?; var syncedAt: Int; var note: String?
}
struct SpotifySummary: Codable, Identifiable {
    var id: String; var name: String; var owner: String?; var thumbnail: String?; var count: Int; var syncedAt: Int
}
struct LikedEntry: Codable, Identifiable {
    enum Status: String, Codable { case matched, unmatched, error, manual, deferred }
    var id: Int; var provider: String; var title: String; var artist: String
    var album: String?; var status: Status; var track: Track?
}
struct ImportJob: Codable, Identifiable {
    enum Status: String, Codable { case running, done, failed }
    var id: Int; var provider: String; var status: Status
    var total: Int; var done: Int; var matched: Int
    var error: String?; var note: String?; var startedAt: Int; var finishedAt: Int?
}
struct LikedState: Codable { var inLibrary: Bool; var lastfmLoved: Bool?; var liked: Bool }
struct HistoryEntry: Codable { var playedAt: Int; var source: String; var scrobbled: Bool; var track: Track }
struct ProfileInfo: Codable {
    enum Active: String, Codable { case main, fresh }
    var active: Active; var freshPlays: Int; var freshStartedAt: Int?
}

// ---- audio sources ----
enum AudioSource: String, Codable { case plex, jellyfin, local, cache, youtube }
enum SourceId: String, Codable, CaseIterable { case plex, jellyfin, local, youtube }   // default order = allCases
enum LibrarySourceId: String, Codable { case plex, jellyfin, local }
struct SourcePref: Codable, Hashable { var id: SourceId; var on: Bool }

struct SourceInfo: Codable {
    struct Item: Codable { var source: LibrarySourceId; var itemId: String; var title: String; var artist: String }
    var source: AudioSource
    var kbps: Int?
    var item: Item?
}
struct LibraryChoice: Codable {
    enum Mode: String, Codable { case auto, picked, off }
    struct Candidate: Codable { var track: Track; var score: Double; var live: Bool }
    var mode: Mode
    var current: String?          // item id (plex ratingKey / jellyfin item id / folder id sans "local_")
    var candidates: [Candidate]
}
typealias PlexChoice = LibraryChoice
struct YoutubeMatch: Codable {
    enum Kind: String, Codable { case selfVideo = "self", picked, matched, none, unknown, plex, library }
    var kind: Kind; var track: Track?; var missing: Bool
}

// ---- prefs and status ----
struct Prefs: Codable {
    enum LastfmSync: String, Codable { case off, pull, both }
    enum ImportPace: String, Codable { case original, normal, slow, very_slow }
    var sources: [SourcePref]
    var scrobble: Bool
    var reportYoutube: Bool
    var loveOnLastfm: Bool
    var lastfmSync: LastfmSync
    var logYoutube: Bool
    var importPace: ImportPace
    var audioCacheHours: Int      // 0 off, -1 forever, default 3, max 720
    var deezer: Bool
}
struct JellyfinInfo: Codable { var connected: Bool; var url: String?; var serverName: String?; var user: String? }
struct PlexServer: Codable {
    struct Connection: Codable { var uri: String; var local: Bool; var relay: Bool }
    var name: String; var clientIdentifier: String; var accessToken: String
    var owned: Bool; var connections: [Connection]
}
struct BuildVersion: Codable { var commit: String?; var commitShort: String?; var dirty: Bool; var builtAt: Int? }
struct Status: Codable {                  // assembled locally on device; server-only fields dropped
    struct YtMusic: Codable {
        var authenticated: Bool; var activeNow: Bool
        var source: String?; var account: String?; var syncedAt: Int?
        var syncError: String?; var expiredSince: Int?
    }
    struct Plex: Codable { var connected: Bool; var url: String?; var loggedIn: Bool; var enabled: Bool? }
    struct Lastfm: Codable { var configured: Bool; var connected: Bool; var username: String? }
    struct AudioCache: Codable { var available: Bool; var hours: Int; var files: Int; var bytes: Int64 }
    var ytmusic: YtMusic; var plex: Plex; var jellyfin: JellyfinInfo
    var version: BuildVersion?; var lastfm: Lastfm
    var deezer: [String: String?]?; var prefs: Prefs; var audioCache: AudioCache
}

// ---- diagnostics ----
struct YtLogEntry: Codable {
    var ts: Int; var kind: String; var endpoint: String; var detail: String; var origin: String
    var outcome: String; var status: Int?; var ms: Int; var attempt: Int; var error: String?
}
struct YtLogWindow: Codable {
    var requests: Int; var cacheHits: Int; var timeouts: Int; var rateLimited: Int
    var errors: Int; var avgMs: Int; var maxMs: Int
}
struct YtLog: Codable {
    struct Stats: Codable {
        var lastMinute: YtLogWindow; var last10Minutes: YtLogWindow; var lastHour: YtLogWindow
        var peakPerMinute: Int
        var byEndpoint: [[String]]    // [name, count] pairs; use a small Codable wrapper for (String, Int)
        var byOrigin: [[String]]; var repeated: [[String]]
    }
    var enabled: Bool; var backgroundGapMs: Int; var path: String?
    var stats: Stats; var recent: [YtLogEntry]
}

// ---- quality ----
enum QualityPref: String, Codable { case auto, high, normal, low }
enum AudioLevel { case high, medium, low
    static func forBudget(_ kbps: Int?) -> AudioLevel {
        guard let k = kbps else { return .high }
        return k >= 128 ? .high : k >= 64 ? .medium : .low
    }
}

// ---- local folder (index row) ----
struct FolderFileRow: Codable, Hashable {
    var path: String; var id: String
    var title: String; var artist: String; var albumArtist: String?; var album: String?
    var duration: Int?; var codec: String?; var size: Int64; var mtime: Int64
    var normTitle: String; var normArtist: String
    var cover: String?            // "embedded" | relative cover path | nil
}
enum FolderPick: Codable { case picked(id: String), off }           // encode as {mode:"picked",id} / {mode:"off"}
struct FolderState: Codable {
    enum State: String, Codable { case none, ready, permission, repick }
    var state: State; var name: String?; var tracks: Int
    var scanning: Bool; var scanned: Int; var lastScanAt: Int?; var error: String?
}

// ---- playback engine (native-only) ----
struct ResolvedAudio { /* see 3.2 */ }
struct PlayerSnapshot {
    var playing: Bool; var buffering: Bool
    var position: Double; var duration: Double
    var source: AudioSource?
    var buffered: [ClosedRange<Double>]
    var streamKbps: Int?; var qualityBudget: Int?; var netKbps: Int?
}
```
Notes: `Track.duration` is `Int` (server `u32`); `SpotifyPlaylist.source` JSON key is `source` (Swift property name must not collide with the `source` meaning elsewhere: keep the `Origin` enum). `YoutubeMatch.kind` raw `"self"` needs the `selfVideo` case mapped as shown. `byEndpoint` is `[[String, number]]` in TS (heterogeneous tuples): decode with a custom `Codable` pair type. `LikedEntry.status` has the five states listed (`deferred` = added without lookup). `Status` drops `ytdlp`, `tailscale`, `publicUrl`, `spotify.exportDirs`.

SQLite tables (suggested, GRDB): `tracks(video_id PK, title, artist, album, duration, thumbnail)`, `queue(profile PK, json)`,
`liked(id PK, video_id, provider, title, artist, album, status, added_at)`, `history(id, video_id, played_at, source, scrobbled, yt_reported, profile)`,
`playlists`, `playlist_tracks`, `linked_playlists`, `spotify_playlists`, `lookup_cache(key PK, video_id NULL, created_at)`,
`video_overrides(video_id PK, target_id, at)`, `plex_matches(video_id PK, matched, rating_key, part_key, codec, title, artist, checked_at, manual, version)`,
`jellyfin_matches` (same shape with `item_id`), `folder_picks(video_id PK, mode, id)`, `missing(video_id PK, reason, at)`, `cache_entries(video_id PK, path, bytes, kbps, itag, created_at)`, `settings(key PK, value)`.

---

## 8. Test plan

### 8.1 Unit tests (no device, no network) — XCTest/Swift Testing

Run them in a Swift package target `YTPCore` (macOS-runnable `swift test`) so CI does not need a simulator.

1. **Format selection** (`FormatPicker`): feed canned `adaptiveFormats` JSON fixtures (record real responses once, strip URLs): 
   - picks 140 for `nil`, `128`, `192`, `320` budgets; picks 141 over 140 only when present and budget `nil` or `>= 256`; picks 139 for `96`/`48` only if the "139 ok" feature flag is on, else 140; never returns an `audio/webm` or `video/*` format; ignores formats with only `signatureCipher` when the decoder is absent; falls back to itag 18 only when no `audio/mp4` format exists; handles `contentLength` as string. `AudioLevel.forBudget` boundaries: 63→low, 64→medium, 127→medium, 128→high, nil→high.
   - `QualityBudget`: `computeBudget` for estimates 0.. (e.g. estimate 90 → half 45 → 48; 200 → 100 → 96; 300 → 150 → 128; 800 → 400 → 320; 1300 → 650 ≥ 640 → nil; nil → nil); `high/normal/low` constants; `reportSpeed` EMA (est 1000, new 500 → `0.6*500+0.4*1000 = 700`; est 500, new 1000 → `0.3*1000+0.7*500 = 650`); `reportStall(130)` caps at 91; return value true only for auto with `budget < streamKbps`; 30-minute expiry of the saved estimate; interface-change reset.
   - Plex/Jellyfin URL builders: `plex_bitrate` table (nil→320, 300→256, 255→192, 100→96, 10→64) and the `build_stream_url` cases already in the Rust tests (mp3 direct, flac direct at 5000, flac at 200 → mp3 192, alac nil → mp3 320 transcode); iOS direct-list differences (opus/vorbis → transcode).
2. **Matching scoring** (port the Rust tests verbatim and add):
   - `normalize("Blinding Lights (Official Video)") == "blinding lights"`, `"Song Name feat. Someone" → "song name"`, `"Hey Jude - Remastered 2015" → "hey jude"`, `primaryArtist("Daft Punk, Pharrell Williams") == "daft punk"`, `normalize("Artist - Topic")`, `"Rock & Roll" → "rock and roll"`, non-Latin letters kept (`"Björk"`, `"米津玄師"`).
   - `score("Get Lucky","Daft Punk",248,"Get Lucky (feat. Pharrell Williams)","Daft Punk, Pharrell Williams",249) > 0.9`; `score("Get Lucky","Daft Punk",248,"Lose Yourself","Eminem",320) < 0.3`; closer duration ranks first (`A Forest` 355 vs 355 vs 361, both `> 0.95`, exact greater).
   - `similarity`: equal → 1; containment `0.7 + 0.25*ratio` (e.g. "love" vs "love me do" = `0.7+0.25*4/10 = 0.8`); Jaccard (`"a b c"` vs `"b c d"` = 0.5); empty → 0; UTF-16 vs grapheme length with an emoji string (decide and pin).
   - `rank`: prefers same album (`+0.15*sim`), penalises live (`-0.2`) unless the wanted is live; uses album artist when higher; clamps base to `[0,1]`.
   - `looksLive`: `"A Forest (Live)"`, album `"Bestival Live 2011"`, `"2008.12.13 West Hollywood, CA"`, `"The 1985 European Tour"` → true; `"Alive"`/`"Alive & Well"` → false.
   - `songId(artist,title)` golden values computed from the TS implementation (generate 20 pairs once in a node script and commit the expected `local_` ids) → proves FNV-1a parity; same for `song_` (SHA-256) vs the Rust `song_id` test.
   - `fromPath` table: `"Artist/Album (2001)/01 - Title.mp3"`, `"Artist - Title.flac"`, `"50 Cent - In Da Club.mp3"` (keeps number), `"1-02 Title.mp3"`, `"07 Title.mp3"`, `"CD1"` folder skipped, `"A_B.mp3"`.
   - Folder candidate pre-filter and `localApi.search` ordering (score 3/2/1).
3. **Cache retention** (`AudioCacheIndex` with an injected clock and in-memory filesystem):
   - `fresh`: hours 3 → fresh at 2h59, stale at 3h01; hours 0 → never fresh and `tee` returns nil; hours -1 → always fresh; `normalize(9999)` → 720; `normalize(-5)` → 0, `-1` stays.
   - purge: with ttl 3 h deletes at `> 3h30` (grace), not at 3h15; forever never deletes `.m4a`; `.part/.tmp` deleted after 1 h idle; the file of the *current/next* item is never purged; lowering hours purges immediately.
   - `Part.add` tests ported from `audiocache.rs` (out-of-order overlapping, single full response, gap not complete, only reported complete once); `MAX_SOURCE_BYTES` guard; `total` change starts a new part.
   - `file_stem`/`safe_name`: `Artist - Title [id]`, `/ \ |` → `-`, `:` → ` -`, `"` → `'`, drop `<>?*`, collapse whitespace, trim dots; 150-byte truncation at a UTF-8 char boundary; empty label → `[id]`; `cached_id` round-trip incl. titles containing brackets (`"Song [Live] [dQw4w9WgXcQ].m4a"` → id from the **last** `[`).
   - `cache_ok`: budget nil/128/130 true for a 130-kbps file; 96 false.
4. **Queue ops** (port `queue.rs` tests and extend): `insert_positions` (`a,b` + auto `r1,r2` + `c` at end → `a,b,c,r1,r2`; `n` next → `a,n,b,c,r1,r2`; `now` sets current), `move_keeps_current` (index 1, move 2→0 → current `b`), plus: remove before/at/after index, remove the last item (index clamps), `clearUpcoming`, `shuffleUpcoming` leaves `items[0...index]` unchanged and is a permutation (seeded RNG injection), `append_auto` dedupes by videoId, `autoplay(false)` drops only pending auto items after the current one, `autofill` trigger table (remaining 0,1,2 → fill; 3 → no; autoplay off → no; empty queue → no), `recommend` interleave (2:1) with exclusions and `name_key` dedupe, radio seeds `[track] + 30`.
5. **Player state machine** (`PlayerEngine` with a fake `AudioBackend` protocol): `previous()` 4 s rule; `next` at end → pause + toast only if `!auto`; `failedInARow` reaches 3 → stops (not skips); resets at `currentTime >= 30` / ended / user action; recovery ladder order (step 0 same URL at same position, step 1 other client, then skip); a paused player never skips on error; stale callbacks (old `loadToken`) ignored; `seekTarget` shown during seek; stall thresholds (2 s mid, 5 s at start, quiet 4 s); watchdog count-once; `switchQuality` cooldown 20 s and `currentTime > 10` rule; preload triggers (fully loaded, `< 60 s` remaining, or up next changed while playing); preload not redone for the same key.
6. **Resolver plan** (`SourcePlan`): port `plan` cases: own source first even when off; library-only never gets youtube; `local` excluded server-side but included client-side at its position; `complete()` appends missing sources on; legacy prefer-plex; `validate` rejects duplicates/missing; `not_found_message` formatting ("Not found in Plex, Jellyfin or YouTube").
7. **Error classifiers**: `video_gone`/`rate_limited` strings from `missing.rs` (and the InnerTube `playabilityStatus` mapping 3.2.4) including the "Video unavailable. This content isn't available, try again later." case → rate limited, not gone.
8. **Parsers**: `Mp4Index.parse`/`playlist` against the Rust fixture (`ftyp 24 + moov 108` → `init_len 132`, segments `[(188,5000,10.0),(5188,4000,9.5)]`, `index_end 188`, playlist lines, truncated sidx → nil, WebM header → nil); `simple_range`/`chunks`/`range_start` tables (including `bytes=-500` → nil, multi-range → nil, `9-3` → nil); live playlist rewriting and parsing (only if local HLS/live follow is implemented); `strip_id3` fixture.
9. **Matching algorithm determinism**: golden JSON of 200 (want, cand) pairs generated by the TS `rank` and compared in Swift within `1e-9`.

### 8.2 Contract tests against recorded fixtures (no network)

Record `/player` responses once per client (`ANDROID_VR`, `IOS`, `VISIONOS`, TV embedded) for: a normal song, a Premium-only 141 song, an age-gated video, a private video, a livestream, a region-blocked video, a rate-limited response. Store (with URLs and visitor data redacted) under `Tests/Fixtures/`. Assert the classifier and the picker output. Re-record monthly; fixtures going stale is the early-warning that the clients changed.

### 8.3 Live-network checks (opt-in, `YTP_LIVE=1`, run before releases and nightly in CI on a Mac runner)

1. **Resolve a known id to a playable AAC URL and HEAD it.** Use a stable, long-lived, embeddable track (e.g. an official audio upload that is unlikely to be removed; keep 3 ids in the test config: a standard song `dQw4w9WgXcQ`-style, a YT Music "Topic" auto-generated track, and a ~1 h mix). For each: `resolve(id)`; assert `itag ∈ {140,141,139}`, `mime` starts `audio/mp4`, `kbps ≥ 40`, `expiresAt` in the future, `contentLength > 100_000`; then **HEAD** the URL with the resolver's headers: expect `200`, `Content-Type: audio/mp4`, `Accept-Ranges: bytes`, `Content-Length == contentLength`; then `GET Range: bytes=0-1` → `206` with `Content-Range: bytes 0-1/<total>`; then `GET Range: bytes=0-8388607` → `206` and `>= 1 MB` received; compare `Content-Length` to the format's. Assert `Content-Type`/magic bytes `ftyp` at offset 4 of the first chunk and parse `moov`+`sidx` (the `Mp4Index` parser) to confirm duration within ±1 s of `approxDurationMs`.
2. **Throughput probe**: download 3 consecutive 8 MiB ranges (2 in flight) of the mix and compute kbps; assert `> 3 × bitrate` (i.e., not throttled to ~2x as an open-ended request would be: the `n`-param/PO-token canary). Also request `bytes=0-` (open-ended) for 5 s and record the rate: expected **throttled ~2x** (documents why chunking matters). A failing probe (<1x bitrate or 403) means the active client needs a PO token → fail the build.
3. **Client ladder**: run each client separately for the same id and print which succeed (matrix). CI fails only if **all** fail; a matrix diff vs last run is posted as a warning when the preferred client changes.
4. **Expiry/re-resolve**: take a resolved URL, alter `expire` to the past? (cannot); instead test `invalidate` → second resolve returns a fresh `expire`; and the 403-then-re-resolve path using a deliberately corrupted `signature`/`sig` parameter (expect 403) → engine re-resolves and succeeds.
5. **AVPlayer end-to-end (device or simulator)**: `AVURLAsset` through the resource loader for the 4-min song: assert `asset.load(.duration)` within ±1 s of expected, status `readyToPlay` in `< 3 s` on Wi-Fi, seek to 50% completes `< 2 s`, `AVPlayerItem` reaches the end, and a cache file appears with size == `contentLength` and plays offline (airplane mode). Repeat for itag 139 (duration check: **the HE-AAC length bug canary**, expect equal to 140's duration; if it doubles, disable 139) and for the 1 h mix (time to first audio `< 5 s`; if AVPlayer visits every fragment, fall back to 3.3.C).
6. **Livestream**: resolve a known 24/7 lofi stream: assert `isLive`, `hlsManifestUrl` present, AVPlayer plays 10 s with `isLiveStream` set and no duration.
7. **Plex/Jellyfin (optional, with a test server and env credentials)**: search, `track_by_key`, direct URL `HEAD` for mp3/flac/m4a, `Range` support, transcode URL returns `audio/mpeg` (or HLS playlist) and AVPlayer plays 5 s; `X-Plex-Token` never logged.
8. **Resolver/match round trip**: `resolver.resolve("Daft Punk", "Get Lucky", 248)` returns a YouTube song with score `>= 0.62`; repeat from cache returns the same id and does not call the network (assert call count 0).
9. **Last.fm**: signature (`api_sig` md5 over sorted `key+value` + secret) against a fixed vector from Last.fm's docs; scrobble threshold simulation (duration 200 s listened 100 s → recorded; 29 s track never; 10 min track recorded at 240 s; seeks do not count).

### 8.4 On-device manual checklist (each iOS release)

Background auto-advance with screen locked for 5 tracks (AVQueuePlayer pre-inserted next item); lock-screen/Control Center/CarPlay play/pause/next/prev/scrub; AirPods double/triple tap; interruption by a phone call resumes; route change (unplug headphones) pauses; Bluetooth car stereo metadata and art; Low Data Mode; airplane mode plays cached songs; kill the app mid-song and relaunch (queue restored paused at the same track; position optionally restored); cache purge after 3 h with the app in background; Settings → Playback cache off/3 h/forever; local folder from iCloud Drive (evicted file), a stale bookmark, a deleted folder; seeking during buffering shows the tapped position until the seek completes; a track whose URL expired mid-song resumes at the same position; three bad tracks in a row stop playback with the message.

### 8.5 Acceptance gates for the playback engine

1. Cold start of a YouTube track on Wi-Fi: tap → first audio `< 3 s` (median of 10), cellular `< 5 s`.
2. Gapless: transition between two cached tracks has no audible gap (measure with a recorded tone test, < 50 ms).
3. Next-track preload begins no later than 60 s before the end; no preload competes with the current track's download.
4. After `YTP_LIVE` passes, a 30 min soak plays 10 tracks with 0 stalls on a stable network and recovers from a forced network drop of 10 s without skipping.
5. Cache: after a full play at High, the file exists with exact `contentLength`, replays offline, and is deleted between `ttl` and `ttl + 30 min` (+ next purge tick, max 10 min), never while playing.
