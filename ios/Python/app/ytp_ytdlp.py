"""YTP's yt-dlp driver: resolves one YouTube video id to a playable audio URL.

Runs inside the CPython embedded in the iOS app (Sources/YTP/YtDlp/PythonRuntime.swift) and, unchanged,
under a desktop python3 for the Linux check (scripts/ytdlp-linux-check.sh). Every entry point takes and
returns JSON strings so the Swift side only ever needs PyUnicode in/out.

No JS runtime exists on iOS (no subprocesses), so only clients that need no JS player are requested
(VISIONOS, IOS_PRODUCER: the same ones the app's own InnerTube resolver uses). JS runtimes and remote
components are disabled explicitly so a desktop run behaves exactly like the phone.
"""

import json
import os
import sys
import time

_ydl = None
_ydl_full = None
_config = {}
_log = []

# ios_producer serves full progressive itag 139/140 byte ranges without PO-token 403s;
# visionos started returning HTTP 403 on full-file ranges (Dec 2026) and is kept as fallback.
DEFAULT_CLIENTS = ['ios_producer', 'visionos']
DEFAULT_FORMAT = 'bestaudio[ext=m4a]/140/141/234/233/18/bestaudio/best'


class _Logger:
    """Keeps the last warnings/errors for the Swift side's diagnostics instead of printing them."""

    def debug(self, msg):
        if msg.startswith('[debug] ') and _config.get('verbose'):
            _keep('debug', msg)

    def info(self, msg):
        pass

    def warning(self, msg):
        _keep('warning', msg)

    def error(self, msg):
        _keep('error', msg)


def _keep(level, msg):
    _log.append(f'{level}: {msg}')
    del _log[:-20]


def _ytdlp_version():
    try:
        from yt_dlp.version import __version__
        return __version__
    except Exception:
        return None


def _new_ydl(fast=True):
    import yt_dlp

    c = _config
    clients = list(c.get('clients') or DEFAULT_CLIENTS)
    yt_args = {
        'player_client': [clients[0]] if fast and clients else clients,
        # Fast path skips webpage, initial_data, DASH, and HLS manifests so a normal VOD resolves in a single
        # /youtubei/v1/player POST (~100 ms instead of 5 serial requests taking 1.4–6 s). Livestreams or videos
        # without progressive formats on the primary client fall back to `_new_ydl(fast=False)`.
        'skip': ['dash', 'hls', 'translated_subs'] if fast else ['dash', 'translated_subs'],
    }
    if fast:
        yt_args['player_skip'] = ['webpage', 'configs', 'js', 'initial_data']
    params = {
        'quiet': True,
        'no_warnings': False,
        'noprogress': True,
        'logger': _Logger(),
        'skip_download': True,
        'format': c.get('format') or DEFAULT_FORMAT,
        'noplaylist': True,
        'socket_timeout': c.get('socket_timeout') or 20,
        'retries': 1,
        'extractor_retries': 1,
        'js_runtimes': {},
        'remote_components': [],
        'extractor_args': {'youtube': yt_args},
        'check_formats': False,
    }
    if c.get('cache_dir'):
        params['cachedir'] = c['cache_dir']
    else:
        params['cachedir'] = False
    if c.get('cookie_file'):
        params['cookiefile'] = c['cookie_file']
    if c.get('verbose'):
        params['verbose'] = True
    return yt_dlp.YoutubeDL(params)


def _import_ytdlp(update_dir):
    """Imports yt_dlp, preferring a downloaded update (Settings → Update yt-dlp) over the bundled copy.

    Returns (module, update_error). A broken update is dropped from sys.path and the bundled copy is used.
    """
    if update_dir and os.path.isfile(os.path.join(update_dir, 'yt_dlp', '__init__.py')):
        sys.path.insert(0, update_dir)
        try:
            import yt_dlp
            return yt_dlp, None
        except BaseException as e:
            err = f'{type(e).__name__}: {e}'
            sys.path.remove(update_dir)
            for name in [m for m in sys.modules if m == 'yt_dlp' or m.startswith('yt_dlp.')]:
                del sys.modules[name]
            import yt_dlp
            return yt_dlp, err
    import yt_dlp
    return yt_dlp, None


