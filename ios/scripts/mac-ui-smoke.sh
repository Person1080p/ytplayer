#!/usr/bin/env bash
# UI smoke tests (UITests/YTPSmokeUITests.swift) on the Mac mini's iOS Simulator: real taps and the lock button.
#   ./mac-ui-smoke.sh [--build] [--os 27.0|17.0] [--device NAME] [--only testName] [--app MAC_PATH] [--work MAC_DIR]
#   --build      run mac-sim-build.sh first (otherwise the last ~/ytp-ci/out/YTP.app is tested)
#   --only T     one test (testTapHomeSongPlays, testTapSearchSongPlays, testLockScreenNowPlaying, testShortcutsPlayAction)
# SwiftPM has no UI-test targets and the package has no Xcode project, so this assembles what Xcode would: the test
# file compiled into YTPSmokeUITests.xctest, a copy of the platform's XCTRunner.app as the runner (with XCTest's
# frameworks), and a .xctestrun file for `xcodebuild test-without-building`. Results, screenshots and the lock
# screen's accessibility tree are copied to ios/.sim-shots/ui-<os>/. Needs the network (YouTube Music).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="${MAC_HOST:-mac}"
OS=27.0; DEVICE=""; ONLY=""; BUILD=0; APP='~/ytp-ci/out/YTP.app'; WORK='~/ytp-ci/uitest'
while [[ $# -gt 0 ]]; do case $1 in
  --build) BUILD=1; shift;; --os) OS=$2; shift 2;; --device) DEVICE=$2; shift 2;; --only) ONLY=$2; shift 2;;
  --app) APP=$2; shift 2;; --work) WORK=$2; shift 2;; *) echo "unknown arg $1"; exit 2;; esac; done
[[ -z $DEVICE ]] && { [[ $OS == 17.0 ]] && DEVICE="iPhone 15 Pro" || DEVICE="iPhone 18 Pro"; }
[[ $BUILD == 1 ]] && "$HERE/mac-sim-build.sh"
ssh "$MAC" "mkdir -p $WORK/src"
scp -q "$HERE/../UITests/YTPSmokeUITests.swift" "$MAC:${WORK/#\~\//}/src/"
ssh "$MAC" "OS='$OS' DEVICE='$DEVICE' ONLY='$ONLY' APP=$APP WORK=$WORK bash -s" <<'REMOTE'
set -euo pipefail
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
PLAT=$(xcrun --sdk iphonesimulator --show-sdk-platform-path)
B=$WORK/build; OUT=$WORK/out; rm -rf "$B" "$OUT"; mkdir -p "$B" "$OUT"
RUNNER=$B/YTPSmokeUITests-Runner.app; XCT=$RUNNER/PlugIns/YTPSmokeUITests.xctest
cp -R "$PLAT/Developer/Library/Xcode/Agents/XCTRunner.app" "$RUNNER"
mv "$RUNNER/XCTRunner" "$RUNNER/YTPSmokeUITests-Runner"
PB=/usr/libexec/PlistBuddy
$PB -c "Set :CFBundleExecutable YTPSmokeUITests-Runner" -c "Set :CFBundleIdentifier com.ytp.music.smoke.xctrunner" \
    -c "Set :CFBundleName YTPSmokeUITests-Runner" "$RUNNER/Info.plist"
mkdir -p "$RUNNER/Frameworks" "$XCT"
# Only these: the other _Testing_* overlays share one bundle id and the simulator refuses to install the runner.
for f in XCTest XCUIAutomation Testing _Testing_Foundation; do
  [[ -d "$PLAT/Developer/Library/Frameworks/$f.framework" ]] && cp -R "$PLAT/Developer/Library/Frameworks/$f.framework" "$RUNNER/Frameworks/"
done
for f in XCTestCore XCUnit XCTAutomationSupport XCTestSupport; do
  cp -R "$PLAT/Developer/Library/PrivateFrameworks/$f.framework" "$RUNNER/Frameworks/"
