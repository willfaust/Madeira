// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  Game details › Display › Graphics: one picker (Game's own / Recommended / Faster) for a game
//  that has a preset. Madeira sets its own switches (resolution, MetalFX, frame generation) and
//  the few keys in the game's own settings file, so a player never opens an ini.
//  plans/graphics-presets-2026-12-01.md. Off switch: env.MADEIRA_GRAPHICS_PRESETS = 0.
//
//  Everything here is Foundation only except the two calls into LibraryEntry/MadeiraConfig.
//  Not compiled yet (no Swift in the cloud box): the laptop owes a compile check.
//

import Foundation

enum GraphicsPresets {
    /// env.MADEIRA_GRAPHICS_PRESETS = 0 turns the picker and every file write off.
    static var enabled: Bool { MadeiraConfig.get("env.MADEIRA_GRAPHICS_PRESETS") != "0" }

    /// nil on the entry = "Game's own": Madeira touches nothing.
    enum Tier: String, CaseIterable {
        case recommended, faster
        var label: String { self == .recommended ? "Recommended" : "Faster" }
    }

    /// One key in a game's own settings file (path under drive_c, as GameIniFiles keeps them).
    struct Edit: Equatable {
        let file: String
        let section: String
        let key: String
        let value: String
    }

    /// What one tier does. Madeira's switches go on the entry (so the Display pickers below
    /// show them); `edits` go in the game's file.
    struct Choice {
        var metalFXUpscale: Double? = nil
        var frameGeneration: Bool? = nil
        var resolution: String? = nil
        var edits: [Edit] = []
    }

    struct Preset {
        let steamAppID: Int
        let recommended: Choice
        let faster: Choice
        /// One plain sentence per tier, shown under the picker.
        let blurb: [Tier: String]
        /// Folders under drive_c to list in the log at launch (the dump that finds the real keys).
        var dumpFolders: [String] = []
        func choice(_ t: Tier) -> Choice { t == .recommended ? recommended : faster }
    }

    /// Games that have a preset. File edits stay EMPTY until the game's real keys are read off the
    /// iPad (see `dump`): no guessing a game's file from the web.
    static let presets: [Preset] = [
        // Elden Ring (Steam 1245620). Works on 183 with kosmickrisp + vkd3d, Quality Low. Its settings
        // file keys are not recorded yet, so for now a tier sets Madeira's side only.
        Preset(steamAppID: 1245620,
               recommended: Choice(metalFXUpscale: nil, frameGeneration: nil),
               faster: Choice(metalFXUpscale: 1.5, frameGeneration: nil),
               blurb: [.recommended: "What Madeira tested: no frame generation, no extra upscaling.",
                       .faster: "Draws fewer pixels and upscales them with MetalFX."],
               dumpFolders: ["users/steamuser/AppData/Roaming/EldenRing"]),
    ]

    static func preset(forSteamAppID id: Int?) -> Preset? {
        guard enabled, let id else { return nil }
        return presets.first { $0.steamAppID == id }
    }

