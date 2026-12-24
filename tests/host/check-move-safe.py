#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""move-safe: Move to takes only the game's own folder, whole, and Play waits for it. GameMover is cut out of
ExternalDrives.swift and runs on temporary folders with the stand-ins of check-move-workshop.py. No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
drives = (root / 'app/Madeira/ExternalDrives.swift').read_text(encoding='utf-8')
start = drives.index('@MainActor final class GameMover: ObservableObject {')
mover = drives[start:drives.index('\n}\n', start) + 3].replace(': ObservableObject', '').replace('@Published ', '')
stands = Path(__file__).with_name('check-move-workshop.py').read_text(encoding='utf-8')
stands = stands[stands.index("MAIN = r'''") + 11:]
stands = stands[:stands.index('@main struct Main')].replace('"MADEIRA_MOVE_WORKSHOP") }', '"MADEIRA_MOVE_SAFE") }', 1)

MAIN = r'''
@main struct Main {
    /// Moves the program at `path`; nil when it was refused.
    @MainActor static func move(_ path: String, to root: String = "External/SSD/Games", prepare: () -> Void = {}) async -> LibraryEntry? {
        try? fm.removeItem(at: drive)
        put(path, "exe"); prepare()
        let entry = LibraryEntry(relativePath: path, steamAppID: nil)
        LibraryModel.shared.entries = [entry]
        return try? await GameMover.shared.move(entry, toRoot: root)
    }
    @MainActor static func kept(_ path: String, _ other: String, _ what: String, to root: String = "External/SSD/Games", stores: [String] = []) async {
        BatchMove.storeFolders = stores
        let moved = await move(path, to: root) { put(other, "other") }
        check(moved == nil && text(path) == "exe" && text(other) == "other", what)
        BatchMove.storeFolders = []
    }
    @MainActor static func main() async throws {
        await kept("Program Files (x86)/Steam/steam.exe", "Program Files (x86)/Steam/steamapps/common/Other/other.exe", "an added steam.exe does not take the Steam client and its games along")
        await kept("External/SSD/Steam Files/steam.exe", "External/SSD/Steam Files/steamapps/common/Other/other.exe", "nor from a Steam folder with another name")
        await kept("External/SSD/Games/game.exe", "External/SSD/Games/Other/other.exe", "a program right in a drive's Games folder does not take the other games along", to: "Games")
        await kept("users/player/Downloads/game.exe", "users/player/Downloads/tax.pdf", "nor one in Downloads the downloads")
        await kept("windows/system32/tool.exe", "windows/system32/ntdll.dll", "nor one in Windows' folder Windows")
        await kept("Program Files/Epic Games/Shooter/mod/tool.exe", "Program Files/Epic Games/Shooter/shooter.exe", "a tool inside a store's game leaves that game whole", stores: ["Program Files/Epic Games/Shooter"])

        let day = Date(timeIntervalSince1970: 1_000_000_000)
        func date(_ path: String) -> Date? { (try? fm.attributesOfItem(atPath: drive.appendingPathComponent(path).path))?[.modificationDate] as? Date }
        let moved = await move("Games/Fallout/fallout.exe") {
            for (index, name) in ["Z.esm", "A.esp"].enumerated() {
                put("Games/Fallout/Data/" + name, name)
                try! fm.setAttributes([.modificationDate: day.addingTimeInterval(Double(index) * 3600)], ofItemAtPath: drive.appendingPathComponent("Games/Fallout/Data/" + name).path)
            }
            try! fm.createDirectory(at: drive.appendingPathComponent("Games/Fallout/Saves/Slot"), withIntermediateDirectories: true)
        }
        check(moved?.relativePath == "External/SSD/Games/Fallout/fallout.exe" && text("External/SSD/Games/Fallout/Data/A.esp") == "A.esp" && !fm.fileExists(atPath: drive.path + "/Games/Fallout"), "a game in its own folder moves")
        check(date("External/SSD/Games/Fallout/Data/Z.esm") == day && date("External/SSD/Games/Fallout/Data/A.esp") == day.addingTimeInterval(3600), "its files keep their dates, so add-ons load in the same order")
        check(fm.fileExists(atPath: drive.path + "/External/SSD/Games/Fallout/Saves/Slot"), "its empty folders come along")
        let deep = await move("users/player/AppData/Local/Programs/Indie/indie.exe")
        check(deep != nil, "a game installed for one Windows user still moves")

        LibraryModel.shared.current = UUID()
        check(await move("Games/Fallout/fallout.exe") == nil, "a game that is starting is not moved")
        LibraryModel.shared.current = nil
#if SAFE
        let entry = LibraryEntry(relativePath: "Games/Big/big.exe", steamAppID: nil), beside = LibraryEntry(relativePath: "Games/Big/editor.exe", steamAppID: nil), other = LibraryEntry(relativePath: "Games/Big 2/big2.exe", steamAppID: nil)
        try? fm.removeItem(at: drive); put(entry.relativePath, "exe")
        fm.createFile(atPath: drive.appendingPathComponent("Games/Big/data.pak").path, contents: Data(count: 200 << 20))
        let run = Task { try await GameMover.shared.move(entry, toRoot: "External/SSD/Games") }
        while GameMover.shared.moving == nil { await Task.yield() }
        check(GameMover.shared.isMoving(entry) && GameMover.shared.isMoving(beside) && !GameMover.shared.isMoving(other), "during a move only that folder's programs wait")
        _ = try await run.value
        check(!GameMover.shared.isMoving(entry), "and no longer after it")
        off = true
        check(await move("Program Files (x86)/Steam/steam.exe") != nil, "switched off: as before")
#endif
        try? fm.removeItem(at: drive)
        exit(failures == 0 ? 0 : 1)
    }
}
'''
failed = 0
content = (root / 'app/Madeira/ContentView.swift').read_text(encoding='utf-8')
for name in ('private func launchLibraryEntry(', 'private func startLibraryEntry('):
    at = content.index(name); body = content[at:content.index('\n    }\n', at)]
    ok = 'GameMover.shared.isMoving(entry)' in body
    print(('PASS: ' if ok else 'FAIL: ') + name.split()[-1][:-1] + ' does not start a game that is being moved (text)'); failed += not ok
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / 'move.swift'
    source.write_text(stands.replace('MOVER\n', mover) + MAIN, encoding='utf-8')
    built = subprocess.run([os.environ.get('SWIFTC') or shutil.which('swiftc'), '-swift-version', '5', '-parse-as-library', str(source), '-o', tmp + '/check']
                           + (['-D', 'SAFE'] if 'func isMoving(' in mover else []), capture_output=True, text=True)
    if built.returncode:
        print('FAIL: the move code compiles\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error' in l)); sys.exit(1)
    failed += subprocess.run([tmp + '/check'], env=dict(os.environ, TMPDIR=tmp)).returncode != 0
print('check-move-safe: ' + ('PASS' if not failed else 'FAILED'))
sys.exit(1 if failed else 0)
