#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 camhawk
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host checks for Add a Game > Import a Folder or ZIP (GameImportCore.swift, GameImports.swift).

Swift, compiled here from the app's own files: a folder and a .zip (stored, deflated, ZIP64, one top folder) land byte
for byte; a pause in the middle of a big file goes on after the bytes on disk; a source that changed, a name Windows
can't hold, a damaged or truncated archive, a full volume and a taken folder name stop it with nothing under Games.
The queue (its non-view half, with stand-ins for the app's other classes): one at a time, a game's start pauses it and
its end resumes it, Pause, Resume, Cancel, leaving and returning to the app, and the library entry at the end.
"""
from pathlib import Path
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text()
for name in ('GameImportCore.swift', 'GameImports.swift'):
    require(f'/* {name} in Sources */,' in project, f'{name}: in the Xcode project sources')
ids = re.findall(r'^\t\t(\w+) /\*[^\n]*\*/ = \{isa = PBX(?:BuildFile|FileReference)', project, re.M)
require(len(ids) == len(set(ids)), 'no Xcode project id is used twice')
require(re.search(r'if GameImports\.on, folder\.standardizedFileURL == LibraryModel\.drive\.standardizedFileURL \{ GameImportRow',
                  (app / 'Library.swift').read_text()) is not None, 'the row is behind the off switch')
require('GameImportKit' in (app / 'legal/PLAYPORT.txt').read_text(),
        "Playport's notice covers the import")

STUBS = r'''
import Foundation
@propertyWrapper struct Published<T> { var wrappedValue: T }
protocol ObservableObject: AnyObject {}
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { fallback } }
func L(_ s: String) -> String { s }
struct LibraryError: LocalizedError { let text: String; static func message(_ t: String) -> LibraryError { .init(text: t) }; var errorDescription: String? { text } }
struct LibraryEntry { var id = UUID(); var title: String; var relativePath: String }
final class LibraryModel {
    nonisolated(unsafe) static let shared = LibraryModel()
    nonisolated(unsafe) static var documents = URL(fileURLWithPath: "/nowhere")
    static var drive: URL { documents.appendingPathComponent("wine/drive_c", isDirectory: true) }
    var entries: [LibraryEntry] = []
    func save(_ e: LibraryEntry) { entries.append(e) }
    static func relativeToDrive(_ u: URL) -> String? { u.path.hasPrefix(drive.path + "/") ? String(u.path.dropFirst(drive.path.count + 1)) : nil }
    static func inspect(_ u: URL) throws -> LibraryEntry { LibraryEntry(title: u.lastPathComponent, relativePath: relativeToDrive(u) ?? "") }
}
final class ExternalDrives {
    nonisolated(unsafe) static let shared = ExternalDrives()
    var roots: [(name: String, path: String)] = []
    static func nativeURL(_ r: String, write: Bool = false) throws -> URL { LibraryModel.drive.appendingPathComponent(r) }
}
@MainActor final class ItchLibrary {
    static let shared = ItchLibrary(); var sessionRunning = false
    /// A slow drive, so that a game can start in the middle.
    nonisolated(unsafe) static var slow = false
    nonisolated static func freeSpace(at: URL) -> Int64? { if slow { Thread.sleep(forTimeInterval: 2.5) }; return nil }
}
final class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ m: String) { print("   " + m) } }
@MainActor final class BackgroundRun {
    struct Token {}
    static let shared = BackgroundRun(); var end: (() -> Void)?
    func beginTask(_ n: String, expiration: @escaping () -> Void) -> Token { end = expiration; return Token() }
    func endTask(_ t: Token) { end = nil }
}
enum UIApplication {
    static let didEnterBackgroundNotification = Notification.Name("bg"), didBecomeActiveNotification = Notification.Name("fg")
}
extension URL {
    func startAccessingSecurityScopedResource() -> Bool { true }
    func stopAccessingSecurityScopedResource() {}
    func bookmarkData() throws -> Data { Data(path.utf8) }
    init(resolvingBookmarkData d: Data, bookmarkDataIsStale: inout Bool) throws { self = URL(fileURLWithPath: String(decoding: d, as: UTF8.self)) }
}
enum ItchKeep { static func replace(_ d: URL, with s: URL, keepOld: Bool) throws {} }
'''

MAIN = r'''
import Foundation
let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true), fm = FileManager.default
@MainActor func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
func same(_ a: URL, _ b: URL) -> Bool {
    func all(_ r: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        for case let p as String in fm.enumerator(atPath: r.path)! {
            var dir: ObjCBool = false
            fm.fileExists(atPath: r.appendingPathComponent(p).path, isDirectory: &dir)
            out[p] = dir.boolValue ? Data() : fm.contents(atPath: r.appendingPathComponent(p).path)!
        }
        return out
    }
    return all(a) == all(b)
}
func importer(_ source: String, _ folder: String) -> GameImporter {
    let games = work.appendingPathComponent("core")
    try? fm.createDirectory(at: games, withIntermediateDirectories: true)
    let url = work.appendingPathComponent(source)
    var dir: ObjCBool = false; fm.fileExists(atPath: url.path, isDirectory: &dir)
    return GameImporter(source: URL(fileURLWithPath: url.path, isDirectory: dir.boolValue), stage: games.appendingPathComponent(".madeira-import/" + folder), games: games, folder: folder)
}
@main struct Main {
    @MainActor static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let game = work.appendingPathComponent("Game"), core = work.appendingPathComponent("core")
        // Folder and archives, byte for byte.
        for (i, s) in ["Game", "deflated.zip", "stored.zip", "zip64.zip", "topfolder.zip"].enumerated() {
            var last: (UInt64, UInt64) = (0, 0), back = false
            let final = try importer(s, "ok\(i)").run { if $0 < last.0 { back = true }; last = ($0, $1) }
            check(same(final, game) && last.0 == last.1 && last.0 > 0 && !back, "\(s): the whole game, and progress goes up to its size")
            check(!fm.fileExists(atPath: core.appendingPathComponent(".madeira-import/ok\(i)").path), "\(s): nothing left behind")
        }
        // What must stop, with nothing under Games.
        for (i, (s, want)) in [("badcrc.zip", "damaged"), ("cut.zip", "Zip"), ("Empty", "empty"), ("BadName", "name"), ("aux.zip", "name"),
                               ("escape.zip", "unsafeName"), ("case.zip", "unsafeName"), ("locked.zip", "unsupported")].enumerated() {
            var got = "finished"
            do { _ = try importer(s, "bad\(i)").run() } catch { got = String(describing: error) }
            check(got.contains(want) && !fm.fileExists(atPath: core.appendingPathComponent("bad\(i)").path), "\(s) stops: \(got)")
        }
        var small = importer("Game", "full"); small.freeSpace = { _ in 1 << 20 }
        do { _ = try small.run(); check(false, "a full volume stops it") } catch { check("\(error)".hasPrefix("space"), "a full volume stops it before copying") }
        do { _ = try importer("Game", "ok0").run(); check(false, "taken") } catch { check("\(error)".hasPrefix("exists"), "a taken folder is not touched") }
        check(GameImporter.freeName("Game", taken: ["game", "Game 2"]) == "Game 3" && GameImporter.freeName("con", taken: []) == "Game"
              && GameImporter.freeName(" Foo. ", taken: []) == "Foo", "folder names")
        // Paused inside the big file, then resumed; both kinds.
        for s in ["Game", "deflated.zip"] {
            let it = importer(s, "pause-" + s)
            let stopped = Task.detached { () -> UInt64 in
                var at: UInt64 = 0
                do { _ = try it.run { done, total in at = done; if done > total / 2 { withUnsafeCurrentTask { $0?.cancel() } } }; return 0 }
                catch is CancellationError { return at }
            }
            let at = try await stopped.value
            check(at > 0 && !fm.fileExists(atPath: core.appendingPathComponent("pause-" + s).path), "\(s): paused, not under Games yet")
            var first: UInt64?
            let final = try it.run { done, _ in if first == nil { first = done } }
            check(same(final, game), "\(s): resumed, the whole game")
            check(first! > 0, "\(s): the files before the pause were kept (\(first!) bytes)")
        }
        do {
            let it = importer("Big", "one-big")
            let stop = Task.detached { do { _ = try it.run { d, t in if d > t / 2 { withUnsafeCurrentTask { $0?.cancel() } } } } catch {} }
            await stop.value
            var second: [UInt64] = []
            let final = try it.run { d, _ in second.append(d) }
            check(second[1] > second.last! / 2 && same(final, work.appendingPathComponent("Big")), "one big file: goes on after the bytes on disk")
        }
        do {
            let it = importer("Changing", "changing")
            let stop = Task.detached { do { _ = try it.run { d, t in if d > t / 2 { withUnsafeCurrentTask { $0?.cancel() } } } } catch {} }
            await stop.value
            try Data("other".utf8).write(to: work.appendingPathComponent("Changing/a.txt"))
            do { _ = try it.run(); check(false, "changed source") } catch { check("\(error)" == "changed", "a source that changed is not mixed with the old copy") }
        }

        // The queue.
        LibraryModel.documents = work.appendingPathComponent("docs")
        try fm.createDirectory(at: LibraryModel.drive, withIntermediateDirectories: true)
        let q = GameImports.shared, itch = ItchLibrary.shared
        func state(_ i: Int) -> GameImports.State { q.jobs[i].state }
        func until(_ s: Double = 20, _ ok: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(s)
            while !ok() { if Date() > end { return false }; try? await Task.sleep(nanoseconds: 2_000_000) }
            return true
        }
        let games = LibraryModel.drive.appendingPathComponent("Games")
        q.add(game, games: "Games"); q.add(game, games: "Games")
        check(q.jobs.map(\.folder) == ["Game", "Game 2"] && state(0) == .importing && state(1) == .waiting, "two imports: one runs, one waits, two names")
        let both = await until { state(0) == .done && state(1) == .done }
        check(both && same(games.appendingPathComponent("Game"), game) && same(games.appendingPathComponent("Game 2"), game), "both arrive")
        check(LibraryModel.shared.entries.map(\.relativePath) == ["Games/Game/Game.exe", "Games/Game 2/Game.exe"] && LibraryModel.shared.entries[0].title == "Game",
              "each is in the library with its program, not its uninstaller")
        check(!fm.fileExists(atPath: games.appendingPathComponent(".madeira-import").path), "no staging folder left")
        // A game starts while one runs.
        ItchLibrary.slow = true
        q.add(work.appendingPathComponent("Big"), games: "Games")
        itch.sessionRunning = true
        let held = await until { state(2) == .waitingForGame || state(2) == .done }
        check(held && state(2) == .waitingForGame, "a game that starts pauses it")
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        check(state(2) == .waitingForGame, "and it stays paused while the game runs")
        itch.sessionRunning = false; ItchLibrary.slow = false
        let after = await until { state(2) == .done }
        check(after && same(games.appendingPathComponent("Big"), work.appendingPathComponent("Big")), "it goes on when the game ends")
        check(q.jobs[2].entry == nil, "no program found: none is made up")
        // Pause, Resume at once; Cancel; the background.
        q.add(work.appendingPathComponent("Big"), games: "Games"); let p = q.jobs[3].id
        q.pause(p); check(state(3) == .paused, "Pause")
        let again = await until { q.resume(p); return state(3) != .paused }
        let done = await until { state(3) == .done }
        check(again && done, "Resume")
        q.add(work.appendingPathComponent("Big"), games: "Games"); let c = q.jobs[4].id
        q.remove(c)
        let gone = await until { !fm.fileExists(atPath: games.appendingPathComponent(".madeira-import/" + c.uuidString).path) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(gone && q.jobs.count == 4 && !fm.fileExists(atPath: games.appendingPathComponent("Big 3").path), "Cancel: off the list, its files gone")
        q.add(work.appendingPathComponent("Big"), games: "Games")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        BackgroundRun.shared.end?()
        check(state(4) == .paused, "background time over: paused")
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let back = await until { state(4) == .done }
        check(back, "back in Madeira: goes on by itself")
        // Refusals and a game that is already in place.
        q.add(work, games: "Games"); check(q.error != nil && q.jobs.count == 5, "a folder that holds Madeira's own drive is refused"); q.error = nil
        let own = LibraryModel.drive.appendingPathComponent("Mine")
        try fm.copyItem(at: game, to: own)
        q.add(URL(fileURLWithPath: own.path, isDirectory: true), games: "Games")
        check(state(5) == .done && LibraryModel.shared.entries.last!.relativePath == "Mine/Game.exe", "a game already in drive_c is added, not copied")
        q.add(work.appendingPathComponent("badcrc.zip"), games: "Games")
        let bad = await until { state(6) == .paused }
        check(bad && q.jobs[6].error != nil, "a damaged archive says so on its row")
        let saved = try JSONDecoder().decode([GameImports.Job].self, from: Data(contentsOf: LibraryModel.documents.appendingPathComponent("madeira-imports.json")))
        check(saved.map(\.id) == q.jobs.map(\.id), "the list is saved")
    }
}
'''


def make(work):
    rnd = random.Random(1)
    game = work / 'Game'
    (game / 'data/empty').mkdir(parents=True)
    (game / 'Game.exe').write_bytes(b'MZ' + rnd.randbytes(200_000))
    (game / 'unins000.exe').write_bytes(b'MZ')
    (game / 'data/zero.bin').write_bytes(b'')
    (game / 'data/big.pak').write_bytes((rnd.randbytes(1 << 20) + b'abcd' * (1 << 18)) * 6)
    (game / 'zz caf\u00e9.txt').write_text('x' * 5000)
    (work / 'Empty').mkdir()
    (work / 'BadName').mkdir(); (work / 'BadName/a?.txt').write_text('x')
    (work / 'Big').mkdir(); (work / 'Big/only.pak').write_bytes(rnd.randbytes(48 << 20))
    (work / 'Changing').mkdir(); (work / 'Changing/a.txt').write_text('one'); (work / 'Changing/b.pak').write_bytes(rnd.randbytes(8 << 20))

    def pack(name, method, prefix='', force64=False):
        with zipfile.ZipFile(work / name, 'w', method) as z:
            for p in sorted(game.rglob('*')):
                rel = prefix + p.relative_to(game).as_posix()
                if p.is_dir():
                    z.writestr(rel + '/', '')
                elif force64:
                    with z.open(zipfile.ZipInfo(rel), 'w', force_zip64=True) as f:
                        f.write(p.read_bytes())
                else:
                    z.write(p, rel)
            if prefix:
                z.writestr('__MACOSX/' + prefix + '._Game.exe', 'junk')
                z.writestr(prefix + '.DS_Store', 'junk')
    pack('deflated.zip', zipfile.ZIP_DEFLATED)
    pack('stored.zip', zipfile.ZIP_STORED)
    pack('zip64.zip', zipfile.ZIP_DEFLATED, force64=True)
    pack('topfolder.zip', zipfile.ZIP_DEFLATED, prefix='My Game/')
    data = bytearray((work / 'stored.zip').read_bytes())
    data[data.find(b'abcdabcd') + 100] ^= 1
    (work / 'badcrc.zip').write_bytes(data)
    (work / 'cut.zip').write_bytes((work / 'stored.zip').read_bytes()[:3 << 20])
    for name, entries in (('aux.zip', ['g/ok.exe', 'g/aux.txt']), ('escape.zip', ['../x.exe']), ('case.zip', ['A.txt', 'a.txt'])):
        with zipfile.ZipFile(work / name, 'w') as z:
            for e in entries:
                z.writestr(e, 'x')
    data = bytearray((work / 'aux.zip').read_bytes())
    at = data.find(b'PK\x01\x02')
    data[at + 8] |= 1
    (work / 'locked.zip').write_bytes(data)


if not Path(SWIFTC).exists():
    print('SKIP: swiftc not found')
else:
    with tempfile.TemporaryDirectory(prefix='game-import-') as t:
        tmp = Path(t)
        (tmp / 'zlib').mkdir()
        (tmp / 'zlib/module.modulemap').write_text('module zlib [system] {\n  header "shim.h"\n  link "z"\n  export *\n}\n')
        (tmp / 'zlib/shim.h').write_text('#include <zlib.h>\n')
        archive = (app / 'SwiftItch/ItchArchive.swift').read_text()
        program = (app / 'ItchLibrary.swift').read_text()
        queue = (app / 'GameImports.swift').read_text().split("/// Add a Game's row for it.")[0]
        queue = queue.replace('import SwiftUI\nimport UniformTypeIdentifiers', 'import Foundation\nimport Glibc' if sys.platform != 'darwin' else 'import Foundation')
        # Linux's Foundation waits for the main queue on the main thread here; Apple's runs the block at once.
        queue = queue.replace('queue: .main)', 'queue: nil)')
        start = program.index('enum ItchProgram {')
        (tmp / 'ItchArchive.swift').write_text(archive.split('// MARK: .7z')[0])
        (tmp / 'ItchProgram.swift').write_text('import Foundation\n' + program[start:program.index('\n}\n', start) + 3])
        (tmp / 'GameImports.swift').write_text(queue)
        (tmp / 'Stubs.swift').write_text(STUBS)
        (tmp / 'Main.swift').write_text(MAIN)
        files = [str(tmp / f) for f in ('ItchArchive.swift', 'ItchProgram.swift', 'GameImports.swift', 'Stubs.swift', 'Main.swift')]
        extra = [] if sys.platform == 'darwin' else ['-I', str(tmp / 'zlib')]
        built = subprocess.run([SWIFTC, '-swift-version', '5', '-O', '-parse-as-library', *extra, str(app / 'GameImportCore.swift'), *files,
                                '-o', str(tmp / 'check')], capture_output=True, text=True)
        require(built.returncode == 0, 'compiles')
        if built.returncode:
            print(built.stderr[-6000:])
        else:
            (tmp / 'w').mkdir()
            make(tmp / 'w')
            ran = subprocess.run([str(tmp / 'check'), str(tmp / 'w')], capture_output=True, text=True, timeout=300)
            print(ran.stdout, end='')
            require(ran.returncode == 0 and 'the list is saved' in ran.stdout, 'ran to the end' + ('' if ran.returncode == 0 else ': ' + ran.stderr[-1500:]))
            failures += ran.stdout.count('FAIL: ')
print('check-game-import: ' + ('passed' if not failures else f'{failures} failed'))
sys.exit(1 if failures else 0)
