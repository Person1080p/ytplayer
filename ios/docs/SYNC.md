# YTP Music: server sync contract (ROUND2 items 5–9)

Status: design, 2026-12-01. Two agents build this in parallel: **S** (Rust server, `server/`) and **I** (iOS, `ios/`). Each must be able to finish without talking to the other: this file is the only contract. If something here is ambiguous, pick the reading that keeps the wire format in §3 unchanged and leave a note in your hand-back.

Source of truth for the existing code: commit d8530fd (`server/src/db.rs`, `routes/mod.rs` auth middleware, `routes/{library,playlists,settings,profile}.rs`, `services/audiocache.rs`; iOS `YTPData/Store/*`, `YTPData/Library/*`, `YTPPlayback/Cache/*`, `YTP/Platform/KeychainSecretStore.swift`).

Contents: §0 decisions · §1 connection and discovery · §2 change tracking (shared SQL) · §3 wire protocol and endpoints · §4 two-way sync algorithm · §5 database import · §6 credential sync · §7 audio cache sync · §8 server work split · §9 iOS work split · §10 tests · §11 security review · §12 open questions.

---

## 0. Key decisions

| # | Decision | Why |
|---|---|---|
| D1 | **State-based sync with a server-issued monotonic cursor.** Each side keeps a `sync_index` table: one row per synced entity key with `seq`, `changed_at`, `deleted`. **SQLite triggers** keep it current on both sides, so every writer (web handlers, importers, the Last.fm daily sync, iOS managers) is tracked without touching handler code. Pull = "rows of `sync_index` with `seq > cursor`", returned with the row's *current* data. Push = the phone's pending rows. | The web app and its handlers stay unchanged. Deletes become tombstones (`deleted=1`). Coalescing is free: a key appears at most once. |
| D2 | **Conflict rule: last writer wins per entity key, by `changed_at` in server-clock milliseconds.** The phone converts its clock to server time with an offset it measures on every contact. Each new write gets `changed_at = MAX(now, previous changed_at of that key + 1)`, so an edit made after seeing a state always beats that state, whatever the clocks say. Ties go to the server. History is append-only (a union); its only deletes are tombstones from "reset fresh profile". | Robust to phone/NAS clock skew and to offline edits on both sides, with no vector clocks. |
| D3 | **Stable identities.** `liked`: `(provider, provider_id)` (already UNIQUE). Playlists: a new random `uid` (32 lowercase hex) column on both sides. Linked playlists: YouTube id. Spotify playlists: Spotify id. History: `(profile, video_id, played_at)`. Settings: the key. Tracks are not an entity: they travel inside the rows that reference them. | Local autoincrement ids differ between the two databases. |
| D4 | **Settings sync is an allowlist** of 8 shared prefs (§2.4). Device-specific values (`prefs.audio_cache_hours`, `device.*`, queue, profile, sign-ins) are never synced as settings. | The queue is excluded by ROUND2. The phone's cache retention is its own business. |
| D5 | **Import = merge by default**, using the same apply code and LWW rule as sync. "Replace" is offered as an option. The YouTube cookie is never imported or synced. | Merging is safe to run twice and never loses data that exists only on the phone. |
| D6 | **Credentials: server → phone**, only through `GET /api/sync/credentials`, which **refuses unless the server has `YTP_ACCESS_TOKEN` set**. Phone → server is allowed only for a service the server has no sign-in for (`PUT`, same rule). A 3-way fingerprint rule stops the two sides overwriting each other (§6). The phone stores credentials in the Keychain only. | ROUND2 item 8. |
| D7 | **Cache: the server transcodes uploads to its usual tagged 192k MP3** (the existing ffmpeg pipeline). The phone keeps server downloads as `.mp3` in a separate **`audio-cache/pinned/`** directory. Pinned files are exempt from time retention, always offered for playback, and limited only by the sync size cap. Wi-Fi only. Downloads use a background `URLSession`. | YouTube's DASH m4a has the 2x-length bug in Safari/AVPlayer. MP3 matches the server's own cache and the web app. Keeping pinned files in their own directory means YTPPlayback needs no database. |
| D8 | **Reachability** is like the web's `transport.ts`. The phone probes the unauthenticated `GET /api/auth/check` (4 s timeout) on launch, on resume, on network change, every 5 min while reachable, and with backoff (15 s → 5 min) while unreachable. One or two configured addresses are tried in order (e.g. LAN and Tailscale). Auth is `Authorization: Bearer <token>` (the existing middleware). | ROUND2 item 5. |

---

## 1. Connection and discovery (item 5)

### 1.1 iOS settings and storage

| What | Where | Default |
|---|---|---|
| Server addresses (1 or 2) | settings `sync.server_urls` = JSON array of strings | `[]` (not configured) |
| Access token | Keychain `SecretKey.syncServerToken = "sync.server_token"` | none |
| Master switch "Sync with the server" | settings `sync.enabled` (`1`/`0`) | `1` once an address is saved |
| "Use the server's sign-ins" | `sync.credentials` | `1` |
| "Allow sign-ins over plain http" | `sync.credentials_http` | `0` |
| "Download the server's cached songs" | `sync.cache_download` | `0` |
| "Upload songs cached on this iPhone" | `sync.cache_upload` | `0` |
| Download size cap (MB) | `sync.cache_cap_mb` (one of 500, 1000, 2000, 5000, 10000, 20000) | `2000` |
| Device id (generated once, uuid lowercase no dashes) | `sync.device_id` | generated |
| Server identity / cursor / clock offset / first-sync flag / last sync | `sync.server_id`, `sync.cursor`, `sync.clock_offset_ms`, `sync.first_done`, `sync.last_sync_at` (unix s), `sync.last_error` | — |
| Credential fingerprints (§6) | `sync.cred.plex`, `sync.cred.lastfm`, `sync.cred.jellyfin` (sha256 hex) | — |

None of the `sync.*` keys is synced. **Address normalization:** trim; if there is no scheme, prepend `http://`; lowercase the scheme and host; strip trailing `/` and a trailing `/api`. Only `http` and `https` are accepted. A path prefix is kept (the server may sit behind a reverse proxy at `/ytp`). All endpoints are `<base>/api/...`.

### 1.2 Reachability state machine (`ServerMonitor`, YTPData/Sync, injected `Clock`)

States (`SyncStatus.Reachability`, YTPCore):

| State | Meaning | Settings copy |
|---|---|---|
| `notConfigured` | no address | "Not connected. The app works on its own." |
| `checking` | probe in flight | "Checking…" |
| `reachable` | probe OK, token accepted, `/api/sync/info` OK | "Connected via {host} · synced {ago}" |
| `unauthorized` | `/api/auth/check` says `required:true, authenticated:false` | no token: "This server needs its access token (YTP_ACCESS_TOKEN)." Token set: "The access token is wrong." |
| `outdated` | `/api/sync/info` returns 404, or `protocol != 1` | "Update the server to use sync." |
| `blockedByATS` | http address that iOS ATS forbids (§1.4); decided before any request | "iOS only allows plain http to IP addresses, .local names and short host names. Use https (e.g. your Tailscale https address) or the server's IP." |
| `unreachable(reason)` | timeout, network error, or the answer wasn't the ytp API | "Can't reach the server. Working offline." (+ a Local Network hint if a LAN address fails while Wi-Fi is up: "Allow Local Network for YTP Music in iOS Settings → Privacy.") |
| `wrongServer` | the two addresses report different `serverId`s | "These two addresses are different servers." |