def setup(config_json):
    """Configures the driver. Keys: cache_dir, cookie_file, ca_file, update_dir, clients, verbose.

    Returns {"ok": true, "version", "python", "path", "updated", "update_error"}.
    """
    global _ydl, _ydl_full, _config
    try:
        _config = json.loads(config_json or '{}')
        ca = _config.get('ca_file')
        if ca and os.path.exists(ca):
            # OpenSSL's default verify paths honour SSL_CERT_FILE; the iOS build ships no CA store of its own.
            os.environ['SSL_CERT_FILE'] = ca
        if _config.get('cache_dir'):
            os.makedirs(_config['cache_dir'], exist_ok=True)
        _ydl = None
        _ydl_full = None
        update_dir = _config.get('update_dir')
        yt_dlp, update_error = _import_ytdlp(update_dir)
        path = os.path.dirname(yt_dlp.__file__)
        return json.dumps({
            'ok': True,
            'version': _ytdlp_version(),
            'python': '.'.join(map(str, sys.version_info[:3])),
            'path': path,
            'updated': bool(update_dir) and path.startswith(update_dir),
            'update_error': update_error,
        })
    except BaseException as e:
        return json.dumps({'ok': False, 'error': f'{type(e).__name__}: {e}', 'kind': 'load'})


def install_update(zip_path, dest_dir):
    """Extracts yt_dlp/ from a downloaded release zipapp into dest_dir (a new, empty directory).

    Returns {"ok": true, "version"} read from yt_dlp/version.py without importing it.
    """
    import re
    import shutil
    import zipfile
    try:
        tmp = dest_dir + '.tmp'
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp)
        with zipfile.ZipFile(zip_path) as z:
            names = [n for n in z.namelist() if n.startswith('yt_dlp/') and not n.endswith('/')]
            if 'yt_dlp/__init__.py' not in names or 'yt_dlp/version.py' not in names:
                raise ValueError('not a yt-dlp release (yt_dlp/ package missing)')
            for n in names:
                if '..' in n.split('/'):
                    raise ValueError(f'unsafe path {n}')
                z.extract(n, tmp)
            m = re.search(r"__version__\s*=\s*'([^']+)'", z.read('yt_dlp/version.py').decode())
        version = m.group(1) if m else None
        shutil.rmtree(dest_dir, ignore_errors=True)
        os.rename(tmp, dest_dir)
        return json.dumps({'ok': True, 'version': version})
    except BaseException as e:
        return json.dumps({'ok': False, 'error': f'{type(e).__name__}: {e}'})


def _pick_client(fmt, info):
    # yt-dlp tags each format dict with the InnerTube client it came from in a private key; fall back to the
    # first requested client.
    for key in ('_client', '__yt_dlp_client'):
        if fmt.get(key):
            return str(fmt[key])
    note = (fmt.get('format_note') or '')
    for c in (_config.get('clients') or DEFAULT_CLIENTS):
        if c in note:
            return c
    return (_config.get('clients') or DEFAULT_CLIENTS)[0]


def _result(video_id, info):
    fmts = info.get('requested_formats') or [info]
    f = fmts[0]
    url = f.get('url')
    if not url:
        raise ValueError('yt-dlp returned no direct URL')
    itag_str = str(f.get('format_id') or '')
    itag_num = int(itag_str.split('-')[0]) if itag_str.split('-')[0].isdigit() else 0
    is_live = bool(info.get('is_live') or info.get('live_status') == 'is_live')
    proto = (f.get('protocol') or '').lower()
    is_hls = bool(is_live or proto.startswith('m3u8'))
    acodec = f.get('acodec')
    if not acodec or acodec == 'none':
        acodec = 'mp4a.40.5' if itag_num == 233 else 'mp4a.40.2'
    abr = f.get('abr') or f.get('tbr')
    if abr is None and itag_num in (233, 234):
        abr = 48 if itag_num == 233 else 128
    ext = f.get('ext') or 'm4a'
    mime = 'application/vnd.apple.mpegurl' if is_hls else f'audio/{"mp4" if ext in ("m4a", "mp4") else ext}; codecs="{acodec}"'
    headers = {k: v for k, v in (f.get('http_headers') or {}).items() if k.lower() in ('user-agent', 'origin', 'referer')}
    return {
        'ok': True,
        'video_id': video_id,
        'url': url,
        'itag': itag_num,
        'mime': mime,
        'abr': abr,
        'filesize': None if is_live else f.get('filesize'),
        'duration': None if is_live else info.get('duration'),
        'headers': headers,
        'client': _pick_client(f, info),
        'is_live': is_live,
        'is_hls': is_hls,
        'title': info.get('track') or info.get('title'),
        'artist': info.get('artist') or (info.get('artists') or [None])[0] or info.get('uploader'),
        'album': info.get('album'),
        'thumbnail': info.get('thumbnail'),
        'version': _ytdlp_version(),
    }


