# YTP Music iOS: UI and UX specification

Source of truth: the React PWA in `web/src` (read at commit d8530fd). This document lets a SwiftUI developer rebuild every screen without opening the web code. The iOS app is **standalone**: no server, no Tailscale, no cross-device queue sync, no Spotify Downloads-folder pickup. Playback engine and server logic are specified in other documents; where a screen depends on them, this spec names the capability needed ("data source") and the web endpoint it used, so the engine spec can map it.

Conventions: "pt" = SwiftUI points (the web's px map 1:1). "Web" = the PWA. Strings in quotes are the exact user-visible copy and should be kept unless a section says ADAPT.

---

## 1. App shell

### 1.1 Identity
- Name "YTP Music", short name "YTP". Description (web manifest): "Self-hosted music player: YouTube Music, Plex and Last.fm" (iOS: drop "Self-hosted").
- Theme/background color `#0f0f12` (the app is **dark only**; `color-scheme: dark`; there is no light theme). Force `.preferredColorScheme(.dark)` and set UIKit status bar to light content.
- Orientation: portrait on phone (manifest says portrait). The web also has a landscape layout for phones (see 1.6); optional on iOS, recommended to support.
- App icon: rounded square (rx 112/512), diagonal gradient `#ff4d6d` (top-left) to `#7c3aed` (bottom-right), white ring (radius 150/512, stroke 28/512) with a white right-pointing play triangle in the middle. Source: `web/public/icon.svg`; PNGs 192/512/maskable 512 and `apple-touch-icon.png` 180 exist in `web/public` and can be rasterised to the 1024 App Store icon.
- Pinch zoom disabled; rubber-band bounce of the page disabled (only inner scroll views scroll).

### 1.2 Navigation structure
Web has 6 destinations. On phones the bottom tab bar shows **5** (Playlists is omitted from the tab bar on phone width; on web it is reachable only via the desktop sidebar, a gap in the web UX). Recommended iOS structure:

| Tab (order) | Label | Icon (web) | Root screen | Notes |
|---|---|---|---|---|
| 1 | Home | HomeIcon | Home | "Listen now" |
| 2 | Search | SearchIcon | Search | |
| 3 | Queue | QueueIcon | Queue | |
| 4 | Library | LibraryIcon | Library | Add a **Playlists entry point here** (see 1.2.1) |
| 5 | Settings | SettingsIcon | Settings | |

1.2.1 Playlists reachability (improvement, required for parity of the Playlists feature): Library screen gets a top segmented control `Liked | Playlists`, or a "Playlists" row/button in its header that pushes the Playlists screen. Playlists must also be reachable by deep link `playlists`. Without this, a phone user cannot reach saved playlists.

- Each tab owns its own `NavigationStack`. Pushed routes: Collection, Artist (by id and by name), BrowseGrid, PlaylistDetail, SpotifyPlaylistDetail.
- Tab bar: web styling is bar height 58 + bottom safe area, background `rgba(10,10,13,0.96)` with 12pt blur, 1pt top border `#2c2c35`, labels 11pt, icons 22pt, selected item tinted accent `#ff4d6d`, unselected muted `#9a9aa8`. In SwiftUI use `TabView` with `.toolbarBackground(Color(0x0a0a0d).opacity(0.96), for: .tabBar)` and `.tint(accent)`.
- Re-tapping the active tab pops to root (web NavLink does this implicitly). Switching profile (Fresh start) or connection state **remounts every page and refetches** (web `key=` trick). iOS: bump an `id` on the root views when the listener profile changes.
- Back button on pushed screens: web shows a ghost pill "‹ Back" (Collection, Artist, BrowseGrid) or "‹ Playlists" (playlist details). Use the native back button; title text unnecessary.

### 1.3 Route and deep-link map
Web routes → iOS destinations. Implement an enum `Route` with these cases and a URL scheme (suggest `ytp://`) for the ones marked "link".

| Web route | iOS | Params |
|---|---|---|
| `/` | Home tab | |
| `/search?q=&tab=` | Search tab, query + tab (`all`/`songs`/`artists`/`albums`) | q, tab; q is mirrored into state while typing (replace, no history) |
| `/collection/:id?title=` | Collection (playlist, album `MPRE…`, podcast `MPSP…`) | id, optional title |
| `/artist/:id` | Artist | browseId (`UC…`) |
| `/artist?name=` | ArtistByName: resolves name to id then **replaces** itself with Artist | name |
| `/browse/:id?params=&title=` | BrowseGrid | id, params, title |
| `/queue` | Queue tab | |
| `/playlists` | Playlists screen | |
| `/playlists/:id` | PlaylistDetail | numeric local id |
| `/spotify/:id` | SpotifyPlaylistDetail | Spotify id |
| `/library?import=1` | Library, import panel pre-opened | |
| `/settings#sources`, `#music-folder`, `#jellyfin`, `#spotify`, `#connection`, `#version` | Settings scrolled to that section (`#connection` and `#version`: connection section is DROP) | |
| `/settings?lastfm=connected` / `error` | Settings + toast "Last.fm connected" / "Last.fm connection failed" | |
| `/oauth/lastfm?token=` | OAuthReturn (see 4.9). On iOS the callback arrives via `ASWebAuthenticationSession`, no route needed | |

How items choose a destination (`itemLink` in Shelf.tsx), reuse exactly:
- HomeItem `kind == artist`: `browseId` present → Artist(browseId); else ArtistByName(title).
- Not a track and has `playlistId ?? browseId` → Collection(id, title=item.title).
- Has a `track` (song or video): not a link, **tap plays** (see Card).
- `artistLink(name)`: take the first artist before `,`, ` & `, ` feat. `, ` ft. ` (case-insensitive) → ArtistByName(that).

YouTube link pasting (Search box, `links.ts`): a pasted/typed YouTube URL is parsed (hosts `youtu.be`, `youtube.com`, `music.youtube.com`, `youtube-nocookie.com`, with `www.`/`m.` stripped; scheme optional; any whitespace inside → not a link):
- video id: `youtu.be/<id>`, `/watch?v=`, `/shorts|embed|live|v/<id>`; id must match `^[\w-]{11}$`. Result `{video, videoId, list?}` where `list` is kept only if it isn't a mix (`RD…`).
- `/playlist?list=` → playlist; `/browse/MPRE…` → album; `/browse/VL<id>` → playlist `<id>`; `/browse/UC…` or `/channel/UC…` → artist; any other URL with `list=` → playlist.
- Non-video links auto-open after a 400 ms pause (so half-typed links don't navigate), the box is cleared, and it is **not** put in history. Playlist/album → Collection; artist → Artist.
- Video links show the single track as a big "From the link" result; Enter plays it with radio. If the link also carries a real playlist, show a ghost button "Open the playlist this link is from".
- Also register `ytp://` and accept shared YouTube URLs through a Share Extension / `onOpenURL` using the same parser (new iOS capability, optional).

### 1.4 Global overlays (always present above the page)
Z-order bottom to top: pages, mini player, tab bar, Now Playing (full screen), TrackMenu sheet, PlaylistPicker sheet, AudioSourceSheet, Toast. In SwiftUI: Now Playing as `.fullScreenCover` (or a custom matched-geometry slide), the three sheets as `.sheet` with `.presentationDetents([.medium, .large])` (web: max-height 80vh, bottom sheet, 520pt max width, corners 18, a 40x4 grip), Toast as an overlay.

Global state needed by all views (web `store.ts`): `queue`, `playing`, `buffering`, `position`, `duration`, `source`, `buffered` ranges, `streamKbps`, `qualityBudget`, `netKbps`, `nowPlayingOpen`, `menuTrack` (track whose TrackMenu is open), `playlistPickerTracks`, `plexMatchTrack` (track whose AudioSourceSheet is open), `toast`, `importTick` (bumped when an import finishes to refresh Library), `missing` (set of videoIds nothing can play), `likedIds`.

- Toast: one at a time, auto-dismiss after **2.8 s**, replaced by a newer one. Pill, background `--text` (#f3f3f6), text `--bg` (#0f0f12), padding 10x18, fully rounded, weight 500, max width 90% of screen, centered, 0.2 s fade in. Position: bottom = mini-player height (64) + tab bar (58) + bottom inset + 18 above the screen bottom (i.e. above the mini player).
- Missing songs: a song marked "missing" shows a red circle-X badge over its artwork everywhere (see Cover).

### 1.5 Safe areas
- Top: content pane pads by top safe area (dynamic island). Now Playing pads top by safe area + 8.
- Bottom: tab bar height = 58 + bottom safe inset; mini player sits directly above it with 6pt side margins; scroll content bottom padding = 64 (mini) + 58 (tab) + inset + 16 so the last row is never covered. The web `--vp-gap`/`viewport.ts` machinery is a workaround for an iOS-PWA bug (fixed elements clipped short of the screen bottom under a translucent status bar). **Not needed natively; do not port.** Native `safeAreaInset(edge: .bottom)` for the mini player is the equivalent.
- Sheets: bottom padding = safe inset + 14.
- Landscape (web only applies this to short phone landscape): sidebar collapses to a 64pt-wide icon rail (plus left inset), tab labels hidden, mini player spans the rest, Now Playing becomes two columns (artwork on the left sized `min(100vh - insets - 72, 40vw)`, controls on the right max 480 wide), volume row hidden. Optional for iOS; if landscape is not supported, lock to portrait.

### 1.6 Desktop/tablet layout (iPad optional)
Web >= 761 px: left sidebar 220 wide (brand "YTP" with icon 28, six nav links with 20pt icons, a ProfileToggle "Fresh start" pinned bottom), content on the right, player bar spans the content width with heart, previous, play, next, volume. For iPad use `NavigationSplitView` with those six entries. Page content max width 1100, horizontal padding 24 (phone: 14, vertical 12).

### 1.7 Login / connection screens (DROP)
Web has an access-token `Login` screen and a `ConnectionBanner` ("Your ytp server isn't reachable from this address." with a "Set up connection" button; Tailscale phases). **DROP both.** No equivalent is needed; the only "offline" state is "no internet", which individual screens handle (see per-screen states).

### 1.8 App launch sequence (what the web does once online, to mirror)
1. Start the player engine (restores queue and position).
2. Load listener profile (`main` or `fresh`).
3. Load the set of liked videoIds (`loadLibraryIds`) so hearts render filled.
4. Fetch status/prefs.
No splash content beyond the system launch screen (background `#0f0f12`, icon centered).

---

## 2. Visual design tokens (from `styles.css`)

### 2.1 Colors (dark only)
| Token | Hex | Use |
|---|---|---|
| bg | `#0f0f12` | app background, now-playing background, toast text |
| bg2 | `#17171c` | panels, inputs, sheets, tabs background, top-result card |
| bg3 | `#212128` | cover placeholder, ghost buttons, selected tab, switch off track, badges bg, current match row |
| line | `#2c2c35` | borders, dividers, seek track, progress track, tab-bar top border |
| seekBuffered | `#5b5b68` | buffered ranges behind progress |
| text | `#f3f3f6` | primary text, play button fill, seek fill (Now Playing) |
| muted | `#9a9aa8` | secondary text, inactive icons |
| accent | `#ff4d6d` | primary buttons, active track title, mini progress fill, selected tab, liked heart, links, focus |
| accent2 | `#7c3aed` | icon gradient only |
| plex | `#e5a00d` | Plex badge |
| ok | `#22c55e` | success dot, Cached badge, switch/“On” pill text |
| warn | `#f59e0b` | warning text and dot |
| danger | `#ef4444` | error text, destructive buttons |
| sidebar/tab bar bg | `#0a0a0d` (tab bar at 0.96 alpha, `rgb(10,10,13)`) | |
| player bar bg | `#17171c` at 0.97 alpha + 14pt blur, 1pt top border `line` | |
| badge YouTube | bg `#cc0000`, text white | |
| badge Jellyfin | bg `#aa5cc3`, text white | |
| badge Music folder (local) | bg `#3b82f6`, text white | |
| badge Cached | bg `ok`, text `#111` | |
| badge Plex | bg `plex`, text `#111` | |
| badge Loading | bg `bg3`, text `muted` | |
| missing badge | fill `#e5383b`, white 1.5 stroke, white X | |
| token-warn pill (YouTube sign-in expired) | bg `rgba(229,56,59,.14)`, border `rgba(229,56,59,.5)`, text `#ff6b6b` | DROP on iOS unless YouTube sign-in is kept (see 4.1) |
| fresh note | bg `rgba(255,77,109,.10)`, border `rgba(255,77,109,.30)` | |
| warning banner | bg `rgba(245,158,11,.14)`, border `rgba(245,158,11,.35)` | |
| backdrop (sheets) | black at 0.55 | |
| Now Playing backdrop | artwork scaled 1.3, blur 60, saturation 1.4, opacity 0.35 over `bg` | |

### 2.2 Typography
System font (SF). Base 15/1.4 weight regular.
| Role | Size | Weight | Color |
|---|---|---|---|
| Page title h1 | 26 (phone 22) | bold | text (margins 8 top 16 bottom) |
| Section title h2 | 18 | semibold-bold | text |
| Now Playing title | 22 | bold | text |
| Top result title | 22 | bold | text |
| Artist name | clamp(28, 6vw, 44) | bold | text |
| Track title | 15 | medium | text (accent when active) |
| Track subtitle | 13 | regular | muted |
| Duration | 13 tabular | regular | muted |
| Card title | 14 | semibold, 2 lines | text |
| Card subtitle | 12 | regular, 2 lines | muted |
| Small | 13 | | |
| Tab bar label | 11 | medium | |
| Badge | 10 | bold uppercase, tracking 0.04em | |
| Seek times | 12 tabular | | muted |
| Queue separator | 12 uppercase tracking 0.06em | | muted |
| Now playing label | 12 uppercase tracking 0.08em | | muted |
| Button | 15 semibold (small: 13) | | |
| Log stat number | 24 | bold | |
| Monospaced (code, textarea) | 13 / 0.9em | | bg3 chip, radius 4 |

### 2.3 Spacing, radii, sizes
| Item | Value |
|---|---|
| Page padding | 14 (phone), 24 (iPad); max width 1100 |
| Shelf spacing | margin 8 top, 26 bottom; scroll gap 14 |
| Card width | 148 (grid uses 140); card gap 14, row gap 18 |
| Track row | min height 60, gap 6, padding 4, radius 10; main button gap 12 |
| Track artwork | 48 square, radius 6 |
| Mini player artwork | 44 |
| TrackMenu header artwork | 52; match rows 44; playlist picker 36 |
| Collection header artwork | 120 |
| Top result artwork | 96 (round for artists) |
| Now Playing artwork | up to 400, max 78% of width, min 120, radius 14, shadow 0 20 60 black 50% |
| Artist photo | `min(200, 44vw)` circle |
| Card artwork radius | 8 (artists: circle) |
| Panel (settings section) | bg2, 1pt line border, radius 12, padding 16, bottom margin 16 |
| Input | bg2, 1pt line border, radius 10, padding 10x12; focus border accent |
| Search box | pill: bg2, 1pt line, horizontal padding 16, inner font 16 (prevents iOS zoom) |
| Buttons | capsule, padding 9x16 (small 6x12); primary accent/white; ghost bg3/text; danger text `danger`; disabled 0.4 opacity |
| Icon button | 40x40 circle, hover/pressed bg3 |
| Mini player | height 64, radius 12, side margin 6, top progress line 2 |
| Sheet | radius 18 top corners, padding 8x12, max-height 80% |
| Sheet row | padding 13x10, gap 14, radius 10 |
| Switch | 38x22 capsule, knob 16; on: accent track, white knob |
| Tabs (segmented) | pill container bg2 pad 3; items padding 6x14, selected bg3 + text |
| Dot (status) | 9pt circle; ok green, off `line`, warn amber |
| Section pill | 12 semibold, padding 2x10; "On" = green text on `rgba(34,197,94,.18)` |
| Tab bar | 58 + inset |
| Seek hit area | 44pt tall (touch), track 4pt (6 while pressed/dragging), thumb 14 (scale 0.85 idle, 1.1 pressed) |

### 2.4 Animations
- Now Playing present: slide up 40 pt with fade, 0.22 s ease-out. Sheet present: slide up 40 pt + fade 0.18 s ease-out; backdrop fade 0.15 s.
- Toast fade 0.2 s.
- Loading ring on the play button: an accent arc (top quarter of a 2.5pt circle, inset -5, big button 3pt/inset -7) rotating 360° in 0.8 s linear, shown while `buffering && playing`.
- Spinner (page loading): 32pt circle, 3pt `line` ring with accent top, 0.8 s linear rotation, 40pt vertical margin, centered.
- Mini progress fill width transitions 0.25 s linear.
- Seek track height/thumb scale transition 0.12 s. Switch knob 0.15 s. Linked-card remove button 0.12 s opacity.
- Haptic: 10 ms vibration when a long-press menu opens → `UIImpactFeedbackGenerator(.light)`.

### 2.5 Artwork rules
- Remote art loads lazily, aspect fill, no referrer. Placeholder: `bg3` square with a centered "♪" (muted). If the image fails, show the placeholder. Round for artists. Cache images on disk (web caches up to 800 images / 30 days for `googleusercontent.com`, `ggpht.com`, `ytimg.com`); use `URLCache` or an image cache with a 30-day / ~800 item policy.
- "Missing" overlay on Cover when `videoId` is in the `missing` set: black 45% scrim and a red circle-X sized `clamp(16, 44, size*0.42)`. Accessibility label "No audio". Hint (tooltip): "No audio found for this song. Pick one with ⋯ → Change audio source."
- Local-folder songs have no thumbnail URL; their cover comes from the folder index (embedded tag art).

---

## 3. Shared components

### 3.1 Cover
Params: `src`, `size` (default 48), `round`, `videoId`. Behavior in 2.5. Used everywhere.

### 3.2 TrackRow
Layout (HStack, min height 60, radius 10, gap 6, pressed/hover bg2):
`[leading?] [main button: Cover(48) + VStack(title, subtitle)] [duration] [trailing?] [⋯ MoreIcon button 40x40]`.
- Title: 1 line truncating; subtitle: `artist` plus ` · album` when album exists, 1 line.
- Active row (the track currently in the queue at the current index, matched by `videoId`, or forced by a prop): title turns accent.
- `dim` (past queue items): whole row at 50% opacity.
- Duration `m:ss` (or `h:mm:ss`); unknown shows `–:––`. **Hidden on phone widths** (also the provider tag).
- Tap main button → row's `onPlay`. **Long press (0.5 s)** on the main button → TrackMenu for the track. The ⋯ button also opens TrackMenu.
- Unmatched variant (Library only): no artwork, title at 65% opacity, subtitle shows `artist · ` plus red "no match found" or "lookup failed — retry".
- `TrackList`: plain vertical list of TrackRows, `onPlay(index)`.

### 3.3 Press-and-hold menu (`pressMenu.ts`)
Behavior to reproduce on every song surface (TrackRow main button, Card with a track):
- Finger-down starts a **500 ms** timer. Moving more than **10 pt** cancels (it's a scroll). Lifting before the timer cancels. Mouse (pointer) uses right-click instead.
- On fire: haptic, open the TrackMenu, and **swallow the touch-up** so it neither plays the item nor taps something the menu put under the finger.
- Only the primary pointer counts. Items without a track (album/artist cards) have no menu.
SwiftUI: `.onLongPressGesture(minimumDuration: 0.5, maximumDistance: 10)` that sets `store.menuTrack`, or `.contextMenu` if you want the native peek (the web design opens its own bottom sheet, so prefer the custom gesture). Disable text selection/image callout on these elements.

### 3.4 Card and Shelf
Card (width 148 default, 140 in grids): `Cover(size, round for artist)`, title (2 lines, center-aligned for artists), subtitle (2 lines, muted, center for artists).
- Tap: if `item.track` exists → play: shelf-supplied `onPlay` or **start radio from that song**; else navigate with `itemLink`.
- Long press: TrackMenu if it has a track.

ShelfView: `h2` title + right-aligned buttons, then a horizontal scroll of Cards (gap 14, snap to card start, no scroll indicators, bottom padding 6).
- "Play all" (ghost small, play icon 14): shown when **every** item is a song and there is more than one. Plays all songs in order.
- When all items are songs and count > 1, tapping a song plays the whole shelf as a queue starting at that song (Quick-picks style). Otherwise a tapped song starts a radio.
- "See all" (ghost small): shown when `more` link given (artist discography, etc.).
- Shelf margins 8 top / 26 bottom.

### 3.5 Buttons / inputs / switches (shared styles)
Use tokens in 2.3. Variants: primary (accent), ghost (bg3), small, danger text, `.on` (accent text + accent border, used by toggled "Linked in Playlists"), `link-btn` (inherits text, underline on hover/press, used for artist name links and "Try again"). Switch rows: label to the right of a 38x22 toggle; "block" variant full-width with 10 vertical margin. Forms: submit via return key.

### 3.6 HeartButton (like)
Icon-only 40x40. Filled accent heart when the track is liked **or loved on Last.fm**; outline heart otherwise. Tap toggles; disabled while the request is in flight. Behavior (`setLiked`): optimistic local update, then persist; on success toast "Added to your library" / "Removed from your library" and keep Last.fm loved state; on failure revert and toast the error. Accessibility: "Add to library" / "Remove from library", `aria-pressed`. On open it asynchronously queries the Last.fm loved state (`api.liked(videoId)`); if "Love on Last.fm" pref is on, toggling also loves/un-loves there. Appears in: Now Playing controls row (22pt), mini player on wide screens only (20pt; hidden on phone), TrackMenu (as a text row).

### 3.7 SourceBadge ("Cached", "YouTube", …)
Small uppercase pill shown next to the artist in the mini player and under the artist in Now Playing.
- While `buffering && playing`: gray "Loading" badge (replaces the source badge).
- Otherwise, if a source is known: label from `SOURCE_LABELS`: `plex` "Plex", `jellyfin` "Jellyfin", `local` "Music folder", `cache` "Cached", `youtube` "YouTube". Colors in 2.1.
- When quality is being limited for the connection (`qualityBudget != nil` and kbps known) append ` · <kbps> kbps` (e.g. "YouTube · 96 kbps").
- Tooltip/long-press help text: for cache "MP3 copy the server kept from a recent YouTube play" (iOS: "Copy saved on this device from a recent YouTube play") plus ` · N kbps`.
- Nothing shown when the source is unknown and not loading.
- Semantics of "Cached" for iOS: the song is playing from the on-device audio cache (a full copy saved after a high-quality YouTube play) instead of streaming. See Settings → Playback → "Keep MP3 copies of YouTube plays".

### 3.8 Seek bar and Player controls
Detailed in section 5.

---

## 4. Screens

Every screen is a scrolling page with 14pt padding unless noted. "Spinner" = the 32pt loading ring. `isNotConnected(e)` in the web means "no server connection": treat as "offline/no internet" on iOS and show the quiet empty state, not a red error.

### 4.1 Home ("Listen now")
**Purpose:** personalised YouTube Music feed plus mixes.
**Data:** `api.home(refresh)` → `GET /home[?refresh=1]` returns `{shelves, continuation?}`; `api.homeMore(token)` → `GET /home/more?token=` for infinite scroll; `api.discover()` → `GET /discover` returns `{shelves}` (personal mixes) loaded only when YouTube is on; status for token warning. Local music-folder shelf is built on device.
**Layout (top to bottom):**
1. Header row: h1 "Listen now" at left. At right: `ProfileToggle` (compact "Fresh start" switch; **on phone only**, because on desktop it lives in the sidebar), the "Token Expired" warning pill when applicable, and a ghost small "Refresh" button.
2. If Fresh start is active: note box: "**Fresh start** — you're listening as a brand-new user: no history, not signed in to YouTube, nothing scrobbled or added to your YouTube history. Recommendations build up from what you play here."
3. Personal shelves (`discover`), each a ShelfView keyed by title (e.g. Supermix, mixes).
4. "From your music folder" shelf (FolderShelf): shown only if the music-folder source is ON and ready with tracks; 20 **random** songs from the folder, picked once per visit (re-picked when the song count changes); all-songs shelf so "Play all" appears.
5. Error text (red), offline text ("Your mixes and recommendations will appear here once you're connected."), spinner while the first load is in flight.
6. Feed shelves (`shelves`), each ShelfView.
7. Infinite-scroll sentinel: when it comes within 900 pt of the viewport bottom, call `homeMore(next)`; show spinner while loading; append shelves; **an empty page ends the feed**. On failure: "Couldn't load more. Try again" (link button), no auto-retry loop.
8. Empty/tips: if feed empty and YouTube off: "YouTube is off, so Home is built from your libraries and what you play. Connect Plex or Jellyfin, or add a music folder, in Settings." (link to Settings → sources). If fewer than 3 shelves, not Fresh start, YouTube on: "Tip: add your YouTube Music cookie in Settings for personalised mixes, Quick picks and your Supermix." (ADAPT: "Sign in to YouTube Music in Settings for …").
**Refresh button:** label "Refresh" / "Refreshing…" while loading, disabled while busy. Tooltip: "Get a fresh feed from YouTube Music" (or "Build the feed again from your libraries" with YouTube off). Calls `home(refresh=true)`. A generation counter drops stale pages when refreshed mid-load. Pull-to-refresh is an acceptable additional iOS affordance.
**Token Expired pill** (`tokenProblem`): shown when YouTube is on, the user is signed in, the sign-in has an `expiredSince` timestamp and refresh failed or is impossible. Red pill with warning triangle "Token Expired", taps to Settings. Explanation text: "Your YouTube Music sign-in has expired: since {date}, YouTube treats the app as a signed-out visitor, so Home shows general picks instead of your mixes, and your likes and history aren't used. {refresh failure} {fix}". ADAPT: with an in-app WKWebView sign-in the app can detect expiry itself (YouTube answers as signed out); keep the pill, and make the tap open the sign-in sheet.
**Actions:** tap card (see 3.4), long press on song cards (TrackMenu), See all / Play all.
**States:** loading spinner; error; offline; empty (above).

### 4.2 Search
**Data:** `api.searchAll(q, filter?)` → `GET /search/all?q=&filter=songs|artists|albums` returning `{top, songs, artists, albums, playlists, videos, fallback?}`; `api.track(videoId)` → `GET /tracks/:id` for link results; folder songs from the on-device index (`localApi.search`) merged first.
**Layout:**
- Pill search box with a search icon (20), `type=search`, placeholder "Songs, artists, albums, or a YouTube link" (YouTube off: "Songs in your libraries"). Focus the field on open **unless** a `q` is already present.
- Tabs (segmented, horizontally scrollable): All, Songs, Artists, Albums. With YouTube off only All and Songs (a stored tab that no longer exists falls back to All). Tabs appear only when the query is non-empty and not a link.
- Query is debounced **350 ms**; each (query, tab) is one request, previous in flight is cancelled; the query and tab are mirrored in navigation state (replace, not push).
- Result order on **All**:
  1. Top result: big card (artwork 96, round for artists), caption "Top result · Artist|Album|Playlist|Song|Video", title 22 bold, subtitle. Tap: song → play with radio; otherwise navigate (itemLink).
  2. "Songs" section: first 5 songs as TrackRows plus "See all" (switches to Songs tab). Tap a song plays it **with radio** (`playRadio`).
  3. Shelves: "Artists", "Albums", "Videos" (video items map to cards with `kind video`), "Playlists".
- **Songs tab:** ghost small "Add all to queue", then all songs as TrackRows (tap = radio).
- **Artists / Albums tabs:** wrapping card grid (cards 140 wide, gap 18/14). If the top result is an artist/album it is prepended on its tab.
- Local folder songs are put first in songs, de-duplicated against server songs by `primaryArtist|normalizedTitle`.
- Notices (small boxed text): YouTube off: "YouTube is off (Settings → Audio sources), so these are songs from your libraries." YouTube search failed (`fallback`): "YouTube search isn't working right now, so these are songs from your libraries and the server's audio cache." (iOS: "…and your downloaded copies.")
- Empty results: "No results." / YouTube off: "Nothing matching in your libraries." / fallback: "Nothing matching in your libraries or the audio cache."
- Empty query hint: "Find songs, artists and albums." (YouTube off: "Find songs in your libraries.") + " Tapping a song plays it with an automatic radio; use ⋯ to queue it instead."
- Errors show in red; spinner while loading.
- If the search server fails but folder songs exist, show the folder songs only.
- Link handling: see 1.3.

### 4.3 Library (liked tracks and imports)
**Data:** `api.library.liked({provider,q,status})` → `GET /library/liked`; `api.library.jobs()` → import jobs; status/prefs; actions: `remove`, `rematch`, `match`, `importYtMusic`, `importLastfm`, `syncLastfm`, `importDeezer`, `importFile`, `importText`; `loadLibraryIds()` refreshes the global liked-id set.
**Header:** h1 "Library"; ghost small button "Import…" / "Hide import" toggles the Import panel. The panel is also **shown automatically when the library is empty**, and when the screen opens with `?import=1`.
**Import panel ("Import liked tracks")** (panel box):
- Intro: YouTube on: "Tracks from other services are matched to YouTube Music automatically. Copies in your libraries (Plex, Jellyfin, music folder) are used for playback when available." YouTube off: "YouTube is off, so imported songs are matched to your libraries (Plex, Jellyfin, music folder) when they play."
- **Matching speed** picker (YouTube on only), label "Matching speed — slower means fewer refusals from YouTube (it pauses and retries when they happen)". Options (value `importPace`, server-side default not visible in UI code, assume `normal`; confirm in the server-logic spec):
  - `original`: "Original · no spacing, no retries (fastest; refused songs are marked to retry)"
  - `normal`: "Normal · about 4 s per song (~3 h for 2,700)"
  - `slow`: "Slow · about 8 s per song (~6 h for 2,700)"
  - `very_slow`: "Very slow · about 16 s per song (~12 h for 2,700)"
- Rows (each `import-row`, divider on top):
  1. **YouTube Music** (YouTube on): subtitle "Cookie configured" / "Needs cookie in Settings" (ADAPT: "Signed in" / "Sign in in Settings"); primary "Import" button, disabled unless signed in. Starts job provider `ytmusic`.
  2. **Last.fm loved tracks**: subtitle "Connected as {user}" / "Connect Last.fm in Settings first"; buttons ghost "Import" (one-way, tooltip "Add loved tracks to the library (one way)") and primary "Sync both ways" which first shows a confirmation: "Two-way sync: every library song not yet loved on Last.fm gets loved, and loved tracks not in the library are added.\n\nAfter this first sync, removing a song on one side removes it on the other." When connected a picker "Every day": "Don't sync" (`off`), "Add new loves to the library (un-loves removed)" (`pull`), "Two-way: library ↔ loved tracks" (`both`). Jobs: provider `lastfm`, `lastfm-sync`.
  3. **Deezer** (only when the Deezer pref is on, see Settings): "Profile ID or URL (profile must be public, or supply an access token)"; fields "e.g. 123456789" and "access token (optional)"; "Import" disabled when no ID. The id is prefilled from saved Deezer user id.
  4. **Other files / paste**: help text "CSV (Exportify, TuneMyMusic, Soundiiz…), JSON, M3U/M3U8, plist, zip backups, YouTube links — or paste “Artist - Title” lines. For a Spotify playlist, export it as CSV from Exportify or Chosic's playlist exporter." (two links). A 4-row multiline text field with placeholder "Daft Punk - Get Lucky"; ghost "Choose file…" (document picker, any file; when a file is chosen show `name · N KB` with a clear (X) button and the text box is replaced); primary "Import" (adds songs immediately, each matched to YouTube on first play; tooltip "Adds the songs right away; each is found on YouTube the first time it plays"); ghost "Complete import" (YouTube on only; tooltip "Looks up every song on YouTube now (at the matching speed above), so unmatched ones show straight away"). Explanatory line (YouTube on): "Import adds the songs straight away, and each is matched on YouTube the first time it plays. Complete import looks every song up now instead." Buttons disabled until a file or text exists. After a successful import clear the file and text. Toast on start: "{label} import started" (label = file name or "Pasted list", plus " (complete)").
  - Demus export files go through this same file path (the README "Library → Import → Demus → Choose export…" flow is the document picker here).
**Jobs strip:** for each job that is running, or finished within the last 10 minutes: card with provider name (PROVIDERS map), status text `done/total` when running (`?` if total unknown) else the status word, plus ` · N matched`; running jobs show a 4pt progress bar (accent on `line`); `note` in muted small; `error` in red small. Failed status colored red. While any job runs: poll the list every **3 s**; when none is running refresh liked IDs.
**Provider names map:** local "Added here", ytmusic "YouTube Music", lastfm "Last.fm", spotify "Spotify", deezer "Deezer", demus "Demus", file "File", rematch "Retry unmatched", lastfm-sync "Last.fm two-way sync".
**Filters row:** search field "Filter liked tracks" (debounced 200 ms), picker "All sources" + the provider names (excluding rematch), toggle "Unmatched only" (status `unmatched`).
**Action row:** when there are playable (matched) tracks: primary "Play N", ghost "Shuffle", ghost "Queue all". When some entries are `unmatched` or `error`: ghost "Retry unmatched (N)" (disabled while a job runs; tooltip "Search again for tracks that didn't match (including ones whose lookup failed)"; toast "Retrying N unmatched tracks").
**List:** for each liked entry:
- Matched (has `track`): TrackRow (tap plays the playable list from that track) with trailing provider tag (hidden on phone): provider name plus " · ✓" when `status == manual` (tooltip "Matched by you") or " · on play" when `deferred` (tooltip "Found on YouTube the first time it plays"), and a "Change match" icon button (MatchIcon) that opens the Match sheet.
- Unmatched: row with title, `artist · no match found|lookup failed — retry`, provider tag, small ghost "Find match", and an X "Remove from library" (toast `Removed “{title}” from your library`).
- Not-yet-implemented in web: swipe actions. iOS recommendation: swipe-to-delete on entries (calls remove) and a swipe action "Change match".
**Match sheet** ("Change match" if it has a track, else "Find match"): subtitle "For **{title}** by {artist} · {album} ({provider})". Source tabs (only when more than one): YouTube (when on) and each connected library, in priority order; default YouTube if present else the first. Explanation when a library tab is active: with an existing match: "Plays the {Lib} file you pick, in the order set in Settings → Audio sources. The current match stays for radio and as a fallback." else "Adds the song from {Lib}. It only plays while {Lib} is reachable." Search form (initial query `artist title`; for library tabs the title only; query swaps appropriately when switching tabs) with a "Search" button; spinner; results as match rows (artwork 44, title, `artist · album · m:ss`); tapping the row previews it (YouTube: radio; library-only ids: plain play); right side "Use this" (or "current" label on the active one). On "Use this": if a library item is chosen and the entry has a YouTube match to keep, set the library match for that video and toast `“{title}” will play from {Lib}`; else set the entry's match and toast `Matched to “{track}”` (+ ` in {Lib}`), refresh liked ids. No results: "Nothing in {Lib} for that — try a shorter search (just the title)." / "No results — try a different search." No sources on: "Turn on YouTube or connect a library (Plex, Jellyfin or a music folder) in Settings → Audio sources to find a match."

### 4.4 Collection (playlist, album, podcast)
**Data:** `api.playlist(id)` → `GET /playlist/:id` (tracks); `api.playlistInfo(id)` (title, artist, thumbnail) when no `title` param and not a podcast; podcasts: `api.podcast(id)` / `podcastMore(id, token)`; `api.playlists.linked()`, `link()`, `unlink()`.
- Types by id prefix: `MPRE…` album, `MPSP…` podcast, otherwise playlist/mix.
- Header: ghost "‹ Back"; artwork 120 (info thumbnail, else first track's); title h1 (`title` param → looked-up title → podcast: first track's artist → "Album" / "Podcast" / "Playlist"); for albums a link-button with the artist (taps to ArtistByName); count text: "Loading…", `N tracks`, or podcast `N episode(s)` + " so far, newest first" while more pages remain.
- Action buttons (once tracks exist): primary "Play", ghost "Shuffle", "Queue all", "Save a copy" (opens PlaylistPicker with all tracks; tooltip "Copy these tracks into one of your playlists"), and a toggle "Link in Playlists" / "Linked in Playlists" (accent when linked). Linking stores `{id, title, subtitle (artist; for albums first track's artist), thumbnail}` and toasts `“{title}” is now in Playlists`; unlinking toasts "Removed from Playlists"; failure `Couldn't link it: …`/`Couldn't remove the link: …`. Tooltip: "Show this on your Playlists page. It opens from YouTube Music each time, so it stays up to date." The linked state is checked on open (until known, shows "Link").
- Track list: tap plays the whole list from that index (no radio).
- Podcast paging: sentinel 600 pt before the end → `podcastMore`; de-duplicate by videoId; empty page ends; error "Couldn't load more episodes. Try again".
- States: spinner; error text; offline (not-connected) shows empty list; Shuffle shuffles locally (Fisher-Yates) then plays from the first.

### 4.5 Artist
**Data:** `api.artist(id)` → `GET /artist/:id` → `{name, thumbnail, description, stats, radioPlaylistId, topSongs, songsPlaylistId, shelves[{title, items, more}]}`; `api.artistLookup(name)` → `{id|null}`; `api.playlist(songsPlaylistId)`; `api.playlist(radioPlaylistId)`; `api.browseGrid(id, params)`.
**ArtistByName:** shows a spinner, resolves the id, then replaces itself with Artist. If none: red "No artist page found for “{name}”." plus ghost "Search for “{name}”" (goes to Search with that query, replacing). Errors show the message.
**Artist page:** scroll to top on open. Back button. Header: circular photo (`min(200, 44vw)`), name h1, optional stats (muted small, e.g. subscribers), buttons: primary "Play" (plays top songs), ghost "Shuffle" (loads **all songs** playlist, falls back to top songs, shuffles), ghost "Radio" (only when `radioPlaylistId`; plays that playlist; toast "No radio for this artist" if empty, or the error).
- "Top songs" section: header with small ghost icon button "Add to queue" (queue icon) and "See all" (to Collection of `songsPlaylistId`, title `{name} · Songs`) when present; TrackList (tap plays top songs from that index).
- Other shelves (`page.shelves`): ShelfView with `more` link: if `more.browseId` starts with `VL` → Collection(`browseId` minus `VL`, title `{artist} · {shelf}`); else BrowseGrid(browseId, params, title).
- "About": h2 + description (muted, line-height 1.55, 4 lines clamp); "More"/"Less" toggle button only when description length > 280.
**BrowseGrid:** back button, h1 (title param, else the page title), spinner, card grid (140), empty text "Nothing here.".
**YouTube off:** artist pages come from YouTube Music, so "Go to artist" links (Now Playing artist, TrackMenu) are hidden when YouTube is off.

### 4.6 Playlists
**Data:** `api.playlists.list()` → `GET /playlists` (local playlists), `.create(name, tracks)`, `.get(id)`, `.update(id, {tracks|append|name})`, `.remove(id)`, `.linked()`, `.unlink(id)`, `.spotify()`, `.spotifyImport(url)`, `.spotifyRemove(id)`, `.spotifyGet(id, refresh)`, `.spotifyExport(id, csv)`.
**List screen:** h1 "Playlists". Create row: text field "New playlist" + primary "+ Create" (disabled when empty) + ghost "Save current queue" (disabled when the queue is empty; name defaults to `Queue {local date}` if the field is blank). Grid (auto-fill min 148, gap 18) of playlist cards: artwork 148 (first track art), name, `N tracks`. Empty: "No playlists yet. Use ⋯ → “Add to playlist” on any track." Load errors show as a toast.
- "From YouTube Music" section (YouTube on and linked playlists exist): "Linked playlists and albums open from YouTube Music, so they stay up to date." Grid of linked cards (subtitle, or "Album"/"Playlist" by `MPRE` prefix) with a round X button at the top-right (always visible on touch; toast `Removed “{title}” from Playlists`). With YouTube off and linked playlists present: small muted "Your N linked YouTube Music playlist(s) is/are hidden while YouTube is off (Settings → Audio sources)." With none linked and YouTube on: "Open a playlist or album from Home or Search and use “Link in Playlists” to keep it here."
- "From Spotify" section: field "Paste a Spotify playlist link" + primary "Import" ("Importing…" while busy). Help: "The list stays in sync with Spotify. Songs are found on YouTube (or in Plex) only when they play. Spotify shows the first 100 songs; for longer playlists, “Sync now” on the playlist gets the rest through Chosic." On success: toast `Imported “{name}” ({n} songs)` and open it. Imported playlists show as cards (`N songs · owner`) with the X remove (toast `Removed “{name}”`).
**Playlist detail (local):** back "‹ Playlists", artwork 120, **editable title** (tap the name, edit inline, saves on blur if non-empty and changed) with hint "N tracks · tap the name to rename"; buttons: primary "Play", ghost "Shuffle", "Queue all", danger ghost "Delete" (confirm: `Delete “{name}”?`, then back). Rows: TrackRow with leading ▲/▼ tiny buttons (22x18, reorder by swapping with neighbour) and trailing X "Remove". Tap plays from that index. iOS: replace ▲/▼ with native `.onMove` drag reordering (+ edit mode) and `.onDelete` swipe.
**Spotify playlist detail:** back "‹ Playlists"; artwork 120; title; line `Spotify · {owner} · {n} songs · synced {ago}` (ago: "just now", "N min ago", "N h ago", "N days ago"); optional note box; buttons: Play, Shuffle, Queue all, "Save a copy", "Sync now" ("Syncing…" / "Loading list…"), "Open in Spotify" (link, `https://open.spotify.com/playlist/{id}`). Rows are TrackRows (ids `spotify_…`, matched to audio at play time; art updates from the queue once the song has played). Empty: "This playlist is empty on Spotify." Opening a stale playlist re-syncs it.
  - Long lists: if the list has >= 100 songs or source is `export`, "Sync now" runs the Chosic flow: copy the playlist link to the clipboard, open Chosic's exporter (`https://www.chosic.com/spotify-playlist-exporter/`), show the box "Full list through Chosic" with the link in a code chip, "Copy link"/"Copy again", "Waiting for the export…", "Or choose the CSV" (file picker; only `.csv`; otherwise toast "That isn't a CSV file (export the playlist as CSV)"), "Not now". Web polls the server every 3 s for up to 10 minutes because the server picks the CSV up from the Downloads folder.
  - **iOS ADAPT:** drop the polling and the Downloads folder. After the user downloads the CSV in Safari/in-app browser, use the document picker (or a Share Extension/`onOpenURL` receiving the CSV) to load it; toast `Loaded all {n} songs from the export`. Open Chosic in an in-app `SFSafariViewController`. Keep the clipboard copy.

### 4.7 Queue
**Data:** local queue state (web `GET /queue`, SSE; iOS: in-memory + persisted, no sync). Ops: `queue.move(from,to)`, `remove(uid)`, `shuffle()`, `clear(false)`, `autoplay(bool)`, `jumpTo(i)`, history `api.history()`.
**Layout:** h1 "Queue" and a two-tab control "Up next" | "History".
**Up next tab:**
- Controls row: switch "Autoplay recommendations" (default **on**); ghost small "Shuffle" (disabled when fewer than 3 songs remain after the current one; shuffles only upcoming); ghost small "Save as playlist" (disabled when empty; opens PlaylistPicker with all queue tracks); ghost small "Clear upcoming" (disabled when nothing after the current item; keeps the current and past songs).
- Empty: "The queue is empty. Search for something or pick a mix on Home."
- List: every item (past, current, upcoming) as a TrackRow: past items dim (50%), current item active (accent title, **no remove button**), tap = jump to that item and play. Leading drag handle (DragIcon, 6 dots, 18pt), trailing X "Remove".
- Separators: "Up next" caption above the item right after the current one; "Autoplay · recommended" above the first auto-added item after the current (items flagged `auto`). Caption style: 12 uppercase tracking 0.06em muted, padding 14/8/4.
- **Drag to reorder:** press the handle (pointer captured, no scroll), drag; the row under the finger is the drop target; a 2pt accent line shows above/below it depending on the drag direction; the dragged row at 40% opacity; on release call move(from,to) if different. Works with touch and mouse. SwiftUI: `List` with `.onMove` and `editMode` always active on the handle, or a custom `DragGesture`; the item under the finger shows the accent insertion line. Reordering past/current items is allowed (indexes are absolute).
- Any queue operation returns the new queue which replaces local state (version guard: ignore a queue whose `version` is older than current).
**History tab:** loads `api.history()` on open (entries `{track, playedAt, source, scrobbled}`); TrackRows (tap plays with radio) with trailing small muted text: `MMM d, HH:mm` plus ` · {Plex|Jellyfin|Music folder|Cached}` when the source isn't YouTube and is known, plus " ✓" when scrobbled (tooltip "Scrobbled"). Empty: "Nothing played yet."
**Standalone:** the queue is local to the device; drop cross-device live sync. Queue and position persist across launches.

### 4.8 Settings
Page: h1 "Settings", then **panels** (rounded boxes with an h2 title, optional status dot: green ok, `line` grey off, amber warn). On a standalone app there is no "not connected" state, so the `!ready` branch (This device panel alone + "Account and playback settings appear here once you're connected to your server.") is **DROP**. Deep links scroll to a section by id (`#sources`, `#music-folder`, `#jellyfin`, `#spotify`, `#version`).

Web section order and iOS disposition (KEEP / ADAPT / DROP):

| # | Web section (id) | Disposition | Order on iOS |
|---|---|---|---|
| 1 | Audio sources (`sources`) | KEEP | 1 |
| 2 | YouTube Music | ADAPT | 2 |
| 3 | Plex / Plexamp | KEEP (talks to Plex directly from the phone) | 3 |
| 4 | Jellyfin (`jellyfin`) | KEEP | 4 |
| 5 | Music folder (`music-folder`) | ADAPT | 5 |
| 6 | Last.fm | ADAPT | 6 |
| 7 | Spotify playlists (`spotify`) | ADAPT | 7 |
| 8 | Deezer | KEEP | 8 |
| 9 | Fresh start | KEEP | 9 |
| 10 | Playback | ADAPT | 10 |
| 11 | Server on Tailscale | DROP | |
| 12 | This device (`connection`) | DROP | |
| 13 | yt-dlp | ADAPT (if the engine bundles an extractor) else DROP | 11 |
| 14 | YouTube request log | ADAPT (optional diagnostics) | 12 |
| 15 | Version (`version`) | ADAPT | 13 |

#### 4.8.1 Audio sources (KEEP)
Status dot: ok when at least one **on** source is usable, else warn.
Copy: "For each song the app tries these from top to bottom and plays the first one that has it. YouTube includes the server's MP3 copies of YouTube plays. With YouTube off the app uses only your libraries: no YouTube search, home feed or radio — those come from your libraries instead." (iOS: "…YouTube includes your on-device copies of YouTube plays.")
Control: an ordered list of exactly **four** sources: Plex, Jellyfin, Music folder, YouTube. **Default order and state: Plex, Jellyfin, Music folder (`local`), YouTube, all ON.** Any missing source is appended in default order; duplicates dropped.
Each row: rank number (1..4), name, state line, up chevron, down chevron (disabled at the ends; keyboard focus stays on the moved row), and an on/off switch. (iOS: `List` with `.onMove` plus the switch is fine; keep the explicit up/down accessibility actions.) Changes save immediately (optimistic, reverted with a toast on failure) to prefs `sources: [{id, on}]`.
State line per source:
- Plex: "Connected · {url}" or "Not connected (see Plex below)".
- Jellyfin: "Connected to {serverName|url|Jellyfin} as {user}" or "Not connected (see Jellyfin below)".
- Music folder: "No folder on this device (see Music folder below)"; "Needs a click to read the folder again (see Music folder below)" (iOS: bookmark permission lost / re-pick); "Pick the folder again for this visit (see Music folder below)"; while scanning "Scanning… N file(s) so far"; else `N track(s) in “{folder}” on this device`; ready only if tracks > 0.
- YouTube: "Signed in as {account}" / "Signed in" / "Not signed in (anonymous)"; always ready.
Off rows show "Off · {state}" and a muted name. A source that is on but not ready shows its state in amber.
Footer warnings (below the list): all off: "Everything is off, so nothing can play." (amber); none usable: "None of the sources that are on is set up yet, so nothing can play." (amber); YouTube off: "YouTube is off: nothing is sent to YouTube, and songs only play when one of your libraries has them." (muted).
Effect of YouTube OFF (affects many screens): Search tabs reduced to All/Songs and placeholder changes; Home builds from libraries; artist pages, "Go to artist", linked playlists, radio via YouTube, the "report to watch history" option and most YouTube settings are hidden; link parsing in Search is disabled.

#### 4.8.2 YouTube Music (ADAPT)
Dot: ok when signed in, warn when not, off when YouTube is off.
- YouTube off: "YouTube is turned off in Audio sources above, so the app doesn't use YouTube Music: search, the home feed and radio come from your libraries." plus, if signed in: "Signed in as **{account}** (not used while off)." and a danger ghost small "Sign out".
- YouTube on, intro: "Search, radio and public playlists work without an account. Signing in adds your personalised home feed, liked songs import, and reporting plays to your YouTube history."
- Signed in: if Fresh start is on: amber "Not used right now — Fresh start is on, so YouTube sees a brand-new anonymous listener." Then "Signed in as **{account}**" followed by either " · kept in sync with {Browser} on the server computer (checked N min ago)" or " · from a pasted cookie". Buttons: ghost small "Sync now" ("Syncing…", only when synced from a browser), danger ghost small "Sign out". Sync errors: "Couldn't refresh it from {browser} on this server ({error}). That's fine while it keeps working: the saved sign-in is still used, and YouTube rejecting it is what would need a new sign-in." When the sign-in has expired (`expiredSince`) the Home "Token Expired" pill links here.
- Signed out: primary "Sign in with Google", ghost "Already signed in? Import" (labels "Looking for your sign-in…" while busy and "I've signed in — finish" after the Google tab opened), switch "Keep in sync with the browser (so the sign-in doesn't expire)" (default **on**), error text, and a collapsible "Or paste a cookie instead (e.g. from another computer)" with instructions and a monospaced 3-row field "VISITOR_INFO1_LIVE=…; SAPISID=…; __Secure-3PAPISID=…" and "Save cookie" ("Checking…"); footer "Your sign-in is stored only on your server." Toasts: `Signed in to YouTube Music as {account} (from {browser})`, `Signed in as {account}`, "YouTube Music connected", "Sign-in refreshed". A sign-in is saved only after YouTube confirms the account.
- **iOS ADAPT:** replace everything about server browsers/Firefox/"computer that runs the server"/keep-in-sync-with-browser with an **in-app Google sign-in via `WKWebView`** loading `https://accounts.google.com/ServiceLogin?service=youtube&passive=true&continue=https%3A%2F%2Fmusic.youtube.com%2F`. When the web view reaches `music.youtube.com` read its cookies (`WKHTTPCookieStore`), keep them in the Keychain, verify the account with a YouTube Music request (show the account name), then dismiss. "Sign in with Google" opens this sheet (full-screen, with Cancel). "Already signed in? Import" and "Keep in sync" go away (cookies are kept fresh by the web view's store; re-open the sheet if expired). "Sync now" becomes "Refresh sign-in" (re-reads cookies). Keep "Sign out" (clear Keychain + web view data). The cookie-paste disclosure may stay as an advanced option. Footer: "Your sign-in is stored only on this device."

#### 4.8.3 Plex / Plexamp (KEEP)
Dot ok if connected else off. Copy: "When a track also exists in your Plex music library, it can play from Plex (lossless if your files are), in the order set in Audio sources."
- Connected: shows `{url}`, ghost small "Change server", danger ghost small "Disconnect".
- Not connected: primary "Sign in with Plex" starts the PIN flow (`plexPin` → `{id, code, authUrl}`), opens `authUrl` (iOS: `ASWebAuthenticationSession`/Safari sheet), shows "Waiting for approval… If no window opened, open plex.tv." and polls `plexPinCheck(id)` every 2 s until authorized, then lists servers (`plexServers`) and refreshes.
- Server list: each server name (+ "(shared)" when not owned) with one ghost small button per connection labelled `Local|Relay|Remote · {uri without scheme, first 48 chars}`; choosing calls `plexSetServer(uri, token)`, toast "Plex server connected".
- Collapsible "Manual connection": fields `http://192.168.1.10:32400` and `X-Plex-Token`, primary "Connect" (enabled when both are filled).
- Standalone note: the phone must reach Plex directly (LAN or remote/relay URL from plex.tv); iOS needs the Local Network permission prompt (`NSLocalNetworkUsageDescription`) and an App Transport Security exception for plain-HTTP LAN servers (`NSAllowsLocalNetworking`). Codecs iOS can't play are transcoded to MP3 by Plex (keep).

#### 4.8.4 Jellyfin (KEEP)
Dot ok/off. Copy: "Like Plex: when a song is also in your Jellyfin music library, it can play from there (lossless if your files are)."
- Connected: `**{serverName|"Jellyfin"}** as {user} · {url}` + danger ghost small "Disconnect" (errors toast).
- Not connected: fields "Server URL, e.g. http://192.168.1.10:8096" (URL keyboard), "Username", "Password" (secure), primary "Connect" ("Connecting…"; disabled without url+username). Success toast `Connected to {serverName|Jellyfin}`; failure shows red small error. Footer "The sign-in is stored only on your server." (iOS: "…on this device", store the token in the Keychain.)

#### 4.8.5 Music folder (ADAPT)
Dot: warn on error or when permission/re-pick is needed, ok when ready, off when none. Copy: "A folder of music on this device (this browser): the app reads the files in it and all its subfolders (tags, length, cover art) and keeps the list here. Songs that match play straight from the files. Other devices have their own folder, or none." (iOS: "…on this iPhone…").
States (`state`): `none`, `permission`, `repick`, `ready`.
- Web-only copy to drop: "This browser can't open folders. Use Chrome or Edge on a computer." and "This browser can't keep the folder between visits…". On iOS the folder is chosen with `UIDocumentPickerViewController` (folder) and kept with a **security-scoped bookmark**, so it persists (no `repick`); when a bookmark goes stale show "Pick the folder again" (the `repick`/`permission` messages).
- Folder name in bold with `· scanning… N file(s) looked at so far` or `· N track(s) · last scanned {ago}` (ago as in `ago()`: "just now", "N min ago", "N h ago", "N d ago").
- Buttons: primary "Choose folder…" (when none) / "Pick folder again…" (re-pick) / ghost "Choose another folder…"; "Allow access" (permission state); ghost small "Rescan now" (ready; disabled while scanning); ghost small "Remove" (confirm: "Stop using this folder on this device? Its song list and your picks here are removed (the files stay).", toast "Music folder removed").
- Red error text from the scanner.
- Scan reads tags (title, artist, album, duration, embedded cover). Also feeds Home's "From your music folder" shelf and Search (songs from the folder merge first).

#### 4.8.6 Last.fm (ADAPT)
Dot ok if connected else off. Copy: "Scrobbles what you listen to and adds Last.fm's similar tracks to recommendations and autoplay."
- Not configured (no API key/secret): "Create an API account at last.fm/api/account/create (callback URL: {origin}/oauth/lastfm), then paste the key and secret." Fields "API key", "Shared secret"; primary "Save" (enabled with both). **iOS ADAPT:** the callback URL becomes the app's custom scheme (e.g. `ytp://oauth/lastfm`); show that exact string. Keep key/secret in the Keychain. (Alternatively ship built-in keys; decide in the server-logic spec.)
- Configured, not connected: primary "Connect Last.fm": get the auth URL (`lastfmLogin(callback)`) and open it with `ASWebAuthenticationSession(callbackURLScheme: "ytp")`; the callback carries `?token=`; exchange it (`lastfmSession(token)` → username) and toast `Last.fm connected as {username}`. Errors toast. Missing token: "Last.fm didn't return a token".
- Connected: "Scrobbling as **{username}**" + ghost small "Disconnect".

#### 4.8.7 Spotify playlists (ADAPT)
Copy: "Spotify playlists imported on the Playlists page show their first 100 songs from Spotify's public page. For longer ones, “Sync now” on the playlist copies its link and opens Chosic's playlist exporter: paste the link there and download the CSV, and the server picks the download up by itself and fills in the rest."
- Web also shows `ExportFolder`: "Playlist exports (CSV) are picked up from {dirs} (set here)." with a Change link and a field "Folder on the server, e.g. /mnt/c/Users/you/Downloads" with Save / "Use Downloads". **DROP this control** (server-only). Replace the copy with: "…download the CSV and open it with YTP (Share → YTP, or Choose CSV on the playlist) to fill in the rest."

#### 4.8.8 Deezer (KEEP)
Dot ok when on, else off. Single switch "Show the Deezer favourites import in Library → Import". Default **off** (`prefs.deezer`).

#### 4.8.9 Fresh start (KEEP)
Dot ok when active, off otherwise. Copy: "Listen as a brand-new user with no history — handy for discovering music outside your usual taste, or for guests. While it's on, YouTube Music sees an anonymous new listener (not your Google account), the app keeps a separate play history and queue that its recommendations learn from, and nothing is scrobbled to Last.fm or added to your YouTube history. Your library, playlists and settings stay the same."
- `ProfileToggle` (see 4.11) and, once loaded and (plays > 0 or active): "Fresh start history: N play(s) since {date}." plus ghost small "Reset to brand new" (confirm: "Forget everything the Fresh start profile has learned and start over?"; toast "Fresh start profile reset — brand new again").
- Standalone: profile is per device; two histories/queues (main and fresh) kept locally; the queue shown switches with the profile.

#### 4.8.10 Playback (ADAPT)
Panel title "Playback" with:
1. Switch "Scrobble to Last.fm" (`scrobble`, default **on**). KEEP.
2. Switch "Add played tracks to my YouTube watch history (improves YouTube Music recommendations)" (`reportYoutube`, default **on**; shown only when YouTube is on). KEEP (needs YouTube sign-in).
3. Switch "♥ also loves / un-loves the song on Last.fm" (`loveOnLastfm`, default **on**). KEEP.
4. Picker "Daily Last.fm loves sync": "Off" (`off`, **default**), "Loved tracks → library" (`pull`), "Two-way: library ↔ loved tracks" (`both`). KEEP (run with `BGAppRefreshTask`; best-effort).
5. Picker "Keep MP3 copies of YouTube plays" (`audioCacheHours`): Off (0), 1 hour, 3 hours (**default**), 6 hours, 12 hours, 1 day, 3 days, 1 week, 30 days, Forever (-1). Help: "Once a song from YouTube has fully loaded at high quality, the server saves it as a tagged MP3 (title, artist, album, cover) and plays that copy instead, shown as “Cached”. {N} saved now ({size})." and with Forever "Copies are never deleted automatically…". Disabled with "Needs ffmpeg on the server (install it, or set YTP_FFMPEG), then restart the server." when conversion unavailable. **ADAPT:** copies live in the app's Caches/Application Support directory on the phone; show `{N} saved now ({MB or GB})`; add a "Clear cache" button; text changes to "…the app saves it as a tagged copy… on this iPhone". The ffmpeg-missing message is DROP unless the engine needs it (if conversion is not possible on-device, store the original container and keep the label "Cached"). Size formatting: >= 1 GB as `x.x GB`, else `N MB`.
6. Picker "Audio quality · this device only" (`QualityPref`, stored locally, default `auto`): 
   - `auto`: "Automatic · adjusts to the connection to your server" → iOS: "…to your connection"
   - `high`: "High · original quality (YouTube ~130 kbps, Plex file as-is)"
   - `normal`: "Normal · about 96 kbps (YouTube ~66 kbps)"
   - `low`: "Low · about 50–64 kbps, for very slow connections"
   Below it: "Measured connection to the server: about {x Mbps|N kbps}. " or "The connection to the server is measured as songs load. "; for auto: "Streaming at full quality." or "New songs are limited to about {budget} kbps." and " A stall mid-song switches it to lower quality straight away." Manual budgets: high none, normal 96, low 48 kbps. Auto budget is about half the measured speed. Consider separate Wi-Fi / Cellular choices on iOS (new).
7. **Crossfade** ("Crossfade between songs: off | N s · this device only"): slider 0..12 s step 1, default 0. Help: "The next song in the queue is loaded once the current one has finished downloading, so songs change without a pause, and the last N s of each song fade into the next." On the web, iPhone/iPad can't change the volume, so this was hidden ("Crossfade isn't available in this browser (iPhone and iPad don't let web pages change the volume). The next song is still downloaded ahead of time."). **A native app can do it: KEEP and enable it on iOS** (needs the engine's dual-player support). The Volume slider in the player (see 5) stays absent: phone volume is hardware.

#### 4.8.11 Server on Tailscale (DROP) and This device (DROP)
Server tailnet state, "Sign the server in to Tailscale", away-from-home access toggle/setup wizard (`TailnetSetup`), "Check connection", QR code "Open on your phone", connection mode text. All DROP. Do not include the "Away-from-home access" pill or setup.

#### 4.8.12 yt-dlp (ADAPT or DROP)
Web: if YouTube off: "Not used while YouTube is off in Audio sources." else "Version {v|not installed} · {path}", "YouTube changes often; if playback breaks, updating yt-dlp usually fixes it.", ghost "Update yt-dlp" ("Updating…", toast `yt-dlp {version}`). Standalone: decide per the playback-engine doc. If the app embeds its own stream extractor, show **"Playback engine"**: version string, a "Check for updates" button (fetch an updated extractor definition/JS) and the same help text. If the engine has no updatable part, **DROP**.

#### 4.8.13 YouTube request log (ADAPT, diagnostics)
Panel "YouTube request log", dot ok when logging. Copy: "Records every call the server makes to YouTube (API requests, play reports, yt-dlp, artwork), how long it took, and which screen or background job caused it. Use it to see whether something is calling YouTube too often." Switch "Log YouTube requests" (`logYoutube`, default off). Shows file path, background spacing text ("Imports and syncs space their requests ~N.N s apart" + " (slowed down after YouTube refused requests)" when the gap exceeds 4 s times the pace multiplier normal 1, slow 2, very_slow 4; "Imports run at the original speed: no spacing between requests and no retries." for `original`), 4 stat tiles (Last minute, Last 10 min, Last hour with requests count, `avg N ms · max N.N s`, `· N cached`, red `N timed out · N rate-limited · N failed`; Busiest minute), breakdown lists ("By caller (last hour)", "By request (last hour)", "Same request 3+ times (last hour)"), a collapsible "Recent requests (N)" table (time, `kind endpoint detail`, `outcome status · ms · try n`, origin, error), "Download log" (share sheet `youtube-YYYYMMDDTHHMMSS.log`) and "Clear". Polls every 5 s while logging. **iOS:** keep as an advanced/diagnostic section if the engine logs requests; hide the file path; use the share sheet for Download. Low priority.

#### 4.8.14 Version (ADAPT)
Web shows "Server: {commit} · built {date}", "This page: {commit}", and mismatch warnings ("This page is older than the server: refresh the page…"). **iOS:** one line "App version {CFBundleShortVersionString} ({build}) · commit {hash} · built {date}"; drop the server/page comparison. Commit links to `https://github.com/Person1080p/ytplayer/commit/{hash}`.

Settings toasts used: "Last.fm connected", "Last.fm connection failed" (from the query string), plus those named above.

### 4.9 OAuthReturn
Web page `/oauth/lastfm?token=…`: shows a spinner, exchanges the token (`api.lastfmSession(token)`), toasts `Last.fm connected as {username}`, then navigates to Settings (replace). Errors: red "Login failed: {message}" and a ghost "Back to settings" ("Last.fm didn't return a token", "Unknown provider"). Runs once (guard against double effects). **iOS ADAPT:** not a screen; the same logic runs when `ASWebAuthenticationSession` returns. On failure show an alert/toast "Login failed: {message}".

### 4.10 Sheets (global)
All sheets: bottom sheet with grip bar (40x4, color `line`), tap-outside or swipe-down dismiss (Esc on web), bg2, radius 18 top.

**TrackMenu** (opened by ⋯, long press, Now Playing ⋯): header = artwork 52 + title + artist. Rows (icon 20, gap 14, each closes the sheet after acting except where noted):
1. Play now (PlayIcon) → insert at the current position and start (`enqueue([t], "now")`).
2. Play next (PlayNextIcon) → insert after current (`"next"`).
3. Add to queue (QueueIcon) → append (`"end"`).
4. Start radio (RadioIcon) → replace queue with this song plus a radio.
5. Add to playlist… (ListIcon) → **swaps** to PlaylistPicker (menu closes, picker opens).
6. Add to library / Remove from library (HeartIcon outline/filled) → `setLiked`.
7. "Go to {first artist before comma}" (SearchIcon) — only when YouTube is on; closes Now Playing if open, navigates to ArtistByName.
8. Change audio source… (MatchIcon) — only when at least one source tab exists for the song; swaps to the AudioSourceSheet.

**PlaylistPicker:** title "Add to playlist" (or "Add N tracks"); create row: field "New playlist name" + primary "+ Create" (disabled when blank; toast `Created {name}`); then a list of existing playlists (artwork 36, name, `· count`); tapping appends the tracks and toasts `Added to {name}` and closes. Errors toast.

**AudioSourceSheet** ("Change audio source"): header artwork 52, title "Change audio source", subtitle `title · artist · m:ss`. A "now playing from" sentence (small): 
- missing and no library plays: "No audio found for this song. Pick a source below." (red)
- library plays: `Plays from {Lib}: {item title} · {item artist}.`
- cache: "Plays from the server's MP3 copy of a YouTube play." (iOS: "Plays from the copy saved on this device.")
- YouTube: "Plays from a YouTube video you picked: {t}." / "Plays from YouTube (its own video)." / "Plays from YouTube: {t} · {artist}." / "Nothing was found on YouTube. Pick a video below." / "Found on YouTube the first time it plays, or pick one below."
Tabs (segmented, only if more than one): in the saved priority order, **YouTube** (only while on and the song is not library-only), **Plex**, **Jellyfin**, **Folder** (only connected libraries, excluding the song's own library). Opens on the source that plays now.
- **YouTube tab:** if a library plays: "{Lib} plays this song now: it comes before YouTube in Settings → Audio sources. To use YouTube, choose “Never use {Lib} for this song” on the {Lib} tab." Current video row (artwork 44, title, `artist · m:ss`, "current"). For a song with its own video: "Wrong video? Search YouTube and pick the right one; this song plays from it from now on." Search form (initial `firstArtist title`) with "Search YouTube" ("Searching…"); results combine songs and videos (de-duplicated, library-only ids excluded); each row `Song|Video · artist · m:ss` with "Use this" (or "current"). Links: for own-video songs with a picked video: "Go back to the song's own video" ("Switching…"); for songs from other services: "Let the app look again automatically" ("Looking…"). Auto-searches immediately when nothing was found or the song is missing. Empty: "Nothing on YouTube for that. Try fewer words."
- **Library tab (Plex / Jellyfin / Folder):** amber if that source is off: "{Lib} is turned off in Settings → Audio sources, so nothing plays from it until it's on again." Buttons (ghost small): "Back to automatic" (when mode isn't auto), "Never use {Lib} for this song" (when mode isn't off). Mode text: off "Never plays from {Lib}. Pick a track below to change that."; picked "Plays the {Lib} track you picked. “Back to automatic” lets the app choose again."; auto with a current match "Plays the highlighted {Lib} track when {Lib} is its first source. Pick another to always use that one."; no match "No {Lib} copy matched automatically. Pick one to use it." Search form (initial: title) "Search {Plex|Jellyfin|Folder}"; candidates listed (each `album · artist · m:ss` plus " · live" flag) with "Use this"/"current". Empty: "Nothing in {Lib} for that. Try a shorter search (just the title)."
- Every change applies immediately, reloads the source if that song is playing (toast adds " — switching now"), toasts like `Plays from YouTube: {title}`, `Plays from {Lib}: {album|title}`, "Back to automatic {Lib} matching", `Won't play from {Lib}`, "Back to the song's own video", `Found: {title}`, "Still nothing on YouTube: pick a video below", and closes the sheet.
- No tabs at all: "Turn on YouTube or connect a library (Plex, Jellyfin or a music folder) in Settings → Audio sources to choose where this song plays from."

**Toast:** see 1.4.

### 4.11 ProfileToggle
Switch "Fresh start" (label turns accent when on). On when the active profile is `fresh`, off for `main`. Disabled while switching. Tooltip (iOS: accessibility hint): "Listen as a brand-new user: no listening history, not signed in to YouTube, no scrobbling". On change: set the profile; toast "Fresh start on — recommendations without your history" / "Back to your profile" (errors toast the message). Switching remounts pages (refetch Home etc.) and swaps the queue. Placement: Home header (phone), Settings → Fresh start panel, sidebar foot (iPad). Compact variant uses 13pt text.

---

## 5. Player

### 5.1 Mini player (bar)
Hidden when nothing is queued. Fixed above the tab bar, 6pt side margins, height 64, radius 12, bg2 at 0.97 + 14pt blur, 1pt top border, clipped.
- Top edge: a 2pt progress line (track `line`, fill accent with 0.25 s linear width animation, buffered ranges in `seekBuffered` behind the fill). **On touch devices it is not interactive**: tapping the bar opens Now Playing. (Web makes it a seek bar only with a mouse; iPad pointer support optional.)
- Left (tappable area, opens Now Playing): artwork 44 (with missing badge), title (1 line), artist + SourceBadge (1 line).
- Right controls (phone): Play/Pause (40x40 white circle with dark glyph; loading ring while `buffering && playing`) and Next. **Hidden on phone:** heart, previous, volume (shown on wide screens: heart 20, previous, play, next, volume slider with mute).
- Swipe gestures are not in the web; optional iOS additions: swipe up on bar opens Now Playing, horizontal swipe = next/previous.

### 5.2 Now Playing (full screen)
Open: tap the mini player. Close: chevron-down button (28) at the top-left, Esc on web; iOS adds drag-down to dismiss.
Layout, top to bottom, centered column max width 520, side padding 24:
1. Header row: close chevron (28), label "Now playing" (12 uppercase, muted), ⋯ button (opens TrackMenu).
2. Artwork: square, up to 400 / 78% width, takes remaining height (min 120), radius 14, soft shadow; blurred full-bleed backdrop of the same art (see 2.1).
3. Meta (centered): title h2 22 bold, then `artist` + ` · album`. The artist is a tappable link ("Go to artist": closes Now Playing and opens ArtistByName) **only when YouTube is on**, plain text otherwise. SourceBadge below (the "Cached"/"YouTube"/… badge).
4. Seek bar with times (see 5.3).
5. Controls row (max width 420, space-between): Heart (22), Previous (30, filled), **Play/Pause** (72x72 white circle, glyph 34, loading ring inset -7 3pt while buffering), Next (30), Queue button (QueueIcon: closes Now Playing and opens the Queue tab).
6. Volume slider row: web only on desktop with adjustable volume; **absent on phones** (hardware buttons). Do not build.
7. Footer: ghost button "(radio icon) Start radio from this song" pinned to the bottom (`margin-top: auto`) which replaces the queue with a radio from the current track.
Vertical spacing: clamp(10, 3vh, 24) at the bottom; content never scrolls unless the screen is extremely short (then it scrolls).

### 5.3 Seek bar behaviour (important)
Two forms: the Now Playing one (big, with times) and the mini player's (static line on touch).
- Geometry: visual track 4pt tall (6pt while pressed/dragging), rounded, color `line`; buffered ranges drawn as `seekBuffered` segments (each `[start,end]` seconds clamped to duration); fill is `text` (#f3f3f6) in Now Playing (accent in the mini player); thumb 14pt circle, scale 0.85 idle / 1.1 pressed; times row below: elapsed left, total right (12pt tabular muted); when duration unknown the bar does nothing.
- **Touch target is 44pt tall** (recent change: "taller touch target"), laid out in the same space as the 28pt design (negative 8pt vertical margins) so a tap near the thin track doesn't miss and land on the time labels.
- Interaction: finger down sets a **drag position** immediately at the touch x (a plain tap works: down then up at the same x); moving updates the drag position; **the actual seek happens on release** (not on every move), at the x of the release. Cancel (system cancel) discards the drag without seeking. While dragging, the thumb/fill/elapsed time show the **drag position** and a small time tooltip (bg3, radius 6, 12pt tabular, clamped 20pt from each edge) floats above the thumb. While dragging do not let the scroll view or sheet-dismiss gesture steal the touch (use a high-priority `DragGesture(minimumDistance: 0)`, set the sheet/dismiss gesture to not interfere).
- **"Seekbar stays where you tapped" fix (commit 9b385f7):** after a seek the displayed position must be **pinned to the requested target** until the player reports the seek finished. On iOS (HLS and non-HLS), AVPlayer/Safari can report the *old* playback time until the new spot is loaded, which made the bar jump back as if the tap had failed. Implementation to mirror: on `seek(t)`: clamp `t` to `[0, duration - 0.5]`, remember `seekTarget = t`, immediately set the published `position = t`, then ask the player to seek. In every time update (periodic observer) and on seek completion: if a seek is still in progress, publish `seekTarget` instead of the player's current time; otherwise clear `seekTarget` and publish the player's real time. In AVPlayer terms: set `position = target` on seek start, ignore periodic time updates while the `seek(to:completionHandler:)` hasn't completed (or `timeControlStatus`/seeking flag), and resume tracking when it completes (use `toleranceBefore/After: .zero` for accurate seeks). Seeking also ends any crossfade and quiets pending fades.
- Accessibility: the bar is a `slider` ("Seek") with value text `"{elapsed} of {total}"`; keyboard/VoiceOver adjust: left/right ±5 s, up/down ±10 s, Home = 0, End = end. Use `accessibilityAdjustableAction` (±5 s) and `accessibilityValue`.
- Buffered ranges: from the player's loaded time ranges; shown for streamed songs, whole bar buffered for cached/local.
- Mouse only (iPad pointer): hover shows the time under the pointer and a lighter "would seek to here" overlay; mini bar becomes a 14pt tall hit zone (3pt visual, 5 on hover).

### 5.4 Play / Pause / loading
- Button toggles play/pause. `buffering && playing` shows the rotating accent arc around the button (and the gray "Loading" badge instead of the source badge).
- iOS-specific web notes (so the native engine matches): only the active player may play; pause stops everything; the preloaded next song must never start on its own. Lock-screen/Control-Center: Now Playing info (title, artist, album, art, duration, elapsed) and remote commands (play, pause, next, previous, seek) are required natively (the PWA used the Media Session). Per the memory notes: iOS "Now Playing" opens the first-installed web app; the native app removes that problem.

### 5.5 Queue behaviour surfaced in UI
- Tapping a song in Search/History/radio-style surfaces plays it **with an automatic radio** appended (queue = song + recommendations flagged `auto`).
- Tapping a song in a list context (album, playlist, library, queue, quick-picks shelf, top songs) plays the list from that index.
- Play now / next / end insertion via TrackMenu; Play all / Shuffle / Queue all on list screens.
- Autoplay toggle (Queue screen) tops the queue up with recommendations when it runs low.

---

## 6. Icons (web set to SF Symbols)

All web icons are 24x24 viewBox, stroke 2, round caps, currentColor; play/pause/next/previous are filled. Default render size 22 (tab bar 22, sidebar 20, small buttons 14-18, big play 34).

| Web icon | Used for | Suggested SF Symbol |
|---|---|---|
| PlayIcon | play, "Play" buttons | `play.fill` |
| PauseIcon | pause | `pause.fill` |
| NextIcon | next | `forward.end.fill` |
| PrevIcon | previous | `backward.end.fill` |
| HomeIcon | Home tab | `house` (`house.fill` selected) |
| SearchIcon | Search tab, search box, "Go to artist" row | `magnifyingglass` |
| QueueIcon | Queue tab, "Add to queue", "Queue all" | `list.bullet` (or `text.line.last.and.arrowtriangle.forward`) |
| LibraryIcon | Library tab | `books.vertical` (`music.note.list` alt) |
| ListIcon | Playlists, "Add to playlist", "Save a copy"/"Save as playlist" | `music.note.list` (or `list.bullet.rectangle`) |
| SettingsIcon | Settings tab | `gearshape` |
| MoreIcon (3 dots vertical) | ⋯ track menu | `ellipsis` (rotate 90°, `ellipsis.vertical` via rotation) |
| ShuffleIcon | Shuffle buttons | `shuffle` |
| RadioIcon | Radio / "Start radio" | `dot.radiowaves.left.and.right` |
| HeartIcon / HeartFilledIcon | like | `heart` / `heart.fill` |
| MatchIcon (two arrows) | Change match, Change audio source, Retry unmatched | `arrow.triangle.2.circlepath` |
| PlusIcon | Create | `plus` |
| TrashIcon | Clear upcoming, Delete | `trash` |
| ChevronDown | close Now Playing, source move down | `chevron.down` |
| ChevronUp | source move up | `chevron.up` |
| DragIcon (6 dots) | queue drag handle | `line.3.horizontal` (or `circle.grid.2x3.fill`) |
| VolumeIcon / VolumeLowIcon / VolumeMuteIcon | volume (desktop only) | `speaker.wave.3.fill` / `speaker.wave.1.fill` / `speaker.slash.fill` (DROP on iPhone) |
| LinkIcon | Link in Playlists, Open in Spotify | `link` |
| CloseIcon | remove, clear, close | `xmark` |
| BackIcon | Back | `chevron.left` |
| PlayNextIcon | Play next | `text.insert` or `text.line.first.and.arrowtriangle.forward` |
| Missing badge (circle X) | no audio | custom red `xmark.circle.fill` (white X on `#e5383b`) |
| Warning triangle | Token Expired | `exclamationmark.triangle.fill` (red) |
| Up/Down triangles ▲▼ | local playlist reorder | replace with drag reorder |
| ♪ placeholder | missing artwork | `music.note` or the "♪" glyph |

---

## 7. Behaviours that need no screen but affect UX
- Error handling pattern: failed actions show a toast with the error message; failed loads show red text in place; "not connected" is a calm empty state.
- Stale-response guards: Home (generation counter), Search (cancel in-flight), Collection (ignore pages for a page you left), queue (ignore older `version`).
- Scroll position: Artist scrolls to top on id change; Settings supports anchored deep links.
- Haptic on long-press menu open; nothing else vibrates.
- Pull-to-refresh is not in the web; add to Home/Library as a bonus.
- Keyboard: search field `type=search`, return key = search; URL-type keyboard for Jellyfin/Plex URLs.
- Accessibility labels used in web (reuse): "Play/pause", "Previous", "Next", "Close", "More", "Queue", "Seek", "Reorder", "Remove", "Add to library", "Remove from library", "Change match", "Clear file", "Move {name} up/down", "Use {name}", "Search YouTube".

---

## 8. PARITY CHECKLIST

Mark each item Pass/Fail/N/A (N/A only where the section above says DROP).

**App shell and navigation**
1. Dark-only theme with the token palette in 2.1; status bar light; background `#0f0f12`.
2. Five-tab bar (Home, Search, Queue, Library, Settings) with icons, labels, accent for the selected tab, blurred dark bar.
3. Playlists reachable on iPhone (Library segment or entry) and by deep link.
4. Per-tab navigation stacks with back; re-tapping a tab returns to root.
5. Route map implemented: collection, artist (by id and by name), browse grid, playlist detail, Spotify playlist detail, library import deep link, settings anchors.
6. YouTube/YouTube Music links (typed, pasted, or shared) parsed and routed (video → single result; playlist/album/artist → auto-open after 400 ms).
7. Safe areas respected (top, bottom, mini player above tab bar, scroll insets so nothing is hidden).
8. Mini player hides when the queue is empty.
9. Global toast: 2.8 s, replace semantics, pill style, placed above the mini player.
10. Pages refetch when the listener profile changes.
11. Pinch zoom and page bounce disabled; no horizontal page scroll.
12. (Optional) iPad sidebar layout and landscape layout.
13. Access-token login and connection banner intentionally absent.

**Home**
14. "Listen now" feed from YouTube Music with shelves of cards.
15. Personal mixes (discover) shelves above the feed when YouTube is on.
16. "From your music folder" shelf with 20 random songs when the folder is on and ready.
17. Infinite scroll with continuation token, spinner, "Couldn't load more. Try again", empty page ends the feed.
18. Refresh button ("Refresh"/"Refreshing…") with stale-response protection.
19. Fresh start note shown on Home when active; compact Fresh start toggle in the header.
20. "Token Expired" pill (when signed in and expired) linking to Settings.
21. Empty/tip texts (YouTube off, fewer than 3 shelves).
22. Offline/error states.
23. Shelf header "Play all" (all-song shelves with 2+ songs) and "See all".
24. Tapping a song card in an all-song shelf plays the shelf from that song; elsewhere starts radio.
25. Long-press on a song card opens the track menu.

**Search**
26. Pill search box, autofocus when no query, placeholders for YouTube on/off.
27. 350 ms debounce, cancel in-flight, query and tab kept in state.
28. Tabs All/Songs/Artists/Albums (All/Songs only with YouTube off).
29. All tab: top result, first 5 songs + "See all", Artists/Albums/Videos/Playlists shelves.
30. Songs tab with "Add all to queue"; Artists/Albums grids.
31. Tapping a song plays it with radio; top result routing.
32. Folder songs merged first and de-duplicated; folder-only fallback when search fails.
33. Notices for YouTube off and YouTube-search-failed fallback.
34. Empty states and empty-query hint text.
35. Video link: "From the link" top result, Enter/tap plays with radio, "Open the playlist this link is from".

**Library**
36. Liked track list with Play N, Shuffle, Queue all.
37. Filter text (200 ms debounce), provider filter, "Unmatched only".
38. Provider tag with "· ✓" (manual) and "· on play" (deferred), hidden on phone widths.
39. Change match sheet (source tabs, search, preview, Use this, current marker, toasts).
40. Unmatched rows: "no match found"/"lookup failed — retry", Find match, Remove.
41. "Retry unmatched (N)" with disabled-while-running and toast.
42. Import panel (auto-shown when library empty): matching speed picker (4 options), YouTube Music import, Last.fm import / "Sync both ways" with confirmation and daily sync picker, Deezer import (when enabled), file/paste import with "Import" and "Complete import".
43. Import jobs strip with progress bar, status, matched count, note, error; 3 s polling; shown for 10 minutes after finishing.
44. Demus and other export files (CSV, JSON, M3U, plist, zip, text) importable through the file picker.
45. Remove from library by swipe/X.

**Collection / Artist / Browse**
46. Collection header (artwork 120, title, album artist link, track/episode count).
47. Play, Shuffle, Queue all, Save a copy, Link/Unlink in Playlists with toasts.
48. Podcast paging with "so far, newest first" and retry.
49. Artist page: photo, name, stats, Play, Shuffle (all songs), Radio, Top songs (+ queue + See all), shelves with See all, About with More/Less (>280 chars).
50. ArtistByName resolution with "No artist page found" and "Search for" fallback.
51. BrowseGrid for discographies; "Nothing here."
52. "Go to artist" hidden when YouTube is off.

**Playlists**
53. Create playlist, "Save current queue" (default name `Queue {date}`).
54. Playlist grid with counts; empty-state text.
55. Linked YouTube Music playlists section with remove, hidden/explained when YouTube is off.
56. Spotify import by link, grid with remove, detail screen with sync, "Sync now", "Open in Spotify", note box, empty text.
57. Spotify long-list export flow adapted (clipboard link, Chosic in-app browser, choose CSV, success toast).
58. Local playlist detail: inline rename, Play/Shuffle/Queue all/Delete (confirm), reorder, remove, tap to play from index.

**Queue**
59. Up next / History tabs.
60. Autoplay switch (default on), Shuffle (disabled under 3 upcoming), Save as playlist, Clear upcoming.
61. Items: past dimmed, current highlighted without remove, tap to jump, remove button.
62. Separators "Up next" and "Autoplay · recommended".
63. Drag-to-reorder with handle, insertion line and dragged-row dimming.
64. Empty-state text; history list with date, source, scrobbled check; "Nothing played yet."
65. Queue and position persist across launches.

**Track menu and sheets**
66. Long-press (0.5 s, 10 pt tolerance, haptic, swallowed touch-up) and ⋯ open the track sheet on every song surface.
67. Track sheet rows: Play now, Play next, Add to queue, Start radio, Add to playlist…, Add/Remove library, Go to artist (YouTube on), Change audio source… (when applicable).
68. Playlist picker: create new inline, list existing, add with toast, multi-track title.
69. Audio source sheet: current-source sentence, tabs in priority order, YouTube pane (search songs and videos, current, own-video reset, look again), library panes (auto/picked/off modes, search, candidates, never-use), apply-and-switch toasts.
70. Missing-audio red badge on artwork, with explanation.

**Player**
71. Mini player layout (artwork, title, artist + source badge, play/pause with loading ring, next, tap to open, progress line, buffered ranges).
72. Now Playing layout (header, artwork with blurred backdrop, title/artist/album, source badge, seek bar with times, heart, previous, play, next, queue, "Start radio from this song").
73. Seek bar: 44 pt target, drag preview with tooltip, seek on release, tap seeks, buffered ranges, accessibility adjust.
74. Seek bar stays at the tapped position while the player loads the new spot (no jump back).
75. Source/quality badge with labels Plex, Jellyfin, Music folder, **Cached**, YouTube; "Loading" badge; ` · N kbps` when quality is limited.
76. Heart reflects library or Last.fm loved state and toggles both, with optimistic update and toasts.
77. Artist name in Now Playing links to the artist (YouTube on).
78. Lock screen / Control Center metadata and remote commands (play, pause, next, previous, seek).
79. Crossfade 0 to 12 s supported natively.
80. No in-app volume slider on iPhone.

**Settings**
81. Audio sources: four reorderable, switchable sources (Plex, Jellyfin, Music folder, YouTube; default order and all on), state lines, warning footers.
82. YouTube Music: sign-in via in-app WKWebView, signed-in state with account, refresh, sign out, Fresh start notice, expired state, YouTube-off variant, cookie paste (optional), "stored only on this device" note.
83. Plex: PIN sign-in, server and connection choice (Local/Relay/Remote), manual URL+token, change server, disconnect.
84. Jellyfin: URL/username/password connect, connected summary, disconnect, error text.
85. Music folder: pick folder with persistent access, scan progress, track count, last scanned, rescan, choose another, remove with confirmation, error text.
86. Last.fm: API key/secret entry, Connect via web auth session with custom-scheme callback, connected state, disconnect, success/failure toasts.
87. Spotify playlists section (adapted: no server folder control).
88. Deezer toggle (default off) controlling the Library import row.
89. Fresh start panel: toggle, history count since date, "Reset to brand new" with confirmation.
90. Playback: scrobble (on), report to YouTube history (on, YouTube only), also love on Last.fm (on), daily Last.fm sync (off/pull/both), audio cache duration (Off, 1h, 3h default, 6h, 12h, 1d, 3d, 1w, 30d, Forever) with file count/size, audio quality (Automatic/High/Normal/Low with measured speed text), crossfade slider.
91. Playback engine / yt-dlp equivalent section (or deliberately dropped).
92. YouTube request log diagnostics (optional).
93. Version/build line.
94. Server on Tailscale, This device, access-token login: absent by design.

**Cross-cutting**
95. Fresh start behaves as a separate profile: separate history/queue, no scrobbling, no YouTube history reporting, anonymous YouTube.
96. YouTube-off mode hides/changes: Search tabs and placeholder, Home feed, artist links, linked playlists, YouTube settings, import matching copy.
97. All toasts and error strings listed above exist with the same copy (or the adapted copy noted).
98. Artwork caching and placeholder behaviour per 2.5.
99. Drag handles, sheets, and gestures do not conflict with scrolling.
100. Offline behaviour: Home/Search/Collection show a calm empty state or cached data instead of red errors; Library, queue and downloaded/cached/local songs keep working.
