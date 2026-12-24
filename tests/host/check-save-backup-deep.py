#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""save-backup-deep (app/Madeira/SavesAndShortcuts.swift): which folders and files Back up saves takes. The walk of
SaveBackup.backup is built as it stands, with a zip stand-in that writes the names down, and run on a small C:\\users."""
import os, pathlib, shutil, subprocess, sys, tempfile
swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(0)
s = (pathlib.Path(__file__).resolve().parents[2] / "app/Madeira/SavesAndShortcuts.swift").read_text()
s = s[s.index("enum SaveBackup {"):]; s = s[:s.index("    /// Puts a backup's files back")] + "}\n"
STUBS = r"""import Foundation
let deepOn = CommandLine.arguments[2] == "1"
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool) -> Bool { n == "MADEIRA_SAVE_BACKUP_DEEP" ? deepOn : fallback } }
enum LibraryModel { static let drive = URL(fileURLWithPath: CommandLine.arguments[1]) }
enum LibraryError: Error { case message(String) }
final class LogStore { static let shared = LogStore(); func log(_ s: String) {} }
var names = [String]()
final class SaveZipWriter { static let maxEntries = 60000; var count = 0, offset: UInt64 = 0; init(url: URL) throws {}
    func add(name: String, data: Data) throws { names.append(name); count += 1 }; func finish() throws {} }
"""
MAIN = "\nlet result = try! SaveBackup.backup()\nprint(names.sorted().joined(separator: \"\\n\")); print(\"left out\", result.leftOut)\n"
files = {"Saved Games/Remnant2/Steam/765/save_0.sav": 1, "Documents/My Games/X/Logs/slot.sav": 1, "Documents/NVIDIA/profile.txt": 1, "AppData/Roaming/Game/Steam/123/a.sav": 1,
         "AppData/LocalLow/Dev/Microsoft/b.sav": 1, "AppData/Local/Game/Saved/SaveGames/s.sav": 1, "AppData/Local/Game/Saved/Logs/game.log": 0, "AppData/Local/Game/Saved/webcache/x": 0,
         "AppData/Local/Steam/htmlcache/cookies": 0, "AppData/Local/Steam/local.vdf": 0, "AppData/Roaming/Copy/Steam/local.vdf": 0, "AppData/Local/Temp/t": 0, "AppData/Local/NVIDIA/DXCache/c": 0,
         "AppData/Roaming/Microsoft/Windows/r.lnk": 0}
bad = 0
def check(what, ok):
    global bad
    print(("PASS " if ok else "FAIL ") + what); bad += not ok
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); (p / "main.swift").write_text(STUBS + s + MAIN)
    for n in files:
        f = p / "c/users/me" / n; f.parent.mkdir(parents=True, exist_ok=True); f.write_text("x")
    b = subprocess.run([swiftc, "-swift-version", "5", "-o", str(p / "t"), str(p / "main.swift")], capture_output=True, text=True)
    if b.returncode: print("FAIL does not build\n" + b.stderr[:2000]); sys.exit(1)
    def run(on):
        o = subprocess.run([str(p / "t"), str(p / "c"), on], capture_output=True, text=True, timeout=60).stdout.split("\n")
        return {x[len("users/me/"):] for x in o if x.startswith("users/me/")}
    on, off = run("1"), run("0")
    for n, want in files.items(): check(("taken:    " if want else "left out: ") + n, (n in on) == bool(want))
    check("0: as before, folders with these names are left out at any depth", off == {"AppData/Local/Game/Saved/SaveGames/s.sav"})
sys.exit(bool(bad))
