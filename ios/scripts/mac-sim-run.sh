#!/usr/bin/env bash
# Install + launch YTP in the iOS Simulator on the Mac, open deep links, screenshot, copy shots + log back.
#   ./mac-sim-run.sh [--device NAME] [--os 27.0|17.0] [--url ytp://...]... [--shots DIR] [--wait SECS]
#                    [--background-after SECS] [--wait-after SECS] [--collect-crashes] [--keep-data] [--crossfade N]
#                    [--boundary-race] [--now-playing] [--toast TEXT] [--panel F] [--landscape]
#   --landscape launches with `-ytpLandscape YES` (the app rotates its scene to landscape right at launch).
# Deep links are passed as launch arguments (see below), one fresh launch per URL.
# Playback repro (e.g. a song boundary): `--url https://youtu.be/<id> --background-after 8 --wait-after 40`
#   opens the link, sends YTP to the background after 8 s (launches Settings), waits 40 s, screenshots, and records
#   whether the YTP process is still alive. --collect-crashes copies new YTP-*.ips crash reports, the app's playback
#   diagnostics file and the MetricKit payloads to <shots>/<os>/ (crash.ips, playback-diagnostics.log, alive.txt).
#   --crossfade N launches with `-ytpCrossfade N` (sets the crossfade pref before the player starts).
#   --boundary-race launches with `-ytpBoundaryRace YES` (QueuePlayerBackend acts as if the queue player hadn't
#   advanced at the end of an item, the iOS 27 device race, so the next load meets the already playing item).
#   --now-playing launches with `-ytpNowPlaying YES` (opens Now Playing once a song is loaded, e.g. the queue restored
#   from an earlier `--url https://youtu.be/<id>` run); --toast TEXT launches with `-ytpToast TEXT` (shows a toast).
#   --panel F launches with `-ytpPanelFraction F` (holds Now Playing F open, 0 < F <= 1, as if mid-drag: the artwork
#   flight). These are for screenshots of those states; they apply to every --url launch.
#   With --background-after or --wait-after the app is uninstalled first (fresh data, no old diagnostics) unless --keep-data.
# Default device: "iPhone 18 Pro" on 27.0, "iPhone 15 Pro" on 17.0 (the installed runtimes lack iPhone 17 Pro).
# Shots: 00-launch.png, then NN-<slug>.png per --url; log: app.log.
set -euo pipefail
MAC="${MAC_HOST:-mac}"
DEVICE=""; OS=27.0; WAIT=6; BG_AFTER=""; WAIT_AFTER=0; CRASHES=0; WIPE=1; XFADE=""; RACE=0; NP=0; TOAST=""; PANEL=""; LAND=0
SHOTS=/home/user/Documents/web-mail-prj/yt-prj/ios/.sim-shots
URLS=()
while [[ $# -gt 0 ]]; do case $1 in
  --device) DEVICE=$2; shift 2;; --os) OS=$2; shift 2;; --url) URLS+=("$2"); shift 2;;
  --shots) SHOTS=$2; shift 2;; --wait) WAIT=$2; shift 2;;
  --background-after) BG_AFTER=$2; shift 2;; --wait-after) WAIT_AFTER=$2; shift 2;;
  --collect-crashes) CRASHES=1; shift;; --keep-data) WIPE=0; shift;; --crossfade) XFADE=$2; shift 2;; --boundary-race) RACE=1; shift;;
  --now-playing) NP=1; shift;; --lyrics) LYR=1; shift;; --toast) TOAST=$2; shift 2;; --panel) PANEL=$2; shift 2;; --landscape) LAND=1; shift;; *) echo "unknown arg $1"; exit 2;; esac; done
