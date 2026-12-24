#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""move-workshop: Move to takes a Steam game's Workshop items along. GameMover's move, copy and check are cut out of
ExternalDrives.swift and run on temporary folders, with the app around them as stand-ins. No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
drives = (root / 'app/Madeira/ExternalDrives.swift').read_text(encoding='utf-8')
start = drives.index('@MainActor final class GameMover: ObservableObject {')
mover = drives[start:drives.index('\n}\n', start) + 3].replace(': ObservableObject', '').replace('@Published ', '')

MAIN = r'''
import Foundation
var failures = 0, off = false
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
let fm = FileManager.default
let drive = fm.temporaryDirectory.appendingPathComponent("madeira-move-" + UUID().uuidString)
enum MadeiraConfig { static func flag(_ name: String) -> Bool { !(off && name == "MADEIRA_MOVE_WORKSHOP") } }
func L(_ text: String) -> String { text }
func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T { try body() }
func wine_process_is_running() -> Int32 { 0 }
extension URL { var fileSystemType: String? { nil }; var freeSpace: Int64? { nil } }
enum ExternalStorageError: Error { case invalidRecord }
struct LibraryEntry { var id = UUID(); var title = "Game"; var relativePath: String; var steamAppID: Int?; var windowsPath: String { relativePath } }
struct DockGame { let id: Int, name: String, library: String, installDir: String }
final class LogStore { static let shared = LogStore(); func log(_ text: String) {} }
@MainActor final class ExternalDrives {
    static let shared = ExternalDrives(), thisDevice = "This device"
    static func nativeURL(_ path: String, write: Bool = false) throws -> URL { drive.appendingPathComponent(path) }
    static func driveName(library: String) -> String? { library.hasPrefix("External/") ? "SSD" : nil }
    static func isConnected(_ name: String) -> Bool { true }
    func refreshSteam() {}
}
@MainActor final class MoveBackground { static let shared = MoveBackground(); func started(_ t: String) {}; func ended() {}; func progress(_ f: Double) {} }
enum LibraryPrefs { static func copyAll(from: String, to: String) {} }
@MainActor final class LibraryModel { static let shared = LibraryModel(); var entries: [LibraryEntry] = [], current: UUID?, movedPaths: [UUID: (from: String, to: String)] = [:]; func save(_ e: LibraryEntry) {} }
@MainActor final class SteamGamesModel { static let shared = SteamGamesModel(); var games: [DockGame] = []; func refresh() {} }
@MainActor final class SteamOwnedLibrary {
    static let shared = SteamOwnedLibrary(); var downloads: [Int: Int] = [:]
    func moveBlocker(_ w: String, scoped: Bool, appID: Int?) -> String? { nil }
    func installMoved(_ id: Int, to: String) {}
}
@MainActor enum BatchMove { static var storeFolders: [String] = [] }
enum SteamInstallPaths { static func isManaged(library: String) -> Bool { true } }
@MainActor final class SteamWorkshopModel { static let shared = SteamWorkshopModel(); static var movesAlong: Bool { MadeiraConfig.flag("MADEIRA_MOVE_WORKSHOP") }; var downloading = false }
MOVER
let here = "Program Files (x86)/Steam/steamapps", there = "External/SSD/SteamLibrary/steamapps"
func put(_ path: String, _ text: String) {
    let url = drive.appendingPathComponent(path)
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); try! Data(text.utf8).write(to: url)
}
func text(_ path: String) -> String? { try? String(contentsOf: drive.appendingPathComponent(path), encoding: .utf8) }
@main struct Main {
    @MainActor static func move(workshop: Bool = true, prepare: () -> Void = {}) async throws {
        try? fm.removeItem(at: drive)
        put(here + "/common/Game/game.exe", "exe"); put(here + "/appmanifest_550.acf", "record")
        put(here + "/workshop/content/999/1/other.vpk", "other")
        if workshop { put(here + "/workshop/content/550/123/a/map.vpk", "map"); put(here + "/workshop/appworkshop_550.acf", "list") }
        prepare()
        SteamGamesModel.shared.games = [DockGame(id: 550, name: "Game", library: here, installDir: "Game")]
        _ = try await GameMover.shared.move(LibraryEntry(relativePath: here + "/common/Game/game.exe", steamAppID: 550), toSteamLibrary: there)
    }
    @MainActor static func main() async throws {
        try await move()
        check(text(there + "/common/Game/game.exe") == "exe" && text(there + "/appmanifest_550.acf") == "record", "the game moves")
        check(text(there + "/workshop/content/550/123/a/map.vpk") == "map" && text(there + "/workshop/appworkshop_550.acf") == "list", "its Workshop items are beside it")
        check(text(here + "/workshop/content/550/123/a/map.vpk") == nil && text(here + "/workshop/appworkshop_550.acf") == nil, "and no longer take space in the old library")
        check(text(here + "/workshop/content/999/1/other.vpk") == "other", "another game's items stay")
        try await move(workshop: false)
        check(text(there + "/common/Game/game.exe") == "exe" && !fm.fileExists(atPath: drive.path + "/" + there + "/workshop"), "a game without Workshop items moves as before")
        try await move { put(there + "/workshop/appworkshop_550.acf", "newer") }
        check(text(there + "/common/Game/game.exe") == "exe" && text(there + "/workshop/appworkshop_550.acf") == "newer" && text(here + "/workshop/appworkshop_550.acf") == "list",
              "items already in the new library are not touched")
        try await move { try! fm.removeItem(at: drive.appendingPathComponent(here + "/workshop/content/550/123")) }
        check(text(there + "/common/Game/game.exe") == "exe" && text(there + "/workshop/appworkshop_550.acf") == "list", "an empty items folder does not stop the move")
        off = true
        try await move()
        check(text(there + "/common/Game/game.exe") == "exe" && text(here + "/workshop/content/550/123/a/map.vpk") == "map", "switched off: as before")
        try? fm.removeItem(at: drive)
        exit(failures == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / 'move.swift'
    source.write_text(MAIN.replace('MOVER\n', mover), encoding='utf-8')
    built = subprocess.run([os.environ.get('SWIFTC') or shutil.which('swiftc'), '-swift-version', '5', '-parse-as-library', str(source), '-o', tmp + '/check'],
                           capture_output=True, text=True)
    if built.returncode:
        print('FAIL: the move code compiles\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error' in l)); sys.exit(1)
    code = subprocess.run([tmp + '/check'], env=dict(os.environ, TMPDIR=tmp)).returncode
print('check-move-workshop: ' + ('PASS' if code == 0 else 'FAILED'))
sys.exit(1 if code else 0)
