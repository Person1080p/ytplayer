# Round 2 review (2026-12-01)

Reviewer audit of the uncommitted round-2 work (ROUND2.md items 1–9) against the code itself: the iOS app (`ios/`),
the Rust server changes (`server/`, `git diff` + `server/src/{routes/sync.rs,services/sync/}`) and the web app (no
changes). Severity: **High** = a requirement doesn't work or data/secrets are at risk; **Medium** = wrong behaviour
in a realistic case; **Low** = hardening, edge cases.

## Fixed

| # | Sev | Area | Finding | Fix |
|---|---|---|---|---|
| F1 | High | 2 yt-dlp | `PythonAPI.literal` built the `sys.executable = "…"` bootstrap line with `JSONEncoder`, which escapes `/` as `\/`. That isn't a Python escape, so `sys.executable` became `\/private\/var\/…\/YTP.app\/YTP`. CPython's `AppleFrameworkLoader` resolves every `.fwork` extension module against `dirname(sys.executable)`, so `_ssl`, `_hashlib`, `_json`, … would fail to load on the device, `import yt_dlp` would fail in `setup`, and the app would silently use only the InnerTube ladder. The Linux check (`ytdlp-check.sh`) runs the driver directly and couldn't catch it. | `.withoutEscapingSlashes` (`Sources/YTP/YtDlp/PythonRuntime.swift`). Checked with the Linux Foundation: the default output is `"\/private\/…"`. |
| F2 | High | 4 Home | The bottom sentinel used `.task(id: pagingKey)` and `pagingKey` contained `loadingMore`. `loadMore()` sets `loadingMore = true` before its request, which changes the id, so SwiftUI **cancelled the task that had just started the request** (cancellation reaches the governor queue / URLSession). `loadingMore` went back to false, the id changed again, and the cycle repeated: page 2 never arrived. That is the reported bug, still there after round 2. | `loadingMore` removed from the key; `loadMoreIfNeeded` runs `loadMore` in an unstructured `Task` so a page that was requested completes even if the shelf scrolls away (`Sources/YTP/UI/Home/HomeView.swift`). |
| F3 | Medium | 2 yt-dlp | `Py_InitializeEx` aborts the process on a fatal error (e.g. a broken stdlib in a bad repack); it doesn't return an error. Python starts on the first YouTube resolve, so a bad bundle would crash on every play, launch after launch, instead of falling back. | Crash-loop breaker: a `UserDefaults` marker (build stamp + strike count) is written before `dlopen`/`Py_InitializeEx` and cleared on any return or throw. After two launches of the same build that died inside, Python isn't started again and the ladder is used. A new build gets another try. |
| F4 | Medium | 8 credentials | A server with Last.fm API keys but nobody signed in (env keys, `sessionKey: null`) returns a Last.fm block. The phone adopted it: it replaced its own API key and, as the key changed, **deleted its own session key**, signing the user out of Last.fm. The server meanwhile counts as "lacking" Last.fm (§6.2), so the phone should have offered its session. | When the server block has no session and the phone has one, the phone PUTs its block (server answers `stored`, or `key_mismatch` and the phone keeps its sign-in). A phone without Last.fm still receives the keys. Test `serverLastfmKeysWithoutSessionDoNotDropThePhonesSignIn`; `FakeSyncServer` now counts Last.fm as connected only with a session, like the server. |
| F5 | Medium | 7 sync | `SettingsManager.update` rewrote all 9 `prefs.*` keys on every change. A key the phone had never stored (a default) became an `INSERT`, which the trigger tracks as a fresh edit (`changed_at = now`). Changing one toggle before the first sync, or while the phone lacks a key the server has, therefore pushed the phone's **defaults over the server's real values** (e.g. `prefs.sources`, or an explicit `prefs.deezer=0` on a server that derives it from `deezer.user_id`). | Only changed fields are written (`Sources/YTPData/Store/Managers.swift`). Test `savingPrefsTracksOnlyWhatChanged`. |
| F6 | Medium | server DB safety | `Db::open` returned the sync migration's error, so any failure there (disk full, a pre-existing duplicate `playlists.uid`, …) would have **stopped the whole server from starting** on the NAS. The migration is one transaction, so a failure leaves nothing behind. | The error is logged and the server starts as before; only the sync routes fail (500) until the next start retries it (`server/src/db.rs`). Test `a_failed_sync_migration_leaves_the_database_as_it_was_and_the_server_starts` (duplicate uids make the unique index fail mid-way; asserts no sync table, trigger or setting is left and web writes still work). |
| F7 | Low | 3 governor | The hidden `WKWebView` cookie refresher (a full `music.youtube.com` page load, dozens of requests) bypasses the governor and ran even during a YouTube cooldown. | `refreshIfDue` skips while the governor is cooling down (the manual Settings button still works). |
| F8 | Low | 6 import | The imported `ytp.sqlite3` is untrusted input. | `PRAGMA trusted_schema = OFF` on the import connection, so the file's own schema can't call functions with side effects. (Reads already only touch `type='table'` names, every value is bound, writes go through `EntityCodec.validate`, no `ATTACH`.) |
| F9 | Low | server push | A pushed **deletion** of `prefs.import_pace` didn't reset the importer's in-memory pace until restart. | `set_pace` runs for any applied `prefs.import_pace` change (it reads the DB, which falls back to the default). |

