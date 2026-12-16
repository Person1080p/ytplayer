# iOS toolchain on this machine (xtool + Swift)

## Installed
- Swift 6.4.3 (swiftly, ubuntu24.04 build): `swift --version` -> `Swift version 6.4.3 (swift-6.4.3-RELEASE)`. Compiles and runs a hello-world.
  - Default toolchain set via swiftly. The old broken 6.4.0 is still installed (it was the ubuntu26.04 build needing GLIBC_2.43).
  - Cause: swiftly auto-detected the platform as `ubuntu2604`. I edited `~/.local/share/swiftly/config.json` platform to `ubuntu2404` (backup: `config.json.bak`). Keep it that way for future `swiftly install`/`update`.
  - Optional apt packages swiftly suggested (needs sudo, not available non-interactively): `sudo apt-get -y install libgcc-13-dev libstdc++-13-dev`. Not needed for plain swift, but may be needed for linking host tools, so install them if a build complains about missing libstdc++/crtbegin.
- xtool 1.24.0 (latest release, x86_64). `xtool --version` -> `xtool 1.24.0`.
  - The AppImage cannot mount (no FUSE). It is extracted at `~/.local/share/xtool/squashfs-root/`; `~/.local/bin/xtool` is a symlink to its `AppRun` (a static binary). Original AppImage: `~/.local/share/xtool/xtool-1.24.0.AppImage`.
  - Upgrading: download the new `xtool-x86_64.AppImage`, run `./xtool-x86_64.AppImage --appimage-extract`, and repoint the symlink.
  - Optional: `sudo apt-get install libfuse2t64` would allow running the AppImage directly (unneeded now). usbmuxd is already installed (only needed for device install).
- No sudo without a password prompt here, so no apt installs were done.

## PATH
```
export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"
```
Both swiftly's `swift` and `xtool` must be on PATH (add to ~/.bashrc if not already).

## Xcode / SDK (manual step for the user)
- xtool 1.24.0 docs (Installation-Linux.md) say: download **Xcode 27.1** `Xcode.xip` and Swift **6.4**. The source has no hard version check in the SDK builder (it validates only that the file is a xar and contains an Xcode.app with Contents/Info.plist, version.plist, Developer), but only 27.1 is the documented/tested version.
- Download page (Apple ID login required in a browser): https://developer.apple.com/download/all/?q=Xcode
- Direct file URL pattern Apple uses (not verifiable without login, so check it in the browser): https://download.developer.apple.com/Developer_Tools/Xcode_27.1/Xcode_27.1.xip
- The XIP is ~3-4 GB+. SDK build downloads helper tools from GitHub (xtool-org/darwin-tools-linux-llvm v1.1.0, xtool-org/OpenAppleMacros v1.4.1), so network is needed. ~97 GB free is enough.

### Install the SDK (no Apple ID needed)
`xtool sdk install` is purely local: it takes a path to Xcode.xip (or Xcode.app, or a prebuilt darwin.xtoolsdk), never calls the auth code, and is non-interactive:
```
xtool sdk install ~/Downloads/Xcode_27.1.xip          # full (keeps Xcode.app/Developer, updatable)
xtool sdk install --slim ~/Downloads/Xcode_27.1.xip   # smaller, cannot be updated in place
xtool sdk status
swift sdk list     # should show: darwin
```
Do NOT use `xtool setup` (it runs `xtool auth` first, which prompts for an Apple login: API key or password). `xtool setup` = `xtool auth && xtool sdk`. Skipping it avoids login entirely.
`xtool sdk build <xip> <outdir>` can build a reusable `darwin.xtoolsdk` instead.

## Login: when is it needed?
Only for: signing with a real identity (`xtool dev build --sign`, `xtool dev`/`run` install to device), `xtool install/uninstall/launch`, and `xtool ds`. Not needed for SDK install nor for `xtool dev build [--ipa]`. `xtool new` runs setup (and so asks for login) by default; use `xtool new --skip-setup <name>`.

