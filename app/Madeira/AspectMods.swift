// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 ft7t8drgwf-wq
// Portions copyright 2026 thebcd69 (BCD): the settings-file size rules and the install checks follow
// BCDAspectRatioMods.swift and BCDAspectRatioInstaller.swift, written again for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
//  Game details › Mods: the aspect ratio card. aspect-mods.json (made by build/tools/gen-aspect-mods.py)
//  lists one mod per Steam game from TLin-Y's SteamAnyAspectRatioMods. No mod is in the app: one is
//  downloaded from that project, at one fixed commit, when the player taps Add, and its size and SHA-256
//  are checked before anything is unpacked. Only the files the list names are taken out of the archive.
//
//  From there it is a mod like any other (ModStore, ModsCore.swift): the game's own files are backed up
//  and come back with Remove, a Steam file or the game's program is never replaced, and the DLL names the
//  mod loads through go into the game's own config while it is on.
//
//  The list leaves out every mod that turns a game's own protection off, every game that is played
//  online, and mods that bring the game's own data files (the reasons are in gen-aspect-mods.py).
//
//  Foundation only: tests/host/check-aspect-mods.py compiles this file with ModsCore.swift.
//

import Foundation

/// One line of the list.
struct AspectMod: Decodable, Equatable {
    /// Where the screen size goes in the mod's settings file. `kind`: "pixels" (1408, 648) or
    /// "ratio" (the smallest whole numbers, 176 and 81).
    struct Size: Decodable, Equatable {
        var section: String
        var width: String
        var height: String
        var kind: String
    }

    var id: String
    var app: Int
    var title: String
    var author: String
    /// The archive in the project, its size and its SHA-256.
    var path: String
    var bytes: Int64
    var sha256: String
    /// The files to install, relative to the game's folder; in the archive they are without `folder`.
    var files: [String]
    var folder: String?
    /// The game's program(s): one of them must be there, or this is another edition of the game.
    var programs: [String]
    /// DLL names Wine must take from the game's folder first.
    var dlls: [String]
    var ini: String?
    var sizes: [Size]?
    /// Folders that get the same files when the game has them (a remaster inside the game).
    var copies: [String]?
    /// Something the player has to do: a key of AspectCard.note.
    var notes: [String]?
}

enum AspectModError: LocalizedError, Equatable {
    case download, wrongFile, otherEdition, noSize
    case clash(String)

    var errorDescription: String? {
        switch self {
        case .download: return "The mod couldn't be downloaded. Check your connection and try again."
        case .wrongFile: return "The download was not the expected file, so nothing was installed."
        case .otherEdition: return "This mod is for another edition of the game, so nothing was installed."
        case .noSize: return "The size in this mod's settings file couldn't be changed."
        case .clash(let name): return "\(name) uses the same files. Turn it off first, then add this mod."
        }
    }
}

enum AspectMods {
    static let project = "TLin-Y/SteamAnyAspectRatioMods"

    struct List: Decodable {
        var commit: String
        var mods: [AspectMod]
    }

    static func parse(_ data: Data) -> List? { try? JSONDecoder().decode(List.self, from: data) }

    /// The list in the app, read once.
    static let list: List? = Bundle.main.url(forResource: "aspect-mods", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }.flatMap(parse)

    static func mod(app: Int?) -> AspectMod? { app.flatMap { id in list?.mods.first { $0.app == id } } }

    private static func encoded(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%;+&")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }

    /// The archive at the list's own commit: a later change in the project can't swap it.
    static func download(_ mod: AspectMod, commit: String) -> URL? {
        URL(string: "https://raw.githubusercontent.com/\(project)/\(commit)/\(encoded(mod.path))")
    }

    /// The mod's own page: its notes, its author and how to support them.
    static func page(_ mod: AspectMod, commit: String) -> URL? {
        URL(string: "https://github.com/\(project)/tree/\(commit)/\(encoded((mod.path as NSString).deletingLastPathComponent))")
    }

    /// Throws unless `file` is the listed archive.
    static func verify(_ file: URL, _ mod: AspectMod) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard size == mod.bytes, (try? SHA256Hasher.hex(ofFile: file)) == mod.sha256 else { throw AspectModError.wrongFile }
    }

