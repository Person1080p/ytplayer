# YTP Music in the car

## How the car finds YTP

Sideloaded YTP (KravaSign) loses the CarPlay entitlement, so YTP is not a CarPlay app: the car (CarPlay or plain
Bluetooth) shows the system **Now Playing** of whichever app iOS considers the "Now Playing app", and the car's
play button (and the "play on connect" many cars send) goes to that app.

YTP keeps itself the Now Playing app:

- the lock screen info (title, artist, album, duration, elapsed time, rate, artwork) is published on every
  song change, play/pause, seek and load (`Sources/YTP/Playback/NowPlayingCenter.swift`); the YouTube thumbnail
  appears straight away and the looked-up album cover replaces it when it arrives;
- the info is never cleared: paused, stopped or at the end of the queue, YTP keeps its last song with rate 0, so
  iOS keeps routing the play button to YTP and not to the previous audio app (Pocket Casts);
- the remote commands (play, pause, play/pause, next, previous, scrubbing, like) are registered at launch, before
  any screen, so a cold launch made by a car's play press finds them.

So: **play something in YTP once** (and pause it, or just leave it); from then on the car's play button and the
car's auto-play on connect go to YTP, as long as no other audio app played after it.

If the car still starts another app (Pocket Casts, Music) when it connects, that app played more recently, or the
car asks for a specific app. The Shortcuts automation below starts YTP every time.

## Start YTP when the phone connects to the car (Shortcuts automation)

YTP adds two actions to the Shortcuts app: **Play YTP Music** (resumes the last song; with nothing queued it
shuffles your library) and **Pause YTP Music**. Both run in the background, without opening the app.

1. Open the **Shortcuts** app → **Automation** tab → **+** (New Automation).
2. Choose **Bluetooth** (or **CarPlay** if the car uses CarPlay).
3. Bluetooth: tap **Device** → pick the car's Bluetooth name → **Done**. Keep **Is Connected**.
   CarPlay: keep **Connects**.
4. Choose **Run Immediately** (and turn **Notify When Run** off if you don't want the banner).
5. Tap **Next** → **New Blank Automation** → **Add Action**, search for **YTP** and pick **Play YTP Music**.
6. Tap **Done**.

Optional: a second automation "Bluetooth → the car → **Is Disconnected** → **Pause YTP Music**" so YTP doesn't
keep playing on the phone's speaker when you leave the car (YTP already pauses when the car's audio route goes
away).

Siri also knows the playback and voice search actions:
- "Play YTP Music", "Resume YTP Music", "Pause YTP Music"
- "Play \<song\> by \<artist\> on YTP Music" (for example, *"Play Oblivion by Grimes on YTP Music"*)
- "Search and play on YTP Music" (prompts for any song or artist query)
- "Next song on YTP Music", "Previous song on YTP Music", "Toggle YTP Music"

Home Screen widgets (Small / Medium), Lock Screen widgets (Circular / Rectangular / Inline), and Control Center playback controls (Play/Pause, Next, Previous) are also bundled in `PlugIns/YTPWidgets.appex` and execute playback actions in the background via `AudioPlaybackIntent`.

If **Play YTP Music** doesn't appear in the action search, YTP was built without its App Intents metadata (the
build log says "WARNING: no App Intents metadata"); install a build that has it, then open YTP once so Shortcuts
picks the actions up.

## Diagnostics

Settings → Playback diagnostics shows, per event:

- `nowplaying publish "<title>" · <artist> · art yes|no · rate 1|0 · state playing|paused · <pos>/<dur> s · <i>/<n>`
  for every lock screen update, and `nowplaying artwork thumbnail|cover WxH` when the artwork arrives;
- `remote commands registered: ...` at launch and `remote enabled: ...` when next / scrubbing / like change;
- `intent Play YTP Music · queue N · <state>` when the Shortcuts action runs (`[error] nothing to play` with an
  empty queue and library).

## Build notes

- Shortcuts reads an app's actions from `YTP.app/Metadata.appintents`, written at build time by Xcode's
  `appintentsmetadataprocessor`. xtool 1.24 doesn't run it (and the processor is a macOS binary), so
  `scripts/package-ipa.sh` gets it from the Mac mini: `scripts/mac-appintents-metadata.sh` builds the package with
  xcodebuild (its ExtractAppIntentsMetadata step covers SwiftPM targets) and copies `Metadata.appintents` back;
  `repack_ipa.py --appintents` puts it in the app. The metadata refers to types by module + mangled name
  (`3YTP13PlayYTPIntentV`), so it matches the xtool-built binary of the same sources. Without the Mac the IPA is
  still built, with a warning and no Shortcuts actions. `mac-sim-build.sh` copies it into the simulator app too.
- Keep the intents' titles, descriptions and phrases literal (`Sources/YTP/App/PlaybackIntents.swift`): the
  processor reads them from the compiler's const values.
- The CarPlay code (`Sources/YTP/CarPlay/`, the `com.apple.developer.carplay-audio` entitlement and the CarPlay
  scene in Info.plist) stays in place for a signer that keeps the entitlement; with it, YTP shows up as a CarPlay
  app with its own Home / Library / Playlists / Queue.
- Audio session: `.playback` with route sharing `.longFormAudio` (AirPlay 2 / HomePod as the Now Playing app
  there). That policy is the one Apple asks music and podcast apps to use, works with Bluetooth and CarPlay, and
  doesn't affect Now Playing eligibility (checked in the simulator: YTP becomes `inferredNowPlayingClient` with it).
