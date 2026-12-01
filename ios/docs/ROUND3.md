# Round 3: device feedback (2026-12-01, round-2 IPA on the user's iPhone)

## Issues reported, with evidence from screenshots
1. **Can't sync to the server.**
   - Server & sync shows "Can't reach the server. Working offline" for `http://192.168.0.243:8090` (the user's NAS; its web UI is also `http://ytplay.local:8090`).
   - YTP Music does **not appear** in iOS Settings → Privacy → Local Network, so the app never made a connection that triggered the local-network prompt.
   - The access-token field was empty in the screenshot.
   - Also: the NAS still runs the OLD server (the round-2 sync endpoints aren't deployed yet), so `/api/sync/info` returns 404 there even once the network works. The app must distinguish "unreachable", "reachable but the server needs updating (no /api/sync/*)", "token missing/wrong (401)" and "ok", and say so clearly.
   - Coordinator already changed Info.plist: ATS is now `NSAllowsArbitraryLoads = true` (the more specific keys were removed, because iOS ignores ArbitraryLoads when they're present).
2. **Home is partly broken without a Last.fm sign-in.** There's a big empty gap between "New releases" and "Listen again": a shelf renders with no items. Shelves without content must not render; Last.fm-only content needs a graceful fallback (match the web app's behaviour without Last.fm).
3. **Home paging is slow.** The next page must be requested well BEFORE the user reaches the bottom (prefetch when a few shelves from the end), so content is already there and the user never has to pull or wait at the bottom.
4. **Now Playing gesture.** Swiping up on the mini player only snaps open/closed. It must be interactive: Now Playing follows the finger, the user can hold it mid-way, and release opens or closes depending on position and velocity. The same goes for dragging Now Playing down to dismiss.
5. **Folders.**
   - (a) The audio cache should live in a visible folder: the app's Documents folder is now exposed in Files (Coordinator added `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`), so the user sees On My iPhone → YTP Music → its cache folder.
   - (b) Setting the local library (music) folder doesn't work: in the folder picker, tapping **Open** does nothing or fails (the screenshot shows the Files picker on an empty "Music" folder with an Open button).

## Ground rules
Same as ROUND2.md:
- PATH: `export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"`. Never modify the toolchain, never use `--sign`/`xtool setup`, never commit, never deploy, never touch server/data/.
- Swift 6 strict concurrency and zero warnings; `#if os(iOS)` guards on app files.
- Use your own `--scratch-path .build-<name>`. Edit only the files your prompt gives you, and SendMessage "main" for anything else.
- Finish with `./scripts/check.sh --ios` (it builds the IPA via package-ipa.sh).