## Creating a project
```
xtool new --skip-setup YTP        # scaffold: Package.swift, xtool.yml, Sources/YTP/{YTPApp,ContentView}.swift, .gitignore
```
Name must match [A-Za-z_][A-Za-z0-9_-]*. One `.library` product = the app (SwiftUI `@main App`). Package.swift uses `// swift-tools-version: 6.0`, `platforms: [.iOS(.v17), .macOS(.v14)]`.

### Deployment target
Taken from Package.swift `platforms: [.iOS(...)]` (default 13.0 if absent) -> written to Info.plist `MinimumOSVersion` and the builder package platform. No xtool.yml key.

### SwiftPM dependencies
Ordinary `dependencies:` in Package.swift; xtool resolves the graph, builds with the Darwin SDK, packs SwiftPM resource bundles (`Pkg_Target.bundle`) into the .app, copies dynamic library products to `Frameworks/`, embeds binary-target dynamic frameworks (static ones are linked, not embedded). Macro targets are skipped as host-only. Keep dependencies pure-Swift/cross-compilable for iOS (no Xcode-only features).

## xtool.yml reference (schema v1, from PackSchema.swift)
```yaml
version: 1                 # required, only 1 is valid
bundleID: com.example.YTP  # one of bundleID / orgID is required (bundleID wins)
# orgID: com.example       # product bundle id = "<orgID>.<product>"
product: YTP               # which library product is the app (optional if only one)
infoPath: Info.plist       # partial plist merged over the generated Info.plist
entitlementsPath: App.entitlements
iconPath: Resources/AppIcon.png   # must be .png (1024x1024 ideally); sets CFBundleIconFile
resources:                 # files copied to the root of the .app
  - Resources/foo.plist
extensions:                # app extensions (optional)
  - product: Widget
    infoPath: Widget-Info.plist
    bundleID: ...          # optional
    entitlementsPath: ...  # optional
    resources: []          # optional
skipLSP: false             # don't auto-create LSP support file
```
There are NO yml keys for display name, background modes, scenes, or deployment target. They all go in the Info.plist file via `infoPath`.

Generated Info.plist defaults: CFBundleVersion "1", CFBundleShortVersionString "1.0.0", MinimumOSVersion, CFBundleIdentifier, CFBundleName/Executable/DisplayName = product name, UIDeviceFamily [1,2], `UILaunchScreen` {}, supported orientations portrait; for apps xtool also forces UIRequiredDeviceCapabilities [arm64], LSRequiresIPhoneOS, CFBundleSupportedPlatforms. The custom plist replaces top-level keys (documented example overrides UISupportedInterfaceOrientations and adds CFBundleDisplayName). To bump version set CFBundleVersion / CFBundleShortVersionString there.

### Example Info.plist for YTP (audio + CarPlay)
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDisplayName</key><string>YTP</string>
  <key>UIBackgroundModes</key><array><string>audio</string></array>
  <key>UIApplicationSceneManifest</key>
  <dict>
    <key>UIApplicationSupportsMultipleScenes</key><true/>
    <key>UISceneConfigurations</key>
    <dict>
      <key>UIWindowSceneSessionRoleApplication</key>
      <array><dict>
        <key>UISceneConfigurationName</key><string>Default</string>
        <key>UISceneDelegateClassName</key><string>$(PRODUCT_MODULE_NAME).PhoneSceneDelegate</string>
      </dict></array>
      <key>CPTemplateApplicationSceneSessionRoleApplication</key>
      <array><dict>
        <key>UISceneConfigurationName</key><string>CarPlay</string>
        <key>UISceneDelegateClassName</key><string>YTP.CarPlaySceneDelegate</string>
      </dict></array>
    </dict>
  </dict>
