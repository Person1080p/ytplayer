#!/usr/bin/env bash
# Install + launch YTP in the iOS Simulator on the Mac, open deep links, screenshot, copy shots + log back.
#   ./mac-sim-run.sh [--device NAME] [--os 27.0|17.0] [--url ytp://...]... [--shots DIR] [--wait SECS]
# Deep links are passed as launch arguments (see below), one fresh launch per URL.
# Default device: "iPhone 18 Pro" on 27.0, "iPhone 15 Pro" on 17.0 (the installed runtimes lack iPhone 17 Pro).
# Shots: 00-launch.png, then NN-<slug>.png per --url; log: app.log.
set -euo pipefail
MAC="${MAC_HOST:-mac}"
DEVICE=""; OS=27.0; WAIT=6
SHOTS=/home/user/Documents/web-mail-prj/yt-prj/ios/.sim-shots
URLS=()
while [[ $# -gt 0 ]]; do case $1 in
  --device) DEVICE=$2; shift 2;; --os) OS=$2; shift 2;; --url) URLS+=("$2"); shift 2;;
  --shots) SHOTS=$2; shift 2;; --wait) WAIT=$2; shift 2;; *) echo "unknown arg $1"; exit 2;; esac; done
if [[ -z $DEVICE ]]; then [[ $OS == 17.0 ]] && DEVICE="iPhone 15 Pro" || DEVICE="iPhone 18 Pro"; fi
mkdir -p "$SHOTS"
TAG="${OS//./-}"
RDIR="~/ytp-ci/shots/$TAG"
ssh "$MAC" "rm -rf $RDIR; mkdir -p $RDIR"
QURLS=""; for u in "${URLS[@]:-}"; do [[ -n $u ]] && QURLS+=" '${u//\'/}'"; done
ssh "$MAC" "DEVICE='$DEVICE' OS='$OS' WAIT='$WAIT' RDIR='$RDIR' bash -s --$QURLS" <<'REMOTE'
set -euo pipefail
RDIR=${RDIR/#\~/$HOME}
RT="com.apple.CoreSimulator.SimRuntime.iOS-${OS//./-}"
UDID=$(xcrun simctl list devices "$OS" available | grep -F "    $DEVICE (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)
if [[ -z $UDID ]]; then
  DT="com.apple.CoreSimulator.SimDeviceType.$(echo "$DEVICE" | tr ' ' '-')"
  UDID=$(xcrun simctl create "$DEVICE" "$DT" "$RT")
fi
# Fresh boot every run: a stale SpringBoard "Open in ...?" alert from an earlier `simctl openurl` survives app relaunches.
xcrun simctl shutdown "$UDID" 2>/dev/null || true
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged --batteryLevel 100 \
  --cellularMode active --cellularBars 4 --wifiBars 3 --operatorName "" || true
xcrun simctl terminate "$UDID" com.ytp.music 2>/dev/null || true
xcrun simctl install "$UDID" ~/ytp-ci/out/YTP.app
xcrun simctl launch "$UDID" com.ytp.music
sleep "$WAIT"
xcrun simctl io "$UDID" screenshot "$RDIR/00-launch.png" 2>/dev/null
i=1
for u in "$@"; do
  [[ -z $u ]] && continue
  # `simctl openurl` pops an "Open in YTP Music?" prompt that cannot be dismissed from the CLI, so relaunch
  # with the -ytpOpenURL launch argument (a small hook in YTPApp.swift) instead.
  xcrun simctl terminate "$UDID" com.ytp.music 2>/dev/null || true
  xcrun simctl launch "$UDID" com.ytp.music -ytpOpenURL "$u" >/dev/null
  sleep "$WAIT"
  slug=$(echo "$u" | sed -E 's|^ytp://||; s|[^A-Za-z0-9]+|-|g; s|-+$||')
  xcrun simctl io "$UDID" screenshot "$RDIR/$(printf %02d $i)-$slug.png" 2>/dev/null
  i=$((i+1))
done
xcrun simctl spawn "$UDID" log show --style compact --last 3m \
  --predicate 'subsystem == "com.ytp.music" OR process == "YTP"' > "$RDIR/app.log" 2>&1 || true
REMOTE
rsync -a "$MAC:ytp-ci/shots/$TAG/" "$SHOTS/$TAG/"
echo "shots in $SHOTS/$TAG:"; ls "$SHOTS/$TAG"
