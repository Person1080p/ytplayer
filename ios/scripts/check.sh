#!/usr/bin/env bash
# Linux checks for every agent: app-target guard, core build, core tests. Optional: iOS IPA build (--ios, the final
# IPA with embedded yt-dlp via scripts/package-ipa.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"

# Every Swift file of the app target must be wrapped in #if os(iOS) … #endif so Linux builds skip it.
bad=0
while IFS= read -r f; do
  first=$(awk 'NF && !/^[[:space:]]*\/\// {print; exit}' "$f")
  last=$(awk 'NF {l=$0} END {print l}' "$f")
  if [[ "$first" != "#if os(iOS)" || "$last" != "#endif" ]]; then echo "missing #if os(iOS) guard: $f"; bad=1; fi
done < <(find Sources/YTP -name '*.swift')
[[ $bad == 0 ]] || exit 1

swift build
swift test 2>&1 | grep -v '^Test Suite' || true
swift test >/dev/null 2>&1 || { echo "swift test FAILED"; exit 1; }

if [[ "${1:-}" == "--ios" ]]; then
  rm -rf xtool
  ./scripts/package-ipa.sh   # xtool dev build --ipa -c release + embedded Python/yt-dlp repack → xtool/YTP.ipa
fi
echo "OK"