</dict></plist>
```
Caveat: xtool does NOT expand Xcode build variables like `$(PRODUCT_MODULE_NAME)`, so write literal module-qualified class names (module = product/target name, e.g. `YTP.CarPlaySceneDelegate`) and use `@objc(Name)` if desired. If using SwiftUI `WindowGroup`, you can drop the UIWindowSceneSessionRoleApplication entry and handle only the CarPlay role via `UIApplicationDelegateAdaptor`'s `application(_:configurationForConnecting:options:)`, which is more robust.

## Entitlements (supported)
`entitlementsPath: App.entitlements` (per app and per extension). Example:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.developer.carplay-audio</key><true/>
</dict></plist>
```
`UIBackgroundModes` audio is an Info.plist key, not an entitlement (see above). On build, if any product has entitlements, xtool ad-hoc signs the bundle with them (`Signer ... identity: .adhoc`), so the entitlement is embedded in the binary's signature. Caveats from xtool docs: entitlements needing special Apple approval (CarPlay is one) will not be provisioned by Apple through xtool's own signing; for our flow KravaSign re-signs, so what matters is that the entitlement exists in the signed binary and that the provisioning/signing service used by KravaSign allows it. Apple only grants `com.apple.developer.carplay-audio` to approved paid accounts via a profile, so a sideloaded free-account signature may strip or reject it (that is a signing limit, not an xtool one).

## Producing an unsigned .ipa (no Apple ID)
```
cd <project>
xtool dev build --ipa -c release
```
- Without `--sign`, xtool never touches auth; it builds with SwiftPM (triple arm64-apple-ios), packs `xtool/<Product>.app`, and (if entitlementsPath is set) ad-hoc signs it, then zips `Payload/<Product>.app` into `xtool/<Product>.ipa`. With no entitlements it is totally unsigned. Either way KravaSign can re-sign it.
- `--sign` is the only option that requires `xtool auth` login; do not use it.
- Output location: `./xtool/<Product>.ipa` (and `./xtool/<Product>.app`). Inspect `xtool/<Product>.app/Info.plist` to confirm merges.
- Equivalent manual route: `xtool dev build -c release` then `mkdir Payload && cp -r xtool/YTP.app Payload/ && zip -r YTP.ipa Payload`.
- Other options: `--triple` (custom target triple), `xtool dev generate-xcode-project`.

## What the user must do manually
1. Download Xcode 27.1 `Xcode.xip` from developer.apple.com (login in browser; ~3-4 GB+).
2. Run: `export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"; xtool sdk install /path/to/Xcode_27.1.xip` (do not run `xtool setup`), then `swift sdk list`.
3. Optional: `sudo apt-get -y install libgcc-13-dev libstdc++-13-dev libfuse2t64`.
4. Later: `xtool dev build --ipa -c release`, sideload with KravaSign.
Caveats: Linux builds cannot use Apple-only frameworks that need Xcode tooling (asset catalogs/storyboards are not compiled; use SwiftPM resources and SwiftUI/UIKit code only). CarPlay entitlement approval is an Apple account matter.

## Ubuntu 25.10 fixes (applied 2026-11-30)

