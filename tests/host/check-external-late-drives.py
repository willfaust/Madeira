#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""external-late-drives: a drive plugged in after Madeira opened works without a restart. Source checks on every host; on
Linux with a Swift compiler the real ExternalDrives class is compiled against small stand-ins for the iOS parts and run
through: drive missing at start then plugged in, Play, unplug and plug in again, a refused folder picked again, switch off."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda p: p.read_text(encoding='utf-8')
ed, cv, so = read(app / 'ExternalDrives.swift'), read(app / 'ContentView.swift'), read(app / 'SteamOwnedLibrary.swift')
cat = read(root / 'build/tools/gen-config-catalog.py')
fails = 0
def check(ok, what):
    global fails
    print(('PASS: ' if ok else 'FAIL: ') + what); fails += not ok

check('static var lateDrives: Bool { launchAsync && MadeiraConfig.flag("MADEIRA_EXTERNAL_LATE_DRIVES") }' in ed, 'switch, on unless 0')
check('"env.MADEIRA_EXTERNAL_LATE_DRIVES"' in cat, 'catalog entry')
late = ed[ed.index('private func openLate('):ed.index('private func openOneLate(')]
check('wine_process_is_running() == 0, wineserver_is_running() == 0' in late, 'never opens a drive under a running game')
check('forceStat: true' in ed[ed.index('private func openOneLate('):], 'late opens use stat, not the URL calls that can freeze the app')
play = cv[cv.index('private func launchLibraryEntry('):]
check(play.index('ExternalDrives.openNow(') < play.index('MadeiraDock.games(') < play.index('startLibraryEntry(entry)'),
      'Play opens the drive before any other check')
run = so[so.index('private func run(_ appID: Int) async'):]
check(run.index('ExternalDrives.openNow(') < run.index('throw SteamDriveMissing'), 'a Steam download opens the drive before it gives up')

