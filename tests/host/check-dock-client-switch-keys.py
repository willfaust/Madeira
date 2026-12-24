#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(dock-client-switch-keys) Changing the Steam client goes through when the registry names another Steam folder, such as
the one Steam Big Picture wrote there; a first setup still keeps a folder of the player's own."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0
def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += 0 if ok else 1
source = (root / 'app/Madeira/SteamRuntime.swift').read_text()
check('MadeiraConfig.flag("MADEIRA_DOCK_CLIENT_SWITCH_KEYS", fallback: true)' in source, 'off switch, on by default')
check('prepareFiles(prefix: prefix, switching: switching, progress: progress)' in source, 'the change of client says that it is one')
start = source.index('    /// A REG_SZ line\'s value, unescaped')
functions = source[start:source.index('\n}\n', start)]
begin = source.index('        let stale: (String) -> Bool = { raw in')
closure = source[begin:source.index('        var pending: [(URL, Data)] = []', begin)]
main = r'''
import Foundation
enum SteamLog { static func event(_ s: String) {} }
enum SteamSignIn { static func flag(_ name: String, default on: Bool) -> Bool { on } }
enum SteamRuntimeFiles {
    enum Failure: Error { case conflict, prefixMissing }
    static let windowsRoot = "C:\\Program Files (x86)\\Steam"
    nonisolated(unsafe) static var lastConflict: String?
FUNCTIONS
}
let fm = FileManager.default
let drive = fm.temporaryDirectory.appendingPathComponent("switch-keys-" + UUID().uuidString)
for f in ["Program Files/Steam Big Picture", "Games/Steam"] {
    let d = drive.appendingPathComponent(f)
    try! fm.createDirectory(at: d, withIntermediateDirectories: true)
    try! Data().write(to: d.appendingPathComponent("steam.exe"))
}
func result(_ value: String, switching: Bool, replaceKeys: Bool = true, machine: Bool = true) -> String {
CLOSURE
    let text = machine
        ? "WINE REGISTRY Version 2\n\n[Software\\\\Valve\\\\Steam] 1\n\"InstallPath\"=\"\(value)\"\n\"Language\"=\"english\"\n"
        : "WINE REGISTRY Version 2\n\n[Software\\\\Valve\\\\Steam] 1\n\"SteamPath\"=\"\(value)\"\n\"Language\"=\"english\"\n"
    guard let out = try? SteamRuntimeFiles.registry(text, machine: machine, stale: stale) else { return "refused" }
    return out.contains(value) || !out.contains("\"Language\"=\"english\"") ? "wrong" : "dock"
}
let big = "C:\\\\Program Files\\\\Steam Big Picture", slashes = "c:/program files/steam big picture", own = "C:\\\\Games\\\\Steam"
func check(_ a: String, _ b: String, _ label: String) { print((a == b ? "PASS: " : "FAIL: ") + label) }
check(result(big, switching: true), "dock", "a change of client replaces Big Picture's folder")
check(result(big, switching: false), "dock", "a first setup replaces Big Picture's folder")
check(result(slashes, switching: false, machine: false), "dock", "the same with forward slashes, as Steam writes SteamPath")
check(result(own, switching: true), "dock", "a change of client replaces a folder of the player's")
check(result(own, switching: false), "refused", "a first setup still keeps a folder of the player's")
check(result(big, switching: true, replaceKeys: false), "refused", "off: refused as before")
check(result("C:\\\\Gone\\\\Steam", switching: false), "dock", "a folder without Steam is replaced as before")
try? fm.removeItem(at: drive)
'''.replace('FUNCTIONS', functions).replace('CLOSURE', closure)
with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / 'main.swift').write_text(main)
    built = subprocess.run([SWIFTC, '-o', tmp + '/t', tmp + '/main.swift'], capture_output=True, text=True)
    check(built.returncode == 0, 'the production code compiles' + ('' if built.returncode == 0 else ': ' + built.stderr[-1500:]))
    out = subprocess.run([tmp + '/t'], capture_output=True, text=True).stdout if built.returncode == 0 else ''
print(out, end='')
check(out.count('PASS') == 7 and 'FAIL' not in out, 'all 7 registry cases')
sys.exit(1 if failures else 0)
