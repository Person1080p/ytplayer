#!/usr/bin/env bash
# Builds the final sideloadable IPA: xtool build + embedded CPython 3.13 + yt-dlp (docs/toolchain.md, "yt-dlp").
#
#   ./scripts/package-ipa.sh              xtool dev build --ipa -c release, then repack → xtool/YTP.ipa
#   ./scripts/package-ipa.sh --no-build   repack the existing xtool/YTP.ipa again (it must be a plain xtool IPA)
#
# Pinned inputs are downloaded once into .build-vendor/ and checked against their SHA-256:
#   - BeeWare Python-Apple-support (Python.xcframework + stdlib for iOS)
#   - yt-dlp's pure-Python zipapp release
#   - certifi (CA bundle; the iOS CPython has no trust store of its own)
# The repack itself is scripts/repack_ipa.py (deterministic: sorted entries, fixed timestamps).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"

PY_SUPPORT_TAG="3.13-b18"
PY_SUPPORT_FILE="Python-3.13-iOS-support.b18.tar.gz"
PY_SUPPORT_SHA="d06acf2a9c7964a8689566353a0e707402eff822037de5e29ba0e16040f7047d"
YTDLP_VERSION="2026.11.23"
YTDLP_SHA="e8665ed64d6b9172773e812f891fb707a0cb1ee8d9ef4fc1acb00cabee4c5256"
CERTIFI_FILE="certifi-2026.11.20-py3-none-any.whl"
CERTIFI_URL="https://files.pythonhosted.org/packages/6d/39/5eec3296860b94ac20bb8ed807725b88f6adfab3f343df592afd975f5f86/$CERTIFI_FILE"
CERTIFI_SHA="7422df25243767b9877031a2248cb14d09ddac9beee846f4cef3d5c9191d488f"

VENDOR=.build-vendor
mkdir -p "$VENDOR"

fetch() { # url sha256 dest
  local url=$1 sha=$2 dest=$3
  if [[ -f "$dest" ]] && echo "$sha  $dest" | sha256sum -c --status; then return; fi
  echo "fetch $url"
  curl -fsSL --retry 3 -o "$dest.tmp" "$url"
  echo "$sha  $dest.tmp" | sha256sum -c --status || { echo "checksum mismatch: $url"; rm -f "$dest.tmp"; exit 1; }
  mv "$dest.tmp" "$dest"
}

fetch "https://github.com/beeware/Python-Apple-support/releases/download/$PY_SUPPORT_TAG/$PY_SUPPORT_FILE" "$PY_SUPPORT_SHA" "$VENDOR/$PY_SUPPORT_FILE"
fetch "https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP_VERSION/yt-dlp" "$YTDLP_SHA" "$VENDOR/yt-dlp-$YTDLP_VERSION.zip"
fetch "$CERTIFI_URL" "$CERTIFI_SHA" "$VENDOR/$CERTIFI_FILE"

PAS="$VENDOR/python-$PY_SUPPORT_TAG"
if [[ ! -f "$PAS/.ok" ]]; then
  rm -rf "$PAS"; mkdir -p "$PAS"
  tar -xzf "$VENDOR/$PY_SUPPORT_FILE" -C "$PAS" Python.xcframework
  touch "$PAS/.ok"
fi

if [[ "${1:-}" != "--no-build" ]]; then
  rm -rf xtool/YTP.app xtool/YTP.ipa
  xtool dev build --ipa -c release
fi
[[ -f xtool/YTP.ipa ]] || { echo "xtool/YTP.ipa not found"; exit 1; }

# Only the bundle id from xtool.yml is needed (framework bundle ids derive from it).
BUNDLE_ID=$(awk '/^bundleID:/ {print $2}' xtool.yml)

# Version stamp: the build number is the commit count (+1 for uncommitted changes), so every IPA is newer than
# the last one and installers update in place. The date is the commit's, so the IPA stays deterministic.
BUILD=$(git rev-list --count HEAD)
COMMIT=$(git rev-parse --short HEAD)
if [[ -n "$(git status --porcelain -- . 2>/dev/null)" ]]; then BUILD=$((BUILD + 1)); COMMIT="$COMMIT+"; fi
BUILT_AT=$(git log -1 --format=%ct)   # epoch seconds, as the Settings version line expects
# The real iOS SDK the app was compiled against (xtool's lld records the deployment target as the SDK, and iOS
# only gives apps linked against SDK 26+ the Liquid Glass design).
SDK_VERSION=$(python3 -I -c 'import json,sys,glob; f=glob.glob(sys.argv[1]+"/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.json"); print(json.load(open(f[0]))["Version"] if f else "")' "$HOME/.swiftpm/swift-sdks/darwin.artifactbundle")

# The embedded CPython is 3.13, so its bytecode must be compiled by a 3.13 host (Ubuntu 24.04 ships 3.12 as python3).
PY=$(command -v python3.13 || command -v python3)
"$PY" -I scripts/repack_ipa.py \
  --ipa xtool/YTP.ipa \
  --out xtool/YTP.ipa \
  --stage .build-ipa \
  --xcframework "$PAS/Python.xcframework" \
  --ytdlp "$VENDOR/yt-dlp-$YTDLP_VERSION.zip" \
  --certifi "$VENDOR/$CERTIFI_FILE" \
  --app-src Python/app \
  --bundle-id "$BUNDLE_ID" \
  --short-version "1.0.$BUILD" \
  --build-number "$BUILD" \
  --commit "$COMMIT" \
  --built-at "$BUILT_AT" \
  ${SDK_VERSION:+--sdk-version "$SDK_VERSION"}