STUBS = r'''
import Foundation
import Glibc
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
let base = URL(fileURLWithPath: CommandLine.arguments[1])
let disk = base.appendingPathComponent("disk")
nonisolated(unsafe) var wineRunning: Int32 = 0
nonisolated(unsafe) var refused = false
nonisolated(unsafe) var resolves = 0
nonisolated(unsafe) var delay: useconds_t = 0
func wine_process_is_running() -> Int32 { wineRunning }
func wineserver_is_running() -> Int32 { 0 }
func L(_ s: String) -> String { s }
enum Level { case info, error }
final class LogStore: @unchecked Sendable {
    static let shared = LogStore(); let l = NSLock(); var lines: [String] = []
    func log(_ s: String, level: Level = .info) { l.lock(); lines.append(s); l.unlock() }
    func count(_ s: String) -> Int { l.lock(); defer { l.unlock() }; return lines.filter { $0.contains(s) }.count }
}
enum MadeiraConfig { nonisolated(unsafe) static var off: Set<String> = []
    static func flag(_ n: String, fallback: Bool = true) -> Bool { off.contains(n) ? false : true } }
struct LibraryEntry { var relativePath = "", steamAppID: Int?, id = UUID() }
@MainActor final class LibraryModel { static let shared = LibraryModel(); nonisolated static var documents: URL { base.appendingPathComponent("Documents") }
    var entries: [LibraryEntry] = []; func removeSteam(appID: Int) {}; func remove(_ id: UUID) {} }
enum LibraryError: Error, LocalizedError { case message(String); var errorDescription: String? { if case .message(let m) = self { return m }; return nil } }
enum MadeiraDock { static var prefix: URL { base.appendingPathComponent("Documents/wine") }; static var drive: URL { prefix.appendingPathComponent("drive_c") } }
enum SteamRuntimeFiles { static let relativeRoot = "Program Files (x86)/Steam" }
enum SteamInstallPaths { static let libraryRelative = "Program Files (x86)/Steam/steamapps" }
enum CompatReport { static let device = "iPhone" }
@MainActor final class SteamOwnedLibrary { static let shared = SteamOwnedLibrary(); func externalStorageReconnected() {}; func moveBlocker(_ s: String) -> String? { nil } }
@MainActor final class SteamGamesModel { static let shared = SteamGamesModel(); var refreshes = 0; func refresh() { refreshes += 1 } }
@MainActor final class GameMover { static let shared = GameMover(); var moving: UUID? }
@MainActor final class UIApplication { static let shared = UIApplication(); enum State { case active, background }; var applicationState = State.active
    nonisolated static let didBecomeActiveNotification = Notification.Name("active") }
extension URLResourceValues { var volumeIsReadOnly: Bool? { false }; var isUbiquitousItem: Bool? { false }; var volumeIsLocal: Bool? { true } }
extension URLResourceKey { static let isUbiquitousItemKey = URLResourceKey.isDirectoryKey, volumeIsLocalKey = URLResourceKey.isDirectoryKey, volumeIsReadOnlyKey = URLResourceKey.isDirectoryKey }
// The bookmark holds "<generation>|<path>". An unplugged disk fails as iOS does; `refused` fails bookmarks of generation 0.
nonisolated(unsafe) var generation = 0
extension URL {
    func bookmarkData() throws -> Data { Data("\(generation)|\(path)".utf8) }
    init(resolvingBookmarkData data: Data, bookmarkDataIsStale: inout Bool) throws {
        resolves += 1; if delay > 0 { usleep(delay) }
        let part = String(decoding: data, as: UTF8.self).split(separator: "|", maxSplits: 1).map(String.init)
        if refused, part[0] == "0" { throw NSError(domain: NSCocoaErrorDomain, code: 257) }
        guard FileManager.default.fileExists(atPath: part[1]) else { throw NSError(domain: "NSFileProviderErrorDomain", code: -2001) }
        self = URL(fileURLWithPath: part[1], isDirectory: true)
    }
    func startAccessingSecurityScopedResource() -> Bool { true }
    func stopAccessingSecurityScopedResource() {}
}
'''
MAIN = r'''
import Foundation
@main struct Main {
    static func main() { setvbuf(stdout, nil, _IOLBF, 0); Task { @MainActor in await go(); exit(0) }; RunLoop.main.run() }
    @MainActor static func go() async {
        let fm = FileManager.default, d = ExternalDrives.shared, away = base.appendingPathComponent("away")
        func say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s) }
        func open(_ n: String) -> Bool { d.folders.first { $0.name == n }.map { d.mounted[$0.id] != nil } ?? false }
        func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func until(_ s: Double, _ ok: () -> Bool) async -> Bool { let end = Date() + s; while Date() < end { if ok() { return true }; await nap(0.05) }; return ok() }
        func off(_ f: @escaping @Sendable () -> Void) async { await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in Thread { f(); c.resume() }.start() } }
        let game = "External/disk/Games/a.exe"
        await off { try! ExternalDrives.shared.add(disk) }
        say(open("disk"), "folder added")
        // the drive is missing at app start
        try! fm.moveItem(at: disk, to: away)
        ExternalDrives.mountAllAtLaunch()
        say(await until(4) { !open("disk") }, "drive missing at start: not open")
        let missing = await ExternalDrives.openNow(game, why: "Play")
        say(missing == "disk isn't connected. Connect it, then try again.", "Play without the drive says so: \(missing ?? "nil")")
        await nap(11)
        say(LogStore.shared.count("disk unavailable") <= 2, "trying again adds no log lines (\(LogStore.shared.count("disk unavailable")))")
        let games = SteamGamesModel.shared.refreshes
        try! fm.moveItem(at: away, to: disk)
        let start = Date()
        say(await until(9) { open("disk") }, String(format: "plugged in while Madeira is open: opened by itself after %.1f s", Date().timeIntervalSince(start)))
        say(LogStore.shared.count("opened late (plugged in)") == 1, "log line")
        say(fm.fileExists(atPath: MadeiraDock.drive.appendingPathComponent(game).path), "the game's file is reachable under drive_c")
        say(await until(2) { SteamGamesModel.shared.refreshes > games }, "the Steam list looks again")
        say((try? ExternalDrives.nativeURL(game)) != nil, "path check passes")
        let n = resolves; await nap(6); say(resolves == n, "an open drive is not opened again and again")
        // unplugged and plugged in again while open, then Play at once
        try! fm.moveItem(at: disk, to: away)
        say(await ExternalDrives.openNow(game, why: "Play") != nil, "unplugged later: Play says so")
        say(!open("disk"), "shown as not connected")
        try! fm.moveItem(at: away, to: disk)
        say(await ExternalDrives.openNow(game, why: "Play") == nil && open("disk"), "plugged in again: Play opens it")
        // running game: nothing is touched
        try! fm.moveItem(at: disk, to: away); _ = await ExternalDrives.openNow(game, why: "Play")
        wineRunning = 1; try! fm.moveItem(at: away, to: disk); await nap(7)
        say(!open("disk"), "not opened while a game runs"); wineRunning = 0
        // iOS refuses the saved access; the same folder is picked again
        refused = true
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil); await nap(1)
        let no = await ExternalDrives.openNow(game, why: "Play")
        say(no?.hasPrefix("iOS did not let Madeira open disk") == true, "refused folder: Play says what to do")
        let before = d.folders[0]; generation = 1
        await off { try! ExternalDrives.shared.add(disk) }
        say(d.folders.count == 1 && d.folders[0].id == before.id && d.folders[0].letter == before.letter, "picked again: same folder entry and letter, no \"disk 2\"")
        say(open("disk") && d.lastPicked == before.id && d.folders[0].bookmark != before.bookmark, "open, with the new access saved")
        say(await ExternalDrives.openNow(game, why: "Play") == nil, "Play goes on")
        refused = false
        // a drive that never answers
        try! fm.moveItem(at: disk, to: away); _ = await ExternalDrives.openNow(game, why: "Play")
        try! fm.moveItem(at: away, to: disk); delay = 14_000_000
        let t = Date(), stuck = await ExternalDrives.openNow(game, why: "Play")
        say(stuck?.contains("did not answer in time") == true && Date().timeIntervalSince(t) < 11, "stuck drive: Play gives up after 10 s")
        say(await until(6) { open("disk") }, "and the late answer still opens it"); delay = 0
        // switch off
        MadeiraConfig.off = ["MADEIRA_EXTERNAL_LATE_DRIVES"]
        try! fm.moveItem(at: disk, to: away); ExternalDrives.mountAllAtLaunch(); await nap(1)
        try! fm.moveItem(at: away, to: disk); await nap(7)
        say(!open("disk"), "switch off: stays closed, as before")
        say(await ExternalDrives.openNow(game, why: "Play") == nil && !open("disk"), "switch off: Play goes straight on")
    }
}
'''
swiftc = shutil.which('swiftc')
if not swiftc or not sys.platform.startswith('linux'):
    print('SKIP: run through on Linux with a Swift compiler')
