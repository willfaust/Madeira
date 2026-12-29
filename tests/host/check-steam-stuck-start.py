#!/usr/bin/env python3
"""[steam-stuck-words] and [steam-refused-record]: a start Steam keeps refusing for missing content (17) or an update (19).

Compiles the app's own status text (DockStartStatus) and record reader (MadeiraDock.refusedRecords) and runs them on the
report fields of a Black Ops II - Zombies player's log (0.3.19) and on made-up install records.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
screen = (app / 'DockStartScreen.swift').read_text(encoding='utf-8').replace('\r\n', '\n')
dock = (app / 'MadeiraDock.swift').read_text(encoding='utf-8').replace('\r\n', '\n')
swiftc = shutil.which('swiftc')
if not swiftc:
    if '--require-swift' in sys.argv: sys.exit('FAIL: swiftc is needed')
    print('SKIP: no swiftc'); sys.exit(0)

def cut(text, head, end):
    if head not in text: sys.exit('FAIL: not in the app: ' + head)
    at = text.index(head)
    return text[at:text.index(end, at) + len(end)]

text_part = cut(screen, 'enum DockStartStatus {', '\n}\n')
record_part = '\n'.join(cut(dock, h, '\n    }\n') for h in (
    '    static func refusedRecords(', '    static func depots(manifest', ))
source = 'import Foundation\n' + (app / 'SteamKeyValues.swift').read_text(encoding='utf-8') + '''
nonisolated(unsafe) var on = true
''' + text_part + 'enum MadeiraDock {\n' + record_part + '''
    static func validAppID(_ id: Int) -> Bool { id > 0 }
    static func steamLibraries(drive: URL) -> [String] { ["none", "lib"] }
}
func check(_ ok: Bool, _ what: String) { print(ok ? "ok" : "FAIL", what); if !ok { exit(1) } }
func say(_ f: [String: String]) -> String { DockStartStatus.text(f, installers: false, installerProgress: nil, installsFinished: false, waited: 0, stuckWords: on) }
var log = ["probe-start-bits": "64", "launch-client-error": "17", "launch-update-wait": "17"]
check(say(log).contains("installing content"), "first refusal: still waiting")
log["launch-update-retry"] = "2"
check(say(log).contains("installing content"), "second retry: still waiting")
log["launch-update-retry"] = "3"
check(say(log).contains("shared files of this game are missing") && say(log).contains("Repair installed files"), "17 after 3 retries names the repair")
var update = log; update["launch-update-wait"] = "19"
check(say(update).contains("needs an update") && say(update).contains("Repair installed files"), "19 after 3 retries")
var busy = log; busy["launch-update-wait"] = "20"
check(say(busy).contains("installing content"), "20 (busy) keeps waiting")
var ready = log; ready["launch-update-ready"] = "1"; ready["launch-client-error"] = "0"
check(say(ready).contains("starting"), "Steam let it start after all")
on = false
check(say(log).contains("installing content"), "off: the old text")

let drive = URL(fileURLWithPath: CommandLine.arguments[1])
let lib = drive.appendingPathComponent("lib")
try! FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
func put(_ id: Int, _ body: String) { try! Data("\\"AppState\\"\\n{\\n\\"appid\\" \\"\\(id)\\"\\n\\"name\\" \\"Secret Name\\"\\n\\"LastOwner\\" \\"76561190000000001\\"\\n\\(body)\\n}\\n".utf8).write(to: lib.appendingPathComponent("appmanifest_\\(id).acf")) }
check(MadeiraDock.refusedRecords(app: 212910, drive: drive) == ["app=212910 record=missing"], "no record")
put(212910, "\\"StateFlags\\" \\"4\\"\\n\\"buildid\\" \\"26246213\\"\\n\\"SharedDepots\\"\\n{\\n\\"202971\\" \\"202970\\"\\n\\"202974\\" \\"202970\\"\\n}")
check(MadeiraDock.refusedRecords(app: 212910, drive: drive) == ["app=212910 StateFlags=4 UpdateResult=- buildid=26246213 TargetBuildID=- owners=1", "app=212910 owner=202970 record=missing"], "the owner app has no record")
put(202970, "\\"StateFlags\\" \\"6\\"\\n\\"InstalledDepots\\"\\n{\\n\\"202971\\"\\n{\\n\\"manifest\\" \\"9223372036854775809\\"\\n}\\n}")
let lines = MadeiraDock.refusedRecords(app: 212910, drive: drive)
check(lines.last == "app=212910 owner=202970 StateFlags=6 UpdateResult=- buildid=- TargetBuildID=- needs=202971:9223372036854775809,202974:missing", "the depot the owner's record lacks: \\(lines.last!)")
check(!lines.joined().contains("Secret") && !lines.joined().contains("7656"), "no name and no account number")
'''
with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / 'main.swift').write_text(source)
    ok = subprocess.run([swiftc, tmp + '/main.swift', '-o', tmp + '/t']).returncode == 0 and subprocess.run([tmp + '/t', tmp]).returncode == 0
if 'stuckWords: MadeiraConfig.flag("MADEIRA_STEAM_STUCK_WORDS", fallback: true)' not in (app / 'Library.swift').read_text(encoding='utf-8'): ok = False; print('FAIL the library passes the switch')
if 'refusedRecords(app: app, drive: drive)' not in cut(dock, '    @MainActor static func pollReport()', '\n    }\n'): ok = False; print('FAIL the report reader logs the records')
print('PASS' if ok else 'FAIL')
sys.exit(0 if ok else 1)