**Probe** (each address in order, first success wins): `GET <base>/api/auth/check`, header `Authorization: Bearer <token>` if a token is set, timeout 4 s. A valid answer is HTTP 200 with a JSON content type and a body whose `required` is a boolean (exactly the web's `probeDirect` test). Then `GET /api/sync/info` (timeout 10 s): it gives `serverId` and the clock offset (§4.2).

**When to probe:**

| Trigger | Action |
|---|---|
| App launch (`AppEnvironment.start`) | probe; sync if reachable |
| Scene becomes active (resume) | probe (forced); sync if reachable |
| `NWPathMonitor` change to satisfied, or an interface change | debounce 2 s, probe (forced), reset backoff |
| Every 5 min while reachable and in the foreground | probe + sync |
| While unreachable/unauthorized, in the foreground | retry after 15 s, 30 s, 60 s, 120 s, 300 s, then every 300 s; reset on resume or network change |
| Local data change (`DataChange` .liked/.playlists/.linkedPlaylists/.spotifyPlaylists/.history/.scrobbled/.prefs) while reachable | if `SELECT COUNT(*) FROM sync_index WHERE pending=1` > 0, sync in 10 s (debounced). The sync's own apply creates no pending rows, so there is no loop. |
| "Sync now" button | forced probe + sync |
| BGAppRefresh `com.ytp.sync` (earliest 30 min) | probe + sync, no new cache transfers |

Only one probe and one sync run at a time; requests made meanwhile coalesce into one follow-up run. Settings and a status line read the current `SyncStatus`, which is published as `DataChange.sync(SyncStatus)`.

### 1.3 Authentication (existing scheme, `routes/mod.rs`)

- `require_auth` applies to every `/api` route except `/api/auth/login` and `/api/auth/check`. With `YTP_ACCESS_TOKEN` unset it lets everything through. With it set, the token is read from `Authorization: Bearer <t>`, the `ytp_token` cookie, or `?token=`, and compared in constant time. A missing or wrong token gets **401 `{"error":"unauthorized"}`**.
- **The phone always uses `Authorization: Bearer <token>`**: on the probe, the API calls and the background cache transfers. It never uses the cookie (`URLSessionTransport` has cookies off) and never `?token=`, which would put the token in logs.
- Every request also carries `X-YTP-Device: <sync.device_id>` (server logs only).
- All new routes go inside the `require_auth` layer. Two of them (credentials, cache upload) also require that a token **is configured** (§6, §7).

### 1.4 TLS, http, ATS

- **Tailscale https** (`https://<host>.<tailnet>.ts.net`, from `tailscale serve` or the server's embedded node) is the recommended address away from home: normal TLS, nothing special.
- **Tailscale IP over http** (`http://100.x.y.z:8080`) is an IP literal, so ATS allows it (`NSAllowsLocalNetworking`). WireGuard encrypts the traffic.
- **LAN http** (`http://192.168.1.10:8080`, `http://nas.local:8080`, `http://nas:8080`) is allowed by the existing `NSAllowsLocalNetworking` (IP literals, `.local`, unqualified names). The token and data travel in clear on the LAN (§11).
- **Not allowed:** `http://` to a dotted, non-`.local` host name (e.g. `http://nas.home.arpa`). `ATSPolicy.allowsPlainHTTP(host)` = IP literal (v4/v6) OR ends with `.local` OR contains no dot. Otherwise the state is `blockedByATS` and no request is made. (`NSAllowsArbitraryLoads` is **not** added; see §12.)
- Info.plist: the existing `NSAllowsLocalNetworking` and `NSAllowsArbitraryLoadsForMedia` stay. Change `NSLocalNetworkUsageDescription` to: "YTP Music connects to your YTP server and your Plex or Jellyfin server on your local network." Add `com.ytp.sync` to `BGTaskSchedulerPermittedIdentifiers`.
- **"Secure transport"** (`SyncTransportSecurity.isProtected(url)`) means https, OR a host in `100.64.0.0/10` (Tailscale CGNAT), OR a host ending `.ts.net`. It gates credentials (§6) and the http warning in Settings ("Your access token travels unencrypted on this network.").

---

## 2. Change tracking: shared schema (both sides)

The SQL below is the **same on both sides**, except the three placeholders in §2.3. S runs it from `db.rs` (via `services/sync`), I from `YTPData/Store/Schema.swift` (migration v2).

### 2.1 Tables

```sql
-- Server: origin column. iOS: pending column instead (see below). Everything else is identical.
CREATE TABLE IF NOT EXISTS sync_index (
  entity     TEXT NOT NULL,              -- 'liked' | 'playlist' | 'linked' | 'spotify' | 'history' | 'setting'
  key        TEXT NOT NULL,              -- stable key, §2.2
  seq        INTEGER NOT NULL,           -- from sync_counter; monotonic per database
  changed_at INTEGER NOT NULL,           -- server-clock unix milliseconds (LWW clock)
  deleted    INTEGER NOT NULL DEFAULT 0, -- 1 = tombstone
  origin     TEXT NOT NULL DEFAULT '',   -- SERVER ONLY: device id that pushed the change; '' = server/web
  -- pending INTEGER NOT NULL DEFAULT 1, -- iOS ONLY (instead of origin): 1 = not yet acknowledged by the server
  PRIMARY KEY (entity, key)
);
CREATE INDEX IF NOT EXISTS sync_index_seq ON sync_index(seq);
-- iOS also: CREATE INDEX IF NOT EXISTS sync_index_pending ON sync_index(pending, seq);

CREATE TABLE IF NOT EXISTS sync_counter (
  id      INTEGER PRIMARY KEY CHECK (id = 1),
  seq     INTEGER NOT NULL DEFAULT 0,
  min_seq INTEGER NOT NULL DEFAULT 0,  -- server: highest seq of pruned tombstones (cursor floor)
  muted   INTEGER NOT NULL DEFAULT 0   -- iOS: 1 while applying remote changes; server: always 0
);
INSERT OR IGNORE INTO sync_counter(id, seq, min_seq, muted) VALUES (1, 0, 0, 0);

-- Playlist identity (both sides). ALTER only if the column is missing (check pragma_table_info).
ALTER TABLE playlists ADD COLUMN uid TEXT;
UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE uid IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS playlists_uid ON playlists(uid);

-- History lookups by natural key (both sides; deliberately NOT unique: old data may hold duplicates).
CREATE INDEX IF NOT EXISTS history_key ON history(profile, video_id, played_at);
```

iOS only:
```sql
-- Upload bookkeeping for cache sync (§7).
CREATE TABLE IF NOT EXISTS sync_cache_uploads (
  video_id TEXT PRIMARY KEY, status TEXT NOT NULL,   -- 'stored' | 'exists' | 'rejected' | 'failed'
  attempts INTEGER NOT NULL DEFAULT 0, bytes INTEGER, at INTEGER NOT NULL, error TEXT);
```

Server only: the settings row `sync.server_id` = `lower(hex(randomblob(16)))`, inserted if absent (`INSERT OR IGNORE`).

### 2.2 Entity keys (`char(31)` = U+001F, written `\u001f` in JSON)

| entity | table(s) | key | SQL key expression (NEW/OLD) |
|---|---|---|---|
| `liked` | `liked` | provider ␟ provider_id | `NEW.provider \|\| char(31) \|\| NEW.provider_id` |
| `playlist` | `playlists` + `playlist_items` | `uid` | `NEW.uid` |
| `linked` | `linked_playlists` | `id` | `NEW.id` |
| `spotify` | `spotify_playlists` | `id` | `NEW.id` |
| `history` | `history` | profile ␟ video_id ␟ played_at | `NEW.profile \|\| char(31) \|\| NEW.video_id \|\| char(31) \|\| NEW.played_at` |
| `setting` | `settings` (allowlist only) | key | `NEW.key` |

`played_at` is concatenated as its decimal integer text (SQLite's integer-to-text conversion, e.g. `1764590000`).

### 2.3 Trigger template and the full list

Template (one trigger per row of the table below). `{W}` is the extra WHEN condition (`1` if none), `{FROM}` an optional FROM clause, `{COND}` the row condition (`1` if none):

```sql
CREATE TRIGGER IF NOT EXISTS sync_{name} AFTER {EVENT} ON {table}
WHEN (SELECT muted FROM sync_counter WHERE id = 1) = 0 AND ({W})
BEGIN
  UPDATE sync_counter SET seq = seq + 1 WHERE id = 1;
  INSERT INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT '{entity}', {KEY}, (SELECT seq FROM sync_counter WHERE id = 1), {NOW_MS}, {DEL}
  {FROM} WHERE ({COND}) AND {KEY} IS NOT NULL
  ON CONFLICT(entity, key) DO UPDATE SET
    seq        = excluded.seq,
    changed_at = MAX(excluded.changed_at, sync_index.changed_at + 1),
    deleted    = excluded.deleted
    {EXTRA_SET};
END;
```

The WHERE before `ON CONFLICT` is required: it resolves SQLite's INSERT…SELECT…ON CONFLICT parsing ambiguity. Keep it.

Placeholders that differ:

| | Server | iOS |
|---|---|---|
| `{NOW_MS}` | `CAST((julianday('now') - 2440587.5) * 86400000.0 AS INTEGER)` | same `+ COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key = 'sync.clock_offset_ms'), 0)` |
| `{EXTRA_SET}` | `, origin = ''` | `, pending = 1` |
| INSERT column list | as written (origin defaults to `''`) | as written (pending defaults to `1`) |

Triggers (`{ALLOW}` is the list in §2.4, written as an SQL tuple):

| name | table | EVENT | {W} | entity | {KEY} | {DEL} | {FROM} / {COND} |
|---|---|---|---|---|---|---|---|
| `liked_ai` | liked | INSERT | 1 | liked | NEW.provider‖␟‖NEW.provider_id | 0 | — |
| `liked_au` | liked | UPDATE | `OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.album IS NOT NEW.album OR OLD.duration IS NOT NEW.duration OR OLD.video_id IS NOT NEW.video_id OR OLD.status IS NOT NEW.status OR OLD.added_at IS NOT NEW.added_at` | liked | NEW… | 0 | — |
| `liked_ad` | liked | DELETE | 1 | liked | OLD… | 1 | — |
| `playlists_ai` | playlists | INSERT | `NEW.uid IS NOT NULL` | playlist | NEW.uid | 0 | — |
| `playlists_au` | playlists | UPDATE | `NEW.uid IS NOT NULL AND (OLD.uid IS NOT NEW.uid OR OLD.name IS NOT NEW.name OR OLD.updated_at IS NOT NEW.updated_at OR OLD.created_at IS NOT NEW.created_at)` | playlist | NEW.uid | 0 | — |
| `playlists_ad` | playlists | DELETE | `OLD.uid IS NOT NULL` | playlist | OLD.uid | 1 | — |
| `items_ai` | playlist_items | INSERT | 1 | playlist | `p.uid` | 0 | `FROM playlists p` / `p.id = NEW.playlist_id` |
| `items_ad` | playlist_items | DELETE | 1 | playlist | `p.uid` | 0 | `FROM playlists p` / `p.id = OLD.playlist_id` |
| `linked_ai` | linked_playlists | INSERT | 1 | linked | NEW.id | 0 | — |
| `linked_au` | linked_playlists | UPDATE | `OLD.title IS NOT NEW.title OR OLD.subtitle IS NOT NEW.subtitle OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.added_at IS NOT NEW.added_at` | linked | NEW.id | 0 | — |
| `linked_ad` | linked_playlists | DELETE | 1 | linked | OLD.id | 1 | — |
| `spotify_ai` | spotify_playlists | INSERT | 1 | spotify | NEW.id | 0 | — |
| `spotify_au` | spotify_playlists | UPDATE | `OLD.data IS NOT NEW.data OR OLD.name IS NOT NEW.name OR OLD.owner IS NOT NEW.owner OR OLD.thumbnail IS NOT NEW.thumbnail` | spotify | NEW.id | 0 | — |
| `spotify_ad` | spotify_playlists | DELETE | 1 | spotify | OLD.id | 1 | — |
| `history_ai` | history | INSERT | 1 | history | NEW.profile‖␟‖NEW.video_id‖␟‖NEW.played_at | 0 | — |
| `history_ad` | history | DELETE | 1 | history | OLD… | 1 | — |
| `settings_ai` | settings | INSERT | `NEW.key IN {ALLOW}` | setting | NEW.key | 0 | — |
| `settings_au` | settings | UPDATE | `NEW.key IN {ALLOW} AND OLD.value IS NOT NEW.value` | setting | NEW.key | 0 | — |
| `settings_ad` | settings | DELETE | `OLD.key IN {ALLOW}` | setting | OLD.key | 1 | — |

Plus one trigger with **no** mute condition: it assigns playlist uids for every writer, including the server's unchanged `POST /playlists`:
```sql
CREATE TRIGGER IF NOT EXISTS playlists_uid AFTER INSERT ON playlists WHEN NEW.uid IS NULL
BEGIN UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE id = NEW.id; END;
```
(That UPDATE fires `sync_playlists_au`, which records the new playlist. `recursive_triggers` stays off; triggers firing *other* triggers is normal SQLite behaviour.)

Notes:
- History **UPDATEs are not tracked** on purpose. `scrobbled`/`yt_reported` are per-device delivery states.
- Settings UPDATE with an identical value is not tracked, so the server's `PUT /prefs`, which rewrites every key, causes no noise.
- Deleting a playlist: on the server the FK cascade removes items after the parent row is gone, so `items_ad` finds no parent and records nothing, and `playlists_ad` records the tombstone. iOS deletes items first and then the playlist; the end state is again `deleted=1`.
- **Trigger versioning:** settings key `sync.triggers_version`, current value `"1"`. On every open, if it differs: `DROP TRIGGER IF EXISTS` every name above (prefix `sync_` plus `playlists_uid`), recreate them, store the version. A later change to the trigger SQL bumps this.

### 2.4 Synced settings allowlist (identical on both sides)

```
('prefs.scrobble','prefs.report_youtube','prefs.love_on_lastfm','prefs.lastfm_sync_mode',
 'prefs.import_pace','prefs.sources','prefs.deezer','deezer.user_id')
```

Never synced as settings: `prefs.audio_cache_hours` (each device keeps its own), `prefs.log_youtube`, legacy `prefs.prefer_plex`/`prefs.lastfm_sync_loves`, `queue.*`, `profile.*`, `device.*`, `ytmusic.*`, `lastfm.*`, `plex.*`, `jellyfin.*`, `resolver.version`, `exportify.*`, `folder.*`, `sync.*`.

Canonical value encodings are the ones both sides already write: bools `"1"`/`"0"`; `prefs.sources` is the compact JSON `[{"id":"plex","on":true},…]`, the same bytes from serde_json and from iOS `SourceList.encode`.

### 2.5 Backfill (runs once, when the sync tables are first created)

```sql
INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT 'liked', provider || char(31) || provider_id, 0, added_at * 1000, 0 FROM liked;
INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT 'playlist', uid, 0, updated_at * 1000, 0 FROM playlists WHERE uid IS NOT NULL;
INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT 'linked', id, 0, added_at * 1000, 0 FROM linked_playlists;
INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT 'spotify', id, 0, MAX(synced_at, added_at) * 1000, 0 FROM spotify_playlists;
INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT 'history', profile || char(31) || video_id || char(31) || played_at, 0, played_at * 1000, 0 FROM history;
INSERT OR IGNORE INTO sync_index(entity, key, seq, changed_at, deleted)
  SELECT 'setting', key, 0, 1, 0 FROM settings WHERE key IN {ALLOW};
UPDATE sync_index SET seq = rowid;
UPDATE sync_counter SET seq = (SELECT COALESCE(MAX(seq), 0) FROM sync_index) WHERE id = 1;
```

Settings get `changed_at = 1` on both sides, so on the first sync the server's settings win the tie (D2). Any later real edit beats them. On iOS the backfilled rows start as `pending = 1` (the column default), and the first pull clears those the server already has (§4.4).

**Server order inside `Db::open`:** after the existing migrations: create the sync tables; add `playlists.uid` and backfill uids; create the indexes. If `sync_counter.seq = 0` and `sync_index` is empty, run the backfill. Then the trigger-version check (create triggers), then `sync.server_id`. All in one transaction.
**iOS:** `Schema.version = 2`. `migrate` runs the v1 script as today, then `if user_version < 2` runs the same steps in a transaction and sets `PRAGMA user_version = 2`. The trigger-version check runs on every open.

---

## 3. Wire protocol and endpoints

JSON is camelCase. Unknown fields are ignored by both sides. Timestamps: `*At` fields are **unix seconds**, except `changedAt` and `serverTimeMs`, which are **unix milliseconds**. `duration` is seconds. Errors keep the existing envelope and add a machine-readable code: `{"error":"<message>","code":"<code>"}`.

`Track` is the existing shape: `{videoId, title, artist, album?, duration?, thumbnail?}`. **Thumbnails on the wire are the server's native format**: Plex art is `/api/plex/art?path=<urlencoded>` and Jellyfin art is `/api/jellyfin/art?id=<id>`. iOS maps them (§9.4); the server does no mapping.

### 3.1 Endpoint list (all under `/api`, all behind `require_auth`)

| # | Method + path | Extra auth rule | Purpose |
|---|---|---|---|
| E0 | `GET /auth/check` | none (existing, unauthenticated) | reachability probe |
| E1 | `GET /sync/info` | — | server identity, cursor floor, clock, capabilities |
| E2 | `GET /sync/changes?since=<seq>&limit=<n>` | — | pull |
| E3 | `POST /sync/push` | — | push |
| E4 | `GET /sync/credentials` | **token must be configured** | Plex/Last.fm/Jellyfin secrets → phone |
| E5 | `PUT /sync/credentials` | **token must be configured** | seed the server with a sign-in it lacks |
| E6 | `GET /sync/cache` | — | list the server's audio cache |
| E7 | `GET /sync/cache/{videoId}` (HEAD too) | — | download one file, Range supported |
| E8 | `PUT /sync/cache/{videoId}` | **token must be configured** | upload a phone-cached m4a; the server transcodes it |

Every E1–E8 response sets `Cache-Control: no-store`.

### 3.2 E1 `GET /api/sync/info`

```json
{
  "protocol": 1,
  "serverId": "9f1c2b7e0d4a4c55a1e3f0b2c6d7e8f9",
  "seq": 1234,
  "minSeq": 0,
  "serverTimeMs": 1764590000123,
  "accessTokenConfigured": true,
  "settingsKeys": ["prefs.scrobble","prefs.report_youtube","prefs.love_on_lastfm","prefs.lastfm_sync_mode","prefs.import_pace","prefs.sources","prefs.deezer","deezer.user_id"],
  "cache": { "available": true, "hours": 3, "files": 12, "bytes": 81234567, "uploads": true, "maxUploadBytes": 209715200 },
  "version": { "commit": "d8530fd" }
}
```
`cache.available` = ffmpeg found. `cache.uploads` = available AND hours ≠ 0 AND token configured AND `YTP_SYNC_UPLOADS` is not `0`. `version.commit` is null when unknown (reuse `settings::version()`).

### 3.3 E2 `GET /api/sync/changes`

Query: `since` (int ≥ 0, default 0), `limit` (default 500, clamped to 1…1000).
- `since > 0 && since < minSeq` → **410** `{"error":"cursor expired","code":"cursor_expired"}`.
- Otherwise: `SELECT entity,key,seq,changed_at,deleted,origin FROM sync_index WHERE seq > ?since ORDER BY seq LIMIT ?limit+1`, then each row's current data is read (§3.5). A row with `deleted=0` whose data row no longer exists is sent as `deleted:true, data:null`. Unknown entities never occur on the server. The client skips unknown ones but still moves its cursor past them.

```json
{
  "since": 0, "next": 41, "hasMore": true, "minSeq": 0, "serverTimeMs": 1764590000123,
  "changes": [
    { "seq": 41, "entity": "liked", "key": "local\u001fdQw4w9WgXcQ", "deleted": false,
      "changedAt": 1764590000123, "origin": "",
      "data": { "provider": "local", "providerId": "dQw4w9WgXcQ", "title": "Never Gonna Give You Up",
                "artist": "Rick Astley", "album": "Whenever You Need Somebody", "duration": 213,
                "videoId": "dQw4w9WgXcQ", "status": "matched", "addedAt": 1764590000,
                "track": { "videoId": "dQw4w9WgXcQ", "title": "Never Gonna Give You Up", "artist": "Rick Astley",
                           "album": "Whenever You Need Somebody", "duration": 213,
                           "thumbnail": "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj" } } }
  ]
}
```
`next` is the seq of the last change in the page (equal to `since` if the page is empty). `hasMore` is true when more rows exist after `next`. Consistency: the server uses one mutex-guarded connection, so transactions are strictly serial and a reader never sees a lower seq commit later. (If the server ever moves to a connection pool, this must be revisited.)

### 3.4 E3 `POST /api/sync/push`

Body limit 16 MiB. At most 500 changes per request (400 `{"code":"invalid"}` if more).
```json
{ "deviceId": "8c1d0e6f3b2a4d9e8f7a6b5c4d3e2f10",
  "changes": [
    { "entity": "playlist", "key": "3f2a9c0d1e2b4a5c6d7e8f90a1b2c3d4", "deleted": false, "changedAt": 1764590001000,
      "data": { "uid": "3f2a9c0d1e2b4a5c6d7e8f90a1b2c3d4", "name": "Road trip", "createdAt": 1764000000, "updatedAt": 1764590001,
                "items": ["dQw4w9WgXcQ", "plex_12345", "song_0123456789abcdef"],
                "tracks": [ { "videoId": "dQw4w9WgXcQ", "title": "Never Gonna Give You Up", "artist": "Rick Astley", "duration": 213 } ] } },
    { "entity": "liked", "key": "local\u001fabcdefghijk", "deleted": true, "changedAt": 1764590002000, "data": null }
  ] }
```
Response 200:
```json
{ "serverTimeMs": 1764590003000,
  "results": [
    { "entity": "playlist", "key": "3f2a…", "status": "applied", "seq": 1236, "error": null },
    { "entity": "liked", "key": "local\u001fabcdefghijk", "status": "stale", "seq": null, "error": null } ] }
```
`results` has the same length and order as `changes`. Server semantics are in §4.5. `status` values: `applied`, `stale` (the server has a newer state; the client gets it on the next pull), `invalid` (failed validation; `error` says why; the client drops the change).

### 3.5 Entity `data` shapes (pull and push identical)

| entity | data (non-deleted) | Server materialization (pull) |
|---|---|---|
| liked | `{provider, providerId, title, artist, album?, duration?, videoId?, status, addedAt, track?}` | `SELECT provider,provider_id,title,artist,album,duration,video_id,status,added_at FROM liked WHERE provider=?1 AND provider_id=?2`, plus `track` from `tracks` by video_id (null if no row or video_id null) |
| playlist | `{uid, name, createdAt, updatedAt, items:[videoId], tracks:[Track]}` | the playlist by uid; `items` = `SELECT video_id FROM playlist_items WHERE playlist_id=? ORDER BY pos`; `tracks` = the distinct `tracks` rows for those ids (items without a track row appear in `items` only) |
| linked | `{id, title, subtitle?, thumbnail?, addedAt}` | row by id |
| spotify | `{id, name, owner?, thumbnail?, count, syncedAt, addedAt, playlist: <SpotifyPlaylist object>}` | row by id; `playlist` = the `data` column parsed as JSON (sent as an object, not a string) |
| history | `{profile, videoId, playedAt, source, track?}` | `SELECT … FROM history WHERE profile=?1 AND video_id=?2 AND played_at=?3 LIMIT 1` (key split on U+001F; `playedAt` parsed as an integer) |
| setting | `{value}` | `SELECT value FROM settings WHERE key=?1` |

Deleted changes always have `data: null`.

**Validation (server on push; iOS on pull, where it skips the change and logs it):**
- liked: `provider` 1–64 chars; `providerId` 1–512; title/artist ≤ 1000; `status` ∈ {matched, unmatched, error, deferred, manual}; `videoId` null or a valid id (`[A-Za-z0-9_-]{1,64}`); key must equal provider␟providerId.
- playlist: `uid` = 32 lowercase hex and equal to key; `name` trimmed, 1–200 chars; ≤ 10000 items, each a valid id; `tracks` ≤ 10000.
- linked: id 1–128 of `[A-Za-z0-9_-]` (same check as `link()`); empty title → "Playlist".
- spotify: id 1–64 alphanumeric; `playlist` must deserialize as `SpotifyPlaylist` with the same `id`; serialized size ≤ 4 MiB.
- history: profile ∈ {main, fresh}; valid videoId; `playedAt` > 0; source 1–32 chars; key consistent.
- setting: key in the allowlist. Value checks per key: bool keys `"0"`/`"1"`; `prefs.import_pace` passes `pace_base_ms`; `prefs.lastfm_sync_mode` ∈ {off, pull, both}; `prefs.sources` parses and passes `sources::validate` (every source exactly once); `deezer.user_id` ≤ 64 chars.
- Track inside data: videoId valid; title/artist ≤ 1000; thumbnail ≤ 2048.

### 3.6 E4/E5 credentials, E6–E8 cache

Specified in §6.2 and §7.2.

---

## 4. Two-way sync algorithm (item 7)

### 4.1 One sync run (iOS `SyncService.run()`)

1. **Info:** `GET /sync/info`, measure the clock offset (§4.2), check `protocol == 1`.
2. **Identity check:**
   - Stored `sync.server_id` is nil or differs (first sync, or a different server): `UPDATE sync_index SET pending = 1`, set `sync.cursor = 0`, clear `sync.first_done`, store the new id. This is **first-sync mode** (§4.6).
   - Same server but `info.seq < sync.cursor` (the server DB was restored from a backup): set cursor 0, **reconcile mode** (§4.7).
3. **Pull** pages (`limit=500`) until `hasMore` is false. Each page is applied in one transaction (§4.4), then `sync.cursor = next` is saved in the same transaction. A **410** switches to reconcile mode and restarts the pull from 0.
4. **Push** pending rows in batches (§4.3) until none are left (at most 20 batches per run).
5. **Pull** again (it picks up the results of stale pushes and anything new).
6. Set `sync.first_done = 1` and `sync.last_sync_at`. Publish the `DataChange`s for the entities that changed (`.liked`, `.playlists`, `.linkedPlaylists`, `.spotifyPlaylists`, `.history`, `.prefs(settings.prefs())`) and `.sync(status)`.
7. **Credentials** (§6), if `sync.credentials = 1`.
8. **Cache** (§7), if on an unmetered network and a cache toggle is on.

Errors: network failure → state `unreachable`, backoff. 401 → `unauthorized`. 5xx → keep the state reachable, store `sync.last_error`, retry on the next trigger. A failed step never rolls back the pages already applied (the cursor only moves after a committed page).

### 4.2 Clock offset

Before E1: `t0 = clock.now()` (ms). After: `t1`. `offset = info.serverTimeMs - (t0 + t1) / 2`. Store it in `sync.clock_offset_ms` (this settings row is read by the iOS triggers) only if `t1 - t0 < 5000`. The push and changes responses' `serverTimeMs` may refresh it the same way.

### 4.3 Push (iOS)

```sql
SELECT entity, key, seq, changed_at, deleted FROM sync_index WHERE pending = 1 ORDER BY seq LIMIT 200;
```
For each row, read the current local data (§3.5 shapes; local reads mirror the server SQL). If a row has `deleted=0` but its data row is gone, send `deleted:true`. Batches stop at 200 changes or about 4 MiB of JSON (a larger single spotify/playlist change goes alone). For each result:

```sql
UPDATE sync_index SET pending = 0 WHERE entity = ?1 AND key = ?2 AND seq = ?3;  -- seq captured when read
```
This runs for `applied`, `stale` and `invalid` alike. If the row was edited during the push, its `seq` has changed and it stays pending. `invalid` changes are also logged (`Log.warn`, no data payload). Push requests are idempotent (§4.5), so after a lost response the same batch is simply resent.

### 4.4 Pull apply (iOS)

One transaction per page:
```
UPDATE sync_counter SET muted = 1 WHERE id = 1
for each change R (skipping unknown entities and invalid data):
    L = SELECT pending, changed_at FROM sync_index WHERE entity=R.entity AND key=R.key
    if L exists AND L.pending = 1 AND L.changed_at > R.changedAt:  continue        -- local edit is newer; it will be pushed
    apply R to the entity tables (table below)
    INSERT INTO sync_index(entity,key,seq,changed_at,deleted,pending)
      VALUES(R.entity, R.key, (SELECT seq FROM sync_counter WHERE id=1), R.changedAt, R.deleted, 0)
      ON CONFLICT(entity,key) DO UPDATE SET changed_at=excluded.changed_at, deleted=excluded.deleted, pending=0
UPDATE settings SET value=<next> WHERE key='sync.cursor'  (upsert)
UPDATE sync_counter SET muted = 0 WHERE id = 1
COMMIT
```
`muted` is set and cleared inside the same transaction. `SQLiteDatabase` holds its recursive lock for the whole `transaction {}`, so no other local write can land while it is muted, and a crash rolls the flag back.

Applying entities (iOS and server use the same logic; the server's version is in §4.5):

| entity | upsert | delete |
|---|---|---|
| liked | upsert `track` (track rule below). `INSERT INTO liked(provider,provider_id,title,artist,album,duration,video_id,status,added_at) VALUES(…) ON CONFLICT(provider,provider_id) DO UPDATE SET title=excluded.title, artist=excluded.artist, album=excluded.album, duration=excluded.duration, video_id=excluded.video_id, status=excluded.status, added_at=excluded.added_at` | `DELETE FROM liked WHERE provider=? AND provider_id=?` |
| playlist | upsert `tracks`. `id = SELECT id FROM playlists WHERE uid=?`. If absent: `INSERT INTO playlists(name,created_at,updated_at,uid)`. Else `UPDATE playlists SET name=?, created_at=?, updated_at=? WHERE id=?`. Then `DELETE FROM playlist_items WHERE playlist_id=?` and insert `items` at pos 0…n−1 | `DELETE FROM playlist_items WHERE playlist_id=(SELECT id FROM playlists WHERE uid=?)`, then `DELETE FROM playlists WHERE uid=?` |
| linked | `INSERT … ON CONFLICT(id) DO UPDATE SET title, subtitle, thumbnail, added_at=excluded.added_at` | `DELETE FROM linked_playlists WHERE id=?` |
| spotify | upsert the `playlist.tracks` into `tracks`. `INSERT … ON CONFLICT(id) DO UPDATE SET name, owner, thumbnail, count, data, synced_at, added_at` with `data` = the re-encoded `playlist` object | `DELETE FROM spotify_playlists WHERE id=?` |
| history | upsert `track`. `INSERT INTO history(video_id,played_at,source,scrobbled,yt_reported,profile) SELECT ?,?,?,2,2,? WHERE NOT EXISTS (SELECT 1 FROM history WHERE profile=? AND video_id=? AND played_at=?)` | `DELETE FROM history WHERE profile=? AND video_id=? AND played_at=?` |
| setting | `INSERT … ON CONFLICT(key) DO UPDATE SET value=excluded.value` | `DELETE FROM settings WHERE key=?` |

- **History rows from the other side always get `scrobbled = 2, yt_reported = 2`** ("not applicable"). Each device scrobbles and reports only its own plays, so nothing is scrobbled twice.
- **Track rule** (receiving side): the existing upsert from spec-server 4.3 (`title` replaced, `artist` only if non-empty, `COALESCE` for album/duration/thumbnail, `updated_at = now`). iOS maps thumbnails on the way in and out (§9.4).
- Liked rows keep `added_at` from the data, so library order matches across devices.

### 4.5 Push apply (server)

All changes of one request run in **one transaction** (`db.call` with `c.transaction()`). For each change C:

1. Validate (§3.5). On failure: `invalid` + error, then the next change. Use a SAVEPOINT per change so a failure in the middle of a change leaves nothing behind.
2. `S = SELECT changed_at, origin FROM sync_index WHERE entity=? AND key=?`.
3. If S exists and `C.changedAt < S.changed_at` → `stale`.
   If `C.changedAt == S.changed_at`: if `S.origin == deviceId`, report `applied` with the current seq (a retried duplicate) and do nothing; otherwise `stale` (a tie goes to the server).
4. Else apply with the table in §4.4 (server SQL identical; the history insert uses `scrobbled=2, yt_reported=2`; tracks go through the `upsert_tracks` SQL inside the transaction). The triggers fire. Then **always** write the index row explicitly, overriding what the triggers wrote:
   ```sql
   UPDATE sync_counter SET seq = seq + 1 WHERE id = 1;
   INSERT INTO sync_index(entity,key,seq,changed_at,deleted,origin)
     VALUES(?1, ?2, (SELECT seq FROM sync_counter WHERE id=1), ?C_changedAt, ?C_deleted, ?deviceId)
     ON CONFLICT(entity,key) DO UPDATE SET seq=excluded.seq, changed_at=excluded.changed_at,
       deleted=excluded.deleted, origin=excluded.origin;
   ```
   This covers no-op applies (identical row, or deleting a missing row), which fire no trigger. Return `applied` with the new seq.
5. After commit: if `prefs.import_pace` was applied, call `st.yt.set_pace(<value>)`. Other allowlisted prefs are read from the DB on use. No SSE event is emitted (the web refetches on navigation; the web app is unchanged).

### 4.6 First sync with both sides holding data

With cursor 0 and all local rows pending, the normal rules give the right merge:
- Same key on both sides (same liked provider/id, linked id, Spotify id, history play, setting): the pull compares `changed_at`. Backfilled rows carry their row timestamps (`added_at`, `played_at`…), so the later one wins. When the timestamps are equal (e.g. data imported from this server's DB file), the server's copy is applied and the local row's `pending` is cleared, so nothing is pushed back.
- Keys only on the server: inserted locally. Keys only on the phone: pushed.
- **Playlists** have random uids per database, so the same playlist created on both sides would duplicate. While `sync.first_done` is unset, before applying a remote playlist whose uid is unknown locally, the client looks for a local playlist that has `pending = 1`, the same `lower(trim(name))` and an identical `items` list. If it finds one, it adopts the remote uid (`UPDATE playlists SET uid=?remote` muted; move its `sync_index` row to the new key) and applies normally. Otherwise both playlists are kept.
- Settings: the backfill sets `changed_at = 1` on both sides, so the server's values win the first sync. Later edits win normally.

### 4.7 Reconcile mode (cursor expired or the server restored from backup)

Pull everything from 0 while collecting the set of `(entity,key)` seen. After the last page, delete local rows of synced entities that are **not pending** and were not seen, muted (the server lost them or pruned their tombstones). Pending local rows are kept and pushed.

### 4.8 Tombstone pruning

- **Server:** a daily loop (first run 10 min after start):
  ```sql
  UPDATE sync_counter SET min_seq = MAX(min_seq, (SELECT COALESCE(MAX(seq),0) FROM sync_index WHERE deleted=1 AND changed_at < ?cutoff)) WHERE id=1;
  DELETE FROM sync_index WHERE deleted=1 AND changed_at < ?cutoff;    -- cutoff = now_ms - 180 days
  ```
  A phone that hasn't synced for 180 days gets a 410 and reconciles.
- **iOS:** after a run, `DELETE FROM sync_index WHERE deleted=1 AND pending=0 AND changed_at < now_ms - 30 days`.

### 4.9 Per-entity conflict summary

| Entity | Rule | Notes |
|---|---|---|
| liked (library + likes) | LWW per row (whole row) | An unlike deletes every row with that video_id; each becomes a tombstone. Imports on both sides converge on the same natural keys. |
| playlist (local) | LWW per playlist as a whole document (name + ordered items) | Concurrent offline rename on one side and reorder on the other: the later edit wins entirely. Accepted for v1. |
| linked / spotify | LWW per row | A Spotify resync rewrites `data` and is then the newest. |
| history | union of plays; tombstones only from "reset fresh" | Each device scrobbles only its own plays (`2/2` on received rows). An unpushed fresh play on the phone survives a fresh reset on the web (accepted). |
| setting | LWW per key | Allowlist only. |

Not synced in v1: queue (ROUND2), `plex_matches`/`source_matches`/`video_overrides`/`lookup_cache`/`missing_audio` (device/server specific; manual matches come over once through import, §5), `import_jobs`, `api_cache`, `lastfm_sync`.

---

## 5. Database import (item 6)

### 5.1 Picking and opening the file

- Settings → Server & sync → "Import server database…" opens a document picker with `allowsMultipleSelection = true` and types `UTType(filenameExtension: "sqlite3")`, `"db"`, `.data`. The user picks `ytp.sqlite3`, optionally with its `ytp.sqlite3-wal`.
- The importer copies the picked files (security-scoped access) into a fresh temp dir as `import.sqlite3`, plus `import.sqlite3-wal` if a file ending in `-wal` with the same stem was picked. `-shm` is ignored. **A missing WAL is the normal case:** SQLite opens the main file alone (the last checkpoint). The inspection screen says: "Changes from the last few minutes may be missing if the server was running. Stop the server or also pick ytp.sqlite3-wal to include them." If the WAL is present, SQLite replays it on open, since the copy is writable.
- It opens the copy with `SQLiteDatabase(path:)`, never the original. Checks, in order:
  - the header is `SQLite format 3\0`, else "That file isn't a SQLite database.";
  - `PRAGMA quick_check` returns `ok`, else "The database file is damaged ({detail}).";
  - the tables `tracks` and `settings` exist and at least one of `liked`/`playlists`/`history` does, else "That isn't a YTP server database."
- The temp dir (and so every copy of the secrets in the file) is **deleted when the import ends, on success or failure** (`defer`).

### 5.2 Old and new server schema versions

Per table: if it is missing from `sqlite_master`, skip it. Per column: read `pragma_table_info` and select only existing columns, defaulting the rest:

| Missing column | Default |
|---|---|
| `history.profile` | `'main'` |
| `plex_matches.manual` / `.version` | `0` / `0` |
| `source_matches` table | skip |
| `import_jobs.note` | (table skipped anyway) |
| `playlists.uid` | new random uid (`lower(hex(randomblob(16)))` equivalent) |
| `linked_playlists`, `spotify_playlists`, `spotify_art`, `video_overrides`, `lastfm_sync` tables | skip |

Unknown extra tables and columns (newer servers) are ignored. If the file has `settings.sync.server_id`, it is noted in the summary only.

### 5.3 Table mapping

Imports go through the **same apply code as the pull** (§4.4), muted, in transactions of 500 rows, with one difference: imported rows keep **`pending = 1`**. Rows the connected server already has are cleared by the next pull without being pushed (equal `changed_at` → the server copy applies, §4.6). The `changed_at` of an imported row is its own timestamp × 1000, the same as the server's backfill (§2.5).

| Server table | Import | Transform |
|---|---|---|
| `settings` | allowlisted prefs (§2.4) → settings, `changed_at = 1` | merge: only keys absent locally. Replace: overwrite. |
| `settings` sign-ins (only if "Import sign-ins" is checked) | `plex.token`, `plex.account_token`, `jellyfin.token`, `lastfm.session_key`, `lastfm.api_key`, `lastfm.api_secret` → **Keychain** (`SecretKey.*`). `plex.url`, `jellyfin.url/.user_id/.user/.server_name/.device_id`, `lastfm.username` → settings | Last.fm: import `session_key` only together with `api_key`+`api_secret` from the file. If the file has none (the server's keys came from env) and the phone has none, skip it and warn: "The Last.fm sign-in needs the server's API key. Connect to the server to copy it." Never logged. Then set the `sync.cred.*` fingerprints (§6.3) to the imported values. |
| `settings` other | skipped: `ytmusic.*` (**never**: the YouTube sign-in stays per device), `queue.*`, `profile.*`, `prefs.audio_cache_hours`, `prefs.log_youtube`, `plex.client_id`, `resolver.version`, `exportify.*`, `spotify*`, `sync.*` | |
| `tracks` | all rows | `INSERT … ON CONFLICT(video_id) DO UPDATE SET … WHERE excluded.updated_at >= tracks.updated_at`; thumbnail mapping (§9.4) |
| `liked` | all rows, entity `liked` | `id` not copied; `changed_at = added_at*1000` |
| `playlists` + `playlist_items` | entity `playlist` | items ordered by `pos`; uid from the file or new; `changed_at = updated_at*1000` |
| `linked_playlists` | entity `linked` | `changed_at = added_at*1000` |
| `spotify_playlists` | entity `spotify` | `data` must decode as `SpotifyPlaylist`, else the row is skipped with a warning; `changed_at = max(synced_at, added_at)*1000` |
| `history` | entity `history` | `scrobbled = 2, yt_reported = 2`; `changed_at = played_at*1000` |
| `plex_matches` | if sign-ins were imported, or the phone's `plex.url` equals the file's | upsert where `excluded.manual = 1 OR plex_matches.manual = 0` |
| `source_matches` | same rule with `jellyfin.url` | same |
| `video_overrides` | yes | `INSERT … ON CONFLICT(video_id) DO UPDATE … WHERE excluded.at > video_overrides.at` |
| `lookup_cache` | positive rows only (`video_id IS NOT NULL`) | `INSERT OR IGNORE` |
| `spotify_art` | yes | `INSERT OR IGNORE` |
| `lastfm_sync` | only if the Last.fm sign-in was imported or `lastfm.username` matches | merge: `ON CONFLICT(key) DO UPDATE SET lf_seen = MAX(lf_seen, excluded.lf_seen)`; replace: delete all, then copy |
| `missing_audio`, `import_jobs`, `api_cache`, `sync_index`, `sync_counter` | **skipped** | environment specific or caches |
| iOS-only `folder_files`, `folder_picks`, `import_pending` | untouched | |

### 5.4 Merge (default) vs replace (option)

- **Merge (recommended):** the LWW apply. Keys on both sides keep the newer row. Nothing that exists only on the phone is lost. Running it twice is a no-op.
- **Replace:** before importing, in one transaction **with triggers live** (not muted): `DELETE FROM liked; DELETE FROM playlist_items; DELETE FROM playlists; DELETE FROM linked_playlists; DELETE FROM spotify_playlists; DELETE FROM history;` and the allowlisted settings. This records tombstones (pending). The import then re-adds the file's keys, which turns their tombstones back into upserts. Keys that existed only on the phone stay deleted, also on the server once sync runs. Confirmation text: "Songs, playlists and plays that are only on this iPhone will be deleted (and from the server too, when sync is on)."
- The importer pauses `SyncService` while it runs (an actor-level flag) and asks for a sync when it finishes.

### 5.5 Flow and API

`ServerDBImporter.inspect(files:) throws -> ServerDBInspection` returns counts per table, `hasWAL`, `missingTables`, `signInsAvailable: [plex, lastfm, jellyfin]` and `serverId?`. The sheet shows them with the mode picker and the sign-in checkbox. Then `run(inspection, options, progress:) async throws -> ServerDBImportSummary` returns per-entity counts and warnings. Afterwards it publishes `.liked/.playlists/.linkedPlaylists/.spotifyPlaylists/.history/.prefs/.plex/.lastfm/.jellyfin`. The app wraps the run in `beginBackgroundTask`.

---

## 6. Credential sync (item 8)

### 6.1 Server keys

| Service | Server source (settings table unless noted) | Phone destination |
|---|---|---|
| Plex | `plex.url`, `plex.token` (server token), `plex.account_token` (plex.tv token) | settings `plex.url`; Keychain `plex.token`, `plex.account_token` |
| Last.fm | `lastfm.session_key`, `lastfm.username`; API key/secret = **`LastFm::keys()`**: env `LASTFM_API_KEY/SECRET` first, else settings `lastfm.api_key/api_secret` | Keychain `lastfm.session_key`, `lastfm.api_key`, `lastfm.api_secret`; settings `lastfm.username` |
| Jellyfin | `jellyfin.url`, `jellyfin.token`, `jellyfin.user_id`, `jellyfin.user`, `jellyfin.server_name`, `jellyfin.device_id` | Keychain `jellyfin.token`; settings for the rest (the phone uses the server's `device_id`, because Jellyfin ties tokens to the device id) |

A session key only works with the API key it was issued for, so the server always returns the effective key and secret, including env ones. Not shared: `plex.client_id` (each device keeps its own) and the YouTube cookie (never; see §12).

### 6.2 Endpoints

Both: if `st.cfg.access_token` is `None` → **412** `{"error":"The server only shares sign-ins when it has an access token (YTP_ACCESS_TOKEN).","code":"no_access_token"}`. Responses set `Cache-Control: no-store`. Bodies and secrets are never logged.

**E4 `GET /api/sync/credentials`** → 200:
```json
{
  "plex":     { "url": "http://192.168.1.20:32400", "token": "xxxx", "accountToken": "yyyy" },
  "lastfm":   { "apiKey": "k", "apiSecret": "s", "keysFromEnv": true, "sessionKey": "sk", "username": "alice" },
  "jellyfin": { "url": "http://192.168.1.21:8096", "token": "t", "userId": "u", "user": "alice", "serverName": "Home", "deviceId": "d" }
}
```
A service is `null` when it isn't connected: Plex needs (`url` and `token`) or `accountToken`; Jellyfin needs `url` and `token`. Last.fm is `null` when there are no keys and no session. With keys but no session it is sent with `sessionKey: null, username: null`.

**E5 `PUT /api/sync/credentials`**: same shape; any service may be omitted or null. Per service present:
- the server already has that service connected (by the same test) → that service fails with `exists`;
- Last.fm with `keysFromEnv` on the server and `apiKey` ≠ the env key → `key_mismatch`;
- otherwise store the keys (`plex.url/token/account_token`; `lastfm.session_key/username`, plus `api_key/api_secret` only when the server has no env keys; the `jellyfin.*` keys) and, for Plex, clear `plex_matches` as `Plex::set_server` does.

Response: `{"plex":"stored"|"exists"|null, "lastfm":"stored"|"exists"|"key_mismatch"|null, "jellyfin":…}`. Validation: URLs are http(s) and ≤ 512 chars; tokens 1–512 chars.

### 6.3 Direction and the 3-way rule (iOS `CredentialSync`)

The phone keeps `sync.cred.<service>` = SHA-256 hex (`Digest`) of the canonical JSON (sorted keys, no whitespace) of the server's service block **as last adopted or pushed**. On each run, per service:

| Server block | Local creds | Stored fingerprint | Action |
|---|---|---|---|
| present, fp ≠ stored | any | any | **adopt** the server's (Keychain + settings), store fp, publish `.plex/.lastfm/.jellyfin`. If Plex `url` changed: `DELETE FROM plex_matches`. |
| present, fp == stored | any | = | nothing (if the user changed or disconnected the service on the phone since, that local choice stands) |
| null | present | any | **push** via E5; if `stored`, store the fp of what was pushed |
| null | none | any | nothing |

Gates: `sync.credentials = 1`; the server reports `accessTokenConfigured`; and the address is "secure" (§1.4) **or** `sync.credentials_http = 1`. Otherwise Settings shows: "Sign-ins aren't shared: the server has no access token (YTP_ACCESS_TOKEN)." or "…: this address isn't encrypted. Use https or Tailscale, or allow it below."
**Storage:** the Keychain only (`SecretStore`, service `com.ytp`, AfterFirstUnlock). Never written to SQLite. `Log` calls never include values. Credential payloads are never written to `sync.last_error`.

---

## 7. Audio cache sync (item 9)

### 7.1 Formats and locations

- **Server:** `<data>/audio-cache/Artist - Title [videoId].mp3` (192k, tagged, via ffmpeg). Retention `prefs.audio_cache_hours` (default 3 h, 0 off, −1 forever) plus a 30 min grace.
- **Phone, play-generated copies:** `audio-cache/Artist - Title [id].m4a` (original AAC), with the phone's own retention.
- **Phone, downloaded from the server:** **`audio-cache/pinned/<name>.mp3`** (new). Pinned files: are indexed by `AudioCacheStore` like the others (`CacheNaming.cachedId` now accepts `].m4a` **and** `].mp3`); are always "fresh" (offered even when the phone's retention is 0 or short); are skipped by `purge()` and by Settings → "Clear cache"; are removed only by sync eviction or "Remove downloaded songs". If a video has both a play copy and a pinned copy, the play copy (the original) is used.

### 7.2 Server endpoints

**E6 `GET /api/sync/cache`** → 200:
```json
{ "available": true, "hours": 3, "uploads": true, "maxUploadBytes": 209715200,
  "files": [ { "videoId": "dQw4w9WgXcQ", "name": "Rick Astley - Never Gonna Give You Up [dQw4w9WgXcQ].mp3",
               "bytes": 5123456, "mtime": 1764589000 } ] }
```
Only **fresh** copies, i.e. the ones new plays would use (`AudioCache::fresh_ids` plus metadata), sorted by `mtime` descending. `name` is informational: clients never use it as a path.

**E7 `GET /api/sync/cache/{videoId}`** (HEAD is automatic in axum): `videoId` must pass `is_video_id` (`[A-Za-z0-9_-]{1,64}`), else 400. The path comes **only** from the in-memory index (`AudioCache::file(videoId)`); if there is no fresh copy, 404. Served with the existing `serve_file` (tower-http `ServeFile`: Range, 206, `Last-Modified`, `If-Range`), with `Content-Type: audio/mpeg`.

**E8 `PUT /api/sync/cache/{videoId}`**: the body is the raw m4a.
- Request headers: `Content-Type: audio/mp4`, `Content-Length` (required; 411 without it), `X-YTP-SHA256: <hex>` (required), `X-YTP-Track: <base64url(JSON Track)>` (optional, ≤ 8 KiB decoded; upserted into `tracks` when the server has no row for the id, so the tags are right).
- Checks, in order:

| Check | Response |
|---|---|
| token configured | else 412 `no_access_token` |
| `YTP_SYNC_UPLOADS` not `0` | else 412 `uploads_disabled` |
| `videoId` is exactly 11 `[A-Za-z0-9_-]` (YouTube ids only) | else 400 `invalid` |
| ffmpeg available | else 412 `no_ffmpeg` |
| hours ≠ 0 | else 412 `cache_off` |
| a fresh copy already exists | **200** `{"status":"exists"}`, body not read |
| Content-Length ≤ 200 MiB | else 413 `too_large` |
| cache dir total + Content-Length ≤ `YTP_SYNC_CACHE_MAX_GB` (default 50) | else 507 `cache_full` |
| an upload slot is free (one at a time: `Semaphore::try_acquire`) | else 429 `busy` + `Retry-After: 30` |
| fewer than 500 uploads today (in-memory counter, reset at UTC midnight) | else 429 `busy` |

- Then stream the body to `<dir>/.upload-<videoId>-<8 random hex>.part` (the name is built only from the validated id) while hashing. A size ≠ Content-Length or hash mismatch → delete the file, 400 `hash_mismatch`. Bytes 4..8 ≠ `ftyp` → 400 `not_mp4`.
- Then transcode with the **same ffmpeg command as `AudioCache::finish`** (refactor it into `transcode_into_cache(video_id, src, meta) -> Result<PathBuf>`), adding `-protocol_whitelist file` for this path. Tags come from `tags(video_id, meta)`; the output is `file_stem(video_id, tags).mp3` with mtime now. The file is registered in `files`, and the part file is deleted in every case.
- **201** `{"status":"stored","name":"…[id].mp3","bytes":N}`. A transcode failure or timeout gives 500 `transcode_failed`. The route has `DefaultBodyLimit::max(201 * 1024 * 1024)`.

An uploaded copy is then offered for the server's `hours`, like any other copy. With the default 3 h this matters little; Settings tells the user to set the server to "Forever" (§7.5).

### 7.3 Phone algorithm (`CacheSync`, runs at the end of a sync run)

Gates: `network.isUnmetered` (Wi-Fi or wired, and not constrained/Low Data; from `NetworkMonitor`) and the app in the foreground for **starting** transfers (background-session transfers already queued continue). Re-checked before each transfer.

**Download** (`sync.cache_download = 1`):
1. `listing = E6`; `local = cache.syncInventory()` (every finished file in the root and `pinned/`, with videoId, bytes, mtime, pinned flag).
2. `desired` = walk `listing.files` (mtime desc), skip ids already present locally (either directory), and keep the greedy prefix whose cumulative bytes fit in `cap = sync.cache_cap_mb × 1 MiB`.
3. For each desired file (newest first): `need = pinnedBytes + file.bytes − cap`. If `need > 0`, evict pinned files **not in `desired`**, oldest mtime first, until it fits. If it still doesn't fit, stop.
4. Download with `Authorization: Bearer`, to a temp file. Checks: final size == `bytes`, and the first bytes are `ID3` or an MPEG frame sync (`0xFF 0xE0` mask), else discard it and log. Then `cache.adoptPinned(videoId:, from:, fileName:)`. The local file name is `CacheNaming.safeName(<listing name without .mp3>)`, which must end in `[<videoId>]`; otherwise `"[<videoId>]"`; then `+ ".mp3"`. It is moved into `pinned/`, excluded from backup, and its mtime set to now.
5. At most 50 downloads per run. Publish `.audioCache` after each.

**Upload** (`sync.cache_upload = 1`, and `listing.uploads`):
- Candidates: root-directory `.m4a` play copies that are fresh by the phone's retention; id `MediaID.isYouTubeId`; not in `listing.files`; not in `sync_cache_uploads` with status ∈ {stored, exists, rejected}, or `failed` with `attempts ≥ 3`; `bytes ≤ maxUploadBytes`. Newest first, **at most 20 per run**, one at a time.
- Compute SHA-256 (`Digest`, streamed in 1 MiB chunks) and PUT with the headers above (`X-YTP-Track` from `tracks`).
- Results: 201 → `stored`, 200 → `exists`, 400/413 → `rejected` (+error), 429 → stop this run, 412/507 → stop and remember until the next info shows `uploads:true`, 5xx/network → `failed`, `attempts += 1`.
- Files that came from the server (`pinned/`) are **never uploaded**. This also prevents an MP3 → MP3 re-transcode loop.

### 7.4 Transfers (`CacheTransferring`, YTPData/Sync)

```swift
public protocol CacheTransferring: Sendable {
    /// GETs `request` into a new temporary file and returns its URL. Throws YTPError on failure.
    func download(_ request: HTTPRequest, expectedBytes: Int64) async throws -> URL
    /// PUTs the file as the request body; returns the response (any status).
    func upload(_ request: HTTPRequest, file: URL) async throws -> HTTPResponse
}
```
- `HTTPCacheTransfer` (YTPData, Linux-testable, the default and test implementation): ranged GETs of ≤ 8 MiB through `HTTPTransport`, appended to a `.part` file. It resumes with `Range` + `If-Range: <Last-Modified>`, and a 200 answer to a ranged request restarts the file. Upload sends the file as `HTTPRequest.body` (fine up to 200 MiB in tests).
- `BackgroundCacheTransfer` (app target): a background `URLSessionConfiguration.background(withIdentifier: "com.ytp.sync.cache")` with `allowsCellularAccess = false`, `allowsExpensiveNetworkAccess = false`, `allowsConstrainedNetworkAccess = false` and `sessionSendsLaunchEvents = true`. Download tasks carry `taskDescription = "dl|<videoId>|<bytes>|<fileName>"`, upload tasks (`uploadTask(with:fromFile:)`) `"ul|<videoId>"`. Delegate callbacks resume continuations kept in a dictionary by task id. **If the app was relaunched** (no continuation), `didFinishDownloadingTo` moves the file to `audio-cache/.sync-inbox/<videoId>.<bytes>.<fileName>`, and `SyncService.start()` adopts inbox files (same checks as step 4) before anything else. `AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)` hands the completion handler to it.

### 7.5 Settings copy for the cache

- "Download the server's cached songs (Wi-Fi only)" toggle; the cap picker "Up to 500 MB / 1 GB / 2 GB / 5 GB / 10 GB / 20 GB"; the row "Downloaded: {n} songs, {size}" with a destructive "Remove downloaded songs" button (`cache.removePinned(all)`).
- "Upload songs cached on this iPhone (Wi-Fi only)" toggle. Disabled with a footnote when `info.cache.uploads` is false: "The server doesn't accept uploads ({reason})."
- If `info.cache.hours` is not −1, the footnote reads: "The server keeps cached songs for {h} h. Set Settings → Playback → Keep cached songs to Forever in the web app to build up an offline library."

---

## 8. Server work split (agent S)

Edit only these files. Don't change existing handlers or the behaviour of existing routes.

| File | Change |
|---|---|
| `server/src/services/sync/mod.rs` (new) | `pub const PROTOCOL: u32 = 1`; `ALLOWED_SETTINGS`; `pub fn migrate(conn: &Connection) -> rusqlite::Result<()>` (§2: tables, uid, indexes, backfill, triggers with versioning, server id); `pub fn info(...)`; `pub fn changes(conn, since, limit) -> Result<ChangesPage, SyncError>`; `pub fn push(conn, device_id, changes) -> Vec<PushResult>`; `pub fn spawn_prune_loop(db: Db)`. |
| `server/src/services/sync/triggers.rs` (new) | trigger spec table + template → SQL (§2.3); `DROP` list. |
| `server/src/services/sync/entities.rs` (new) | data structs (serde camelCase) per entity, materialize (§3.5), validate, apply (§4.4/4.5), `upsert_tracks_tx`. |
| `server/src/services/sync/credentials.rs` (new) | gather/store (§6.2), using `LastFm::keys()`. |
| `server/src/services/mod.rs` | `pub mod sync;` |
| `server/src/routes/sync.rs` (new) | handlers E1–E8, error type → `{error, code}` with the status codes above, `Cache-Control: no-store`, `X-YTP-Device` read for logging. |
| `server/src/routes/mod.rs` | `pub mod sync;` and the routes, **before** the `require_auth` layer: `/sync/info`, `/sync/changes`, `/sync/push` (body limit 16 MiB), `/sync/credentials` (get+put), `/sync/cache`, `/sync/cache/{video_id}` (get+put, put with `DefaultBodyLimit::max(201 MiB)`). |
| `server/src/services/audiocache.rs` | add `pub fn list_fresh(&self) -> Vec<CacheFileInfo>`; `pub fn fresh_file(&self, id) -> Option<PathBuf>`; `pub fn total_bytes(&self)`; `pub async fn ingest_upload(&self, video_id, src: &Path, meta: Meta) -> anyhow::Result<(PathBuf, u64)>`; refactor `finish` to share `transcode_into_cache`; make `is_video_id` `pub(crate)`. Existing behaviour unchanged. |
| `server/src/db.rs` | at the end of `Db::open`, before `Ok(...)`: `crate::services::sync::migrate(&conn)?;` (nothing else). |
| `server/src/config.rs` | `sync_uploads: bool` (env `YTP_SYNC_UPLOADS`, default true unless `0`/`false`), `sync_cache_max_bytes: u64` (env `YTP_SYNC_CACHE_MAX_GB`, default 50). |
| `server/src/main.rs` | `services::sync::spawn_prune_loop(state.db.clone());` |
| `server/README.md` / `docker-compose.yml` | **not** touched (the coordinator documents it). |

Dependencies: use the existing `sha2`, `rand`, `uuid`, `hex`, `futures`. **`base64` is not a direct dependency.** Either decode `X-YTP-Track` with a small base64url decoder in `routes/sync.rs`, or add `base64 = "0.22"` to `Cargo.toml` (allowed; it is the only permitted addition). Stream the upload body with `axum::body::Body::into_data_stream()` + `futures::StreamExt`.

---

## 9. iOS work split (agent I)

Rules from ROUND2 apply: Swift 6, zero warnings, `#if os(iOS)` in `Sources/YTP`, own `--scratch-path .build-sync`, `./scripts/check.sh --ios` before hand-back.

### 9.1 YTPCore (additive only)

| File | Addition |
|---|---|
| `Platform/Platform.swift` | `SecretKey.syncServerToken = "sync.server_token"` (also added to `all`) |
| `Util/SettingsKey.swift` | the `sync.*` keys of §1.1, plus `syncedSettingsKeys: [String]` (§2.4) |
| `Models/Sync.swift` (new) | `SyncStatus { reachability: Reachability, activeURL: String?, syncing: Bool, lastSyncAt: Int?, lastError: String?, pending: Int, credentials: CredentialState, cache: CacheSyncState }`; `Reachability` (§1.2 cases, `unreachable(String)`); `CredentialState` (off, ok, noServerToken, insecureAddress, error(String)); `CacheSyncState { pinnedFiles, pinnedBytes, capBytes, downloading, uploadsBlockedReason? }`; `LocalCacheFile { videoId, url, bytes, modified, pinned }` |
| `Models/DataChange.swift` | `case sync(SyncStatus)` |
| `Contracts/PlaybackContracts.swift` | `protocol AudioCacheSyncing: Sendable { func syncInventory() async -> [LocalCacheFile]; func adoptPinned(videoId: String, from file: URL, fileName: String) async throws -> URL; func removePinned(_ videoIds: Set<String>?) async /* nil = all */; func pinnedStats() async -> (files: Int, bytes: Int64) }` |

### 9.2 YTPPlayback

| File | Change |
|---|---|
| `Cache/CachePart.swift` | `CacheNaming.cachedId` accepts `].m4a` and `].mp3`; add `pinnedDirectoryName = "pinned"`. |
| `Cache/AudioCacheStore.swift` | conform to `AudioCacheSyncing`. Index `pinned/` (pinned entries: never purged, always fresh in `freshFile`/`freshVideoIDs`/`isFresh`; a root `.m4a` beats a pinned copy). `clear()` leaves `pinned/` alone. `stats()` keeps counting the root only. The `.sync-inbox/` dir is ignored by purge. |

### 9.3 YTPData/Sync (new directory; all Foundation-only and tested on Linux)

| File | Contents |
|---|---|
| `SyncModels.swift` | Codable wire types of §3 (`SyncInfo`, `SyncChange`, `ChangesPage`, `PushRequest`, `PushResult`, entity data structs, `CredentialsBundle`, `CacheListing`). Tolerant decoding (unknown entity → `.unknown`). |
| `SyncSchema.swift` | v2 SQL: tables, uid, indexes, trigger template + table (§2.3, iOS placeholders), backfill, trigger versioning. Called from `Store/Schema.swift`. |
| `ServerConfig.swift` | URL normalization, `ATSPolicy.allowsPlainHTTP`, `SyncTransportSecurity.isProtected`, settings/Keychain accessors. |
| `SyncClient.swift` | E0–E8 over `HTTPTransport` with Bearer + `X-YTP-Device`; error → `SyncClientError` (unreachable, unauthorized, outdated, cursorExpired, http(status, code, message)). |
| `ServerMonitor.swift` | actor; the reachability state machine and backoff (§1.2), injected `Clock`. |
| `SyncStore.swift` | `sync_index` and cursor queries, the mute helper, pending count, tombstone pruning. |
| `EntityCodec.swift` | local read (for push) and apply (for pull/import) per entity (§3.5, §4.4); track upsert. |
| `ThumbnailMapping.swift` | §9.4. |
| `SyncService.swift` | `public actor SyncService`: `init(store: DataStore, settings: any KeyValueStore, secrets: any SecretStore, http: any HTTPTransport, clock: any Clock, random: any RandomSource, changes: ChangeBroadcaster, cache: any AudioCacheSyncing, transfer: any CacheTransferring, network: any NetworkConditions)`; `start()`, `trigger(_ reason: SyncTrigger)`, `syncNow()`, `status()`, `forgetServer()`, `pause()/resume()` (for import); the run of §4.1. |
| `CredentialSync.swift` | §6.3. |
| `CacheSync.swift` | §7.3 planner (pure functions: `desiredDownloads`, `evictions`, `uploadCandidates`) plus the executor; `NetworkConditions` protocol (`var isUnmetered: Bool { get async }`). |
| `HTTPCacheTransfer.swift` | §7.4 Linux/default `CacheTransferring`. |
| `ServerDBImporter.swift` | §5. |

`Store/Schema.swift`: `version = 2`, calls `SyncSchema.migrateV2(db)` and `SyncSchema.ensureTriggers(db)`. Managers (`LibraryManager`, `PlaylistManager`, …) need **no** changes: the triggers track them.

### 9.4 Thumbnail mapping (iOS only)

- Wire → iOS: `/api/plex/art?path=<p>` → `ytp-plex://` + percent-decode(p); `/api/jellyfin/art?id=<id>` → `ytp-jf://<id>`; anything else unchanged.
- iOS → wire: the reverse (percent-encode the path with the URL query allowed set minus `&=+/?`); `ytp-folder://…` → `null`; anything else unchanged.

Applied to every `Track.thumbnail` in data (liked.track, history.track, playlist.tracks, spotify playlist tracks, linked.thumbnail) and in the importer's `tracks` copy.

### 9.5 App target (`Sources/YTP`)

| File | Change |
|---|---|
| `UI/Settings/SettingsServerSync.swift` (new) | "Server & sync" section: address, other address (optional), access token (`SecureField`, saved to the Keychain on submit), status row (§1.2 copy, http warning), "Sync with the server" toggle, "Sync now", "Use the server's sign-ins" + "Allow sign-ins over plain http" + the §6.3 footnotes, the offline-songs block (§7.5), "Import server database…" (picker → inspection sheet → mode/sign-ins → progress → summary), "Forget server" (clears URLs, token, server id, cursor; keeps local data). Footer: "Streaming never goes through the server." |
| `UI/Settings/SettingsView.swift` | add the section (one `NavigationLink`/`Section` line). |
| `Platform/BackgroundCacheTransfer.swift` (new) | §7.4. |
| `Platform/DocumentPickers.swift` | add a multi-select database picker. |
| `App/AppEnvironment.swift` | build `SyncService` after `DataServices` (cache = `audioCache`, transfer = `BackgroundCacheTransfer.shared`, network = an adapter over `NetworkMonitor`); call `sync.start()` in `start()`. |
| `App/AppDelegate.swift` | the background URLSession events handler; register BG task `com.ytp.sync`. |
| `App/BackgroundTasks.swift` | schedule/handle `com.ytp.sync`. |
| `App/YTPApp.swift` | scene phase `.active` → `sync.trigger(.resume)`. |
| `Playback/NetworkMonitor.swift` | expose the status for the adapter; on change → `sync.trigger(.network)` (via AppEnvironment). |
| `Info.plist` | §1.4 (BG id, local network text). |

---

## 10. Acceptance tests

### 10.1 Server (`cargo test`, unit tests in `services/sync/*` and `audiocache.rs`; temp DB via `Db::open(std::env::temp_dir().join(uuid))`)

1. **Migration:** an old-shape DB (no `history.profile`, no `plex_matches.manual`, playlists without uid, rows in every synced table) → after `Db::open`: every playlist has a unique 32-hex uid; `sync_index` has one row per key with `seq = 1…n`; `sync_counter.seq = n`; `sync.server_id` set. A second open changes nothing (same counts and seq). The triggers exist (`sqlite_master`).
2. **Web writes are tracked** (the exact SQL of the existing handlers): `add_to_library` insert, `DELETE FROM liked WHERE video_id`, `UPDATE liked SET video_id, status='manual'`, playlist create/update(tracks/append/rename)/delete, link/unlink, spotify upsert/remove, `INSERT history` → each bumps seq with the right entity/key/deleted. **Not tracked:** `UPDATE history SET scrobbled=1`; `set_setting` of a non-allowlisted key; `set_setting` with an unchanged value; a re-import upsert with identical values.
3. **Monotonic changed_at:** with a sync_index row's changed_at set 1 h in the future, a web edit of that key gives `old + 1`.
4. **Changes:** pagination (`limit=2`) walks all rows in seq order; a key edited three times appears once; tombstone data is null; a row with deleted=0 but no data row is sent as deleted; `since < min_seq` → 410 `cursor_expired` after the prune.
5. **Push:** a newer change applies (`applied`, data written, origin = device, changed_at = sent); an older one gives `stale`; a tie with the same origin gives `applied` (idempotent retry); a tie with another origin gives `stale`; an invalid change in the middle of a batch gives `invalid` and the others still apply; a history push is stored with `scrobbled=2, yt_reported=2`; a playlist push replaces items in order and creates the row by uid if missing; setting validation (bad pace → invalid); `prefs.import_pace` applied → pace updated.
6. **Golden JSON:** serializing the §3.3/§3.4 example rows gives exactly those field names and types (`\u001f` keys, `playlist` as an object for spotify).
7. **Credentials:** gather returns env Last.fm keys when set; returns nulls when not connected; store refuses services that exist; `key_mismatch` with env keys.
8. **Audio cache:** `list_fresh` excludes expired copies; `fresh_file` uses only the index; `ingest_upload` (skipped if no ffmpeg) produces `Artist - Title [id].mp3` and registers it; the route-level validators reject `../x`, `a/b`, an empty id and a 12-char id for PUT.

### 10.2 iOS on Linux (`swift test --filter YTPDataTests`; `Tests/YTPDataTests/Sync/*.swift`, fixtures in `Tests/YTPDataTests/Fixtures/sync/` = the §3 JSON examples verbatim)

`FakeSyncServer: HTTPTransport` is an in-memory Swift implementation of E0–E8 with the **server rules of §4.5**, keeping its own SQLite DB that is created from a copy of `db.rs` `SCHEMA` (fixture string `ServerSchemaFixture.swift`) plus `SyncSchema` with the server placeholders. That way the fake runs the *real shared trigger SQL*.

1. **Triggers:** each `LibraryManager`/`PlaylistManager`/`PlaybackReporter`/`SettingsManager` write creates pending rows; `muted` suppresses them; applying a pull creates no pending rows.
2. **Pull apply:** a remote newer row overwrites a local pending one and clears pending; a local newer pending row survives and is pushed; tombstones delete; history arrives with `2/2`; thumbnails are mapped.
3. **Two devices plus the fake server:** offline edits on both sides with skewed clocks (`ManualClock` +2 h on one device) converge to the later real-time edit; the edit-after-seeing rule holds even when the device clock is behind.
4. **First sync:** the duplicate playlist (same name and items) is merged by uid; different items keep both; settings take the server's values.
5. **Reconcile:** a 410 → full pull deletes non-pending unseen local rows and keeps pending ones.
6. **ServerMonitor:** backoff schedule 15/30/60/120/300 s; resume or network change resets it; `unauthorized`/`outdated`/`blockedByATS`/`wrongServer` transitions; URL normalization cases; the ATS policy cases (`192.168.1.2`, `nas.local`, `nas`, `[fd00::1]` allowed; `nas.home.arpa` blocked; https always allowed).
7. **Credentials:** every row of the §6.3 table; Keychain (in-memory fake) holds the values and SQLite holds none of the secret keys (asserted by scanning `settings`).
8. **Cache planner:** cap and greedy prefix; eviction order; files already local are skipped; pinned files are never upload candidates; the `attempts` limit; not unmetered → no transfers. `AudioCacheStore`: an `.mp3` in `pinned/` is fresh with retention 0, survives `purge()` and `clear()`, and a root `.m4a` wins.
9. **Importer:** fixture server DBs built in the test (current schema; old schema without profile/manual/uid/linked/spotify tables; a main file plus a `-wal` with uncheckpointed rows, made by opening with WAL and not checkpointing, then copying both); merge twice = no-op; replace records tombstones; sign-ins go to the fake Keychain only; `ytmusic.cookie` is never read into anything; a damaged or non-YTP file gives the exact error copy; the temp dir is removed.

### 10.3 End to end against the real server (`YTP_SYNC_E2E=1`)

- `ios/scripts/sync-e2e.sh` (agent I writes it; the coordinator runs it after both agents hand back):
  ```bash
  DATA=$(mktemp -d); TOKEN=e2e-$(head -c 12 /dev/urandom | xxd -p)
  ffmpeg -loglevel error -f lavfi -i sine=frequency=440:duration=3 -c:a aac "$DATA/tone.m4a"
  (cd server && YTP_DATA_DIR="$DATA" YTP_BIND=127.0.0.1:18080 YTP_ACCESS_TOKEN="$TOKEN" YTP_WEB_DIR=/nonexistent \
     TS_EMBEDDED=0 YTDLP_PATH=/bin/true cargo run --no-default-features -q) & PID=$!
  until curl -sf http://127.0.0.1:18080/api/auth/check >/dev/null; do sleep 1; done
  (cd ios && YTP_SYNC_E2E=1 YTP_SYNC_URL=http://127.0.0.1:18080 YTP_SYNC_TOKEN="$TOKEN" \
     YTP_SYNC_E2E_M4A="$DATA/tone.m4a" swift test --scratch-path .build-sync --filter SyncServerE2E); RC=$?
  kill $PID; rm -rf "$DATA"; exit $RC
  ```
  (`--no-default-features` drops the embedded Tailscale/Go build. `YTDLP_PATH=/bin/true` stops the server downloading yt-dlp.)
- `Tests/YTPIntegrationTests/SyncServerE2ETests.swift` (`@Suite(.serialized, .enabled(if: env["YTP_SYNC_E2E"] == "1"))`), using a real `DataStore` (temp file), `URLSessionTransport`, `HTTPCacheTransfer` and a temp `AudioCacheStore`:
  1. A wrong token → `unauthorized`; the right token → `reachable`, `protocol 1`.
  2. Phone like + playlist (3 items) + a history play + `prefs.import_pace=very_slow` → sync → the server's existing endpoints show them (`GET /api/library/liked`, `/api/playlists` + `/api/playlists/{id}` in the same order, `/api/history`, `/api/status` → `prefs.importPace`).
  3. Web-side edits through the existing endpoints (`PUT /api/tracks/{id}/liked {liked:false}`, `PUT /api/playlists/{id} {tracks reversed}`, `POST /api/linked-playlists`, `PUT /api/prefs`) → sync → the phone DB matches, and no new pending rows remain.
  4. Delete on the phone (unlike, playlist delete) → gone on the server; delete on the server → gone on the phone.
  5. Push idempotency: resend the last push batch → all `applied` or `stale`, no duplicates.
  6. Credentials: GET → all null; PUT `plex {url:"http://127.0.0.1:9", token:"t"}` → `stored`; a second PUT → `exists`; GET → returned; a phone `CredentialSync` run adopts it into the in-memory Keychain.
  7. Cache: E6 empty → upload `tone.m4a` as `dQw4w9WgXcQ` with the right SHA → 201 (skipped if `YTP_SYNC_E2E_M4A` is unset) → E6 lists the `.mp3` → `CacheSync` download into `pinned/` with size matched → a Range request `bytes=0-99` returns 206 and 100 bytes → a wrong SHA gives 400 `hash_mismatch` → `../etc` gives 400.

---

## 11. Security review

| Risk | Mitigation in this design | Residual |
|---|---|---|
| **Token on LAN http** (sniffable on the same Wi-Fi) | Bearer header only (never in URLs or logs). Settings warns for non-secure addresses (§1.4). Tailscale IPs and `*.ts.net` count as secure (WireGuard or TLS). | Anyone on the LAN who captures the token can use the whole API, as with the web app over http today. Recommend `tailscale serve`/https, and a token of ≥ 32 random characters. |
| **Credentials in transit** | E4/E5 need a configured token (412 otherwise, so an open server never hands out secrets). The phone requests them only over a secure address unless the user explicitly allows http. `Cache-Control: no-store`. Never logged on either side. | A compromised token exposes Plex/Last.fm/Jellyfin. The server already holds these secrets, and the token already gives full API use (e.g. scrobbling as the user). |
| **Credentials at rest on the phone** | Keychain only (`com.ytp`, AfterFirstUnlock). Importer: secrets go straight from the temp copy to the Keychain, then the temp dir is deleted. Tests assert no secret keys in SQLite. | AfterFirstUnlock (needed for background refresh) is readable while the device is unlocked once since boot. |
| **Server DB file contains secrets** (incl. the YouTube cookie) | The importer copies it into the app's temp dir, never reads `ytmusic.*`, and deletes the copy (+WAL/SHM) in `defer`. | The user's own copy in Files stays where they put it. The picker sheet notes: "This file contains your sign-ins; delete it from Files when done." |
| **Upload abuse** (disk filling, CPU, malicious media) | Token required; YouTube-id-only names; 200 MiB body limit; one upload at a time; 500/day; total-cache cap → 507; SHA-256 and `ftyp` checks before ffmpeg; ffmpeg with `-protocol_whitelist file`, the existing 10 min timeout and transcode semaphore(2); ingested files follow normal retention. | ffmpeg parsing untrusted MP4 is the main attack surface. Authenticated-only reduces it to token holders. |
| **Path traversal via cache names** | Download and upload are addressed by `videoId` validated against `[A-Za-z0-9_-]` (11 chars for PUT). Server paths come only from the in-memory index or are built from the validated id. The phone never uses the server's `name` as a path: it sanitizes with `CacheNaming.safeName` and requires the `[videoId]` suffix. Temp names: `.upload-<id>-<rand>.part`. | None known. |
| **Push data injection** (huge or malformed rows, SQL) | All SQL parameterized; per-entity validation and size limits (§3.5); body limit 16 MiB; max 500 changes; settings allowlist + value validation (a phone can't set `ytmusic.cookie`, `plex.token`, etc. through push). | A token holder can rewrite the library, which they could already do through the existing endpoints. |
| **Pull leaks** | The settings allowlist has no secrets. History and library are user data, behind the token. | — |
| **Brute-forcing the token** | Constant-time compare (existing); failed attempts logged (path only). | No rate limit. Optional hardening (not required in this round): a 300 ms sleep before a 401 in `require_auth`. |
| **Replay / duplicate push** | Pushes are idempotent (LWW + same-origin tie rule); there are no counters to inflate. | — |
| **Background transfers** | The background session forbids cellular, expensive and constrained networks. The auth header is set per task. Inbox files are re-verified (size + magic) before adoption. | — |
| **Two clients racing** | The server's single connection serializes transactions; the triggers' per-key `MAX(…, old+1)` makes changed_at monotonic per key. | Wall-clock LWW can drop a concurrent edit made within the offset error (≈ RTT/2). Acceptable. |

---

## 12. Open questions for the user (defaults chosen; the agents implement the defaults)

1. **YouTube sign-in sync:** not synced or imported. Sharing one Google session between the NAS's Firefox and the phone risks Google signing both out. Default: no.
2. **ATS:** plain http only to IPs, `.local` and short host names. Adding `NSAllowsArbitraryLoads` (fine for a sideloaded app) would allow `http://nas.home.arpa`. Default: no; use https/Tailscale or the IP.
3. **Server cache retention:** cache sync is most useful when the server keeps copies "Forever". The design doesn't change the server's default (3 h); it suggests it in the UI.
4. **Manual matches** (`video_overrides`, manual Plex/Jellyfin picks): imported once from the DB file, not two-way synced in v1. Could become entity 7 later.

---

## Server implementation notes (agent S)

Wire format unchanged. Choices where the contract was open:

- **Last.fm "connected" for PUT /sync/credentials** means "has a session key". A server with only API keys (no session) still returns a Last.fm block from GET (`sessionKey:null`), but a PUT with a session is stored (and `exists` only once a session exists). Without env keys, PUT needs `apiKey`+`apiSecret`+`sessionKey`; with env keys, `apiKey` must equal the env key (else `key_mismatch`), and env keys are never copied into the database.
- A PUT body that fails validation (non-http URL, token outside 1-512, missing required fields) gives 400 `invalid` for the whole request; nothing is stored.
- Push: `changedAt <= 0` is `invalid`; a `deviceId` that is not 1-64 of `[A-Za-z0-9_-]`, or more than 500 changes, is a 400 `invalid` for the whole request. A DB error while applying one change rolls back its savepoint and reports `invalid` ("could not apply").
- Pull `playlist.tracks` is ordered by videoId (the order is not significant). Optional fields are sent as `null`, not omitted.
- E7 honours `If-Range` against `Last-Modified` (a mismatch returns the whole file, 200). Content-Type is `audio/mpeg`.
- E8 check order: token, `YTP_SYNC_UPLOADS`, 11-char id, ffmpeg, cache hours, "exists" (200), Content-Length (411), size (413), `X-YTP-SHA256` present and 64 hex (else 400 `invalid`), `X-YTP-Track` valid and for the same id (else 400 `invalid`), cache size (507), upload slot and daily count (429 `busy`, Retry-After 30). The daily count is consumed by any upload that gets past the slot. The `cache dir total` counts every file in `audio-cache/`.
- Settings visibility change only: `routes/settings.rs` `version()` and `Version.commit_short` are now `pub(crate)`; `routes/stream.rs` `serve_file` is `pub(crate)`. No behaviour change.
- Run end to end: `ios/scripts/sync-e2e.sh` (`--server-only`, `--keep`, `-- CMD`). It seeds by default (liked `seedLike01`, playlist "Seed list", linked `PLseed0001`, `prefs.import_pace=normal`); `YTP_E2E_SEED=0` starts empty. Env for tests: `YTP_SYNC_E2E`, `YTP_SYNC_URL`, `YTP_SYNC_TOKEN`, `YTP_SYNC_E2E_M4A`, `YTP_SYNC_E2E_DATA`, `YTP_SYNC_E2E_SEEDED`. The script builds with `--no-default-features` and restarts the server on a clean data dir before running the Swift tests.

## Round 3 note: ATS (2026-12-01)
- The round-2 IPA used `NSAllowsLocalNetworking` + `NSAllowsArbitraryLoadsForMedia`. On iOS 17+ that blocked plain-http connections to IP addresses such as `http://192.168.0.243:8090`. ATS refuses before any socket opens, so iOS never showed the Local Network prompt, and the app never appeared in Settings → Privacy → Local Network. Both symptoms seen on device.
- Info.plist now sets only `NSAllowsArbitraryLoads = true`. iOS ignores that key when the more specific keys are present, which is why they were removed.
- Sections 1.4 and 12 above describe the old policy and are superseded by this note. The app still warns when a token would travel over plain http to a non-LAN host.