- Ubuntu 25.10 only ships libxml2.so.16, but swift-build, swift-sdk and lld need libxml2.so.2. Ubuntu 24.04's libxml2.so.2.9.14, libicuuc.so.74 and libicudata.so.74 were copied into `~/.local/share/swiftly/toolchains/6.4.3/usr/lib/swift/linux/`, with RUNPATH set to `$ORIGIN`. The same three files are symlinked from `usr/lib/`, because lld's RUNPATH is `$ORIGIN/../lib`.
- If the toolchain is reinstalled, redo both steps.
- After any toolchain change, `rm -rf .build xtool` in the project. Otherwise a stale cached build description keeps reporting `Could not parse output of ld.lld -version_details as JSON`.
- Verified: a sample `xtool new` project builds with `xtool dev build --ipa` to an arm64 Payload/*.app IPA.
- libsqlite3-dev is installed, so `/usr/include/sqlite3.h` exists for Linux tests.

## Final IPA with embedded yt-dlp (ROUND2 item 2)

One command builds the sideloadable IPA:
```
./scripts/package-ipa.sh            # xtool dev build --ipa -c release, then repack → xtool/YTP.ipa
./scripts/package-ipa.sh --no-build # repack an existing plain xtool/YTP.ipa again
./scripts/ytdlp-check.sh [ids…]     # run the packed Python payload on Linux against real YouTube
```
`./scripts/check.sh --ios` uses it. A plain `xtool dev build --ipa` still produces a working app, just without yt-dlp: the resolver then uses only the InnerTube ladder.

- **Pinned inputs**, downloaded once into `.build-vendor/` (gitignored by `.build-*/`) and checked against SHA-256 in the script: BeeWare `Python-3.13-iOS-support.b18` (CPython 3.13 Python.xcframework + stdlib), the yt-dlp `2026.11.23` pure-Python zipapp (`yt-dlp` release asset), and `certifi 2026.11.20` (CA bundle; iOS CPython has no trust store). To bump one, change its version and checksum in `scripts/package-ipa.sh`.
- **Why a repack and not a SwiftPM binaryTarget**: CPython on iOS needs more than a framework. It needs the stdlib copied into the app, and every C extension module turned into its own `.framework` with a `.fwork` stub, which Xcode does in a build phase (`Python.xcframework/build/utils.sh`). `scripts/repack_ipa.py` does the same steps without Xcode: it adds `Frameworks/Python.framework`, adds `Frameworks/<module>.framework` ×50 (with Info.plist and the `.origin` back-reference), and writes `python/lib/python3.13` (trimmed stdlib) and `python/app` (driver `Python/app/ytp_ytdlp.py`, `yt_dlp`, `certifi`). All Python is compiled to sourceless `.pyc` by the host `python3`, which **must be 3.13**, because the bytecode magic must match the embedded 3.13.x. The zip is deterministic (sorted entries, fixed timestamps, unchecked-hash pycs).
- **No linking**: the app `dlopen`s `Frameworks/Python.framework/Python` and `dlsym`s ~18 C API functions (`Sources/YTP/YtDlp/PythonRuntime.swift`). Package.swift has no Python target and needs no headers. The app binary already has `LC_RPATH @executable_path/Frameworks`, which the extension modules' `@rpath/Python.framework/Python` needs.
- **Signing**: nothing is signed by the repack. The app's ad-hoc `_CodeSignature` from xtool is stale after it, and KravaSign re-signs the app and every nested framework.
- **Size** (2026-12-01): the xtool IPA is 11.0 MB; the repacked IPA is 19.5 MB, about 52 MB installed. Python.framework is 5.3 MB, the extension modules 15 MB (`_ssl`/`_hashlib` statically link OpenSSL), the stdlib 11 MB, and yt_dlp 13 MB.
- **Runtime**: Python starts lazily on the first YouTube resolve, on one dedicated thread (16 MiB stack). yt-dlp's state lives in `Application Support/YTP/yt-dlp/` (`cache/`, `cookies.txt`, `update/<tag>/` + `update/current`). Settings → yt-dlp → "Update yt-dlp" downloads the latest release's `yt-dlp` zipapp, checks it against `SHA2-256SUMS`, and extracts it there. It is used from the next launch, and a broken update falls back to the bundled copy.

## Version stamping (2026-12-02)
- `scripts/package-ipa.sh` stamps the app's Info.plist during the repack (`repack_ipa.py --short-version/--build-number/--commit/--built-at`):
  - `CFBundleVersion` = `git rev-list --count HEAD`, plus 1 when `ios/` has uncommitted changes;
  - `CFBundleShortVersionString` = `1.0.<that number>`;
  - `YTPCommit` = the short hash (`+` when dirty);
  - `YTPBuiltAt` = the commit time in epoch seconds, which keeps the IPA deterministic.
- Each IPA is newer than the previous one, so installers update in place. iOS still refuses an in-place update when the signing team or certificate changes, so KravaSign must sign with the same certificate and keep the bundle id `com.ytp.music`.
- The source Info.plist keeps `1.0.0` / `1`: the stamp is applied only to the packaged copy.

## GitHub releases (2026-12-06)
- `./scripts/release-ipa.sh` builds with package-ipa.sh and publishes the IPA as a GitHub release `ios-v1.0.N`:
  - `YTP-1.0.N.ipa`, plus `YTP.ipa` under a fixed name, so `https://github.com/Person1080p/ytplayer/releases/latest/download/YTP.ipa` always gives the newest build;
  - notes are the commit subjects under ios/ since the previous `ios-v*` tag, plus the SHA-256.
- It refuses to run with uncommitted changes in ios/, when the tag already exists, or when the IPA's stamp doesn't match HEAD.
- Flags: `--no-build` releases the IPA already built for this commit; `--draft` makes a draft release.
- Needs gh (installed at ~/.local/bin/gh) signed in once with `gh auth login`.