Also added: `backfill_of_a_large_history_is_fast` (100 000 history rows: the whole sync migration takes 1.05 s in a
debug build, 0.33 s in release).

## Checked and fine

**1. 2x length.** `Mp4HeaderFix` rewrites the moov at the same size: `mvhd`/`tkhd`/`mdhd` durations 0 (version 0 and 1
offsets are right, including tkhd's track id + reserved), `mvex/mehd` = the sidx sum converted from the sidx timescale to
the **mvhd** timescale (the mehd's unit), version 1 when it exceeds 2^32. Room comes from dropping `udta`/`free`/`skip`
and padding with `free`. If there's no room, or 1–7 bytes of slack, it falls back to zeroing only. 64-bit box headers
(moov or children) are handled: the header is copied, and a 16-byte mvex header becomes 8 bytes, absorbed by the slack.
A second pass is a no-op, so the fix is idempotent. Plain MP4s (no `mvex`) and moov-at-end files are left alone without
reading the whole file. Stream gate: everything runs on the session's serial queue, no data byte is served before the
fix is decided (head first), and the overlay patches any range that straddles the moov, so a request at 0 never sees
unpatched bytes. The `.part` keeps YouTube's bytes. When the finished copy is repaired in place while the stream still
reads through the same inode, the overlay writes the same bytes again. A cached copy is repaired before its item is
created, and an already fixed file gets no write. The safety net (`checkedDuration` → `forwardPlaybackEndTime` when the
item reports > 1.5x the sidx length) is in place.

**2. yt-dlp.** dlopen/dlsym of plain C functions, `LoadError` for a missing framework/symbol/stdlib → ladder fallback.
GIL: released after init with `PyEval_SaveThread`, taken per call with `PyGILState_Ensure` on the same dedicated
16 MiB-stack thread, so the main actor is never blocked (the engine is an actor, calls are `async` over a
continuation). Updater: GitHub `SHA2-256SUMS` is checked before anything is written. Extraction goes to `<tag>.tmp`
with a `..` check and is then renamed. The `current` marker is written atomically and read only at the next start. A
broken update (import error) is dropped and the bundled copy is used. Nothing from the download is imported before it
is verified and installed. Repack: pinned SHA-256 inputs, sorted entries, fixed timestamps/modes, unchecked-hash
sourceless pycs with `stripdir`/`prependdir`, so the output is reproducible on a given host Python 3.13.

**3. Governor.** Every InnerTube POST/GET (metadata, `account_menu`, history ping, sts page/script) takes a slot in
`InnerTubeClient`. Stream resolves go through `governed(Composite(yt-dlp, governed(ladder)))`. The nested wrapper takes
its own slots via the task-local `ResolveSlot`, and `GovernedTransport` gates each ladder `/player` step. googlevideo
traffic (`ChunkDownloader`'s own `URLSession`, `probeTotal`, the ladder's 1-byte probe) is not throttled. Thumbnails are
outside it, as documented. Pump: highest lane first, FIFO within a lane, the nap is cancelled when a higher lane
arrives, and cancellation is handled whether it comes before or after enqueue. No lock is held across awaits (actor
reentrancy only at the nap), so there's no deadlock. Background can starve under constant foreground use, by design.
The cooldown (until/strikes/last trip) is persisted in settings and restored in `init`.

**5–9. Sync.** Every new route is inside `require_auth`. Credentials and uploads also require a configured token (412).
`Cache-Control: no-store` is set. No log line on either side contains a credential or token: the server logs paths
only, the PUT body isn't echoed, and iOS logs only entity names and error summaries. On iOS, the token and secrets are
in the Keychain only, and the tests assert no secret reaches SQLite. Uploads: 200 MiB cap checked from Content-Length
and while streaming, SHA-256 + `ftyp` before ffmpeg, one slot, 500/day, total-size cap. The part name is built only
from the 11-char validated id. ffmpeg runs without a shell, with `-protocol_whitelist file` on the uploaded input. The
output name goes through `safe_name`. Download paths come only from the in-memory index. On the phone, names go through
`safeName` + the `[videoId]` suffix, and `adoptPinned` re-checks there's no `/` and the id matches. All server SQL is
parameterized. The only `format!` SQL is the constant allowlist tuple and the trigger templates (constants). iOS
dynamic SQL interpolates only constant table names and `pragma_table_info` column names that were verified to exist.

Conflict rules: LWW per key with `MAX(now, old+1)`. A tie goes to the server, except a same-origin retry (idempotent).
A stale push is acked and its newer server state comes in the second pull (any edit that makes a push stale has a seq
past the cursor). Clock offset: `serverTimeMs − (t0+t1)/2`, stored only when RTT < 5 s, and used by the iOS triggers.
410 / `info.seq < cursor` → reconcile from 0, keeping pending rows. History: union. Rows received from the other side
get `scrobbled = yt_reported = 2`, both scrobble loops select only `= 0`, and imported rows go through the same apply,
so nothing is scrobbled twice. Playlists are ordered by `pos` both ways. First sync: equal timestamps let the server
copy win and clear `pending`. Identical playlists (name + items) are adopted while `first_done` is unset.

**Server DB.** One transaction. Idempotent: `IF NOT EXISTS`, column check, backfill only on an empty index, trigger
version, `INSERT OR IGNORE` server id. It runs after the existing ad-hoc migrations and doesn't use `user_version`, so
there's no conflict with `db.rs`. Existing routes write through `ON CONFLICT DO UPDATE` (identical prefs aren't
tracked). No `SELECT *`/positional `INSERT INTO playlists` exists, so the new `uid` column breaks nothing. A playlist
reorder (delete all items + reinsert) fires 2N small triggers that coalesce into one `sync_index` row. A cascade
delete's `items_ad` finds no parent and records nothing beyond a wasted counter bump. Growth: one index row per history
play. The web app (`web/`) is unchanged.

## Not fixed (with reasons)

| # | Sev | Finding | Why not / recommendation |
|---|---|---|---|
| N1 | Medium | yt-dlp makes several YouTube requests per resolve (watch page + one `/player` per client, ~3) under **one** governor slot, so the budget undercounts yt-dlp resolves about 3x and its internal requests aren't spaced. | Needs on-device testing of `player_skip=webpage,configs` with the VISIONOS/IOS_PRODUCER clients before changing yt-dlp's behaviour. Per-resolve gating still bounds it (≤ 4 resolves/video/10 min, spacing between resolves, cooldown on refusal). |
| N2 | Low | After yt-dlp gets a **bot check**, `CompositeStreamResolver` falls back to the ladder (up to ~3 spaced `/player` calls) before the outer governed resolve reports the refusal. A hard 429 trips the shared `RateGate`, so the ladder fails fast there. | Documented as intentional (the ladder has its own visitor id). Revisit if bot checks persist on device. |
| N3 | Medium | Credential 3-way rule: when the server **disconnects** a service (null block) and the phone still has it, the phone PUTs it back, reconnecting the server against the user's choice (§6.3 specifies "null → push" regardless of the fingerprint). | Telling "disconnected on the server" apart from "never had it" needs a second, local fingerprint per service, which is a contract change. Workaround: disconnect on both sides, or turn off "Use the server's sign-ins". |
| N4 | Low | The phone sends `Authorization: Bearer` on the probe to each configured address. A LAN address like `http://192.168.1.10:8080` probed on a **foreign** Wi-Fi sends the token to whatever host has that IP there. | Same exposure as the web app's cookie for that origin. Recommend the Tailscale (`100.x`/`*.ts.net`) address, or https, as the only address used away from home, and a long random token. |
| N5 | Low | The second pull of each run downloads the phone's own just-pushed changes again (origin = this device) and re-applies them (a playlist rewrites its items). | Correct, just wasteful. It could be skipped when `origin == deviceId && changedAt == local.changedAt && !pending`. |
| N6 | Low | "Replace" import deletes with triggers live, so keys absent from the file become pending tombstones and are pushed. If the file is older than the server, that **deletes newer server rows** (e.g. recent history). | It is the documented meaning of Replace (§5.4). The UI should warn that Replace also affects the server when sync is on. |
| N7 | Low | `Mp4HeaderFix` doesn't touch an `edts/elst` whose segment duration claims the full length. | YouTube's DASH audio has no edit list. The `forwardPlaybackEndTime` safety net covers it if one ever appears. |
| N8 | Low | The yt-dlp updater trusts GitHub for both the zip and `SHA2-256SUMS` (integrity, not authenticity). `SHA2-256SUMS.sig` isn't verified. | That needs a GPG/minisign verifier in the app. Updating is a manual action in Settings. |
| N9 | Low | Plays that a phone pushes to the server use `yt_reported = 2`, so the server never reports them to YouTube history, and vice versa (each device reports its own plays). | By design (§4.4). |

## Test results

- `cd ios && ./scripts/check.sh --ios`: passes: Linux build and every test suite green (YTPDataTests 166, incl. the 2 new ones), IPA built and repacked (yt-dlp 2026.11.23, Python 3.13.17, 19.9 MB).
- `cd server && cargo test`: 92 passed (incl. the 2 new migration tests).
- `ios/scripts/sync-e2e.sh`: passes: 13 curl checks against the real release server, plus `SyncServerE2E` (3 tests).

## Server deploy checklist (the migration runs on the real NAS database at the next start)

1. **Back up the database first**, with the app stopped so the WAL is checkpointed:
   stop the `ytp` app, then copy `ytp.sqlite3` **and** `ytp.sqlite3-wal`/`-shm` if present (or, while it runs:
   `sqlite3 ytp.sqlite3 ".backup ytp-pre-sync.sqlite3"`). Keep the copy until sync has been used for a while.
2. Check free disk space: the backfill adds one `sync_index` row per liked song, playlist, linked/Spotify playlist,
   history play and synced pref (about 100 bytes each plus indexes, e.g. about 15 MB for 100k plays). It runs in one
   transaction, so the WAL briefly grows by about the same amount.
3. Deploy the new image and start it. Watch the log for `sync: setting up change tracking failed`. If it appears, the web
   app works as before but sync is off: send the error. Expected start-up delay: well under a second for 100k plays
   (0.33 s measured in release).
4. Verify: `curl -H "Authorization: Bearer $YTP_ACCESS_TOKEN" http://<nas>:8080/api/sync/info` returns `protocol: 1`, a
   `serverId` and `seq` > 0 (the backfill count). The web app's library, playlists (create, rename, reorder, delete),
   likes and history all behave as before.
5. Sign-ins and uploads need `YTP_ACCESS_TOKEN` to be set (use ≥ 32 random characters). Optional env:
   `YTP_SYNC_UPLOADS=0` turns uploads off, and `YTP_SYNC_CACHE_MAX_GB` (default 50) caps the cache directory. For an
   offline library on the phone, set web Settings → Playback → Keep cached songs → Forever.
6. On the phone: set the server address (prefer the Tailscale https/`100.x` address), the token, then "Sync now".
   First sync with an imported DB: equal timestamps clear the imported rows without pushing them back.
7. **Rollback:** the old binary runs fine on the migrated DB (the changes are additive, and the triggers only write the
   sync tables), so you can simply redeploy the previous image. To remove the change tracking completely (with the app
   stopped):
   ```sql
   DROP TRIGGER IF EXISTS playlists_uid;
   -- and every sync_* trigger:
   SELECT 'DROP TRIGGER ' || name || ';' FROM sqlite_master WHERE type='trigger' AND name LIKE 'sync\_%' ESCAPE '\';
   DROP TABLE IF EXISTS sync_index; DROP TABLE IF EXISTS sync_counter;
   DELETE FROM settings WHERE key IN ('sync.server_id','sync.triggers_version');
   DROP INDEX IF EXISTS playlists_uid; DROP INDEX IF EXISTS history_key;   -- playlists.uid itself can stay
   ```
   A later re-deploy recreates everything, with a new backfill and a new server id (the phone then does a first-sync
   merge, which is safe).
