# Integration to-do (collected by the coordinator from the agent hand-backs)

These items cross module boundaries. The build/test agent owns them after A–D finish.

1. **DONE (agent B): folder artwork.** The scanner writes `Application Support/YTP/folder-art/<localId>.jpg` (`AppPaths.folderArt`), and `PlayerEngine.start()` calls `setFolderArtDirectory`. Original note: call `data.artwork.setFolderArtDirectory(dir)` at startup. The resolver expects `<dir>/<localId>.jpg` for `ytp-folder://<localId>` URLs, which the UI uses for music-folder tracks. Agent B's folder scanner must write embedded art to that same path.
2. **YouTube response-cache purge:** nothing calls `YouTubeMusicClient.purgeCache()` yet. Wire it into the foreground/BG catch-up pass, hourly, purging entries older than 1 week.
3. **Daily Last.fm sync:** call `data.imports.runDailyLastfmSyncIfDue()` from the foreground/BG catch-up pass.
4. **DONE (agent B): `start` is reported on first play.** Spotify album art on play: `data.playlists.artOnPlay(videoId:)` is already called by the reporter on `start` events. Verify the player emits those events.
5. **Last.fm mobile-session fallback:** `LastFmClient.completeMobileAuth(username:password:)` exists only on the concrete class. Expose it through `LastFmService` only if the UI needs it. Never store the password.
6. **Version line:** `AppModel` reads the optional Info.plist keys `YTPCommit` and `YTPBuiltAt`. Optional to fill them.
7. **Request log (checklist 92):** agent A built `YouTubeRequestLog`, but the UI didn't build the screen because YTPCore has no contract for it. Optional.
8. **Known deferrals:** age-gated videos (need a signed-in web/TV client), the iPad layout (12), the yt-dlp section (91, dropped), Plex HLS (uses MP3 transcode instead), the import resume UI, and the Jellyfin album-art fallback.

## Round 2 (build/test agent, 2026-12-01)

New features, all integrated and passing `./scripts/check.sh --ios`, `swift test` (357 tests, 3 clean runs), `sync-e2e.sh` (3 e2e tests incl. importer then double sync) and `YTP_LIVE=1 swift test`:
- Home infinite scroll: continuation loads only at the bottom.
- Embedded yt-dlp: Python 3.13 and yt-dlp packed into the IPA by `scripts/package-ipa.sh` (`Frameworks/Python.framework`, extension modules as frameworks, `python/` payload). The InnerTube resolver is the fallback. Check on Linux: `scripts/ytdlp-check.sh`.
- Length fix: `Mp4HeaderFix` (2x length bug); see spec-playback.md rows 5 and 14, section 3.3.C.
- YouTube governor: one pacer/budget, caching, dedupe, backoff (YOUTUBE-BUDGET.md).
- Server sync: library, likes, playlists, history, settings, credentials (Keychain), audio cache both ways (SYNC.md); auto-detect reachability; `ytp.sqlite3` import via the document picker; new BG task `com.ytp.sync`; `NSLocalNetworkUsageDescription`.

Device checks for Round 2: see PARITY.md "Round 2".