    static func isRightEdition(_ mod: AspectMod, gameFolder: URL) -> Bool {
        mod.programs.contains { FileManager.default.fileExists(atPath: gameFolder.appendingPathComponent(ModPath.existing($0, under: gameFolder)).path) }
    }

    /// The aspect ratio mod in a game's mods, if one was added.
    static func installed(in mods: [ModRecord]) -> ModRecord? { mods.first { $0.aspect != nil } }

    /// "1408x648" as two numbers.
    static func pixels(_ text: String?) -> (Int, Int)? {
        let parts = (text ?? "").lowercased().split(separator: "x").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, let w = parts[0], let h = parts[1], (1...16384).contains(w), (1...16384).contains(h) else { return nil }
        return (w, h)
    }

    // MARK: Install, change the size, remove

    /// Checks the archive, takes the listed files out of it, writes the game's size into the mod's settings
    /// file and turns the mod on. An older version of the mod goes first. `unpack` is ItchArchive's in the app.
    static func install(_ mod: AspectMod, archive: URL, game: ModGame, store folder: URL,
                        unpack: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        try verify(archive, mod)
        guard isRightEdition(mod, gameFolder: game.gameFolder) else { throw AspectModError.otherEdition }
        let store = ModStore(folder: folder, game: game)
        let old = installed(in: store.mods)
        let id = UUID().uuidString
        let modFolder = folder.appendingPathComponent(id, isDirectory: true)
        let files = modFolder.appendingPathComponent("files", isDirectory: true)
        let content = modFolder.appendingPathComponent("content", isDirectory: true)
        do {
            try fm.createDirectory(at: modFolder, withIntermediateDirectories: true)
            try unpack(archive, files)
            var targets: [String] = []
            for target in mod.files {
                let prefix = mod.folder.map { $0 + "/" } ?? ""
                guard target.hasPrefix(prefix), let inside = ModPath.clean(String(target.dropFirst(prefix.count))) else { throw ModError.outside(target) }
                let source = files.appendingPathComponent(ModPath.existing(inside, under: files))
                let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink != true else { throw ModError.missingSource(inside) }
                var places = [target]
                for copy in mod.copies ?? [] where ModPath.isDirectory(game.gameFolder.appendingPathComponent(ModPath.existing(copy, under: game.gameFolder))) {
                    places.append(copy + "/" + inside)
                }
                for place in places {
                    guard let place = ModPath.clean(place) else { throw ModError.outside(place) }
                    let url = content.appendingPathComponent(place)
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: source, to: url)
                    targets.append(place)
                }
            }
            try? fm.removeItem(at: files)
            var size: String?
            if let (w, h) = pixels(game.screen), mod.sizes?.isEmpty == false {
                for ini in inis(mod, in: content) { try write(w, h, to: ini, mod) }
                size = "\(w)x\(h)"
            }
            // Another mod that is on and has one of these files (BepInEx's winhttp.dll) would stop working.
            for target in targets {
                guard let owner = store.manifest.files[target.lowercased()]?.owners.last(where: { $0 != old?.id }),
                      let other = store.mods.first(where: { $0.id == owner }) else { continue }
                throw AspectModError.clash(other.name)
            }
            if let old { try remove(old, store: store) }
            try store.add(id: id, name: mod.title, content: id + "/content", target: "", kind: .plain,
                          dlls: mod.dlls, aspect: AspectInstalled(id: mod.id, sha256: mod.sha256, size: size))
            try store.enable(id)
        } catch {
            try? store.remove(id)
            try? fm.removeItem(at: modFolder)
            throw error
        }
    }

    /// The mod's settings files under `folder` (the kept copy or the game's folder).
    private static func inis(_ mod: AspectMod, in folder: URL) -> [URL] {
        guard let ini = mod.ini else { return [] }
        let prefix = mod.folder.map { $0 + "/" } ?? ""
        let copies = (mod.copies ?? []).map { $0 + "/" + ini.dropFirst(prefix.count) }
        return ([ini] + copies).map { folder.appendingPathComponent(ModPath.existing($0, under: folder)) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func write(_ w: Int, _ h: Int, to ini: URL, _ mod: AspectMod) throws {
        guard let text = AspectIni.setting(try Data(contentsOf: ini), width: w, height: h, sizes: mod.sizes ?? []) else { throw AspectModError.noSize }
        try text.write(to: ini, options: .atomic)
    }

    /// The game's size changed after the mod was added: the settings file in the game's folder (with what the
    /// player changed in it) gets the new size, and so does the kept copy.
    static func resize(_ mod: AspectMod, game: ModGame, store folder: URL) throws {
        let store = ModStore(folder: folder, game: game)
        guard let record = installed(in: store.mods), var aspect = record.aspect, let (w, h) = pixels(game.screen) else { return }
        for ini in inis(mod, in: store.contentURL(record)) + (record.enabled ? inis(mod, in: game.gameFolder) : []) { try write(w, h, to: ini, mod) }
        aspect.size = "\(w)x\(h)"
        try store.setAspect(record.id, aspect)
    }

    /// Off and out, with the log each .asi file wrote beside itself.
    static func remove(_ record: ModRecord, store: ModStore) throws {
        let plugins = ((try? store.files(of: record)) ?? []).map(\.0).filter { $0.lowercased().hasSuffix(".asi") }
        let logs = plugins.map { String($0.dropLast(4)) + ".log" }.filter { store.manifest.files[$0.lowercased()] == nil }
        // First, so that a folder the mod made is empty when it is looked at.
        for log in logs {
            let url = store.game.gameFolder.appendingPathComponent(ModPath.existing(log, under: store.game.gameFolder))
            if ModPath.inside(url, store.game.gameFolder) { try? FileManager.default.removeItem(at: url) }
        }
        try store.remove(record.id)
    }
}

/// The size in a mod's settings file; every other byte stays as it is (comments, spacing, line ends, a byte
/// order mark). Read as Latin-1, so any byte survives.
enum AspectIni {
    static let largest = 256 * 1024

    /// nil: the file is not one the rules fit.
    static func setting(_ data: Data, width: Int, height: Int, sizes: [AspectMod.Size]) -> Data? {
        guard data.count <= largest, let text = String(data: data, encoding: .isoLatin1) else { return nil }
        // "\r\n" is one Character in Swift: the scalars are split instead.
        var lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        func divisor(_ a: Int, _ b: Int) -> Int { b == 0 ? a : divisor(b, a % b) }
        let d = divisor(width, height)
        for size in sizes {
            let ratio = size.kind == "ratio"
            guard set(&lines, size.section, size.width, ratio ? width / d : width),
                  set(&lines, size.section, size.height, ratio ? height / d : height) else { return nil }
        }
        return lines.joined(separator: "\n").data(using: .isoLatin1)
    }

    /// Writes `value` over the number of [section] key, once in the file; a number with decimals keeps them (16.0).
    private static func set(_ lines: inout [String], _ section: String, _ key: String, _ value: Int) -> Bool {
        var current = "", found: (line: Int, range: Range<String.Index>)?
        for (i, line) in lines.enumerated() {
            // A UTF-8 byte order mark reads as these three in Latin-1.
            let body = i == 0 && line.hasPrefix("\u{EF}\u{BB}\u{BF}") ? line.dropFirst(3) : line[...]
            let bare = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if bare.hasPrefix("["), let close = bare.firstIndex(of: "]") {
                current = bare[bare.index(after: bare.startIndex)..<close].trimmingCharacters(in: .whitespaces)
                continue
            }
            guard current.caseInsensitiveCompare(section) == .orderedSame, let eq = body.firstIndex(of: "="),
                  body[..<eq].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(key) == .orderedSame else { continue }
            guard found == nil, let start = body[body.index(after: eq)...].firstIndex(where: { $0 != " " && $0 != "\t" }) else { return false }
            let end = body[start...].firstIndex { !"0123456789.".contains($0) } ?? body.endIndex
            guard start < end else { return false }
            found = (i, start..<end)
        }
        guard let found else { return false }
        let old = lines[found.line][found.range]
        let decimals = old.firstIndex(of: ".").map { "." + String(repeating: "0", count: old.distance(from: $0, to: old.endIndex) - 1) } ?? ""
        lines[found.line].replaceSubrange(found.range, with: String(value) + decimals)
        return true
    }
}
