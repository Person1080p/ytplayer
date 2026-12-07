#!/usr/bin/env bash
# Run the package tests on the Mac mini.
#   ./mac-test.sh [--no-sync] [--macos-only | --ios-only] [--device "iPhone 15 Pro"] [--os 17.0]
# 1) `swift test` on the macOS host (Foundation-only targets: YTPCore/YTPYouTube/YTPData/YTPPlayback + tests).
# 2) `xcodebuild test -scheme YTP -destination 'platform=iOS Simulator,...'` on a real iOS runtime.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MAC="${MAC_HOST:-mac}"
SYNC=1; DO_MAC=1; DO_IOS=1; DEVICE="iPhone 15 Pro"; OS=17.0
while [[ $# -gt 0 ]]; do case $1 in
  --no-sync) SYNC=0; shift;; --macos-only) DO_IOS=0; shift;; --ios-only) DO_MAC=0; shift;;
  --device) DEVICE=$2; shift 2;; --os) OS=$2; shift 2;; *) echo "unknown arg $1"; exit 2;; esac; done
[[ $SYNC == 1 ]] && "$HERE/mac-sync.sh"
rc=0
if [[ $DO_MAC == 1 ]]; then
  echo "=== swift test (macOS host) ==="
  ssh "$MAC" 'cd ~/ytp-ci/ios && swift test 2>&1 | grep -E "Executed .* tests|Test run with|error:|✘" | tail -15'; 
  [[ ${PIPESTATUS[0]} == 0 ]] || rc=1
fi
if [[ $DO_IOS == 1 ]]; then
  echo "=== xcodebuild test (iOS Simulator $DEVICE, iOS $OS) ==="
  ssh "$MAC" "cd ~/ytp-ci/ios && xcodebuild test -scheme YTP -destination 'platform=iOS Simulator,name=$DEVICE,OS=$OS' -derivedDataPath ~/ytp-ci/dd-test CLANG_ENABLE_CODE_COVERAGE=NO > ~/ytp-ci/test-ios.log 2>&1; grep -E 'Test run with|error:|✘|TEST (SUCCEEDED|FAILED)' ~/ytp-ci/test-ios.log | tail -40; echo '(full log: mac:~/ytp-ci/test-ios.log)'"
fi
exit $rc
