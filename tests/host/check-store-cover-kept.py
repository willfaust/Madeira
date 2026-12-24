#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(store-cover-kept) A cover picked by hand while a store's cover is on its way stays (app/Madeira/Library.swift).

The six upsert functions are cut out of the source and run with a small entry type and real files. While the store's cover
is "downloaded" the test writes the picked cover as the game's page does: the file first, the entry later or at once."""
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
    static let drive = FileManager.default.temporaryDirectory, documents = URL(fileURLWithPath: CommandLine.arguments[1])
    func persist(_ next: [LibraryEntry], metadata: Set<UUID>?) { entries = next }
    static func inspect(_ url: URL) throws -> LibraryEntry { var e = LibraryEntry(title: "", relativePath: "", bits: 64); e.graphicsAPI = "D3D12"; return e }
    /// What the player does while the cover comes down.
    @MainActor static var meanwhile: () -> Void = {}
    @MainActor static func storeCover(_ url: URL) async -> Data? { meanwhile(); return Data("store".utf8) }
    @MainActor static func epicCover(_ url: URL) async -> Data? { meanwhile(); return Data("store".utf8) }
''' + model + r'''}

let cover = URL(string: "https://example.invalid/c.jpg")!
func say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s) }
@MainActor func run(_ name: String, _ set: (inout LibraryEntry) -> Void, _ install: () -> Void, _ upsert: (LibraryModel) async -> Void) async {
    install()
    for stored in [false, true] {
        let model = LibraryModel(); var entry = LibraryEntry(title: "Game", relativePath: "Games/G/old.exe", bits: 64); set(&entry); model.entries = [entry]
        let file = LibraryModel.documents.appendingPathComponent("madeira-art/\(entry.id.uuidString).jpg")
        LibraryModel.meanwhile = { [model] in
            try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! Data("mine".utf8).write(to: file, options: .atomic)
            if stored { model.entries[0].coverFile = file.lastPathComponent }
        }
        await upsert(model)
        say((try? Data(contentsOf: file)) == Data("mine".utf8) && model.entries[0].coverFile == (stored ? file.lastPathComponent : nil), "\(name): the picked cover stays (\(stored ? "its entry was stored" : "only its file is there yet"))")
        LibraryModel.meanwhile = {}
    }
    let model = LibraryModel(); var entry = LibraryEntry(title: "Game", relativePath: "Games/G/old.exe", bits: 64); set(&entry); model.entries = [entry]
    let file = LibraryModel.documents.appendingPathComponent("madeira-art/\(entry.id.uuidString).jpg")
    try! Data("removed long ago".utf8).write(to: file); try! FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: file.path)
    await upsert(model)
    say((try? Data(contentsOf: file)) == Data("store".utf8) && model.entries[0].coverFile == file.lastPathComponent, "\(name): without a picked cover the store's is used")
}
@MainActor func all() async {
    let new = Game()
    await run("GOG", { $0.gogProductID = "g" }, { GOGLibrary.shared.installed["g"] = new }) { await $0.upsertGOG(new, previous: nil, cover: cover) }
    await run("itch.io", { $0.itchGameID = 7 }, { ItchLibrary.shared.installed[7] = new }) { await $0.upsertItch(new, cover: cover) }
    await run("Game Jolt", { _ in }, { GameJoltLibrary.shared.installed[7] = new }) { await $0.upsertGameJolt(title: "Game", programPath: new.programPath, previous: "Games/G/old.exe", installBytes: 900, cover: cover) }
    await run("EA", { $0.eaOfferID = "g" }, { EALibrary.shared.installed["g"] = new }) { await $0.upsertEA(new, previous: nil, cover: cover) }
    await run("Amazon", { $0.amazonProductID = "g" }, { AmazonLibrary.shared.installed["g"] = new }) { await $0.upsertAmazon(new, previous: nil, cover: cover) }
    await run("Epic", { $0.epicAppName = "g" }, { EpicLibrary.shared.installed["g"] = new }) { await $0.upsertEpic(new, cover: cover) }
}
await all()
'''
with tempfile.TemporaryDirectory(prefix='store-cover-') as folder:
    main, program = Path(folder) / 'main.swift', Path(folder) / 'run'
    main.write_text(swift, encoding='utf-8')
    subprocess.run(['swiftc', '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(program)], check=True)
    out = subprocess.run([str(program), folder], check=True, capture_output=True, text=True).stdout
    print(out, end='')
sys.exit('FAIL' in out or out.count('PASS') != 18)
