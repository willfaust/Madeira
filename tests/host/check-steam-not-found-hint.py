#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(steam-not-found-hint) A Steam game that did not reach Steam: SteamMiss reads steam_api's own
words from the run's log, LogSummary names them, and the library offers Madeira Dock once.
The lines are the shapes players' logs have (0.2.216 to 0.2.229)."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0
def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += 0 if ok else 1
library = (root / 'app/Madeira/Library.swift').read_text()
check('MadeiraConfig.flag("MADEIRA_STEAM_MISS_HINT")' in library, 'off switch env.MADEIRA_STEAM_MISS_HINT')
check('if DirectXPill.enabled || steamMissHints { dxLogStart' in library, "this run's part of the log is known without the DirectX pill")
check('guard entry.steamAppID != nil, entry.desktop != true' in library, 'only for a Steam game')
check('canSwitch: direct && reason == "direct"' in library, 'Use Madeira Dock only for a game started without it')
dock = (root / 'app/Madeira/MadeiraDock.swift').read_text()
report = dock[dock.index('    struct Report {'):dock.index('    @MainActor private static var lastReport =')]
summary = (root / 'app/Madeira/LogSummary.swift').read_text()
checks = r'''
let ods = "0150:err:seh:ios_exc_dump_str [exc] ml812   OutputDebugStringA: \""
let loadOnly = ods + "[S_API] SteamAPI_Init(): SteamAPI_IsSteamRunning() did not locate a running instance of Steam..\""
let loaded = ods + "[S_API] SteamAPI_Init(): Loaded 'C:\\Program Files (x86)\\Steam\\steamclient64.dll' OK..\""
let pipe = ods + "[S_API FAIL] SteamAPI_Init() failed; create pipe failed.\""
let none = ods + "[S_API FAIL] SteamAPI_Init() failed; unable to locate a running instance of Steam, or a local steamclient.dll.\""
let dir = ods + "[S_API] SteamAPI_Init(): Could not determine Steam client install directory..\""
let pool = ods + "[S_API FAIL] SteamAPI_Init() failed; Sys_LoadModule failed to load: C:\\Program Files (x86)\\Steam\\steamclient64.dll.\""
let noID = ods + "[S_API FAIL] SteamAPI_Init() failed; no appID found.\""
let early = ods + "[S_API FAIL] Tried to access Steam interface SteamUtils010 before SteamAPI_Init succeeded..\""
let old = "[win-name] #4 hwnd=0x10052 class='Static' text=\"Unable to init Steam API: No SteamUtils011\" rev=ml853"
for l in [pipe, none, dir] { assert(SteamMiss.read(l) == .notRunning, l) }
let copied = "[guest-log] #9 tid=0114 [steam] init failed: status 3 (No SteamUtils011) app 5037200"   // Godot copying the last run's log
for l in [copied, loadOnly, loaded, pool, noID, early, "No Steam game is installed", "No SteamInput"] { assert(SteamMiss.read(l) == nil, l) }
assert(SteamMiss.read(old) == .tooOld("SteamUtils011"))
assert(SteamMiss.worse(.tooOld("SteamUtils011"), .notRunning) == .tooOld("SteamUtils011"))

func problems(_ lines: [String]) -> String {
    let head = ["[22:02:41.548] [OK] JIT pool: RX=0x148000000, RW=0x7000000000, size=896MB", "[22:02:41.600] [INFO] [WineProc] Target exe: C:\\g\\game.exe"]
    return LogSummary.text(LogSummary.facts(lines: (head + lines).map { Substring($0) }), source: "test")
}
assert(problems([loadOnly, loaded, pipe]).contains("Start with > Madeira Dock"))
assert(!problems([loadOnly, loaded]).contains("looked for Steam"))
assert(problems(["[22:02:52.654] [INFO] [dock-report] launch-client-error=0", none]).contains("although Madeira Dock had started it"))
assert(problems([old]).contains("newer Steam client"))

// The file reader: an earlier run before the offset is not counted, and a line across the 1 MB cut is found.
let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("steam-miss-\(getpid()).txt")
let before = pipe + "\n"
try! before.write(to: url, atomically: true, encoding: .utf8)
assert(LogSummary.steamMiss(in: url, from: 0) == .notRunning)
assert(LogSummary.steamMiss(in: url, from: UInt64(before.utf8.count)) == nil)
let filler = String(repeating: "x", count: 99) + "\n"
let long = String(repeating: filler, count: (1 << 20) / 100) + pipe + "\n" + String(repeating: filler, count: 20000)
try! (before + long).write(to: url, atomically: true, encoding: .utf8)
assert(LogSummary.steamMiss(in: url, from: UInt64(before.utf8.count)) == .notRunning)
try! (filler + old).write(to: url, atomically: true, encoding: .utf8)
assert(LogSummary.steamMiss(in: url, from: 0) == .tooOld("SteamUtils011"))
try? FileManager.default.removeItem(at: url)
print("ok")
'''
if not Path(SWIFTC).exists():
    print('SKIP: no swiftc'); sys.exit(1 if failures else 0)
with tempfile.TemporaryDirectory() as d:
    main = Path(d) / 'main.swift'; exe = Path(d) / 't'
    main.write_text('import Foundation\nenum MadeiraConfig { static func flag(_ key: String, fallback: Bool = true) -> Bool { false } }\nenum MadeiraDock {\n' + report + '\n}\n'
                    + summary.replace('import Foundation\n', '', 1) + '\n' + checks)
    built = subprocess.run([SWIFTC, '-Onone', '-o', str(exe), str(main)], capture_output=True, text=True)
    check(built.returncode == 0, 'LogSummary compiles' + ('' if built.returncode == 0 else '\n' + built.stderr[-3000:]))
    if built.returncode == 0:
        run = subprocess.run([str(exe)], capture_output=True, text=True)
        check(run.returncode == 0 and 'ok' in run.stdout, 'reads the players\' log lines' + ('' if run.returncode == 0 else ': ' + run.stderr[-1500:]))
sys.exit(1 if failures else 0)
