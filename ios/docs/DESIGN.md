# YTP design system: Liquid Glass and motion

The app is dark only (`Theme` in `Sources/YTP/UI/Theme.swift`: `bg` #0f0f12, `bg2`, `bg3`, `line`, `text`, `muted`,
`accent` #ff4d6d). On top of that palette, controls that float above content are **glass** and every state change
uses one of a few **motion tokens**. The pieces live in `Sources/YTP/UI/Design/`:

- `Glass.swift`: surfaces, buttons, chip, card, group, system chrome helpers.
- `Motion.swift`: animation tokens, press feedback, reveal-once, shelf scroll transition, skeletons, tab cross-fade.

Phase 1 applied them to the mini player, Now Playing, the tab bar, toasts, sheets and Home. Phase 2 applies them to
the remaining screens with the same rules.

## Principles

1. **Content is solid, controls float.** Lists, rows, cards in a feed and page backgrounds stay `Theme.bg` /
   plain. Glass is for things that sit *over* content: transport controls, the mini player, toasts, chips over
   artwork, floating action buttons, header buttons over imagery. Never stack glass on glass (a glass button inside a
   glass card): put neighbours in one `GlassGroup` instead.
2. **One tinted (prominent) control per screen**: the primary action (Now Playing's play/pause). Everything else is
   untinted glass.
3. **`.clear` over imagery, `.regular` elsewhere.** `.clear` lets the blurred artwork show through (Now Playing);
   `.regular` is frosted and legible over anything (mini player, toasts, chips over lists).
4. **Every animation is Reduce Motion aware.** Use the helpers below; they fall back to a short fade or no motion.
   Every glass surface is Reduce Transparency aware (solid `Theme.bg2` + `Theme.line` stroke).
5. **iOS 26+ uses the real APIs, iOS 17-25 a fallback.** All availability checks are inside the helpers; call sites
   never need `#available`.

## Glass components (`Glass.swift`)

| API | What it is | Use for |
|---|---|---|
| `.glassSurface(shape, style: .regular/.clear, tint:, interactive:, shadow:)` | The primitive. iOS 26: `glassEffect(Glass.regular/.clear [.tint] [.interactive()], in: shape)`. iOS 17-25: `.regularMaterial`/`.ultraThinMaterial` in the shape, optional tint fill at 80 %, a top-lit hairline gradient stroke (white 22 % to 6 %, 0.75 pt) and a shadow (black 28 %, radius 14, y 6). Reduce Transparency: `Theme.bg2` fill + `Theme.line` 1 pt stroke. | Anything custom that floats: mini player capsule, toasts, the seek track. Pass `interactive: true` on tappable surfaces (iOS 26 glass then scales/shimmers under the finger). |
| `.buttonStyle(.glassCircle(diameter, style:, tint:, foreground:))` | Round glass button, SF Symbol label centred. Press feedback: interactive glass on 26, scale 0.92 before. | Icon buttons over content or imagery: Now Playing chevron / more / previous / next / queue / heart; floating close buttons. |
| `.buttonStyle(.glassCapsule(prominent:, small:, style:))` | Glass pill with text/icon (15 pt semibold, 13 small). `prominent` tints with `Theme.accent`, white label. | Secondary actions that float: "Start radio", Home "Refresh". Replaces `.pill()` where the button sits over content. Keep `.pill(.primary)` for in-flow primary buttons in forms. |
| `.systemGlassButton(prominent:)` | iOS 26: the system `.buttonStyle(.glass)` / `.glassProminent` (tinted accent). Before: `GlassCapsuleButtonStyle`. | Toolbar-like buttons where the system sizing/metrics are wanted. |
| `GlassChip(text, systemImage:, selected:)` | Small glass pill (13 pt semibold); `selected` = accent tint. | Filters, tags, segmented choices over content (phase 2: Search filters, Library segments). |
| `.glassCard(cornerRadius: 20, padding: 16, style:)` | Padding + rounded continuous glass. | Floating panels over imagery (e.g. an artist header info box). Not for feed cards. |
| `GlassGroup(spacing:) { ... }` | `GlassEffectContainer` on 26 (shapes closer than `spacing` blend and morph, one sampling pass), plain before. | Wrap every row/cluster of glass buttons (Now Playing transport). |
| `.glassID(id, in: namespace)` | `glassEffectID` on 26, no-op before. | Glass shapes that appear/disappear inside a `GlassGroup` and should morph (e.g. an expanding toolbar). |
| `.ytpTabBarChrome()` | iOS 26: system Liquid Glass tab bar + `tabBarMinimizeBehavior(.onScrollDown)`. Before: the opaque `Theme.tabBar` 96 % background. | Only on the root `TabView`. |
| `.ytpSheetBackground(color)` | iOS 26: nothing (system glass sheet, system corner radius). Before: `presentationBackground(color)` + 18 pt corners. | Every `.sheet` (replaces `presentationBackground` + `presentationCornerRadius`). |

### Sizes used so far

- Glass circles: 40 (header), 46 (secondary: heart, queue), 58 (previous/next), 76 (play/pause, accent tint 85 %).
- Mini player: 60 pt glass capsule (`Metrics.miniHeight`), 10 pt side margins, 6 pt above the tab bar; cover 42 pt
  radius 8 (`NowPlayingFlight.miniRadius`).
- Toast: glass capsule, 15 pt semibold `Theme.text`, 12/20 padding.

## Motion tokens (`Motion.swift`)

| Token | Value | Use |
|---|---|---|
| `Motion.snappy` | `spring(response: 0.28, dampingFraction: 0.82)` | Touch feedback: press-scale, seek thumb grow, small toggles. |
| `Motion.smooth` | `spring(response: 0.45, dampingFraction: 0.86)` | Content moving/changing: track-change title slide, toasts, mini player appearing. |
| `Motion.bouncy` | `spring(response: 0.36, dampingFraction: 0.6)` | Playful confirmation; the paused/playing artwork uses `bouncy.speed(0.8)`. |
| `Motion.reveal` | `spring(response: 0.6, dampingFraction: 0.9)` | First appearance of content (shelf fade-and-rise, 18 pt rise). |
| `Motion.fade` | `easeInOut(0.25)` | Opacity only: tab cross-fade, skeleton to content. |
| `Motion.crossfade` | `easeInOut(0.45)` | Large imagery swaps: artwork / backdrop at a track change (`CoverView(crossfade: true)`). |
| `Motion.pressScale` / `rowPressScale` | 0.96 / 0.98 | Pressed card / pressed full-width row. |
| `NowPlayingPanel.toggleAnimation` | `spring(response: 0.38, dampingFraction: 0.88)` | Now Playing open/close by tap (the drag release uses an interpolating spring, stiffness 230, damping 30, that continues the finger's velocity). |

Helpers:

- `.motion(animation, value:)`: `animation(_:value:)` that becomes a 0.2 s fade under Reduce Motion.
  `Motion.resolved(animation, reduceMotion:)` does the same for `withAnimation`.
- `.buttonStyle(.pressScale)` (cards, NavigationLinks) / `.pressScaleRow` (rows): scale while pressed, spring back;
  opacity dip under Reduce Motion. For gesture-driven views, `PressedScale(pressed:)`; `pressMenu(track:pressScale:)`
  already applies it (rows 0.98 by default, Home cards pass 0.96).
- `.revealOnce(id:, tracker:, delay:)` + `RevealTracker` (one per screen model, e.g. `HomeModel.reveals`): fade and
  rise the first time an id appears; never again when a lazy stack re-creates it. Render-only (opacity + offset), so
  lazy-stack heights are unaffected.
- `.shelfScrollTransition()`: horizontal shelf items scale to 0.93 (anchored bottom) and fade to 55 % at the edges
  (`scrollTransition(.interactive)`; no scale under Reduce Motion).
- `.shimmer()`, `SkeletonBlock`, `SkeletonShelf`: loading placeholders (`Theme.bg3` blocks with a moving 9 % white
  highlight, 1.3 s; static under Reduce Motion). Use skeletons instead of `Spinner()` where the final layout is known.
- `TabCrossFade(selected:)`: the selected tab fades in (0.25 s).
- SF Symbols: `.contentTransition(.symbolEffect(.replace))` for glyphs that swap (play/pause, heart);
  `.symbolEffect(.bounce, options: .speed(1.4), value: reduceMotion ? 0 : taps)` for taps (`TransportButton`).
- Keyframes: the heart pops 1.0 → 1.4 → 0.9 → 1.0 (`keyframeAnimator`, springs) when liking.
- Haptics: `.sensoryFeedback(.impact(weight: .medium), trigger:)` on play/pause, `.impact(weight: .light)` on like;
  `Haptics.light()` on long-press menus.

## Mini player and Now Playing

- **Mini player** (`UI/Player/MiniPlayer.swift`): on iOS 26.1+ it is the system tab bar accessory
  (`tabViewBottomAccessory(isEnabled:)`), which is drawn as a Liquid Glass capsule above the tab bar and moves inline
  (`tabViewBottomAccessoryPlacement == .inline`, compact layout) when the tab bar minimises on scroll. The system
  insets the pages, so `MiniPlayerClearance` adds nothing there. Before 26.1 it is `MiniPlayerBar`, a floating glass
  capsule overlaid on each tab's NavigationStack; `MiniPlayerClearance` reserves `Metrics.miniHeight + 12`. Both
  share `MiniPlayerContent` (cover, sliding title/artist, play/pause with a progress ring, next) and
  `MiniPlayerInteractions` (tap, interactive drag via `NowPlayingDragGesture`, horizontal swipe to skip, long-press
  "Show queue", accessibility actions).
- **Artwork flight** (`UI/Player/ArtworkFlight.swift`): the mini cover grows into the Now Playing artwork. It is not
  a `matchedGeometryEffect` (that only animates between discrete states, and the panel follows the finger): the mini
  player reports its cover frame (`NowPlayingPanel.miniCover`), the host publishes the panel position in
  `\.nowPlayingFlight`, and `ArtworkFlightEffect` (an `Animatable` modifier on the panel offset) places the artwork
  between the cover and its open frame in proportion to the panel position. Drag frames, the release spring and tap
  toggles therefore all stay in sync. Off under Reduce Motion (the panel cross-fades instead).
- **Now Playing** (`NowPlayingView.swift`): `.clear` glass header circles, accent-tinted glass play/pause, clear
  glass transport circles in one `GlassGroup`, a glass seek track (6 pt, 12 pt with a 24 pt thumb while dragging,
  `Motion.snappy`), a glass "Start radio" capsule, the blurred artwork backdrop (scale 1.4, blur 70, saturation
  1.7, 80 % over a black 25 % → 65 % gradient). The artwork scales to 0.86 with a closer shadow while paused.
- **Toast** (`RootView.swift`): glass capsule above the mini player; at the top while Now Playing is open.

## Test hooks for screenshots

`scripts/mac-sim-run.sh --now-playing` (launch argument `-ytpNowPlaying YES`) opens Now Playing once a song is
loaded; `--toast TEXT` (`-ytpToast TEXT`) keeps a toast on screen for about 25 s; `--panel F`
(`-ytpPanelFraction F`, hook in `NowPlayingPanel.holdForScreenshot`) holds the panel F open as if mid-drag, to see the
artwork flight. Load a song first with
`--url https://youtu.be/jNQXAC9IVRw` (the queue is restored on later launches). The hooks are in `YTPApp.swift`
and `NowPlayingHost.swift` and inert unless the argument is passed.

## Phase 2 (applied)

- **Mini player legibility (iOS 26.1+ accessory)**: the system accessory glass is almost clear over busy artwork, so
  `MiniPlayerAccessory` adds a 45 % black capsule scrim inside the glass; title is `Theme.text`, artist
  `white 78 %` (explicit colours: the vibrant `.secondary` vanished), the play button sits on a 35 % black disc with a
  28 % white ring track. The pre-26.1 floating `MiniPlayerBar` is unchanged (its own `.regular` glass).
- **`SegmentedTabs`** (Search filters, Queue Up next / History, sheets) is now `GlassChip`s in a `GlassGroup`,
  `pressScale`, selection animated with `Motion.snappy`.
- **Search**: glass search capsule (accent ring while focused), recents as `GlassChip` flow, `SkeletonRows` while
  loading, top-result card press-scale.
- **Library**: Play (prominent) / Shuffle `glassCapsule` in a `GlassGroup`, skeleton rows, numeric-text subtitle.
  Toolbar menu stays the system (glass on 26) item. Rows keep their gestures/swipe actions (no extra gesture on Lists).
- **Playlists**: skeleton rows until loaded, numeric-text counts; the "+" menu is the system toolbar item.
- **Collection / Artist / BrowseGrid**: `HeroBackdrop` (blurred, saturated artwork fading into the page, bleeding
  under the nav bar; works on 17 and 26, instead of `backgroundExtensionEffect`), glass action capsules
  (`PlayActions`, Artist Play/Shuffle/Radio, Save a copy, Link) in a `GlassGroup`, `SkeletonRows` / `SkeletonGrid` /
  artist skeleton while loading, rows `revealOnce` with a 30 ms stagger (first 8), numeric-text counts.
  Playlist detail keeps its `List` (solid bg) with glass actions.
- **Sheets**: `sheetList()` / `sheetListBackground()` (Theme.swift) paint nothing on iOS 26 so the system glass sheet
  shows (Queue, Import); track menu and playlist picker rows use `pressScaleRow`, create button is a prominent glass
  capsule, the like row's icon swaps with a symbol replace.
- **Settings**: stays native inset-grouped; root icon badges get a glass-tinted look (top highlight + hairline).
- New in `Motion.swift`: `SkeletonRows`, `SkeletonGrid`, `HeroBackdrop`.
- Still open: Spotify playlist page and the Match / Audio source sheets only inherit `PlayActions` / chips.
- CarPlay is template-based and unaffected.