if [[ -z $DEVICE ]]; then [[ $OS == 17.0 ]] && DEVICE="iPhone 15 Pro" || DEVICE="iPhone 18 Pro"; fi
mkdir -p "$SHOTS"
TAG="${OS//./-}"
RDIR="~/ytp-ci/shots/$TAG"
ssh "$MAC" "rm -rf $RDIR; mkdir -p $RDIR"
QURLS=""; for u in "${URLS[@]:-}"; do [[ -n $u ]] && QURLS+=" '${u//\'/}'"; done
ssh "$MAC" "DEVICE='$DEVICE' OS='$OS' WAIT='$WAIT' RDIR='$RDIR' BG_AFTER='$BG_AFTER' WAIT_AFTER='$WAIT_AFTER' CRASHES='$CRASHES' WIPE='$WIPE' XFADE='$XFADE' RACE='$RACE' NP='$NP' LYR='${LYR:-}' PANEL='$PANEL' LAND='$LAND' TOAST='${TOAST//\'/}' bash -s --$QURLS" <<'REMOTE'
set -euo pipefail
RDIR=${RDIR/#\~/$HOME}
MARK=$(mktemp); START=$(date +%s)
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
[[ $WIPE == 1 && ( -n $BG_AFTER || $WAIT_AFTER != 0 ) ]] && xcrun simctl uninstall "$UDID" com.ytp.music 2>/dev/null || true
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
  XARGS=(); [[ -n $XFADE ]] && XARGS+=(-ytpCrossfade "$XFADE")
  [[ $RACE == 1 ]] && XARGS+=(-ytpBoundaryRace YES)
  [[ $NP == 1 ]] && XARGS+=(-ytpNowPlaying YES)
  [[ ${LYR:-} == 1 ]] && XARGS+=(-lyrics.open YES)
  [[ $LAND == 1 ]] && XARGS+=(-ytpLandscape YES)
  [[ -n $TOAST ]] && XARGS+=(-ytpToast "$TOAST")
  [[ -n $PANEL ]] && XARGS+=(-ytpPanelFraction "$PANEL")
  xcrun simctl launch "$UDID" com.ytp.music -ytpOpenURL "$u" ${XARGS[@]+"${XARGS[@]}"} >/dev/null
  sleep "$WAIT"
  slug=$(echo "$u" | sed -E 's|^[a-z]+://||; s|[^A-Za-z0-9]+|-|g; s|-+$||')
  xcrun simctl io "$UDID" screenshot "$RDIR/$(printf %02d $i)-$slug.png" 2>/dev/null
  if [[ -n $BG_AFTER ]]; then
    sleep "$BG_AFTER"
    pid() { pgrep -f "$UDID/.*/YTP.app/YTP" | head -1 || true; }
    echo "pid before background: $(pid)" | tee -a "$RDIR/alive.txt"
    xcrun simctl launch "$UDID" com.apple.Preferences >/dev/null
    echo "$(date +%T) backgrounded" | tee -a "$RDIR/alive.txt"
    left=$WAIT_AFTER
    while (( left > 0 )); do sleep 5; left=$((left-5)); echo "$(date +%T) pid $(pid)" >> "$RDIR/alive.txt"; done
    echo "pid after wait: $(pid)" | tee -a "$RDIR/alive.txt"
    xcrun simctl io "$UDID" screenshot "$RDIR/$(printf %02d $i)-$slug-after.png" 2>/dev/null
  elif (( WAIT_AFTER > 0 )); then
    sleep "$WAIT_AFTER"
    xcrun simctl io "$UDID" screenshot "$RDIR/$(printf %02d $i)-$slug-after.png" 2>/dev/null
  fi
  i=$((i+1))
done
MINS=$(( ( $(date +%s) - START ) / 60 + 2 ))
xcrun simctl spawn "$UDID" log show --style compact --last ${MINS}m \
  --predicate 'subsystem == "com.ytp.music" OR process == "YTP"' > "$RDIR/app.log" 2>&1 || true
if [[ $CRASHES == 1 ]]; then
  n=0
  for f in $(find ~/Library/Logs/DiagnosticReports -maxdepth 2 \( -name 'YTP*.ips' -o -name 'YTP*.crash' \) -newer "$MARK" 2>/dev/null); do
    n=$((n+1)); cp "$f" "$RDIR/crash-$n.ips"
  done
  echo "crash reports: $n" | tee -a "$RDIR/alive.txt"
  DATA=$(xcrun simctl get_app_container "$UDID" com.ytp.music data 2>/dev/null || true)
  if [[ -n $DATA ]]; then
    find "$DATA" -name 'playback-diagnostics.log' -exec cp {} "$RDIR/" \; 2>/dev/null || true
  fi
fi
rm -f "$MARK"
REMOTE
rm -rf "${SHOTS:?}/$TAG"; rsync -a "$MAC:ytp-ci/shots/$TAG/" "$SHOTS/$TAG/"
echo "shots in $SHOTS/$TAG:"; ls "$SHOTS/$TAG"
