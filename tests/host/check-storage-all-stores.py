#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""storage-all-stores: the Storage page guards Xbox and Game Jolt like the other stores. ProgramFolder, ownerPaths and
anyDownload are cut out of StorageManager.swift and run with stand-ins for the stores. No network."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

text = (Path(__file__).resolve().parents[2] / 'app/Madeira/StorageManager.swift').read_text(encoding='utf-8')
def cut(head, end='\n    }\n'):
    at = text.index(head); return text[at:text.index(end, at) + len(end)]
MAIN = r'''
import Foundation
var on = true
enum MadeiraConfig { static func flag(_ n: String) -> Bool { on } }
enum StorageUsage { static var allStores: Bool { MadeiraConfig.flag("") } }
enum GameOwnLogs { static let sharedFolders: Set<String> = [] }
enum StorageScan { static func isLink(_ u: URL) -> Bool { false }; static func inside(_ u: URL, _ d: URL) -> Bool { true } }
struct Game { var folder: String }
struct Entry { var id = UUID(), relativePath = "" }
struct LibraryModel { nonisolated(unsafe) static var shared = LibraryModel(); var entries: [Entry] = [] }
STORES
''' .replace('STORES', '\n'.join(f'struct {n}Library {{ nonisolated(unsafe) static var shared = {n}Library(); var installed: [String: Game] = [:], downloads: [String: Int] = [:], busy = false }}'
                                 for n in ('Epic', 'GOG', 'EA', 'Amazon', 'Itch', 'Xbox', 'GameJolt', 'SteamOwned'))) \
 + cut('enum ProgramFolder {', '\n}\n') + 'struct Model {\n' + cut('    private func ownerPaths()').replace('private ', '') + cut('    private var anyDownload').replace('private ', '') + '}\n' + r'''
var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failures += 1 } }
let drive = URL(fileURLWithPath: CommandLine.arguments[1]), model = Model()
func deletes(_ path: String) -> Bool {
    try! FileManager.default.createDirectory(at: drive.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
    let tool = Entry(relativePath: path); LibraryModel.shared.entries = [tool]
    return ProgramFolder.url(relativePath: path, owner: "program-\(tool.id.uuidString)", others: model.ownerPaths(), drive: drive) != nil
}
XboxLibrary.shared.installed["x"] = Game(folder: "XboxGames/Racer"); GameJoltLibrary.shared.installed["j"] = Game(folder: "gamejolt/Jumper")
check(!deletes("XboxGames/Racer/Tools/editor.exe"), "deleting a tool added by hand leaves the Xbox game around it whole")
check(!deletes("gamejolt/Jumper/jumper-editor.exe"), "and a Game Jolt game")
check(deletes("Games/Own/own.exe"), "an added program's own folder can still be deleted")
check(!model.anyDownload, "no download, nothing waits")
GameJoltLibrary.shared.busy = true
check(model.anyDownload, "Temporary files are not cleared under a Game Jolt download")
GameJoltLibrary.shared.busy = false; XboxLibrary.shared.downloads["x"] = 1
check(model.anyDownload, "nor under an Xbox download")
if text { on = false; check(!model.anyDownload && deletes("gamejolt/Jumper/jumper-editor.exe"), "switched off: as before") }
exit(failures == 0 ? 0 : 1)
'''.replace('if text ', 'if true ' if 'allStores' in text else 'if false ')
with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / 'main.swift').write_text(MAIN, encoding='utf-8')
    built = subprocess.run([shutil.which('swiftc'), '-swift-version', '5', tmp + '/main.swift', '-o', tmp + '/check'], capture_output=True, text=True)
    if built.returncode: print('FAIL: the storage code compiles\n' + built.stderr[-3000:]); sys.exit(1)
    code = subprocess.run([tmp + '/check', tmp + '/drive']).returncode
print('check-storage-all-stores: ' + ('PASS' if code == 0 else 'FAILED')); sys.exit(code)