    /// drive_c on the host (same folder as LibraryModel.drive).
    static var drive: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wine/drive_c", isDirectory: true)
    }

    /// A path Madeira will write: inside drive_c, no "..", a settings file type.
    static func safe(_ e: Edit) -> Bool {
        let parts = e.file.split(separator: "/")
        return !parts.isEmpty && !parts.contains("..") && !e.file.hasPrefix("/")
            && GameIniFiles.isSettingsFile(e.file, anyXML: true)
            && !e.key.isEmpty && !e.value.contains("\n") && !e.value.contains("\r")
    }

    static let backupSuffix = ".madeira-orig"

    /// Writes the edits: backs each file up once, changes only the named keys, keeps the file's
    /// encoding and line endings. A file or key the game does not have is skipped (an XML file
    /// never gets new keys). Returns (keys written, skipped notes) for the log.
    @discardableResult
    static func write(_ edits: [Edit], drive: URL = GraphicsPresets.drive) -> (wrote: Int, skipped: [String]) {
        var wrote = 0
        var skipped: [String] = []
        let fm = FileManager.default
        for (file, group) in Dictionary(grouping: edits.filter(safe), by: \.file) {
            let url = drive.appendingPathComponent(file)
            guard let data = try? Data(contentsOf: url), let text = IniFileText(data: data) else {
                skipped.append("\(file): not found or not readable"); continue
            }
            let backup = URL(fileURLWithPath: url.path + backupSuffix)
            if !fm.fileExists(atPath: backup.path) { try? data.write(to: backup, options: .atomic) }
            let name = file.lowercased()
            var doc = IniDocument(text: text.text, cfgLines: name.hasSuffix(".cfg"), xml: name.hasSuffix(".xml"))
            for e in group {
                if let s = doc.settings.first(where: { $0.section.caseInsensitiveCompare(e.section) == .orderedSame
                                                       && $0.key.caseInsensitiveCompare(e.key) == .orderedSame }) {
                    if s.value != e.value { doc.set(line: s.line, to: e.value) }
                    wrote += 1
                } else if doc.xml {
                    skipped.append("\(file): no \(e.key)")
                } else {
                    doc.add(section: e.section, key: e.key, value: e.value); wrote += 1
                }
            }
            if let out = text.data(doc.text), out != data { try? out.write(to: url, options: .atomic) }
        }
        return (wrote, skipped)
    }

    /// "Game's own": puts every backed-up file back exactly as it was (the backup is kept so a
    /// later choice still starts from the original).
    @discardableResult
    static func restore(_ edits: [Edit], drive: URL = GraphicsPresets.drive) -> Int {
        var n = 0
        for file in Set(edits.filter(safe).map(\.file)) {
            let url = drive.appendingPathComponent(file)
            let backup = URL(fileURLWithPath: url.path + backupSuffix)
            if let data = try? Data(contentsOf: backup), (try? data.write(to: url, options: .atomic)) != nil { n += 1 }
        }
        return n
    }

    /// Both tiers' edits, so "Game's own" restores every file either one touched.
    static func allEdits(_ p: Preset) -> [Edit] { p.recommended.edits + p.faster.edits }

    /// The one entry point the picker and the launch call. `tier` nil = Game's own.
    /// Sets the entry's Madeira-side switches (and clears them for Game's own), then the file.
    static func apply(_ tier: Tier?, preset p: Preset, entry: inout LibraryEntry) {
        guard enabled else { return }
        if let tier {
            let c = p.choice(tier)
            entry.metalFXUpscale = c.metalFXUpscale
            entry.frameGeneration = c.frameGeneration   // clash guard: the preset owns both, never two frame generators
            if let r = c.resolution { entry.resolution = r }
            let r = write(c.edits)
            LogStore.shared.log("[preset] game=\(entry.title) tier=\(tier.rawValue) wrote \(r.wrote) keys" +
                                (r.skipped.isEmpty ? "" : "; skipped: " + r.skipped.joined(separator: " | ")) +
                                " (env.MADEIRA_GRAPHICS_PRESETS = 0 turns this off)")
        } else {
            entry.metalFXUpscale = nil
            entry.frameGeneration = nil
            let n = restore(allEdits(p))
            LogStore.shared.log("[preset] game=\(entry.title) tier=own restored \(n) files")
        }
    }

    /// At launch: the game may have rewritten its file, so the chosen tier's keys go in again,
    /// and the settings files the game has are listed in the log (this is the iPad dump that
    /// tells us the real keys; no values are changed by it).
    static func atLaunch(entry: LibraryEntry) {
        guard let p = preset(forSteamAppID: entry.steamAppID) else { return }
        if let t = entry.graphicsPreset.flatMap(Tier.init(rawValue:)) { _ = write(p.choice(t).edits) }
        let folder = GameIniFiles.gameFolder(relativePath: entry.relativePath, isDirectory: false)
        var files = GameConfigFolders.files(drive: drive, gameFolder: folder)
        for dir in p.dumpFolders {
            guard let walker = FileManager.default.enumerator(atPath: drive.appendingPathComponent(dir).path) else { continue }
            while let inside = walker.nextObject() as? String {
                if inside.split(separator: "/").count > 3 { walker.skipDescendants(); continue }
                if GameIniFiles.isSettingsFile(inside, anyXML: true) { files.append(dir + "/" + inside) }
            }
        }
        for file in files.prefix(12) {
            guard let data = try? Data(contentsOf: drive.appendingPathComponent(file)),
                  let text = IniFileText(data: data) else { continue }
            let name = file.lowercased()
            let doc = IniDocument(text: text.text, cfgLines: name.hasSuffix(".cfg"), xml: name.hasSuffix(".xml"))
            let keys = doc.settings.prefix(60).map { "\($0.section)/\($0.key)=\($0.value)" }.joined(separator: " ")
            LogStore.shared.log("[preset-dump] \(file) (\(doc.settings.count) settings): \(keys)")
        }
    }
}