## Mac mini (simulator + tests)
The M2 Mac mini (`ssh mac`, Xcode 27.0, iOS 17.0 + 27.0 simulator runtimes, no Homebrew) is used to see the app and to run the tests on Apple platforms. Everything lives under `~/ytp-ci/` on the Mac (`ios/` mirror, `dd/` DerivedData, `out/YTP.app`, `shots/`). Nothing is signed with a real identity and no secrets go to the Mac. Scripts (all in `ios/scripts/`, run from Linux):

| script | what it does |
|---|---|
| `mac-sync.sh` | rsync `ios/` to `mac:~/ytp-ci/ios` (excludes `.build*`, `xtool/`, `.build-vendor`, `.build-ipa`, `.sim-shots`; falls back to `tar \| ssh`) |
| `mac-sim-build.sh [--no-sync] [--release]` | sync + build for the iOS Simulator (arm64) and assemble `~/ytp-ci/out/YTP.app` |
| `mac-sim-run.sh [--device N] [--os 27.0\|17.0] [--url ytp://...]... [--shots DIR] [--wait S]` | fresh-boot a simulator, status bar 9:41, install + launch, one screenshot per deep link, copy PNGs + `app.log` to `ios/.sim-shots/<os>/` (gitignored) |
| `mac-sim-run.sh ... --url https://youtu.be/ID --background-after S --wait-after S --collect-crashes [--crossfade N] [--boundary-race]` | playback repro: open a video (song radio), send YTP to the background after S s (launches Settings), wait, then copy new `YTP-*.ips` crash reports (`crash-N.ips`), the app's `playback-diagnostics.log` and `alive.txt` (YTP pid every 5 s). `--crossfade N` / `--boundary-race` set the crossfade pref / force the iOS 27 boundary race through launch arguments. The app is uninstalled first (fresh data) unless `--keep-data`. `jNQXAC9IVRw` (19 s) resolves anonymously and makes a quick boundary. |
| `mac-sim-run.sh ... --now-playing \| --toast TEXT \| --panel F` | screenshot hooks (launch arguments `-ytpNowPlaying YES`, `-ytpToast TEXT`, `-ytpPanelFraction F`): open Now Playing once a song is loaded, keep a toast up, hold the Now Playing panel F open (artwork flight). Load a song first with `--url https://youtu.be/jNQXAC9IVRw`; the queue is restored on later launches. See docs/DESIGN.md |
| `mac-test.sh [--no-sync] [--macos-only\|--ios-only] [--device N --os V]` | `swift test` on macOS, then `xcodebuild test` on an iOS simulator runtime |
| `mac-ui-smoke.sh [--build] [--os V] [--device N] [--only TEST] [--app P] [--work D]` | UI smoke tests (`UITests/YTPSmokeUITests.swift`) with real taps: first Home song plays, a search result plays, the lock screen shows Now Playing (`pressLockButton`), the Shortcuts "Play YTP Music" action resumes a quit YTP. Results + screenshots in `ios/.sim-shots/ui-<os>/` |
| `mac-appintents-metadata.sh OUT` | builds the package for iOS on the Mac (`~/ytp-ci/intents`) and copies the `Metadata.appintents` that Xcode's ExtractAppIntentsMetadata writes to `OUT/` (used by package-ipa.sh) |

Typical loop: `ios/scripts/mac-sim-build.sh && ios/scripts/mac-sim-run.sh --os 27.0 --url ytp://home --url ytp://queue`, then Read the PNGs in `ios/.sim-shots/27-0/`.

