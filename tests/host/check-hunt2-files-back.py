#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-files-back: three places where a player's own file could not come back (off: env.MADEIRA_HUNT2_FILES_BACK = 0).

Runs the real SaveZipWriter and SaveZipReader with 65,535 files, the real ModsCore.swift on real folders, and the real
GameIniFiles.importFile with a write that fails half way (a file size limit stands in for a full drive).
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile, zipfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
saves, ini = read('SavesAndShortcuts.swift'), read('GameIniFiles.swift')
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def cut(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a + len(start))]


MAIN = r'''
import Foundation
import Glibc
setvbuf(stdout, nil, _IOLBF, 0)
FLAG
let fm = FileManager.default
let scratch = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { !(n == "MADEIRA_HUNT2_FILES_BACK" && ProcessInfo.processInfo.environment["BACK_OFF"] != nil) } }
enum LibraryError: Error { case message(String) }
func crc32(_ a: Int, _ b: UnsafePointer<UInt8>?, _ n: UInt32) -> UInt32 { 0 }
typealias Bytef = UInt8
typealias uInt = UInt32
let COMPRESSION_ZLIB = 0
func compression_decode_buffer(_ d: UnsafeMutablePointer<UInt8>, _ n: Int, _ s: UnsafePointer<UInt8>, _ m: Int, _ x: Int?, _ a: Int) -> Int { 0 }
ZIP
enum GameIniFiles {
IMPORT
}
func write(_ text: String, _ url: URL) {
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}
func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
func zip(_ n: Int) -> URL {
    let url = scratch.appendingPathComponent("\(n).zip"), w = try! SaveZipWriter(url: url)
    for i in 0..<n { try! w.add(name: "users/a/\(i)", data: Data([UInt8(i & 255)])) }
    try! w.finish()
    return url
}
// The backup's loop stops at maxEntries.
do {
    let full = try? SaveZipReader(url: zip(SaveZipWriter.maxEntries))
    check(full?.entries.count == SaveZipWriter.maxEntries && (try? full?.extract(full!.entries.last!))?.count == 1, "backup-full: a backup that reached the most files can be restored")
    let old = try? SaveZipReader(url: zip(0xFFFF))
    check(old?.entries.count == 0xFFFF, "backup-full: so can one of 65,535 files an earlier build made")
    check((try? SaveZipReader(url: zip(3)))?.entries.count == 3, "a small backup reads as before")
    check((try? SaveZipReader(url: URL(fileURLWithPath: CommandLine.arguments[2])))?.entries.count == 65_600, "a zip64 file reads as before")
}
// A mod replaced a file; the folder it was in is gone when the mod goes off.
do {
    func bench(_ name: String) -> (URL, ModStore) {
        let base = scratch.appendingPathComponent(name), drive = base.appendingPathComponent("drive_c"), game = drive.appendingPathComponent("Games/Game")
        write("exe", game.appendingPathComponent("Game.exe")); write("own", game.appendingPathComponent("data/tex/a.dds"))
        let store = ModStore(folder: base.appendingPathComponent("store"), game: ModGame(id: name, gameFolder: game, drive: drive, program: "Game.exe", bethesda: nil, readConfig: { "" }, writeConfig: { _ in }))
        write("mod", store.folder.appendingPathComponent("m/files/data/tex/a.dds"))
        try! store.add(id: "m", name: "m", content: "m/files", target: "", kind: .plain, dlls: nil)
        try! store.enable("m")
        return (game, store)
    }
    let (game, store) = bench("one")
    check(text(game.appendingPathComponent("data/tex/a.dds")) == "mod", "the mod is on")
    try! fm.removeItem(at: game.appendingPathComponent("data"))
    let off: Void? = try? store.remove("m")
    check(off != nil && store.manifest.mods.isEmpty, "mod-folder-gone: the mod can be removed")
    check(text(game.appendingPathComponent("data/tex/a.dds")) == "own", "mod-folder-gone: the game's own file is back")
    let (gone, second) = bench("two")
    try! fm.removeItem(at: gone)
    try? second.disable("m")
    check(!fm.fileExists(atPath: gone.path), "a game folder that is gone is not made again")
}
// Import over the game's own file.
do {
    let drive = scratch.appendingPathComponent("ini/drive_c"), own = drive.appendingPathComponent("Games/G/Engine.ini")
    write("own", own)
    let source = scratch.appendingPathComponent("engine.ini"); write(String(repeating: "x", count: 50_000), source)
    signal(SIGXFSZ, SIG_IGN)
    var limit = rlimit(); getrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit)
    let was = limit; limit.rlim_cur = 10_000
    setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit)
    let failed = (try? GameIniFiles.importFile(source, into: "Games/G", drive: driveBACK)) == nil
    limit = was; setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit)
    check(failed && text(own) == "own", "import-full-drive: an import that fails leaves the game's own file in place")
    let left = (try! fm.contentsOfDirectory(atPath: own.deletingLastPathComponent().path)).filter { $0.contains("before-import") }
    check(left.isEmpty, "import-full-drive: and no second copy \(left)")
    let done = try? GameIniFiles.importFile(source, into: "Games/G", drive: drive)
    check(done?.file == "Games/G/Engine.ini" && done?.backup == "Games/G/Engine.ini.before-import" && text(drive.appendingPathComponent(done!.backup!)) == "own", "an import that works keeps the old file as before")
}
'''
MAIN = MAIN.replace('driveBACK', 'drive, putBack: MadeiraConfig.flag("MADEIRA_HUNT2_FILES_BACK")' if 'putBack' in ini else 'drive')
MAIN = MAIN.replace('\nFLAG\n', '\nModFolderBack.on = MadeiraConfig.flag("MADEIRA_HUNT2_FILES_BACK")\n' if 'ModFolderBack' in read('ModsCore.swift') else '\n')
MAIN = MAIN.replace('\nZIP\n', '\n' + cut(saves, 'final class SaveZipWriter {', '// MARK: - Save backups') + '\n').replace(
    '\nIMPORT\n', '\n    ' + cut(ini, 'static func importFile(', '\n    }\n') + '\n    }\n')
