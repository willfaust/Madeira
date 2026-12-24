#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""steam-pin-cfg (app/Madeira/SteamRuntime.swift SteamRuntimeFiles.syncPinCfg, ContentView.swift).

Source checks: the session start calls syncPinCfg before the wineserver/steam.exe, with the
env.MADEIRA_STEAM_PIN_CLIENT switch, and the switch is in the catalog.
Swift fixture (skipped without swiftc; --require-swift makes that a failure): pinned client ->
steam.cfg written once and a user's own steam.cfg is never touched; switch off or unpinned client ->
only Madeira's exact steam.cfg is removed.
"""
from pathlib import Path
import argparse, os, re, shutil, subprocess, sys, tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(cond, what):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + what)
    failures += not cond


sr = (app / 'SteamRuntime.swift').read_text(encoding='utf-8')
cv = (app / 'ContentView.swift').read_text(encoding='utf-8')
catalog = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
check('static func syncPinCfg(prefix: String, enabled: Bool, log: (String) -> Void)' in sr, 'SteamRuntimeFiles.syncPinCfg exists')
check('BootStrapperInhibitAll=Enable' in sr, 'steam.cfg text inhibits the bootstrapper')
check('keptClientSHA256.contains(' in sr and '"669fa08e259277fbf5a1dfe15ce88afe734e89151194304b44d92f418dcc985b"' in sr
      and '[clientSHA256,' in sr, 'kept builds: January (installed) and Nov 13 2026 (Dock adapter 202611)')
dock = (root / 'madeira-dock/src/client_layout.c').read_text(encoding='utf-8')
check(all(h in dock for h in re.findall(r'"([0-9a-f]{64})"', sr[sr.index('keptClientSHA256'):sr.index('keptClientSHA256') + 400])),
      'every kept build has a Dock layout')
call = cv.find('SteamRuntimeFiles.syncPinCfg(')
check(call > 0 and 'MadeiraConfig.flag("MADEIRA_STEAM_PIN_CLIENT", fallback: true)' in cv[call:call + 400],
      'session start calls it with env.MADEIRA_STEAM_PIN_CLIENT (default on)')
check(call > 0 and call < cv.find('ml2100: XInput (default) or the HID controller; before the wineserver starts'),
      'called before the wineserver starts')
check('"env.MADEIRA_STEAM_PIN_CLIENT"' in catalog, 'catalog lists env.MADEIRA_STEAM_PIN_CLIENT')

start = sr.index('    static let pinCfgText')
end = sr.index('    /// The registry value or file that stopped the last setup')
body = sr[start:end]
fixture = '''import Foundation
enum SteamRuntimeFiles {
    static var pinned = true
    static func isPinnedClient(atPath path: String) -> Bool { pinned }
''' + body + '''}
let p = CommandLine.arguments[1]
let d = p + "/drive_c/Program Files (x86)/Steam"
let cfg = d + "/steam.cfg"
var lines: [String] = []
func rd() -> String { (try? String(contentsOfFile: cfg, encoding: .utf8)) ?? "<none>" }
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: true, log: { lines.append($0) })
print("noDll=\\(rd() == "<none>")")
_ = FileManager.default.createFile(atPath: d + "/steamclient64.dll", contents: Data([1]))
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: true, log: { lines.append($0) })
print("wrote=\\(rd() == SteamRuntimeFiles.pinCfgText)")
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: true, log: { lines.append($0) })
print("once=\\(lines.filter { $0.contains("wrote steam.cfg") }.count == 1)")
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: false, log: { lines.append($0) })
print("offRemoves=\\(rd() == "<none>")")
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: true, log: { lines.append($0) })
SteamRuntimeFiles.pinned = false
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: true, log: { lines.append($0) })
print("unpinnedRemoves=\\(rd() == "<none>")")
try! "BootStrapperInhibitAll=Enable\\n# mine\\n".write(toFile: cfg, atomically: true, encoding: .utf8)
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: false, log: { lines.append($0) })
print("userKeptOff=\\(rd().contains("# mine"))")
SteamRuntimeFiles.pinned = true
SteamRuntimeFiles.syncPinCfg(prefix: p, enabled: true, log: { lines.append($0) })
print("userKeptOn=\\(rd().contains("# mine"))")
print("tagged=\\(lines.allSatisfy { $0.hasPrefix("[steam-pin-cfg]") })")
'''

compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP: Swift compiler unavailable locally; macOS CI must run this check with --require-swift')
    failures += args.require_swift
else:
    with tempfile.TemporaryDirectory(prefix='madeira-spc-') as directory:
        t = Path(directory)
        (t / 'main.swift').write_text(fixture, encoding='utf-8')
        build = subprocess.run([compiler, '-swift-version', '5', str(t / 'main.swift'), '-o', str(t / 'spc')])
        check(build.returncode == 0, 'syncPinCfg compiles')
        if build.returncode == 0:
            prefix = t / 'wine'
            (prefix / 'drive_c/Program Files (x86)/Steam').mkdir(parents=True)
            run = subprocess.run([str(t / 'spc'), str(prefix)], capture_output=True, text=True)
            out = dict(l.split('=', 1) for l in run.stdout.splitlines() if '=' in l)
            check(run.returncode == 0, 'fixture runs' + ('' if run.returncode == 0 else ': ' + run.stderr[-400:]))
            for key, what in (('noDll', 'no steamclient64.dll: nothing written'),
                              ('wrote', 'pinned client: steam.cfg written'),
                              ('once', 'written once, not every session'),
                              ('offRemoves', 'switch off removes Madeira\'s steam.cfg'),
                              ('unpinnedRemoves', 'client no longer pinned: Madeira\'s steam.cfg removed'),
                              ('userKeptOff', 'a user\'s own steam.cfg is kept when off'),
                              ('userKeptOn', 'a user\'s own steam.cfg is not overwritten'),
                              ('tagged', 'every log line starts [steam-pin-cfg]')):
                check(out.get(key) == 'true', what)

print('steam-pin-cfg: ' + ('PASS' if not failures else f'FAIL ({failures})'))
sys.exit(1 if failures else 0)