### How the simulator build works
- `xcodebuild -scheme YTP -destination 'generic/platform=iOS Simulator'` builds, but SwiftPM's only product is a *library*, so xcodebuild stops at relocatable objects (`YTP.o`, `YTPCore.o`, ... in `dd/Build/Products/<cfg>-iphonesimulator/`). There is no `.app`. `YTP.o` already contains the SwiftUI `@main` (`_main`).
- The script passes `ARCHS=arm64 CLANG_ENABLE_CODE_COVERAGE=NO`, thins the objects to arm64, and links them itself with `swiftc -target arm64-apple-ios17.0-simulator -sdk <iphonesimulator sdk> *.o -lsqlite3 -profile-generate` (`-profile-generate` only because the SwiftPM scheme compiles with coverage instrumentation; harmless).
- It then builds `YTP.app`: Info.plist from `ios/Info.plist` plus CFBundleExecutable=YTP, CFBundleIdentifier=com.ytp.music, CFBundlePackageType=APPL, CFBundleVersion, MinimumOSVersion, CFBundleSupportedPlatforms=iPhoneSimulator, UIDeviceFamily, UILaunchScreen, CFBundleIconFile; `AppIcon.png`; any SwiftPM `*.bundle` (none today); ad-hoc `codesign -s -`.
- App entitlements are NOT applied: the simulator refuses to spawn an ad-hoc-signed app with the restricted `com.apple.developer.carplay-audio` entitlement ("Security policy issue"). CarPlay is therefore not testable in the simulator.
- The embedded Python/yt-dlp payload is skipped; the app falls back to the InnerTube resolver. Playback is not exercised by the screenshots anyway. The Info.plist has no `$(VAR)` build settings, so nothing needs resolving.
- Deep links: `simctl openurl` shows a SpringBoard "Open in YTP Music?" alert that cannot be dismissed from the CLI (and survives relaunches until the simulator is rebooted). `mac-sim-run.sh` therefore terminates + relaunches the app per URL with `-ytpOpenURL <url>`; `YTPApp.swift` has a small `.task` that reads that UserDefaults launch argument and calls `model.handle(url:)` after 1 s. It is inert unless the argument is passed. The simulator is shut down + rebooted at the start of each run for the same reason.
- Default devices: iPhone 18 Pro on iOS 27.0, iPhone 15 Pro on iOS 17.0 (there is no iPhone 17 Pro in these runtimes). A missing device is created with `simctl create`.
- Debug builds only so far (`--release` is accepted but unverified). First build is about 2 minutes, incremental is quicker.

### Tests
- `swift test` on macOS (real Foundation): all five test targets run (YTPCore, YTPYouTube, YTPData, YTPIntegration, YTPPlayback; about 480 Swift Testing tests, a few XCTest-style suites with 0 tests). The `YTP` app target is `#if os(iOS)`, so it is empty on macOS.
- `xcodebuild test -scheme YTP -destination 'platform=iOS Simulator,name=iPhone 15 Pro,OS=17.0'` runs the same targets on an iOS runtime. `Tests/YTPIntegrationTests/Mp4DurationLiveTests.swift` (opt-in live test using `Process`) is wrapped in `#if !os(iOS)` so the test bundle compiles for iOS.
- Results (2026-12-07): macOS 479 tests all pass. iOS 17.0 simulator: 478 pass, 1 real failure: `LinkTests.table()` (YTPYouTubeTests/LinkTests.swift:32), `YouTubeLinks.parse("HTTPS://WWW.YOUTUBE.COM/watch?v=...")` returns nil on iOS (passes on Linux/macOS Foundation). The iOS run takes about 8 minutes, mostly simulator boot + test host start; the full log is `mac:~/ytp-ci/test-ios.log`.
- No UI tests exist; the app target has no unit tests.

