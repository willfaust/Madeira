#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(dock-client-need) Play offers the newer Steam client when a game's steam_api DLL asks for an interface the
installed client lacks (Path of Exile 2: No SteamUtils011). The production finder runs on made-up files.
Optional: check-dock-client-need.py <steam_api64.dll> <steamclient64.dll> also prints the answer for real files."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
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
view = (app / 'MadeiraDockView.swift').read_text()
check('choiceEnabled && MadeiraConfig.flag("MADEIRA_DOCK_CLIENT_NEED", fallback: true)' in runtime, 'off switch env.MADEIRA_DOCK_CLIENT_NEED, and off with the client choice')
start = content.index('if SteamRuntimeFiles.needEnabled, !clientNeedChecked.contains(appID)')
check(content.index('[install-check] app=') < start < content.index('BCDLaunch.applyLibrary(entry)\n            startDock('), 'asked after the install check and before the Dock start')
check('LibraryModel.sessionsThisRun == 0' in content[start:start + 300], 'never offered once a session ran in this app run')
check('clientNeedChecked.insert(appID)' in content[start:start + 1400], 'one check per game per app run')
check('.modifier(SteamClientNeedSheet(need: $steamClientNeed) { launchLibraryEntry($0, again: true) })' in content, 'the start goes on after the sheet')
check('UserDefaults.standard.set(before, forKey: SteamRuntimeFiles.buildKey)' in view, 'a failed switch keeps the old choice')
check('Play without switching' in view, 'the player can decline')
finder = runtime[runtime.index('/// (dock-client-need) Does a game ask'):runtime.index('actor SteamRuntimeInstaller {')]
main = r'''
import Foundation
enum MadeiraConfig { static func flag(_ k: String, fallback: Bool) -> Bool { fallback } }
enum SteamRuntimeFiles { static let choiceEnabled = true; static let november = 202611; static let relativeRoot = "Program Files (x86)/Steam" }
FINDER
let fm = FileManager.default
if CommandLine.arguments.count == 3 {
    let a = URL(fileURLWithPath: CommandLine.arguments[1]), c = URL(fileURLWithPath: CommandLine.arguments[2])
    for n in SteamRuntimeFiles.newerInterfaces { print("REAL: \(n) game=\(SteamRuntimeFiles.names(n, in: a)) client=\(SteamRuntimeFiles.names(n, in: c))") }
    exit(0)
}
let drive = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? fm.removeItem(at: drive) }
func put(_ path: String, _ words: [String]) {
    let url = drive.appendingPathComponent(path)
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! (Data([0x4D, 0x5A, 0]) + Data(words.joined(separator: "\0").utf8) + [0]).write(to: url)
}
func ask(_ game: String) -> String? { SteamRuntimeFiles.missingInterface(gameFolder: drive.appendingPathComponent(game), drive: drive) }
put("poe2/steam_api64.dll", ["SteamUser023", "SteamUtils011"])
precondition(ask("poe2") == nil, "no client installed: nothing to replace")
let client = "Program Files (x86)/Steam/steamclient64.dll"
put(client, ["SteamUtils009", "SteamUtils010"])
put("old/steam_api64.dll", ["SteamUtils010"])
put("names/steam_api64.dll", ["SteamAPI_SteamUtils_v011", "SteamUtils0110"])
put("unity/Game_Data/Plugins/x86_64/Steam_API64.dll", ["SteamUtils011"])
put("none/game.exe", ["SteamUtils011"])
precondition(ask("poe2") == "SteamUtils011")
precondition(ask("unity") == "SteamUtils011", "found below the top folder, any letter case")
precondition(ask("old") == nil && ask("names") == nil && ask("none") == nil && ask("missing") == nil)
put(client, ["SteamUtils010", "SteamUtils011"])
precondition(ask("poe2") == nil && ask("unity") == nil, "a client that has it is left alone")
print("ok")
'''.replace('FINDER', finder)
if not Path(SWIFTC).exists():
    print('SKIP: no swiftc'); sys.exit(1 if failures else 0)
with tempfile.TemporaryDirectory() as d:
    (Path(d) / 'main.swift').write_text(main)
    built = subprocess.run([SWIFTC, '-O', '-o', d + '/t', d + '/main.swift'], capture_output=True, text=True)
    check(built.returncode == 0, 'the finder compiles' + ('' if built.returncode == 0 else '\n' + built.stderr[-3000:]))
    if built.returncode == 0:
        run = subprocess.run([d + '/t'], capture_output=True, text=True)
        check(run.returncode == 0 and 'ok' in run.stdout, 'finds the missing interface, and only that' + ('' if run.returncode == 0 else ': ' + run.stderr[-1500:]))
        if len(sys.argv) == 3: print(subprocess.run([d + '/t', *sys.argv[1:]], capture_output=True, text=True).stdout, end='')
sys.exit(1 if failures else 0)
