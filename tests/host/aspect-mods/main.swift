// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  Run by tests/host/check-aspect-mods.py with ModsCore.swift and AspectMods.swift.
//  main <aspect-mods.json> <scratch> small       a made-up mod, through every step
//  main <aspect-mods.json> <scratch> <archives>  every mod of the list, from its real archive
//

import Foundation

let fm = FileManager.default
let list = AspectMods.parse(try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))!
let scratch = URL(fileURLWithPath: CommandLine.arguments[2])
var failures = 0

func check(_ ok: Bool, _ label: String) {
    print((ok ? "PASS: " : "FAIL: ") + label)
    if !ok { failures += 1 }
}

func fails(_ wanted: AspectModError, _ label: String, _ work: () throws -> Void) {
    do { try work(); check(false, label + " (nothing was thrown)") } catch { check(error as? AspectModError == wanted, label + " (\(error))") }
}

/// Every file and folder below `folder`, with the files' bytes.
func snapshot(_ folder: URL) -> [String: Data] {
    var all: [String: Data] = [:]
    for name in fm.enumerator(atPath: folder.path)?.allObjects as? [String] ?? [] {
        all[name] = fm.contents(atPath: folder.appendingPathComponent(name).path) ?? Data()
    }
    return all
}

func put(_ text: String, _ url: URL) {
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

/// The app uses ItchArchive.unpackAny. unzip answers 1 for names with \, which it reads as folders too.
func unzip(_ archive: URL, _ folder: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    p.arguments = ["-qq", "-o", archive.path, "-d", folder.path]
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    if p.terminationStatus > 1 { throw AspectModError.wrongFile }
}

final class Config { var text: String; init(_ text: String) { self.text = text } }

func makeGame(_ name: String, _ config: Config, screen: String?) -> (ModGame, URL) {
    let drive = scratch.appendingPathComponent(name + "/drive_c"), folder = drive.appendingPathComponent("Games/Game")
    try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let game = ModGame(id: name, gameFolder: folder, drive: drive, program: nil, bethesda: nil,
                       readConfig: { config.text }, writeConfig: { config.text = $0 }, steamAppID: 1, screen: screen)
    return (game, scratch.appendingPathComponent(name + "/mods"))
}

func small() throws {
    let mod = list.mods[0], newer = list.mods[1], archive = scratch.appendingPathComponent("small.zip")
    let start = "env.WINEDLLOVERRIDES = video64=\nvram-mb = 4000\n"
    let config = Config(start)
    var (game, store) = makeGame("small", config, screen: "1408x648")
    let bin = game.gameFolder.appendingPathComponent("Bin"), ini = bin.appendingPathComponent("Fix.ini")

    fails(.otherEdition, "a game without the mod's program is another edition") { try AspectMods.install(mod, archive: archive, game: game, store: store, unpack: unzip) }
    put("program", bin.appendingPathComponent("game.exe"))
    put("the game's own", bin.appendingPathComponent("DINPUT8.dll"))
    put("data", game.gameFolder.appendingPathComponent("Remaster/Bin/data.pak"))
    let before = snapshot(game.gameFolder)
    var wrong = mod
    wrong.sha256 = String(repeating: "0", count: 64)
    fails(.wrongFile, "a wrong hash installs nothing") { try AspectMods.install(wrong, archive: archive, game: game, store: store, unpack: unzip) }
    wrong = mod
    wrong.bytes += 1
    fails(.wrongFile, "a wrong size installs nothing") { try AspectMods.install(wrong, archive: archive, game: game, store: store, unpack: unzip) }
    check(snapshot(game.gameFolder) == before && config.text == start && ModStore(folder: store, game: game).mods.isEmpty, "a refused archive changes nothing")

    try AspectMods.install(mod, archive: archive, game: game, store: store, unpack: unzip)
    let record = AspectMods.installed(in: ModStore(folder: store, game: game).mods)
    check(record?.enabled == true && record?.aspect?.size == "1408x648" && record?.name == mod.title, "Add: one mod, on, at the game's size")
    check(try String(contentsOf: ini, encoding: .utf8) == "[Resolution]\r\nWidth = 1408 ; px\r\nHeight = 648\r\n[Shape]\r\nX=176.0\r\nY=81.0\r\n", "the settings file has the size and the shape, and its line ends")
    check(fm.contents(atPath: bin.appendingPathComponent("DINPUT8.dll").path) == Data("proxy".utf8) && !fm.fileExists(atPath: bin.appendingPathComponent("dinput8.dll").path),
          "the game's file of another case is replaced, not doubled")
    check(fm.fileExists(atPath: game.gameFolder.appendingPathComponent("Remaster/Bin/Fix.asi").path), "the remaster inside the game gets the files too")
    check(!fm.fileExists(atPath: bin.appendingPathComponent("readme.txt").path), "a file the list doesn't name stays out")
    check(config.text == "env.WINEDLLOVERRIDES = video64=;dinput8=n,b\nvram-mb = 4000\n", "the game's own config names the DLL, after what it had")

    put(try String(contentsOf: ini, encoding: .utf8).replacingOccurrences(of: "; px", with: "; mine"), ini)
    game.screen = "1280x960"
    try AspectMods.resize(mod, game: game, store: store)
    let text = try String(contentsOf: ini, encoding: .utf8)
    check(text.contains("Width = 1280 ; mine\r\nHeight = 960") && text.contains("X=4.0\r\nY=3.0"), "a new size keeps what the player changed")
    check(AspectMods.installed(in: ModStore(folder: store, game: game).mods)?.aspect?.size == "1280x960", "the new size is remembered")

    let old = AspectMods.installed(in: ModStore(folder: store, game: game).mods)!
    let shared = ModStore(folder: store, game: game)
    try shared.disable(old.id)
    check(config.text == start && fm.contents(atPath: bin.appendingPathComponent("DINPUT8.dll").path) == Data("the game's own".utf8), "off: the game's file and config are back")
    try AspectMods.install(newer, archive: archive, game: game, store: store, unpack: unzip)
    check(ModStore(folder: store, game: game).mods.map { $0.aspect?.id } == [newer.id], "adding again replaces the old one")

    put("log", bin.appendingPathComponent("Fix.log"))
    try AspectMods.remove(AspectMods.installed(in: ModStore(folder: store, game: game).mods)!, store: ModStore(folder: store, game: game))
    check(snapshot(game.gameFolder) == before && config.text == start, "Remove: the game's folder and config are as they were, its log gone")
    try check(ModStore(folder: store, game: game).mods.isEmpty && fm.subpathsOfDirectory(atPath: store.path).sorted() == ["backups", "mods.json"], "Remove: nothing is left in the mod store")

    // Another mod with the same file, on.
    let other = ModStore(folder: store, game: game)
    put("another", store.appendingPathComponent("other/files/Bin/dinput8.dll"))
    try other.add(id: "other", name: "Other Mod", content: "other/files", target: "", kind: .plain)
    try other.enable("other")
    let with = snapshot(game.gameFolder)
    fails(.clash("Other Mod"), "a mod that has the same file is named, not replaced") { try AspectMods.install(mod, archive: archive, game: game, store: store, unpack: unzip) }
    check(snapshot(game.gameFolder) == with && ModStore(folder: store, game: game).mods.map(\.id) == ["other"], "after a clash the other mod is as it was")

    // Config lines the player wrote stay.
    let own = "env.WINEDLLOVERRIDES = dinput8,dsound.dll=b\n"
    check(ModConfigLines.adding(own, dll: "dsound") == (own, false), "a DLL the config names already is left alone")
    let two = ModConfigLines.adding(ModConfigLines.adding("", dll: "dxgi").text, dll: "winmm").text
    check(ModConfigLines.removing(two, dll: "dxgi").contains("winmm=n,b") && ModConfigLines.removing(ModConfigLines.removing(two, dll: "dxgi"), dll: "winmm").isEmpty, "two DLL names come and go one by one")

    // mods.json from a build before this one.
    let before236 = #"{"version":1,"mods":[{"id":"a","name":"A","enabled":true,"order":1,"content":"a/files","target":"","kind":"plain","plugins":[],"bepinex":false}],"files":{},"folders":[],"addedOverride":false,"madePluginLists":[],"iniBackups":[]}"#
    let oldStore = scratch.appendingPathComponent("old")
    put(before236, oldStore.appendingPathComponent("mods.json"))
    check(ModStore(folder: oldStore, game: game).mods.map(\.name) == ["A"], "a mods.json from an older build still reads")

    // The settings-file rules.
    let size = [AspectMod.Size(section: "A", width: "W", height: "H", kind: "pixels")]
    func rule(_ text: String) -> String? { AspectIni.setting(text.data(using: .isoLatin1)!, width: 1408, height: 648, sizes: size).flatMap { String(data: $0, encoding: .isoLatin1) } }
    check(rule("\u{EF}\u{BB}\u{BF}[a]\n;W = 1\nw=1280\n h\t=\t800 \n[B]\nW=5\u{E9}") == "\u{EF}\u{BB}\u{BF}[a]\n;W = 1\nw=1408\n h\t=\t648 \n[B]\nW=5\u{E9}", "comments, other sections, case, spacing and odd bytes stay")
    check(rule("[A]\nW=1\nW=2\nH=3") == nil && rule("[A]\nW=1") == nil && rule("[A]\nW=auto\nH=3") == nil, "a key twice, missing or not a number changes nothing")
    check(AspectMods.pixels("1408x648")! == (1408, 648) && AspectMods.pixels("0x5") == nil && AspectMods.pixels(nil) == nil && AspectMods.pixels("a") == nil, "sizes")
}

/// Adds, resizes and removes every listed mod in a game folder that has a file of its own under each name.
func real(_ archives: URL) throws {
    var good = 0
    for mod in list.mods {
        do {
            let config = Config("vram-mb = 1\n")
            var (game, store) = makeGame("real", config, screen: "1408x648")
            put("program", game.gameFolder.appendingPathComponent(mod.programs[0]))
            for copy in mod.copies ?? [] { try fm.createDirectory(at: game.gameFolder.appendingPathComponent(copy), withIntermediateDirectories: true) }
            for file in mod.files.prefix(1) { put("own", game.gameFolder.appendingPathComponent(file)) }
            let before = snapshot(game.gameFolder)
            try AspectMods.install(mod, archive: archives.appendingPathComponent(mod.id + ".zip"), game: game, store: store, unpack: unzip)
            let there = mod.files.allSatisfy { (fm.contents(atPath: game.gameFolder.appendingPathComponent($0).path)?.count ?? 0) > 3 }
            let named = mod.dlls.allSatisfy { config.text.contains($0 + "=n,b") }
            game.screen = "1600x900"
            try AspectMods.resize(mod, game: game, store: store)
            var sized = true
            if let sizes = mod.sizes {
                let text = String(data: fm.contents(atPath: game.gameFolder.appendingPathComponent(mod.ini!).path)!, encoding: .isoLatin1)!
                sized = sizes.allSatisfy { size in
                    (size.kind == "ratio" ? [(size.width, "16"), (size.height, "9")] : [(size.width, "1600"), (size.height, "900")]).allSatisfy { key, value in
                        text.range(of: "(?mi)^[ \\t]*\(NSRegularExpression.escapedPattern(for: key))[ \\t]*=[ \\t]*\(value)(\\.0+)?[ \\t\\r;#]*", options: .regularExpression) != nil
                    }
                }
            }
            try AspectMods.remove(AspectMods.installed(in: ModStore(folder: store, game: game).mods)!, store: ModStore(folder: store, game: game))
            let back = snapshot(game.gameFolder) == before && config.text == "vram-mb = 1\n"
            if there && named && sized && back { good += 1 } else { print("FAIL: \(mod.id): files \(there), config \(named), size \(sized), removed \(back)") }
        } catch { print("FAIL: \(mod.id): \(error)") }
        try? fm.removeItem(at: scratch.appendingPathComponent("real"))
    }
    check(good == list.mods.count, "\(good) of \(list.mods.count) real mods: added, sized, resized and removed without a trace")
}

if CommandLine.arguments[3] == "small" { try small() } else { try real(URL(fileURLWithPath: CommandLine.arguments[3])) }
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
