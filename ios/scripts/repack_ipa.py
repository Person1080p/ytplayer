"""Repacks xtool's IPA with an embedded CPython + yt-dlp. Called by scripts/package-ipa.sh.

What Xcode's "install_python" build phase does for a BeeWare/CPython iOS app (Python.xcframework/build/utils.sh),
reproduced without Xcode:

  YTP.app/Frameworks/Python.framework/{Python,Info.plist}       libpython (install name @rpath/Python.framework/Python;
                                                                the app binary already has @executable_path/Frameworks)
  YTP.app/python/lib/python3.13/...                             trimmed stdlib, compiled to sourceless .pyc
  YTP.app/python/lib/python3.13/lib-dynload/<mod>.fwork         text file pointing at the framework below
  YTP.app/Frameworks/<mod>.framework/{<mod>,<mod>.origin,Info.plist}   each extension module as a framework
  YTP.app/python/app/ytp_ytdlp.py                               the driver (source)
  YTP.app/python/app/{yt_dlp,certifi}/                          sourceless .pyc + data files
  YTP.app/Frameworks/GoogleCast.framework/                      Google Cast SDK (--cast-framework; dlopen'ed, not linked)

The .pyc files are compiled by the host python3, which must be 3.13 (same bytecode magic as the embedded 3.13.x).
Nothing is code-signed here: KravaSign re-signs the app and every nested framework.

Deterministic output: sorted zip entries, fixed timestamps, fixed permissions, unchecked-hash pycs.
"""

import argparse
import compileall
import json
import os
import plistlib
import py_compile
import re
import shutil
import stat
import sys
import zipfile

FIXED_TIME = (2020, 1, 1, 0, 0, 0)
PYVER = 'python3.13'

STDLIB_EXCLUDE_DIRS = {
    'test', 'idlelib', 'tkinter', 'turtledemo', 'ensurepip', 'pydoc_data', 'venv', 'unittest', 'curses',
    '__phello__', 'site-packages', '__pycache__', 'config-3.13-iphoneos',
}
STDLIB_EXCLUDE_FILES = {'turtle.py', '__hello__.py', 'antigravity.py', 'this.py'}
DYNLOAD_EXCLUDE_PREFIXES = ('_test', '_ctypes_test', 'xxlimited', 'xxsubtype', '_xxtestfuzz', '_interp')


def log(msg):
    print(f'repack: {msg}', flush=True)


def copytree(src, dst, exclude_dirs=(), exclude_files=()):
    for root, dirs, files in os.walk(src):
        dirs[:] = sorted(d for d in dirs if d not in exclude_dirs)
        rel = os.path.relpath(root, src)
        out = os.path.join(dst, rel) if rel != '.' else dst
        os.makedirs(out, exist_ok=True)
        for f in sorted(files):
            if f in exclude_files or f.startswith('libpython'):
                continue
            s = os.path.join(root, f)
            if os.path.islink(s):
                continue
            shutil.copyfile(s, os.path.join(out, f))


def compile_sourceless(directory, app_root):
    """Compiles every .py under `directory` to a sibling .pyc (legacy layout) and deletes the source."""
    ok = compileall.compile_dir(
        directory, quiet=2, legacy=True, optimize=0, workers=1,
        invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH,
        stripdir=app_root, prependdir='/YTP.app',
    )
    if not ok:
        # A few stdlib files are deliberately invalid for the running version (e.g. lib2to3 test data); those are
        # in excluded dirs. Anything else failing is a real problem.
        raise SystemExit(f'compileall failed under {directory}')
    for root, _, files in os.walk(directory):
        for f in files:
            if f.endswith('.py'):
                os.remove(os.path.join(root, f))


def framework_plist(template, executable, bundle_id):
    with open(template, 'rb') as fh:
        p = plistlib.load(fh)
    p['CFBundleExecutable'] = executable
    p['CFBundleIdentifier'] = bundle_id
    p['CFBundlePackageType'] = 'FMWK'
    p['CFBundleName'] = executable
    return plistlib.dumps(p, fmt=plistlib.FMT_XML, sort_keys=True)


