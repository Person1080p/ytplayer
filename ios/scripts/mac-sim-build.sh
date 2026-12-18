#!/usr/bin/env bash
# Build YTP for the iOS Simulator (arm64) on the Mac mini and assemble ~/ytp-ci/out/YTP.app.
#   ./mac-sim-build.sh [--no-sync] [--release]
# SwiftPM library products do not link into an app under xcodebuild (it only emits YTP.o, a relocatable
# object that contains the SwiftUI @main's _main), so this script links the executable itself.
# The embedded Python/yt-dlp payload is skipped; the app falls back to its InnerTube resolver.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="${MAC_HOST:-mac}"
SYNC=1; CONFIG=Debug
for a in "$@"; do case $a in --no-sync) SYNC=0;; --release) CONFIG=Release;; esac; done
[[ $SYNC == 1 ]] && "$HERE/mac-sync.sh"
ssh "$MAC" CONFIG=$CONFIG bash -s <<'REMOTE'
set -euo pipefail
cd ~/ytp-ci/ios
DD=~/ytp-ci/dd
xcodebuild -scheme YTP -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DD" \
  -configuration "$CONFIG" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CLANG_ENABLE_CODE_COVERAGE=NO build 2>&1 | grep -E 'error:|warning: unable|BUILD (SUCCEEDED|FAILED)' || true
xcodebuild -scheme YTPWidgets -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DD" \
  -configuration "$CONFIG" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CLANG_ENABLE_CODE_COVERAGE=NO build 2>&1 | grep -E 'error:|warning: unable|BUILD (SUCCEEDED|FAILED)' || true
P="$DD/Build/Products/$CONFIG-iphonesimulator"
[[ -f "$P/YTP.o" ]] || { echo "build failed: no $P/YTP.o"; exit 1; }
[[ -f "$P/YTPWidgets.o" ]] || { echo "build failed: no $P/YTPWidgets.o"; exit 1; }
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
OUT=~/ytp-ci/out; APP="$OUT/YTP.app"
rm -rf "$OUT"; mkdir -p "$APP" "$OUT/obj"
for t in YTP YTPCore YTPData YTPPlayback YTPYouTube YTPWidgetShared; do
  lipo "$P/$t.o" -thin arm64 -output "$OUT/obj/$t.o" 2>/dev/null || cp "$P/$t.o" "$OUT/obj/$t.o"
done
xcrun swiftc -target arm64-apple-ios17.0-simulator -sdk "$SDK" "$OUT"/obj/*.o -o "$APP/YTP" \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks -lsqlite3 -profile-generate
# Info.plist
cp Info.plist "$APP/Info.plist"
PB=/usr/libexec/PlistBuddy
setk() { $PB -c "Set :$1 $2" "$APP/Info.plist" 2>/dev/null || $PB -c "Add :$1 ${3:-string} $2" "$APP/Info.plist"; }
setk CFBundleExecutable YTP; setk CFBundleIdentifier com.ytp.music; setk CFBundleName YTP
setk CFBundlePackageType APPL; setk CFBundleVersion 1; setk MinimumOSVersion 17.0
setk CFBundleIconFile AppIcon.png
$PB -c "Add :CFBundleSupportedPlatforms array" -c "Add :CFBundleSupportedPlatforms:0 string iPhoneSimulator" "$APP/Info.plist" 2>/dev/null || true
$PB -c "Add :UIDeviceFamily array" -c "Add :UIDeviceFamily:0 integer 1" -c "Add :UIDeviceFamily:1 integer 2" "$APP/Info.plist" 2>/dev/null || true
$PB -c "Add :UILaunchScreen dict" "$APP/Info.plist" 2>/dev/null || true
cp Resources/AppIcon.png "$APP/AppIcon.png"
# SwiftPM resource bundles (none today, but copy any that appear)
find "$P" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$APP/" \;
# App Intents metadata (Shortcuts actions), written by Xcode's ExtractAppIntentsMetadata step for the YTP target.
[[ -d "$P/YTP.appintents/Metadata.appintents" ]] && cp -R "$P/YTP.appintents/Metadata.appintents" "$APP/"
plutil -lint "$APP/Info.plist" >/dev/null
# The simulator rejects the restricted CarPlay entitlement on an ad-hoc signature ("Security policy issue"),
# so the app entitlements (only com.apple.developer.carplay-audio) are dropped: sign with none.
codesign --force -s - "$APP" 2>&1
echo "built $APP"
REMOTE