def _classify(msg):
    m = msg.lower()
    if 'confirm you' in m and 'bot' in m:
        return 'bot'
    if '429' in m or 'too many requests' in m or 'try again later' in m or 'rate-limit' in m or 'rate limit' in m:
        return 'rate'
    if 'age' in m and ('restricted' in m or 'confirm your age' in m or 'inappropriate' in m):
        return 'login'
    if 'sign in' in m or 'login required' in m or 'members-only' in m or 'join this channel' in m:
        return 'login'
    if 'requested format is not available' in m or 'no video formats' in m:
        return 'formats'
    if ('live event will begin' in m or 'premieres in' in m
            or 'this live stream recording is not available' in m or 'is offline' in m):
        return 'not_live'
    if ('video unavailable' in m or 'private video' in m or 'has been removed' in m
            or 'this video is not available' in m or 'not available in your country' in m
            or 'uploader has not made this video available' in m
            or 'terminated' in m or 'copyright' in m or 'no longer available' in m or 'is unavailable' in m
            or 'incomplete youtube id' in m):
        return 'gone'
    if ('timed out' in m or 'urlopen error' in m or 'connection' in m or 'network is unreachable' in m
            or 'name or service not known' in m or 'nodename nor servname' in m or 'temporary failure' in m):
        return 'network'
    if 'certificate' in m or 'ssl' in m:
        return 'ssl'
    return 'other'


def _select_format(ydl, spec):
    """YoutubeDL builds its format selector once from params['format']; rebuild it when the spec changes."""
    if ydl.params.get('format') != spec:
        ydl.params['format'] = spec
        ydl.format_selector = ydl.build_format_selector(spec)


def _extract(ydl, video_id, spec):
    _select_format(ydl, spec)
    info = ydl.extract_info(f'https://www.youtube.com/watch?v={video_id}', download=False, process=True)
    return _result(video_id, info)


def resolve(video_id, options_json='{}'):
    """Resolves one video. Options: format, fresh. Returns the `_result` dict on success,
    {"ok": false, "error", "kind"} otherwise."""
    global _ydl, _ydl_full
    started = time.monotonic()
    del _log[:]
    used = None
    try:
        opts = json.loads(options_json or '{}')
        spec = opts.get('format') or _config.get('format') or DEFAULT_FORMAT
        if _ydl is None or opts.get('fresh'):
            _ydl = _new_ydl(fast=True)
            _ydl_full = None
        used = _ydl
        try:
            out = _extract(_ydl, video_id, spec)
        except BaseException as fast_err:
            if isinstance(fast_err, KeyboardInterrupt):
                raise
            fast_msg = str(fast_err)
            if fast_msg.startswith('ERROR: '):
                fast_msg = fast_msg[7:]
            fast_kind = _classify(fast_msg)
            # Terminal errors won't succeed on a slower full extract; only retry full mode for missing formats,
            # livestreams (HLS skipped in fast mode), or extractor quirks.
            if fast_kind in ('gone', 'not_live', 'rate', 'bot', 'login', 'network', 'ssl'):
                raise
            if _ydl_full is None:
                _ydl_full = _new_ydl(fast=False)
            used = _ydl_full
            out = _extract(_ydl_full, video_id, spec)
    except BaseException as e:  # DownloadError, ExtractorError, KeyboardInterrupt from a cancelled call, ...
        msg = str(e)
        if msg.startswith('ERROR: '):
            msg = msg[7:]
        out = {'ok': False, 'error': msg, 'kind': _classify(msg), 'type': type(e).__name__}
    try:
        if used is not None and _config.get('cookie_file'):
            used.cookiejar.save()
    except Exception as e:
        _keep('warning', f'cookie save failed: {e}')
    out['ms'] = int((time.monotonic() - started) * 1000)
    out['log'] = list(_log)
    return json.dumps(out)


def version():
    return _ytdlp_version() or ''


if __name__ == '__main__':
    # Desktop check: python3 ytp_ytdlp.py <cache_dir> <video_id> [...]
    print(setup(json.dumps({'cache_dir': sys.argv[1], 'cookie_file': os.path.join(sys.argv[1], 'cookies.txt')})))
    for vid in sys.argv[2:]:
        print(resolve(vid))