swiftc = shutil.which('swiftc')
if not swiftc:
    print('FAIL: no swiftc on PATH'); sys.exit(1)
with tempfile.TemporaryDirectory(prefix='hunt2-back-') as tmp:
    tmp = Path(tmp)
    (tmp / 'main.swift').write_text(MAIN, encoding='utf-8')
    (tmp / 'work').mkdir(); (tmp / 'work-off').mkdir()
    with zipfile.ZipFile(tmp / 'big.zip', 'w') as z:
        for i in range(65_600):
            z.writestr(str(i), b'')
    built = subprocess.run([swiftc, '-swift-version', '5', '-O', str(app / 'ModsCore.swift'), str(tmp / 'main.swift'), '-o', str(tmp / 'run')], capture_output=True, text=True)
    check(built.returncode == 0, 'the real code compiles' + ('' if built.returncode == 0 else '\n' + built.stderr[-3000:]))
    if built.returncode == 0:
        run = subprocess.run([str(tmp / 'run'), str(tmp / 'work'), str(tmp / 'big.zip')], capture_output=True, text=True, timeout=100)
        for line in run.stdout.splitlines():
            check(line.startswith('PASS: '), line[6:])
        check(run.returncode == 0 and run.stdout.count('\n') == 11, 'it ran to the end ' + run.stderr[-500:])
        if 'ModFolderBack' in read('ModsCore.swift'):
            off = subprocess.run([str(tmp / 'run'), str(tmp / 'work-off'), str(tmp / 'big.zip')], env={**os.environ, 'BACK_OFF': '1'}, capture_output=True, text=True, timeout=100)
            for case in ('backup-full: a backup', 'mod-folder-gone: the mod', 'import-full-drive: an import'):
                check('FAIL: ' + case in off.stdout, 'switch at 0, as before: ' + case)
            check('ModFolderBack.on = MadeiraConfig.flag("MADEIRA_HUNT2_FILES_BACK")' in read('ModsArchive.swift'), 'structure only: the mods switch is read')
print('FAILED' if failures else 'ALL PASS', failures)
sys.exit(1 if failures else 0)
