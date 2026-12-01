#!/usr/bin/env bash
# End-to-end sync check against the REAL server (ios/docs/SYNC.md §10.3).
#
# Starts `cargo run --release` (no embedded Tailscale) on a free localhost port with a temporary data
# directory and an access token, seeds it through the web app's own API routes, runs a built-in
# curl check of the sync endpoints, then runs the iOS end-to-end tests (or the command after `--`).
# The server and its data are removed on exit. Nothing here touches server/data.
#
#   ios/scripts/sync-e2e.sh                 server check, then `swift test --filter SyncServerE2E`
#   ios/scripts/sync-e2e.sh --server-only   server check only (no Swift needed)
#   ios/scripts/sync-e2e.sh --keep          leave the server running (prints the env) until Ctrl-C
#   ios/scripts/sync-e2e.sh -- CMD ARGS     run CMD with the env below instead of swift test
#
# Env given to the test command:
#   YTP_SYNC_E2E=1  YTP_SYNC_URL=http://127.0.0.1:<port>  YTP_SYNC_TOKEN=<token>
#   YTP_SYNC_E2E_M4A=<a 3 s AAC .m4a tone>  YTP_SYNC_E2E_DATA=<server data dir>
#   YTP_SYNC_E2E_SEEDED=1 when seeded (YTP_E2E_SEED=0 starts the server empty)
# Seeded data: liked "seedLike01" (Seed Song / Seed Artist), playlist "Seed list" with that song, linked
# playlist PLseed0001, prefs.import_pace=normal.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

MODE=swift; KEEP=0; CMD=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --server-only) MODE=none ;;
    --keep) KEEP=1; MODE=none ;;
    --) shift; MODE=cmd; CMD=("$@"); break ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

for tool in curl jq python3 ffmpeg cargo; do command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }; done

DATA="$(mktemp -d)"
TOKEN="e2e-$(head -c 16 /dev/urandom | xxd -p)"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
URL="http://127.0.0.1:$PORT"
PID=""
cleanup() { [[ -n "$PID" ]] && kill "$PID" 2>/dev/null && wait "$PID" 2>/dev/null || true; rm -rf "$DATA"; }
trap cleanup EXIT

ffmpeg -loglevel error -f lavfi -i sine=frequency=440:duration=3 -c:a aac "$DATA/tone.m4a"

echo "building the server (release)…"
(cd "$ROOT/server" && cargo build --release --no-default-features -q)
BIN="$ROOT/server/target/release/ytp-server"

# YTDLP_PATH=/bin/true: don't download yt-dlp. A bin dir inside the temp data dir keeps everything contained.
YTP_DATA_DIR="$DATA/data" YTP_BIND="127.0.0.1:$PORT" YTP_ACCESS_TOKEN="$TOKEN" YTP_WEB_DIR=/nonexistent \
  TS_EMBEDDED=0 YTDLP_PATH=/bin/true YTP_BIN_DIR="$DATA/bin" RUST_LOG=ytp_server=warn \
  "$BIN" >"$DATA/server.log" 2>&1 &
PID=$!
for _ in $(seq 1 60); do
  curl -sf "$URL/api/auth/check" >/dev/null 2>&1 && break
  kill -0 "$PID" 2>/dev/null || { echo "server exited:"; cat "$DATA/server.log"; exit 1; }
  sleep 0.5
done
curl -sf "$URL/api/auth/check" >/dev/null || { echo "server did not start"; cat "$DATA/server.log"; exit 1; }
echo "server up at $URL"

