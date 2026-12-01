# Round 2: fixes and server sync (user feedback after device testing, 2026-12-01)

The app works on device. The user reported these issues and decisions. All of them are requirements.

## Issues to fix
1. **2x length bug.** YouTube songs report double their real length, and the second half is silent. Safari had the same problem; the web app fixed it with HLS playlists built from the file's `sidx` index (commits ee87d71, 2684118) and by repacking to plain MP4 (4c1e379). AVPlayer has the bug too: spec-playback.md §3.3.C (local HLS) was deferred, and that was a mistake.
2. **Stream with yt-dlp.** yt-dlp must be EMBEDDED in the iOS app and run on the phone. Streaming stays fully on-device and separate from the server. The existing custom InnerTube resolver remains only as a fallback, if the embedded yt-dlp fails to load or errors.
3. **YouTube rate limiting.** In normal use the app overloads YouTube's APIs and gets blocked. Keep YouTube calls to a minimum and spaced out: one global budget/pacer, aggressive caching and request dedupe, lazy loading instead of eager prefetch, and backoff on bot checks and 429s.
4. **Home infinite scroll.** Scrolling to the bottom of Home doesn't load more. Fix the continuation paging. It has to load only when the user reaches the bottom, which also helps item 3.

## Server sync (new; the app is no longer server-free)
5. **Server connection.** Settings gets a server URL and an optional access token (`YTP_ACCESS_TOKEN`). The app AUTO-DETECTS reachability, like the web app's direct check: on launch, on resume, on network change, and periodically while reachable. It syncs whenever the server is reachable and works standalone otherwise. The server is never used for streaming.
6. **Import the user's existing `ytp.sqlite3`** (the server's database file) through the document picker, mapping it into the iOS schema.
7. **Two-way sync** with the webapp server: library, likes, playlists, listening history and settings. NOT the queue.
8. **Credential sync.** On sync, the Plex and Last.fm credentials come from the server, so the user doesn't sign in again. Credentials are secrets: only send them to an authenticated client, and store them in the Keychain on iOS.
9. **Two-way audio cache sync.** The phone downloads the server's cached songs for offline play (Wi-Fi only, with a size cap setting), and uploads songs it cached that the server lacks.

## Ground rules (all agents)
- PATH: `export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"`. Never modify the toolchain; never use `xtool setup` or `--sign`. Don't commit. Don't deploy the server to the NAS.
- Swift 6 strict concurrency, zero warnings. App-target files are wrapped in `#if os(iOS)` … `#endif`.
- Several agents work concurrently: edit only the files your prompt gives you. For Linux builds use your own `--scratch-path .build-<name>`. `xtool dev build` shares `.build`/`xtool`, so wait on the lock.
- Before handing back: `./scripts/check.sh` (add `--ios` if you touched `Sources/YTP`).
