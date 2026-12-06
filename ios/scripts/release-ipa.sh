#!/usr/bin/env bash
# Builds the sideloadable IPA and publishes it as a GitHub release, so the phone can update from a stable URL.
#
#   ./scripts/release-ipa.sh            build (package-ipa.sh) and release the current commit
#   ./scripts/release-ipa.sh --no-build release the xtool/YTP.ipa already built for the current commit
#   ./scripts/release-ipa.sh --draft    create the release as a draft
#
# Each release is tagged ios-v1.0.N (N = the build number package-ipa.sh stamps: the commit count) and carries:
#   YTP-1.0.N.ipa   the versioned file
#   YTP.ipa         the same file under a fixed name, so this link always gives the newest build:
#                   https://github.com/<owner>/<repo>/releases/latest/download/YTP.ipa
# Release notes are the commit subjects under ios/ since the previous ios-v* tag.
# Needs: a clean ios/ tree (the stamp must match a real commit), and gh authenticated (`gh auth login`).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"

BUILD_IPA=1 DRAFT=()
for arg in "$@"; do
  case "$arg" in
    --no-build) BUILD_IPA=0 ;;
    --draft) DRAFT=(--draft) ;;
    *) echo "unknown option: $arg"; exit 2 ;;
  esac
done

command -v gh >/dev/null || { echo "gh (GitHub CLI) is not installed"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "gh is not signed in: run 'gh auth login' once"; exit 1; }
if [[ -n "$(git status --porcelain -- . 2>/dev/null)" ]]; then
  echo "ios/ has uncommitted changes: commit first, so the release matches a commit"; exit 1
fi

N=$(git rev-list --count HEAD)
VERSION="1.0.$N"
TAG="ios-v$VERSION"
COMMIT=$(git rev-parse --short HEAD)

if gh release view "$TAG" >/dev/null 2>&1; then
  echo "release $TAG already exists (one release per commit; commit something new to release again)"; exit 1
fi

if [[ $BUILD_IPA == 1 ]]; then ./scripts/package-ipa.sh; fi
[[ -f xtool/YTP.ipa ]] || { echo "xtool/YTP.ipa not found"; exit 1; }

# The IPA must carry this commit's stamp (guards against releasing a stale or dirty build).
STAMP=$(unzip -p xtool/YTP.ipa Payload/YTP.app/Info.plist | python3 -I -c '
import sys, plistlib
p = plistlib.loads(sys.stdin.buffer.read())
print(p.get("CFBundleShortVersionString", ""), p.get("YTPCommit", ""))')
if [[ "$STAMP" != "$VERSION $COMMIT" ]]; then
  echo "xtool/YTP.ipa is stamped '$STAMP', expected '$VERSION $COMMIT': rebuild without --no-build"; exit 1
fi

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp xtool/YTP.ipa "$STAGE/YTP-$VERSION.ipa"
cp xtool/YTP.ipa "$STAGE/YTP.ipa"

PREV=$(git tag --list 'ios-v*' --sort=-v:refname | head -1)
{
  echo "YTP Music $VERSION (build $N, commit $COMMIT). Unsigned IPA: sign it with KravaSign."
  echo
  echo "Newest build, always: https://github.com/$(gh repo view --json nameWithOwner -q .nameWithOwner)/releases/latest/download/YTP.ipa"
  echo
  echo "Changes:"
  if [[ -n "$PREV" ]]; then
    git log --no-merges --format='- %s' "$PREV"..HEAD -- .
  else
    git log --no-merges --format='- %s' -n 15 -- .
  fi
  echo
  echo "SHA-256: $(sha256sum "$STAGE/YTP-$VERSION.ipa" | cut -d' ' -f1)"
} > "$STAGE/notes.md"

git tag -a "$TAG" -m "YTP Music $VERSION" HEAD
git push origin "$TAG"
gh release create "$TAG" "${DRAFT[@]}" --latest --title "YTP Music $VERSION" --notes-file "$STAGE/notes.md" \
  "$STAGE/YTP-$VERSION.ipa" "$STAGE/YTP.ipa"
echo "released $TAG"