api() { # method path [json]
  local m="$1" p="$2"; shift 2
  if [[ $# -gt 0 ]]; then
    curl -sS -X "$m" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d "$1" "$URL/api$p"
  else
    curl -sS -X "$m" -H "Authorization: Bearer $TOKEN" "$URL/api$p"
  fi
}
check() { # description, jq filter that must output true, json
  [[ "$(jq -r "$2" <<<"$3")" == "true" ]] || { echo "FAIL: $1"; echo "  got: $3" | head -c 600; echo; exit 1; }
  echo "ok: $1"
}

TRACK='{"videoId":"seedLike01","title":"Seed Song","artist":"Seed Artist","duration":120}'
seed() {
  api PUT /tracks/seedLike01/liked "{\"liked\":true,\"track\":$TRACK}" >/dev/null
  api POST /playlists "{\"name\":\"Seed list\",\"tracks\":[$TRACK]}" >/dev/null
  api POST /linked-playlists '{"id":"PLseed0001","title":"Seed linked"}' >/dev/null
  api PUT /prefs '{"scrobble":true,"reportYoutube":true,"loveOnLastfm":true,"lastfmSync":"off","logYoutube":false,"importPace":"normal","deezer":false,"audioCacheHours":-1}' >/dev/null
}
SEEDED=0
if [[ "${YTP_E2E_SEED:-1}" != "0" ]]; then SEEDED=1; seed; echo "seeded through the web API"; fi

# ---- server-half check (the contract's wire format, over real HTTP) ----
H=(-H "Authorization: Bearer $TOKEN")
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$URL/api/sync/info")" == 401 ]] || { echo "FAIL: info without token should be 401"; exit 1; }
echo "ok: sync routes need the token"
INFO="$(curl -sS "${H[@]}" "$URL/api/sync/info")"
check "info: protocol 1, token configured, 8 settings keys" '.protocol==1 and .accessTokenConfigured and (.settingsKeys|length)==8 and (.serverId|length)==32' "$INFO"
CH="$(curl -sS "${H[@]}" "$URL/api/sync/changes?since=0&limit=100")"
if [[ $SEEDED == 1 ]]; then
  check "pull shows the seeded like, playlist, linked playlist and pref" \
    '([.changes[]|select(.entity=="liked" and .data.videoId=="seedLike01")]|length)==1 and ([.changes[]|select(.entity=="playlist" and .data.name=="Seed list" and .data.items==["seedLike01"])]|length)==1 and ([.changes[]|select(.entity=="linked" and .key=="PLseed0001")]|length)==1 and ([.changes[]|select(.entity=="setting" and .key=="prefs.import_pace" and .data.value=="normal")]|length)==1' "$CH"
fi
NOW=$(( $(date +%s) * 1000 + 60000 ))
PUSH="$(jq -n --argjson at "$NOW" '{deviceId:"e2escript0001",changes:[
  {entity:"liked",key:"local\u001fpushedSong1",deleted:false,changedAt:$at,data:{provider:"local",providerId:"pushedSong1",title:"Pushed",artist:"Phone",status:"matched",addedAt:1764590000,videoId:"pushedSong1"}},
  {entity:"setting",key:"prefs.import_pace",deleted:false,changedAt:$at,data:{value:"very_slow"}},
  {entity:"setting",key:"plex.token",deleted:false,changedAt:$at,data:{value:"nope"}}]}' \
  | curl -sS "${H[@]}" -H 'Content-Type: application/json' -d @- "$URL/api/sync/push")"
check "push: two applied, the secret setting refused" '[.results[].status]==["applied","applied","invalid"]' "$PUSH"
check "the web API sees the pushed like and pace" \
  'tostring | contains("Pushed")' "$(api GET /library/liked)"
check "status shows prefs.importPace=very_slow" '.prefs.importPace=="very_slow"' "$(api GET /status)"
check "credentials start empty" '.plex==null and .lastfm==null and .jellyfin==null' "$(curl -sS "${H[@]}" "$URL/api/sync/credentials")"
check "credentials are refused without a token header" '.error=="unauthorized"' "$(curl -sS "$URL/api/sync/credentials")"