def install_dynload(app, dynload_dir, template, bundle_id):
    """utils.sh install_dylib: each .so becomes Frameworks/<module>.framework/<module> + a .fwork stub."""
    count = 0
    for f in sorted(os.listdir(dynload_dir)):
        if not f.endswith('.so'):
            continue
        module = f.split('.')[0]
        full = os.path.join(dynload_dir, f)
        if module.startswith(DYNLOAD_EXCLUDE_PREFIXES):
            os.remove(full)
            xcp = os.path.join(dynload_dir, module + '.xcprivacy')
            if os.path.exists(xcp):
                os.remove(xcp)
            continue
        fw_rel = f'Frameworks/{module}.framework'
        fw = os.path.join(app, fw_rel)
        os.makedirs(fw, exist_ok=True)
        with open(os.path.join(fw, 'Info.plist'), 'wb') as fh:
            fh.write(framework_plist(template, module, f'{bundle_id}.{module}'.replace('_', '-')))
        shutil.move(full, os.path.join(fw, module))
        rel_so = os.path.relpath(full, app)
        fwork = full[:-3] + '.fwork'
        with open(fwork, 'w') as fh:
            fh.write(f'{fw_rel}/{module}\n')
        with open(os.path.join(fw, module + '.origin'), 'w') as fh:
            fh.write(rel_so[:-3] + '.fwork\n')
        xcp = os.path.join(dynload_dir, module + '.xcprivacy')
        if os.path.exists(xcp):
            shutil.move(xcp, os.path.join(fw, 'PrivacyInfo.xcprivacy'))
        count += 1
    return count


def extract_package(archive, package, dest):
    """Extracts `package/` from a zip (yt-dlp's zipapp tolerates the shebang prefix; wheels are plain zips)."""
    n = 0
    with zipfile.ZipFile(archive) as z:
        for name in sorted(z.namelist()):
            if not name.startswith(package + '/') or name.endswith('/'):
                continue
            if '..' in name.split('/') or name.startswith('/'):
                raise SystemExit(f'unsafe path in {archive}: {name}')
            out = os.path.join(dest, name)
            os.makedirs(os.path.dirname(out), exist_ok=True)
            with z.open(name) as src, open(out, 'wb') as dst:
                shutil.copyfileobj(src, dst)
            n += 1
    if not n:
        raise SystemExit(f'{package}/ not found in {archive}')
    return n


def is_macho(path):
    with open(path, 'rb') as fh:
        return fh.read(4) in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe')


