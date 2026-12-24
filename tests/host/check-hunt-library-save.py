#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""A finished store download changes only what it changed (app/Madeira/Library.swift).

LibraryModel.save and the six upsert functions (GOG, itch.io, Game Jolt, EA, Amazon, Epic) are cut out of the source
and run with a small entry type. While the cover is "downloaded" the test does what a player can do in that time.

A3  a setting changed while the cover was fetched was saved away by the copy taken before it.
A4  a game uninstalled (its entry removed) in that time came back as an entry without files.
A5  the new install size and graphics API were replaced by the old ones when the game had been scanned before.
off env.MADEIRA_HUNT_LIBRARY_SAVE = 0 behaves as before.
"""
from pathlib import Path
import subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/Library.swift').read_text(encoding='utf-8')


def block(header, optional=False):
    if optional and header not in source:
        return ''
    start = source.index(header)
    brace = source.index('{\n', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end] + '\n'


model = ''.join(block(h) for h in ['    func save(_ entry: LibraryEntry'])
model += block('    func saveDownloaded(', True).replace('    func', '    @MainActor func', 1)
model += block('    func placeStoreCover(', True).replace('    func', '    @MainActor func', 1)
for name in ['GOG', 'Itch', 'GameJolt', 'EA', 'Amazon', 'Epic']:
    model += block(f'    func upsert{name}(').replace('    func', '    @MainActor func', 1)

swift = '''import Foundation
enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool {
    ProcessInfo.processInfo.environment[name].map { $0 != "0" } ?? fallback } }
struct LogStore { static let shared = LogStore(); func log(_ text: String) {} }
enum GameRecommendations { @discardableResult static func prepare(_ entry: inout LibraryEntry, new: Bool = false) -> Bool { false } }
enum LibraryPrefs { static func follow(from: String, to: String) {} }
struct LibraryEntry {
    var id = UUID()
    var title: String, relativePath: String, bits: Int
    var arguments = "", resolution = "1280x720"
    var workingDirectory: String?, launchMode: String?, startServices: Bool?, coverFile: String?, graphicsAPI: String?
    var folderBytes: Int64?, metadataChecked: Date?, metadataRevision: Int?, steamMetadataInstall: String?, lastPlayed: Date?, loadedDirectX: String?
    var steamAppID: Int?, gogProductID: String?, itchGameID: Int?, epicAppName: String?, eaOfferID: String?, amazonProductID: String?, xboxProductID: String?
    init(title: String, relativePath: String, bits: Int) { self.title = title; self.relativePath = relativePath; self.bits = bits }
    var windowsPath: String { relativePath }
}
struct Game { var productID = "g", appName = "g", offerID = "g", gameID = 7, title = "Game", programPath = "Games/G/new.exe", arguments = "-new"
    var workingWindowsPath: String? = "C:\\\\new"; var installBytes: Int64 = 900; var setup: String? = nil }
typealias GOGInstalledGame = Game; typealias ItchInstalledGame = Game; typealias EAInstalledGame = Game
typealias AmazonInstalledGame = Game; typealias EpicInstalledGame = Game
@MainActor final class Store<Key: Hashable> { var installed: [Key: Game] = [:] }
@MainActor enum GOGLibrary { static let shared = Store<String>() }
@MainActor enum ItchLibrary { static let shared = Store<Int>() }
@MainActor enum GameJoltLibrary { static let shared = Store<Int>() }
@MainActor enum EALibrary { static let shared = Store<String>() }
@MainActor enum AmazonLibrary { static let shared = Store<String>() }
@MainActor enum EpicLibrary { static let shared = Store<String>() }
''' + block('enum LibrarySaveFresh {', True) + '''
enum GamePageSave { static let on = true }
extension LibraryEntry {
''' + block('    func isSameStoreGame(', True) + '''}
final class LibraryModel: @unchecked Sendable {
    var entries: [LibraryEntry] = [], readOnly = false, error: String?
    var movedPaths: [UUID: (from: String, to: String)] = [:]
    static let drive = FileManager.default.temporaryDirectory, documents = FileManager.default.temporaryDirectory
    func persist(_ next: [LibraryEntry], metadata: Set<UUID>?) { entries = next }
    static func inspect(_ url: URL) throws -> LibraryEntry { var e = LibraryEntry(title: "", relativePath: "", bits: 64); e.graphicsAPI = "D3D12"; return e }
    /// What the player does while the cover comes down.
    @MainActor static var meanwhile: () -> Void = {}
    @MainActor static func storeCover(_ url: URL) async -> Data? { meanwhile(); return nil }
    @MainActor static func epicCover(_ url: URL) async -> Data? { meanwhile(); return nil }
''' + model + '''}
func say(_ name: String, _ ok: Bool) { print("\\(ok ? "PASS" : "FAIL") \\(name)") }
let cover = URL(string: "https://example.invalid/c.jpg")!
let old: Game = { var g = Game(); g.programPath = "Games/G/old.exe"; g.arguments = "-old"; g.workingWindowsPath = "C:\\\\old"; return g }()
@MainActor func run(_ name: String, _ set: @escaping (inout LibraryEntry) -> Void, install: @escaping (Game?) -> Void, _ upsert: (LibraryModel) async -> Void) async {
    func fresh(scanned: Bool = false) -> LibraryModel {
        install(Game())
        var entry = LibraryEntry(title: "Game", relativePath: old.programPath, bits: 32); set(&entry)
        entry.arguments = old.arguments; entry.workingDirectory = old.workingWindowsPath; entry.folderBytes = 100; entry.graphicsAPI = "D3D9"
        if scanned { entry.metadataChecked = Date(timeIntervalSinceNow: -600); entry.metadataRevision = 12 }
        let model = LibraryModel(); model.entries = [entry]; return model
    }
    var model = fresh()
    LibraryModel.meanwhile = { [model] in model.entries[0].resolution = "1920x1080"; model.entries[0].arguments = "-mine" }
    await upsert(model)
    say("A3 \\(name): a setting changed meanwhile stays", model.entries.count == 1 && model.entries[0].resolution == "1920x1080" && model.entries[0].arguments == "-mine")
    say("   \\(name): the new program is taken over", model.entries[0].relativePath == "Games/G/new.exe" && model.entries[0].bits == 64)
    model = fresh()
    LibraryModel.meanwhile = { [model] in install(nil); model.entries = [] }
    await upsert(model)
    say("A4 \\(name): an uninstalled game does not come back", model.entries.isEmpty)
    LibraryModel.meanwhile = {}
    model = fresh(scanned: true)
    await upsert(model)
    say("A5 \\(name): the new size and API show at once", model.entries[0].folderBytes == 900 && model.entries[0].graphicsAPI == "D3D12" && (model.entries[0].metadataChecked == nil || model.entries[0].metadataRevision != 12))
    model = fresh(); model.entries = []
    LibraryModel.meanwhile = { [model] in   // its page is opened, changed and closed before the entry is made
        var mine = LibraryEntry(title: "Game", relativePath: "Games/G/new.exe", bits: 0); set(&mine); mine.resolution = "1920x1080"; mine.arguments = "-new"; model.entries = [mine] }
    await upsert(model)
    say("A3 \\(name): a first install keeps what its page saved", model.entries.count == 1 && model.entries[0].resolution == "1920x1080" && model.entries[0].bits == 64)
    LibraryModel.meanwhile = {}
    model = fresh(); model.entries = []
    await upsert(model)
    say("   \\(name): a first install is added", model.entries.count == 1 && model.entries[0].folderBytes == 900)
}
@MainActor func all() async {
    let new = Game()
    await run("GOG", { $0.gogProductID = "g" }, install: { GOGLibrary.shared.installed["g"] = $0 }) { await $0.upsertGOG(new, previous: old, cover: cover) }
    await run("itch.io", { $0.itchGameID = 7 }, install: { ItchLibrary.shared.installed[7] = $0 }) { await $0.upsertItch(new, cover: cover) }
    await run("Game Jolt", { _ in }, install: { GameJoltLibrary.shared.installed[7] = $0 }) {
        await $0.upsertGameJolt(title: "Game", programPath: new.programPath, previous: old.programPath, installBytes: 900, cover: cover) }
    await run("EA", { $0.eaOfferID = "g" }, install: { EALibrary.shared.installed["g"] = $0 }) { await $0.upsertEA(new, previous: old, cover: cover) }
    await run("Amazon", { $0.amazonProductID = "g" }, install: { AmazonLibrary.shared.installed["g"] = $0 }) { await $0.upsertAmazon(new, previous: old, cover: cover) }
    await run("Epic", { $0.epicAppName = "g" }, install: { EpicLibrary.shared.installed["g"] = $0 }) { await $0.upsertEpic(new, cover: cover) }
}
await all()
'''

with tempfile.TemporaryDirectory(prefix='hunt-library-save-') as folder:
    main, program = Path(folder) / 'main.swift', Path(folder) / 'run'
    main.write_text(swift, encoding='utf-8')
    subprocess.run(['swiftc', '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(program)], check=True)
    out = subprocess.run([str(program)], check=True, capture_output=True, text=True).stdout
    print(out, end='')
    failed = 'FAIL' in out
    off = subprocess.run([str(program)], check=True, capture_output=True, text=True, env={'MADEIRA_HUNT_LIBRARY_SAVE': '0'}).stdout
    same = all(off.count(f'FAIL {case} ') >= 6 for case in ('A3', 'A4', 'A5')) and 'FAIL    ' not in off
    print(('PASS' if same else 'FAIL') + ' off: the switch brings the old behaviour back')
    failed |= not same
print('FAIL' if failed else 'PASS')
sys.exit(1 if failed else 0)