M4A="$DATA/tone.m4a"
SHA="$(sha256sum "$M4A" | cut -d' ' -f1)"
TRACK_HDR="$(printf '%s' '{"videoId":"dQw4w9WgXcQ","title":"E2E Tone","artist":"Script"}' | base64 -w0 | tr '+/' '-_' | tr -d '=')"
UP="$(curl -sS -X PUT "${H[@]}" -H 'Content-Type: audio/mp4' -H "X-YTP-SHA256: $SHA" -H "X-YTP-Track: $TRACK_HDR" --data-binary @"$M4A" "$URL/api/sync/cache/dQw4w9WgXcQ")"
check "cache upload is transcoded and stored" '.status=="stored" and (.name|endswith("[dQw4w9WgXcQ].mp3"))' "$UP"
LIST="$(curl -sS "${H[@]}" "$URL/api/sync/cache")"
check "cache list has the mp3" '(.files|length)==1 and .files[0].videoId=="dQw4w9WgXcQ"' "$LIST"
RANGE="$(curl -sS -D - -o "$DATA/range.bin" -H "Authorization: Bearer $TOKEN" -H 'Range: bytes=0-99' "$URL/api/sync/cache/dQw4w9WgXcQ")"
[[ "$(head -n1 <<<"$RANGE" | cut -d' ' -f2)" == 206 && "$(stat -c %s "$DATA/range.bin")" == 100 ]] || { echo "FAIL: range request"; echo "$RANGE"; exit 1; }
echo "ok: Range bytes=0-99 gives 206 and 100 bytes"
BAD="$(curl -sS -X PUT "${H[@]}" -H "X-YTP-SHA256: $(printf x | sha256sum | cut -d' ' -f1)" --data-binary @"$M4A" "$URL/api/sync/cache/aaaaaaaaaaa")"
check "wrong SHA gives 400 hash_mismatch" '.code=="hash_mismatch"' "$BAD"
check "../ in the id gives 400" '.code=="invalid"' "$(curl -sS -X PUT "${H[@]}" -H "X-YTP-SHA256: $SHA" --data-binary @"$M4A" "$URL/api/sync/cache/%2E%2E%2Fetc")"
echo "server half OK"

export YTP_SYNC_E2E=1 YTP_SYNC_URL="$URL" YTP_SYNC_TOKEN="$TOKEN" YTP_SYNC_E2E_M4A="$M4A" YTP_SYNC_E2E_DATA="$DATA/data"
export YTP_SYNC_E2E_SEEDED="$SEEDED"
# The checks above changed the server (pushed rows, one cached song). A test run starts from a clean copy.
if [[ "$MODE" != none ]]; then
  kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null || true
  rm -rf "$DATA/data" "$DATA/bin"
  YTP_DATA_DIR="$DATA/data" YTP_BIND="127.0.0.1:$PORT" YTP_ACCESS_TOKEN="$TOKEN" YTP_WEB_DIR=/nonexistent \
    TS_EMBEDDED=0 YTDLP_PATH=/bin/true YTP_BIN_DIR="$DATA/bin" RUST_LOG=ytp_server=warn \
    "$BIN" >"$DATA/server.log" 2>&1 &
  PID=$!
  for _ in $(seq 1 60); do curl -sf "$URL/api/auth/check" >/dev/null 2>&1 && break; sleep 0.5; done
  if [[ $SEEDED == 1 ]]; then seed; fi
fi

case "$MODE" in
  none)
    if [[ $KEEP == 1 ]]; then
      echo; echo "server kept running; use:"
      echo "  export YTP_SYNC_E2E=1 YTP_SYNC_URL=$URL YTP_SYNC_TOKEN=$TOKEN YTP_SYNC_E2E_M4A=$M4A"
      echo "Ctrl-C to stop (the data dir is then deleted)."
      wait "$PID" || true
    fi ;;
  cmd) "${CMD[@]}" ;;
  swift)
    export PATH="$HOME/.local/share/swiftly/bin:$HOME/.local/bin:$PATH"
    command -v swift >/dev/null || { echo "swift not found; server half passed" ; exit 0; }
    (cd "$ROOT/ios" && swift test --scratch-path .build-sync --filter SyncServerE2E) ;;
esac