### Things the user may need to do on the Mac
Nothing so far (Xcode first-launch checks pass; no sudo was needed). If macOS ever shows a "developer tools access" or license prompt, run `sudo xcodebuild -license accept` and `sudo xcodebuild -runFirstLaunch` once. `pkg-config` is absent, so `xcodebuild -list` prints a harmless sqlite3 pkg-config warning (iOS/macOS use the SDK's SQLite).

## Binary SDK version (2026-12-15)
- xtool's lld records the deployment target (17.0) as the SDK in the app binary's LC_BUILD_VERSION. iOS uses that field to decide whether an app gets the iOS 26+ Liquid Glass design, so device builds showed the old flat tab bar while Xcode-built simulator builds (sdk 27.0) showed glass.
- package-ipa.sh reads the real SDK version from the darwin SDK's SDKSettings.json, and repack_ipa.py `--sdk-version` patches the main executable's LC_BUILD_VERSION `sdk` field.
- Check with: `llvm-objdump --macho --private-headers Payload/YTP.app/YTP | grep -A4 LC_BUILD_VERSION`.

## Google Cast (2026-12-15)
- The Google Cast iOS SDK 4.8.6 (Google's `GoogleCastSDK-ios-4.8.6_dynamic.zip` from dl.google.com, pinned by SHA-256 in package-ipa.sh) is a self-contained dynamic xcframework: system frameworks only, no GTMSessionFetcher/Protobuf. The CocoaPods `google-cast-sdk` pod is the static build. Licence: Google APIs ToS + Cast SDK Additional Developer Terms; it is downloaded at build time and never committed.
- Embedded the same way as Python.framework: `repack_ipa.py --cast-framework` copies the ios-arm64 `GoogleCast.framework` (binary, Info.plist, resource bundles, privacy manifest; no Headers/Modules) into `Frameworks/`. Not linked and not in Package.swift: `Sources/YTP/Cast/GoogleCastSDK.swift` `dlopen`s it and drives it through the Objective-C runtime (`@objc` protocol mirrors of the selectors used, `objc_msgSend` with explicit ownership for `alloc`/`init…`). All selectors are checked at load; a mismatch disables Cast instead of throwing.
- Without the framework (simulator build, plain `xtool dev build --ipa`) Cast is off and the Now Playing output button is the system AirPlay picker.
- Default Media Receiver (`CC1AD845`), so no Google developer registration. Info.plist: `NSBonjourServices` `_googlecast._tcp` + `_CC1AD845._googlecast._tcp`; `NSLocalNetworkUsageDescription` was already there.

## App Intents metadata (2026-12-16)
- Shortcuts / Siri read an app's intents from `YTP.app/Metadata.appintents` (`extract.actionsdata`, `version.json`), written by Xcode's `appintentsmetadataprocessor` from the Swift const values. xtool 1.24 doesn't produce it, and the processor in the darwin SDK bundle is a macOS binary.
- Xcode runs `ExtractAppIntentsMetadata` for SwiftPM targets too: building the package with xcodebuild leaves `Build/Products/<cfg>-<sdk>/YTP.appintents/Metadata.appintents`. `scripts/mac-appintents-metadata.sh` does that build for `generic/platform=iOS` on the Mac and copies the folder back; package-ipa.sh passes it to `repack_ipa.py --appintents` (prints `Metadata.appintents embedded (actions: PauseYTPIntent, PlayYTPIntent)`). Mac unreachable or build failed: a WARNING and an IPA without Shortcuts actions; `YTP_NO_APPINTENTS=1` skips it. `mac-sim-build.sh` copies it into the simulator app.
- The metadata refers to types by module and mangled name (`3YTP13PlayYTPIntentV`, `YTP.PlayYTPIntent`), no addresses and no bundle id, so the Mac-built metadata matches the xtool-built binary of the same sources.
- Verified on the iOS 27 simulator: Shortcuts → Library → Apps lists "YTP Music", and running its "Play YTP Music" app shortcut cold-launches YTP in the background and resumes the paused song (`mac-ui-smoke.sh --only testShortcutsPlayAction`). See docs/CAR.md.

## UI smoke tests (2026-12-16)
- SwiftPM has no UI-test targets and there is no Xcode project, so `mac-ui-smoke.sh` builds what Xcode would: `swiftc -emit-library` of `UITests/YTPSmokeUITests.swift` into `YTPSmokeUITests.xctest`, a copy of the platform's `XCTRunner.app` as the runner (with XCTest, XCUIAutomation, Testing, _Testing_Foundation and the platform's `usr/lib/*.dylib` in `Frameworks/`; the other `_Testing_*` overlays share a bundle id and break the install), and a FormatVersion 1 `.xctestrun`, run with `xcodebuild test-without-building -collect-test-diagnostics never`.
- AppleScript can't drive the Simulator over ssh (System Events has no Accessibility permission, and Xcode 27 has no Simulator.app); the lock button is `XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))`.
- Song taps use a 0.25 s press, like a finger: XCUITest's instant tap got through 1.0.60's long-press gesture (`onPressingChanged`) where real taps didn't; with the press the Home test fails on 1.0.62 and passes after the fix.

