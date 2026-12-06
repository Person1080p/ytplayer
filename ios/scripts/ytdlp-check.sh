#!/usr/bin/env bash
# Runs the IPA's embedded yt-dlp payload on Linux against real YouTube (needs network and host python3.13).
#
#   ./scripts/ytdlp-check.sh [video_id ...]      after ./scripts/package-ipa.sh (uses .build-ipa/Payload/YTP.app)
#
# What runs is exactly what the phone loads from YTP.app/python: the driver, yt_dlp + certifi bytecode and the
# trimmed stdlib bytecode (only the C extension modules come from the host). No site-packages (-I -S), no JS runtime,
# so a missing stdlib module or a client that needs JS shows up here first.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=.build-ipa/Payload/YTP.app
[[ -d "$APP/python" ]] || { echo "run ./scripts/package-ipa.sh first"; exit 1; }
STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT
[[ $# -gt 0 ]] || set -- dQw4w9WgXcQ fJ9rUzIMcZQ aaaaaaaaaaa

# The embedded CPython is 3.13, so its bytecode must be compiled by a 3.13 host (Ubuntu 24.04 ships 3.12 as python3).
PY=$(command -v python3.13 || command -v python3)
"$PY" -I -S - "$APP" "$STATE" "$@" <<'EOF'
import json, os, sys, sysconfig
app, state, ids = os.path.abspath(sys.argv[1]), sys.argv[2], sys.argv[3:]
dynload = sysconfig.get_config_var('DESTSHARED') or os.path.join(sys.base_prefix, 'lib', 'python3.13', 'lib-dynload')
sys.path[:] = [f'{app}/python/app', f'{app}/python/lib/python3.13', dynload]
preloaded = {m.split('.')[0] for m in sys.modules}   # interpreter start-up imports (host stdlib, same version)
os.environ['SSL_CERT_FILE'] = f'{app}/python/app/certifi/cacert.pem'
import ytp_ytdlp
cfg = {'cache_dir': f'{state}/cache', 'cookie_file': f'{state}/cookies.txt',
       'ca_file': os.environ['SSL_CERT_FILE'], 'clients': ['visionos', 'ios_producer']}
setup = json.loads(ytp_ytdlp.setup(json.dumps(cfg)))
print('setup', setup)
assert setup['ok'], setup
failures = 0
for vid in ids:
    r = json.loads(ytp_ytdlp.resolve(vid, json.dumps({'format': 'bestaudio[ext=m4a]/140/141/18'})))
    if r['ok']:
        print(f"{vid}: itag {r['itag']} {r['mime']} {r['filesize']} B {r['duration']} s client={r['client']} {r['ms']} ms")
    else:
        print(f"{vid}: FAILED kind={r['kind']} {r['error'][:160]}")
        failures += vid != 'aaaaaaaaaaa'   # a known-bad id must fail (as "gone")
outside = sorted({m.__name__ for m in list(sys.modules.values())
                  if getattr(m, '__file__', None) and not m.__file__.startswith((app, dynload))
                  and m.__name__.split('.')[0] not in preloaded
                  and getattr(getattr(m, '__spec__', None), 'origin', None) != 'frozen'})   # frozen into libpython
print('modules loaded from outside the payload:', outside or 'none')
sys.exit(1 if failures or outside else 0)
EOF
