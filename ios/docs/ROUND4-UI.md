# Round 4: UI cleanup (device feedback, 2026-12-02)

Sync, Plex, Last.fm, the music folder and offline songs all work on device now. This round is about polish. The user finds several screens cluttered and verbose.

## Design direction (all agents)
- **Native iOS feel, dark.** Inset-grouped lists/sections where content is a list of settings or items, consistent spacing (8/12/16/24), and one accent colour for primary actions only.
- **Less text.** No paragraph explanations inline. Keep at most one short footer line per group. Move longer explanations behind an ⓘ button (popover/sheet) or onto a detail page. Keep the existing wording only where it's an error/status.
- **Progressive disclosure.** Secondary actions go in a toolbar `Menu` (⋯ or +), swipe actions or context menus, not rows of pill buttons. Per-row icons only when they're the primary action.
- **Mini player.** Every scrollable screen must leave room for the mini player + tab bar. Never use `.ignoresSafeArea()` on content (only on backgrounds/header images, and then `.top` only).
- **Keyboard.** Every screen with a text field dismisses the keyboard on scroll (`.scrollDismissesKeyboard(.interactively)`) and on a tap on empty space.
- **Feature parity stays.** Nothing is removed; things are only reorganised. Every action that exists today must still be reachable (check against spec-ui.md and PARITY.md).
- **Stable identity.** ForEach over model data uses stable ids (videoId/playlistId/shelf id), never `\.offset` or array indices, wherever items can be inserted, reordered or appended.

## Ground rules
Same as ROUND3.md:
- PATH: `export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"`.
- No toolchain changes, no `--sign`, don't commit.
- Swift 6 and zero warnings; `#if os(iOS)` guards on app files.
- Edit only your own files, and SendMessage "main" for anything else.
- Finish with `./scripts/check.sh --ios`.
- Nothing here can render iOS, so reason carefully about SwiftUI layout. Keep views simple, and write down your layout reasoning for anything height- or identity-sensitive.
