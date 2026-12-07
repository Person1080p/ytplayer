#!/usr/bin/env bash
# Mirror ios/ to the Mac mini (mac:~/ytp-ci/ios). Excludes build output and the xtool SDK.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
MAC="${MAC_HOST:-mac}"
ssh "$MAC" 'mkdir -p ~/ytp-ci/ios'
if command -v rsync >/dev/null && ssh "$MAC" 'command -v rsync' >/dev/null; then
  rsync -a --delete \
    --exclude '.build*' --exclude 'xtool/' --exclude '.build-vendor' --exclude '.build-ipa' \
    --exclude '.sim-shots/' --exclude '__pycache__/' --exclude '*.ipa' --exclude '.DS_Store' \
    "$HERE/" "$MAC:ytp-ci/ios/"
else
  ssh "$MAC" 'find ~/ytp-ci/ios -mindepth 1 -maxdepth 1 -exec rm -rf {} +'
  tar -C "$HERE" --exclude='.build*' --exclude=xtool --exclude=.sim-shots --exclude='*.ipa' -cf - . \
    | ssh "$MAC" 'tar -C ~/ytp-ci/ios -xf -'
fi
echo "synced $HERE -> $MAC:~/ytp-ci/ios"