else:
    with tempfile.TemporaryDirectory(prefix='madeira-eld-') as tmp:
        tmp = Path(tmp)
        cls = ed[ed.index('struct ExternalFolder: Codable'):ed.index("/// Games already on an external folder: the programs")]
        (tmp / 'Drives.swift').write_text('import Foundation\nimport Glibc\n' + cls, encoding='utf-8')
        (tmp / 'Storage.swift').write_text(read(app / 'ExternalStorage.swift'), encoding='utf-8')
        kv = next(p for p in sorted(app.glob('*.swift')) if 'struct SteamKeyValues' in read(p))
        (tmp / 'KV.swift').write_text(read(kv), encoding='utf-8')
        (tmp / 'Stubs.swift').write_text(STUBS, encoding='utf-8'); (tmp / 'Main.swift').write_text(MAIN, encoding='utf-8')
        work = tmp / 'work'; (work / 'disk/Games').mkdir(parents=True); (work / 'disk/Games/a.exe').write_text('MZ')
        (work / 'Documents/wine/drive_c').mkdir(parents=True)
        r = subprocess.run([swiftc, '-swift-version', '5', '-parse-as-library', '-o', str(tmp / 'run')] + [str(tmp / f) for f in
                           ('Drives.swift', 'Storage.swift', 'KV.swift', 'Stubs.swift', 'Main.swift')], capture_output=True, text=True)
        check(r.returncode == 0, 'the drive code compiles')
        if '-v' in sys.argv or r.returncode: print(r.stderr[-6000:])
        if r.returncode == 0:
            out = subprocess.run(['timeout', '110', str(tmp / 'run'), str(work)], capture_output=True, text=True)
            print(out.stdout, end=''); fails += out.stdout.count('FAIL: ')
            check(out.returncode == 0 and out.stdout.count('PASS: ') >= 20, 'run through ended' + ('' if out.returncode == 0 else ': ' + out.stderr[-800:]))
print('external-late-drives: ' + ('PASS' if not fails else f'FAIL ({fails})'))
sys.exit(1 if fails else 0)