done
cp "$PLAT"/Developer/usr/lib/*.dylib "$RUNNER/Frameworks/"   # libXCTestSwiftSupport, lib_TestingInterop, ...
xcrun swiftc -target arm64-apple-ios17.0-simulator -sdk "$SDK" -F "$PLAT/Developer/Library/Frameworks" \
  -I "$PLAT/Developer/usr/lib" -L "$PLAT/Developer/usr/lib" -module-name YTPSmokeUITests -parse-as-library \
  -emit-library -o "$XCT/YTPSmokeUITests" "$WORK/src/YTPSmokeUITests.swift" -framework XCTest -lXCTestSwiftSupport \
  -Xlinker -rpath -Xlinker @loader_path/../../Frameworks -Xlinker -rpath -Xlinker @executable_path/Frameworks
cat > "$XCT/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>YTPSmokeUITests</string>
<key>CFBundleIdentifier</key><string>com.ytp.music.smoke</string>
<key>CFBundleName</key><string>YTPSmokeUITests</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
<key>MinimumOSVersion</key><string>17.0</string>
</dict></plist>
PL
codesign --force -s - "$XCT" >/dev/null 2>&1
for f in "$RUNNER"/Frameworks/*; do codesign --force -s - "$f" >/dev/null 2>&1; done
codesign --force -s - --entitlements "$RUNNER/RunnerEntitlements.plist" "$RUNNER" >/dev/null 2>&1 || codesign --force -s - "$RUNNER"
APPDIR=$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")
cp -R "$APPDIR" "$B/YTP.app"
UDID=$(xcrun simctl list devices "$OS" available | grep -F "    $DEVICE (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)
[[ -n $UDID ]] || UDID=$(xcrun simctl create "$DEVICE" "com.apple.CoreSimulator.SimDeviceType.$(echo "$DEVICE" | tr ' ' '-')" "com.apple.CoreSimulator.SimRuntime.iOS-${OS//./-}")
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null
# One xcodebuild run per test, each on a fresh install (a restored queue from the test before changes what a tap does).
xctestrun() {
cat > "$B/$1.xctestrun" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>YTPSmokeUITests</key><dict>
  <key>TestBundlePath</key><string>__TESTHOST__/PlugIns/YTPSmokeUITests.xctest</string>
  <key>TestHostPath</key><string>__TESTROOT__/YTPSmokeUITests-Runner.app</string>
  <key>TestHostBundleIdentifier</key><string>com.ytp.music.smoke.xctrunner</string>
  <key>UITargetAppPath</key><string>__TESTROOT__/YTP.app</string>
  <key>UITargetAppBundleIdentifier</key><string>com.ytp.music</string>
  <key>IsUITestBundle</key><true/>
  <key>IsXCTRunnerHostedTestBundle</key><true/>
  <key>DependentProductPaths</key><array><string>__TESTROOT__/YTP.app</string><string>__TESTROOT__/YTPSmokeUITests-Runner.app</string></array>
  <key>EnvironmentVariables</key><dict><key>YTP_SMOKE_OUT</key><string>$OUT</string></dict>
  <key>TestingEnvironmentVariables</key><dict><key>YTP_SMOKE_OUT</key><string>$OUT</string></dict>
  <key>OnlyTestIdentifiers</key><array><string>YTPSmokeUITests/$1</string></array>
</dict>
<key>__xctestrun_metadata__</key><dict><key>FormatVersion</key><integer>1</integer></dict>
</dict></plist>
PL
}
TESTS=${ONLY:-testTapHomeSongPlays testTapSearchSongPlays testLockScreenNowPlaying testShortcutsPlayAction}
rc=0
for t in $TESTS; do
  xcrun simctl uninstall "$UDID" com.ytp.music 2>/dev/null || true
  xctestrun "$t"
  trc=0
  xcodebuild test-without-building -xctestrun "$B/$t.xctestrun" -destination "id=$UDID" -collect-test-diagnostics never \
    -resultBundlePath "$OUT/$t.xcresult" > "$OUT/$t.log" 2>&1 || trc=$?
  grep -E "Test Case .*(passed|failed|skipped)|error: -|XCTSkip" "$OUT/$t.log" | tail -5 || true
  [[ $trc == 0 ]] || rc=$trc
done
echo "xcodebuild exit $rc"
REMOTE
TAG="ui-${OS//./-}"; DEST="$HERE/../.sim-shots/$TAG"
rm -rf "$DEST"; mkdir -p "$DEST"
rsync -a --exclude '*.xcresult' "$MAC:${WORK/#\~\//}/out/" "$DEST/"
echo "artifacts in $DEST:"; ls "$DEST"
