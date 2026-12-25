#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 camhawk
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(dock-web-helper) Dock starts Valve's own steamwebhelper.exe for a game that needs ISteamHTMLSurface (Company of
Heroes 2). The production unpacker and publish step run on made-up packages; the rest is read from the source."""
from pathlib import Path
import os, re, shutil, struct, subprocess, sys, tempfile, zipfile, random
from targets import main_source
root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0
def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += 0 if ok else 1
app = root / 'app/Madeira'
runtime = (app / 'SteamRuntime.swift').read_text()
content = main_source((app / 'ContentView.swift').read_text())
patch = (root / 'build/dock-patches/0019-dock-web-helper.patch').read_text()
catalog = (root / 'build/tools/gen-config-catalog.py').read_text()

start = content.index('if !webHelperAsked.contains(appID)')
check(content.index('if SteamRuntimeFiles.needEnabled, !clientNeedChecked') < start < content.index('BCDLaunch.applyLibrary(entry)\n            startDock('),
      'asked after the client check and before the Dock start')
check('LibraryModel.sessionsThisRun == 0' in content[start:start + 200] and 'webHelperAsked.insert(appID)' in content[start:start + 400],
      'once per game per app run, never after a session')
check('Play without it' in (app / 'MadeiraDockView.swift').read_text(), 'the player can decline')
check('GetEnvironmentVariableW(L"MADEIRA_DOCK_WEB_HELPER", value, 4) == 1 && value[0] == L\'1\'' in patch, 'Dock starts it only for MADEIRA_DOCK_WEB_HELPER=1')
check('"env.MADEIRA_DOCK_WEB_HELPER": ("1"' in catalog and re.search(r'WEB_HELPER": \("1", "[^"]*", "steam:231430 exe:RelicCoH2.exe"\)', catalog) is not None,
      'on by itself for Company of Heroes 2 only')
folder = re.search(r'relativeRoot = "(Program Files/Steam Web Helper)"', runtime)
check(folder is not None and 'C:\\\\Program Files\\\\Steam Web Helper' in patch, 'the app and Dock name the same folder')
pins = re.findall(r'file: "((?:bins_cef|bins_webhelpers)_win64\.zip\.[0-9a-f]{40})", bytes: ([\d_]+),\s+sha256: "([0-9a-f]{64})"', runtime)
check(len(pins) == 6 and len({p[2] for p in pins}) == 6, 'a Chromium and a helper package pinned for each of the three client builds')

body = runtime[runtime.index('enum SteamWebHelper {'):runtime.index('#if canImport(CryptoKit)\nprivate final class')]
base = runtime[runtime.index('enum SteamRuntimeFiles {'):runtime.index('    // Parse the central directory, then validate')] + '}\n'
main = r'''
let fm = FileManager.default, args = CommandLine.arguments
let archive = URL(fileURLWithPath: args[2]), out = URL(fileURLWithPath: args[3])
switch args[1] {
case "extract":
    do { print("OK " + (try SteamWebHelper.extract(archive, into: out)).sorted().joined(separator: "|")) } catch { print("REFUSED") }
case "publish":
    do { try SteamWebHelper.publish(stage: archive, build: Int(args[4])!, drive: out); print("OK \(SteamWebHelper.installed(drive: out))") }
    catch { print("REFUSED \(SteamWebHelper.installed(drive: out))") }
default: fatalError()
}
'''
random.seed(7)
big = bytes(random.getrandbits(8) for _ in range(300_000)) + b'\0' * 3_000_000 + bytes(random.getrandbits(8) for _ in range(200_000))
CEF = 'bin\\cef\\cef.win64\\'
def pack(path, entries, method=zipfile.ZIP_DEFLATED):
    with zipfile.ZipFile(path, 'w', method) as z:
        for name, data in entries: 
            info = zipfile.ZipInfo('x'); info.filename = name; info.compress_type = method
            z.writestr(info, data)
with tempfile.TemporaryDirectory() as t:
    t = Path(t)
    (t / 'main.swift').write_text('import Foundation\nimport zlib\n' + base + body + main)
    zmod = t / 'zlib'; zmod.mkdir()
    (zmod / 'module.modulemap').write_text('module zlib { header "z.h" link "z" }\n'); (zmod / 'z.h').write_text('#include <zlib.h>\n')
    built = subprocess.run([SWIFTC, '-I', str(zmod), '-o', str(t / 'run'), str(t / 'main.swift')], capture_output=True, text=True)
    if built.returncode: print(built.stderr[-4000:]); check(False, 'the production code compiles'); sys.exit(1)
    def run(*a): return subprocess.run([str(t / 'run'), *map(str, a)], capture_output=True, text=True).stdout.strip()
    def extract(z, name):
        d = t / name; d.mkdir(); return run('extract', z, d), d
    good = [(CEF, b''), (CEF + 'libcef.dll', big), (CEF + 'steamwebhelper.exe', b'MZ helper'), (CEF + 'empty.pak', b''), ('SteamUI.dll', b'no'),
            ('tier0_s64.dll', b'MZ t'), ('vstdlib_s64.dll', b'MZ v'), ('SDL3.dll', b'MZ s'), ('steamclient64.dll', b'no')]
    for method, label in ((zipfile.ZIP_DEFLATED, 'deflated'), (zipfile.ZIP_STORED, 'stored')):
        z = t / (label + '.zip'); pack(z, good, method); said, d = extract(z, label)
        kept = sorted(str(p.relative_to(d)) for p in d.rglob('*') if p.is_file())
        check(said.startswith('OK ') and kept == sorted(['SDL3.dll', 'tier0_s64.dll', 'vstdlib_s64.dll'] + ['bin/cef/cef.win64/' + n for n in ('libcef.dll', 'steamwebhelper.exe', 'empty.pak')]),
              label + ": Valve's backslash names, only the helper's files kept")
        check((d / 'bin/cef/cef.win64/libcef.dll').read_bytes() == big, label + ': a file of many pieces is byte for byte the same')
    raw = bytearray((t / 'stored.zip').read_bytes()); at = raw.index(big[:64]); raw[at + 5] ^= 1; (t / 'crc.zip').write_bytes(raw)
    check(extract(t / 'crc.zip', 'crc')[0] == 'REFUSED', 'a changed byte is refused')
    raw = bytearray((t / 'deflated.zip').read_bytes()); at = raw.index(b'PK\x03\x04', 10); raw[at + 2000:at + 2064] = b'\xff' * 64; (t / 'inflate.zip').write_bytes(raw)
    check(extract(t / 'inflate.zip', 'inflate')[0] == 'REFUSED', 'a broken stream is refused')
    (t / 'short.zip').write_bytes((t / 'deflated.zip').read_bytes()[:-30]); check(extract(t / 'short.zip', 'short')[0] == 'REFUSED', 'a cut-off archive is refused')
    for bad in ('bin\\cef\\cef.win64\\..\\..\\..\\..\\x', '\\x', 'C:\\x'):
        pack(t / 'bad.zip', [(bad, b'x')]); check(run('extract', t / 'bad.zip', t) == 'REFUSED', 'an unsafe name is refused: ' + bad)
    import warnings; warnings.simplefilter('ignore')
    pack(t / 'twice.zip', [('SDL3.dll', b'a'), ('sdl3.dll', b'b')]); check(extract(t / 'twice.zip', 'twice')[0] == 'REFUSED', 'the same name twice is refused')

    drive = t / 'drive_c'; drive.mkdir(); home = drive / 'Program Files/Steam Web Helper'
    check(run('publish', t / 'deflated', drive, 202601) == 'OK 202601' and (home / 'bin/cef/cef.win64/libcef.dll').exists(), 'a complete set is put in place with its build')
    check(run('publish', t / 'stored', drive, 202611) == 'OK 202611', "Madeira's own copy is replaced for another client build")
    (t / 'half').mkdir(); check(run('publish', t / 'half', drive, 202601) == 'REFUSED 202611', 'an incomplete set is refused and the old one stays')
    (home / 'madeira-web-helper.txt').unlink(); (home / 'mine.txt').write_text('x'); extract(t / 'deflated.zip', 'again')
    check(run('publish', t / 'again', drive, 202601) == 'REFUSED 0' and (home / 'mine.txt').exists(), 'a folder that is not ours is never touched')
print('FAILED' if failures else 'dock-web-helper: all checks pass')
sys.exit(1 if failures else 0)