def write_ipa(stage, out):
    entries = []
    for root, dirs, files in os.walk(stage):
        dirs.sort()
        for d in dirs:
            entries.append(os.path.join(root, d))
        for f in sorted(files):
            entries.append(os.path.join(root, f))
    entries.sort(key=lambda p: os.path.relpath(p, stage))
    tmp = out + '.tmp'
    with zipfile.ZipFile(tmp, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for p in entries:
            rel = os.path.relpath(p, stage)
            if os.path.isdir(p):
                info = zipfile.ZipInfo(rel + '/', FIXED_TIME)
                info.external_attr = (stat.S_IFDIR | 0o755) << 16
                z.writestr(info, b'')
                continue
            info = zipfile.ZipInfo(rel, FIXED_TIME)
            mode = 0o755 if (os.stat(p).st_mode & 0o111 or is_macho(p)) else 0o644
            info.external_attr = (stat.S_IFREG | mode) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            with open(p, 'rb') as fh:
                z.writestr(info, fh.read(), compresslevel=9)
    os.replace(tmp, out)


def stamp_version(app, a):
    """Write the version, build number and commit into the app's Info.plist (and matching versions on PlugIns/*.appex)."""
    stamps = {'CFBundleShortVersionString': a.short_version, 'CFBundleVersion': a.build_number,
              'YTPCommit': a.commit, 'YTPBuiltAt': a.built_at}
    stamps = {k: v for k, v in stamps.items() if v is not None and v != ''}
    if not stamps:
        return
    path = os.path.join(app, 'Info.plist')
    with open(path, 'rb') as fh:
        raw = fh.read()
    fmt = plistlib.FMT_BINARY if raw.startswith(b'bplist') else plistlib.FMT_XML
    p = plistlib.loads(raw)
    p.update(stamps)
    with open(path, 'wb') as fh:
        fh.write(plistlib.dumps(p, fmt=fmt, sort_keys=True))
    log('stamped ' + ', '.join(f'{k}={v}' for k, v in stamps.items()))

    ext_stamps = {k: v for k, v in (('CFBundleShortVersionString', a.short_version), ('CFBundleVersion', a.build_number)) if v}
    plugins = os.path.join(app, 'PlugIns')
    if ext_stamps and os.path.isdir(plugins):
        for name in sorted(os.listdir(plugins)):
            if not name.endswith('.appex'):
                continue
            ext_plist = os.path.join(plugins, name, 'Info.plist')
            if not os.path.isfile(ext_plist):
                continue
            with open(ext_plist, 'rb') as fh:
                eraw = fh.read()
            efmt = plistlib.FMT_BINARY if eraw.startswith(b'bplist') else plistlib.FMT_XML
            ep = plistlib.loads(eraw)
            ep.update(ext_stamps)
            with open(ext_plist, 'wb') as fh:
                fh.write(plistlib.dumps(ep, fmt=efmt, sort_keys=True))
            log(f'stamped {name} ' + ', '.join(f'{k}={v}' for k, v in ext_stamps.items()))


def patch_sdk_version(binary, version):
    """Set the `sdk` field of LC_BUILD_VERSION (0x32) in a thin 64-bit Mach-O to `version` (X.Y[.Z])."""
    import struct
    parts = [int(x) for x in version.split('.')] + [0, 0]
    encoded = (parts[0] << 16) | (parts[1] << 8) | parts[2]
    with open(binary, 'r+b') as fh:
        data = bytearray(fh.read())
        magic, _cpu, _sub, _ftype, ncmds = struct.unpack_from('<IiiII', data, 0)
        if magic != 0xFEEDFACF:
            raise SystemExit(f'{binary}: not a thin 64-bit Mach-O (magic {magic:#x})')
        off, found = 32, False
        for _ in range(ncmds):
            cmd, size = struct.unpack_from('<II', data, off)
            if cmd == 0x32:  # LC_BUILD_VERSION: cmd, cmdsize, platform, minos, sdk, ntools
                old = struct.unpack_from('<I', data, off + 16)[0]
                struct.pack_into('<I', data, off + 16, encoded)
                log(f'binary sdk {old >> 16}.{(old >> 8) & 0xff}.{old & 0xff} -> {version}')
                found = True
            off += size
        if not found:
            raise SystemExit(f'{binary}: no LC_BUILD_VERSION')
        fh.seek(0); fh.write(data); fh.truncate()


def verify_appintents_binary(binary, actions_data):
    """Fail if the app binary stripped AppIntents.framework or any intent/provider nominal type descriptor."""
    import struct
    with open(binary, 'rb') as fh:
        data = fh.read()
    magic, _cpu, _sub, _ftype, ncmds = struct.unpack_from('<IiiII', data, 0)
    if magic != 0xFEEDFACF:
        raise SystemExit(f'{binary}: not a thin 64-bit Mach-O (magic {magic:#x})')
    off, has_appintents, strtab = 32, False, b''
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, off)
        if cmd in (0xC, 0x80000018):  # LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB
            str_off = struct.unpack_from('<I', data, off + 8)[0]
            dylib = data[off + str_off:off + size].split(b'\x00', 1)[0]
            if b'AppIntents.framework/AppIntents' in dylib:
                has_appintents = True
        elif cmd == 0x2:  # LC_SYMTAB
            _symoff, _nsyms, stroff, strsize = struct.unpack_from('<IIII', data, off + 8)
            strtab = data[stroff:stroff + strsize]
        off += size
    if not has_appintents:
        raise SystemExit(f'{binary}: AppIntents.framework not linked (types were dead-stripped in release?)')
    needed = []
    for section in ('actions', 'entities', 'queries'):
        for item in actions_data.get(section, {}).values():
            m = item.get('mangledTypeName')
            if m:
                needed.append(m)
    prov = actions_data.get('autoShortcutProviderMangledName')
    if prov:
        needed.append(prov)
    missing = [m for m in needed if f'_$s{m}Mn'.encode() not in strtab]
    if missing:
        raise SystemExit(f'{binary}: AppIntents types stripped from binary: {", ".join(missing)}')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--ipa', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--stage', required=True)
    ap.add_argument('--xcframework', required=True)
    ap.add_argument('--ytdlp', required=True)
    ap.add_argument('--certifi', required=True)
    ap.add_argument('--app-src', required=True)
    ap.add_argument('--cast-framework', help='GoogleCast.framework (ios-arm64 slice of the dynamic xcframework) to embed; the app dlopens it')
    ap.add_argument('--bundle-id', required=True)
    ap.add_argument('--short-version', help='CFBundleShortVersionString to stamp, e.g. 1.0.46')
    ap.add_argument('--build-number', help='CFBundleVersion to stamp; must rise with every build so installers update in place')
    ap.add_argument('--commit', help='YTPCommit shown on the Settings version line')
    ap.add_argument('--sdk-version', help='real iOS SDK version (e.g. 27.2) to record in the app binary; xtool\'s lld writes the deployment target there, and iOS only gives apps built against SDK 26+ the Liquid Glass design')
    ap.add_argument('--appintents', help='Metadata.appintents folder (from scripts/mac-appintents-metadata.sh) to put in the .app, so Shortcuts/Siri see the app\'s App Intents; xtool doesn\'t generate it')
    ap.add_argument('--widget-appintents', help='Metadata.appintents folder for PlugIns/YTPWidgets.appex (interactive widgets / Control Center controls)')
    ap.add_argument('--built-at', type=int, help='YTPBuiltAt in epoch seconds; the commit time keeps the IPA deterministic')
    a = ap.parse_args()

    if sys.version_info[:2] != (3, 13):
        raise SystemExit(f'host python must be 3.13 to compile bytecode for the embedded 3.13 (got {sys.version.split()[0]})')

    before = os.path.getsize(a.ipa)
    shutil.rmtree(a.stage, ignore_errors=True)
    os.makedirs(a.stage)
    with zipfile.ZipFile(a.ipa) as z:
        names = z.namelist()
        if any(n.startswith('Payload/YTP.app/Frameworks/Python.framework/') for n in names):
            raise SystemExit(f'{a.ipa} is already repacked; rebuild it with xtool first')
        z.extractall(a.stage)
    apps = [d for d in os.listdir(os.path.join(a.stage, 'Payload')) if d.endswith('.app')]
    if len(apps) != 1:
        raise SystemExit(f'expected one .app in Payload, got {apps}')
    app = os.path.join(a.stage, 'Payload', apps[0])
    stamp_version(app, a)
    if a.sdk_version:
        exe = plistlib.load(open(os.path.join(app, 'Info.plist'), 'rb'))['CFBundleExecutable']
        patch_sdk_version(os.path.join(app, exe), a.sdk_version)
        plugins = os.path.join(app, 'PlugIns')
        if os.path.isdir(plugins):
            for name in sorted(os.listdir(plugins)):
                if not name.endswith('.appex'):
                    continue
                ext_dir = os.path.join(plugins, name)
                ext_plist = os.path.join(ext_dir, 'Info.plist')
                if os.path.isfile(ext_plist):
                    ext_exe = plistlib.load(open(ext_plist, 'rb'))['CFBundleExecutable']
                    patch_sdk_version(os.path.join(ext_dir, ext_exe), a.sdk_version)

    xc = a.xcframework
    slice_dir = os.path.join(xc, 'ios-arm64')
    template = os.path.join(xc, 'build', 'iOS-dylib-Info-template.plist')

    # 1. Python.framework (binary + Info.plist; headers stay out of the app).
    fw = os.path.join(app, 'Frameworks', 'Python.framework')
    os.makedirs(fw)
    shutil.copyfile(os.path.join(slice_dir, 'Python.framework', 'Python'), os.path.join(fw, 'Python'))
    shutil.copyfile(os.path.join(slice_dir, 'Python.framework', 'Info.plist'), os.path.join(fw, 'Info.plist'))

    # 2. stdlib: shared part + the arm64 device slice (sysconfigdata, lib-dynload).
    lib = os.path.join(app, 'python', 'lib')
    copytree(os.path.join(xc, 'lib'), lib, STDLIB_EXCLUDE_DIRS, STDLIB_EXCLUDE_FILES)
    copytree(os.path.join(slice_dir, 'lib-arm64'), lib, STDLIB_EXCLUDE_DIRS, STDLIB_EXCLUDE_FILES)
    stdlib = os.path.join(lib, PYVER)
    if not os.path.isdir(os.path.join(stdlib, 'lib-dynload')):
        raise SystemExit('lib-dynload missing from the xcframework slice')

    # 3. Extension modules → frameworks.
    n = install_dynload(app, os.path.join(stdlib, 'lib-dynload'), template, a.bundle_id)
    log(f'{n} extension modules packaged as frameworks')

    # 4. App code: driver (source), yt-dlp and certifi.
    site = os.path.join(app, 'python', 'app')
    copytree(a.app_src, site, {'__pycache__'})
    log(f'yt_dlp: {extract_package(a.ytdlp, "yt_dlp", site)} files; certifi: {extract_package(a.certifi, "certifi", site)} files')

    # Versions for Settings (read without starting Python).
    with open(os.path.join(site, 'yt_dlp', 'version.py')) as fh:
        ytv = re.search(r"__version__\s*=\s*'([^']+)'", fh.read()).group(1)
    with open(os.path.join(fw, 'Info.plist'), 'rb') as fh:
        pyv = plistlib.load(fh).get('CFBundleShortVersionString')
    with open(os.path.join(site, 'ytp_versions.json'), 'w') as fh:
        json.dump({'yt_dlp': ytv, 'python': pyv}, fh, sort_keys=True)
    log(f'yt-dlp {ytv}, Python {pyv}')

    # 5. Bytecode.
    compile_sourceless(stdlib, app)
    compile_sourceless(os.path.join(site, 'yt_dlp'), app)
    compile_sourceless(os.path.join(site, 'certifi'), app)

    # 6. Google Cast SDK: the framework as shipped (binary, Info.plist, resource bundles, privacy manifest), without
    #    headers and module map. Not linked: the app dlopens it (Sources/YTP/Cast/GoogleCastSDK.swift); its install
    #    name is @rpath/GoogleCast.framework/GoogleCast and the app has @executable_path/Frameworks.
    if a.cast_framework:
        dst = os.path.join(app, 'Frameworks', 'GoogleCast.framework')
        copytree(a.cast_framework, dst, {'Headers', 'Modules', '_CodeSignature'})
        if not is_macho(os.path.join(dst, 'GoogleCast')):
            raise SystemExit('GoogleCast.framework has no Mach-O binary')
        with open(os.path.join(dst, 'Info.plist'), 'rb') as fh:
            castv = plistlib.load(fh).get('CFBundleShortVersionString')
        log(f'GoogleCast.framework {castv} embedded')

    # 7. App Intents metadata (Shortcuts "Play YTP Music"): the folder Xcode's appintentsmetadataprocessor writes
    #    into the .app; made on the Mac from the same sources (scripts/mac-appintents-metadata.sh).
    if a.appintents:
        actions = os.path.join(a.appintents, 'extract.actionsdata')
        if not os.path.isfile(actions):
            raise SystemExit(f'{a.appintents} has no extract.actionsdata')
        with open(actions) as fh:
            actions_data = json.load(fh)
        names = sorted(actions_data.get('actions', {}))
        exe = plistlib.load(open(os.path.join(app, 'Info.plist'), 'rb'))['CFBundleExecutable']
        verify_appintents_binary(os.path.join(app, exe), actions_data)
        copytree(a.appintents, os.path.join(app, 'Metadata.appintents'))
        log(f'Metadata.appintents embedded (actions: {", ".join(names)}; binary verified)')

    if a.widget_appintents:
        widget_appex = os.path.join(app, 'PlugIns', 'YTPWidgets.appex')
        w_actions = os.path.join(a.widget_appintents, 'extract.actionsdata')
        if os.path.isdir(widget_appex) and os.path.isfile(w_actions):
            with open(w_actions) as fh:
                w_data = json.load(fh)
            w_names = sorted(w_data.get('actions', {}))
            w_exe = plistlib.load(open(os.path.join(widget_appex, 'Info.plist'), 'rb'))['CFBundleExecutable']
            verify_appintents_binary(os.path.join(widget_appex, w_exe), w_data)
            copytree(a.widget_appintents, os.path.join(widget_appex, 'Metadata.appintents'))
            log(f'YTPWidgets.appex/Metadata.appintents embedded (actions: {", ".join(w_names)}; binary verified)')

    # 8. Zip.
    write_ipa(a.stage, a.out)
    after = os.path.getsize(a.out)
    size = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(app) for f in fs)
    log(f'{a.out}: {before / 1e6:.1f} MB → {after / 1e6:.1f} MB (installed app {size / 1e6:.1f} MB)')


if __name__ == '__main__':
    main()
