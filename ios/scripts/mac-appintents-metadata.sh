#!/usr/bin/env bash
# App Intents metadata (Metadata.appintents) for the IPA, made on the Mac mini.
#   ./mac-appintents-metadata.sh OUT_DIR [--sdk iphoneos|iphonesimulator]
# Shortcuts / Siri only know an app's intents (PlayYTPIntent, PauseYTPIntent, the YTPShortcuts phrases) from the
# Metadata.appintents folder in the .app, written at build time by Xcode's `appintentsmetadataprocessor` from the
# compiler's const values. xtool on Linux doesn't run it (and the processor is a macOS binary), so this builds the
# package with xcodebuild on the Mac (its own mirror ~/ytp-ci/intents, separate from the simulator scripts), where
# the ExtractAppIntentsMetadata step of the YTP target writes YTP.appintents/Metadata.appintents, and copies that
# folder to OUT_DIR/Metadata.appintents. The metadata names types by module + mangled name (`3YTP13PlayYTPIntentV`),
# not by address, so it matches the xtool-built binary of the same sources.
# Exit 0 with OUT_DIR/Metadata.appintents, non-zero (and nothing written) when the Mac is unreachable or the build fails.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
MAC="${MAC_HOST:-mac}"
OUT=${1:?OUT_DIR}; SDK=iphoneos
[[ "${2:-}" == "--sdk" ]] && SDK=${3:?}
DEST='generic/platform=iOS'; [[ $SDK == iphonesimulator ]] && DEST='generic/platform=iOS Simulator'
ssh -o ConnectTimeout=8 -o BatchMode=yes "$MAC" 'mkdir -p ~/ytp-ci/intents/ios' || { echo "mac unreachable"; exit 3; }
rsync -a --delete \
  --exclude '.build*' --exclude 'xtool/' --exclude '.sim-shots/' --exclude '__pycache__/' --exclude '*.ipa' \
  --exclude '.DS_Store' --exclude 'Python/' "$HERE/" "$MAC:ytp-ci/intents/ios/"
ssh "$MAC" "SDK=$SDK DEST='$DEST' bash -s" <<'REMOTE'
set -euo pipefail
cd ~/ytp-ci/intents/ios
DD=~/ytp-ci/intents/dd
xcodebuild -scheme YTP -destination "$DEST" -derivedDataPath "$DD" -configuration Debug ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES CLANG_ENABLE_CODE_COVERAGE=NO CODE_SIGNING_ALLOWED=NO build > ~/ytp-ci/intents/build.log 2>&1 \
  || { grep -E 'error:' ~/ytp-ci/intents/build.log | head -20; echo "xcodebuild YTP failed"; exit 1; }
xcodebuild -scheme YTPWidgets -destination "$DEST" -derivedDataPath "$DD" -configuration Debug ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES CLANG_ENABLE_CODE_COVERAGE=NO CODE_SIGNING_ALLOWED=NO build >> ~/ytp-ci/intents/build.log 2>&1 \
  || { grep -E 'error:' ~/ytp-ci/intents/build.log | head -20; echo "xcodebuild YTPWidgets failed"; exit 1; }
M="$DD/Build/Products/Debug-$SDK/YTP.appintents/Metadata.appintents"
[[ -f "$M/extract.actionsdata" ]] || { echo "no $M (ExtractAppIntentsMetadata didn't run for YTP)"; exit 1; }
grep -q '"PlayYTPIntent"' "$M/extract.actionsdata" || { echo "PlayYTPIntent missing from the metadata"; exit 1; }
rm -rf ~/ytp-ci/intents/Metadata.appintents && cp -R "$M" ~/ytp-ci/intents/Metadata.appintents
WM="$DD/Build/Products/Debug-$SDK/YTPWidgets.appintents/Metadata.appintents"
rm -rf ~/ytp-ci/intents/YTPWidgets.Metadata.appintents
if [[ -f "$WM/extract.actionsdata" ]]; then
  cp -R "$WM" ~/ytp-ci/intents/YTPWidgets.Metadata.appintents
fi
REMOTE
mkdir -p "$OUT"
rm -rf "$OUT/Metadata.appintents.tmp" "$OUT/YTPWidgets.Metadata.appintents.tmp"
rsync -a "$MAC:ytp-ci/intents/Metadata.appintents/" "$OUT/Metadata.appintents.tmp/"
rm -rf "$OUT/Metadata.appintents" && mv "$OUT/Metadata.appintents.tmp" "$OUT/Metadata.appintents"
if ssh "$MAC" 'test -d ~/ytp-ci/intents/YTPWidgets.Metadata.appintents'; then
  rsync -a "$MAC:ytp-ci/intents/YTPWidgets.Metadata.appintents/" "$OUT/YTPWidgets.Metadata.appintents.tmp/"
  rm -rf "$OUT/YTPWidgets.Metadata.appintents" && mv "$OUT/YTPWidgets.Metadata.appintents.tmp" "$OUT/YTPWidgets.Metadata.appintents"
  echo "widget intents metadata -> $OUT/YTPWidgets.Metadata.appintents ($(ls "$OUT/YTPWidgets.Metadata.appintents" | tr '\n' ' '))"
fi
echo "app intents metadata -> $OUT/Metadata.appintents ($(ls "$OUT/Metadata.appintents" | tr '\n' ' '))"
