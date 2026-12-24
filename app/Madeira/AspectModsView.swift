// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  Game details › Mods: the aspect ratio card, for a game the list has a mod for (AspectMods.swift). Add
//  downloads the mod, checks it and installs it at the game's size; then the card offers the new size when the
//  game's Resolution was changed, the listed version when that changed, and Remove, which asks first.
//

import SwiftUI

struct AspectCard: View {
    let game: ModGame
    let mod: AspectMod
    let commit: String
    /// The mod as installed in this game, if it is.
    let record: ModRecord?
    let store: URL
    let blocked: Bool
    @Binding var problem: Error?
    /// Asks, then removes (the page's own dialog).
    let remove: () -> Void
    @ObservedObject private var busy = BepInExBusy.shared

    /// env.MADEIRA_ASPECT_MODS = 0 in the global settings file hides the card (a mod already added then shows in
    /// the list below, with its switch and Remove).
    static var on: Bool { MadeiraConfig.flag("MADEIRA_ASPECT_MODS") }   // 0: no aspect ratio card on the Mods page

    private var installed: Bool { record?.enabled == true }
    private var step: BepInExStep? { busy.aspect[game.id] }
    /// The game's size, when the mod has another one in its settings file.
    private var newSize: String? {
        guard installed, let size = record?.aspect?.size, let (w, h) = AspectMods.pixels(game.screen), size != "\(w)x\(h)" else { return nil }
        return "\(w)x\(h)"
    }
    private static func shown(_ size: String) -> String { size.replacingOccurrences(of: "x", with: "×") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "aspectratio.fill").font(.title2).foregroundStyle(.blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Aspect ratio mod").font(.headline)
                        if installed {
                            Text("Installed").font(.caption2.bold()).foregroundStyle(.green)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.green.opacity(0.18), in: Capsule())
                        }
                    }
                    if installed, let size = record?.aspect?.size {
                        Text("Set to \(Self.shown(size)). Loads when you start this game.").font(.caption).foregroundStyle(.secondary)
                    } else if installed {
                        Text("Loads automatically when you start this game.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Made to fit this game to screens that aren't 16:9.").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("By \(mod.author)").font(.caption).foregroundStyle(.secondary)
                    ForEach(mod.notes ?? [], id: \.self) { note in
                        Self.note(note).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            if let step {
                HStack(spacing: 10) {
                    ProgressView()
                    switch step {
                    case .downloading: Text("Downloading the mod…").font(.subheadline)
                    case .installing: Text("Installing…").font(.subheadline)
                    }
                }
            } else {
                if !installed {
                    Button(action: add) { Text("Add Aspect Ratio Mod").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).tint(.blue)
                        .padRow("mods-aspect-add", when: !blocked, press: add)
                } else if record?.aspect?.sha256 != mod.sha256 {
                    Button(action: add) { Text("Update").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).tint(.blue)
                        .padRow("mods-aspect-update", when: !blocked, press: add)
                } else if let newSize {
                    Button(action: resize) { Text("Change to \(Self.shown(newSize))").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).tint(.blue)
                        .padRow("mods-aspect-size", when: !blocked, press: resize)
                }
                if record != nil {
                    Button(action: remove) { Text("Remove").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered).tint(.gray)
                        .padRow("mods-aspect-remove", when: !blocked, press: remove)
                }
            }
        }
        .padding(.vertical, 4)
        .disabled(blocked)
        if let url = AspectMods.page(mod, commit: commit) {
            Link(destination: url) { Label("Mod page", systemImage: "safari") }
        }
    }

    /// What the player has to do for this mod to work (gen-aspect-mods.py picks which mods have which).
    @ViewBuilder private static func note(_ key: String) -> some View {
        switch key {
        case "set-window-mode": Text("Set the game to Windowed in its own settings first. It won't start in full screen with this mod.")
        case "launcher-1920x1080-high": Text("In the game's launcher, choose 1920x1080 and set Render Resolution to High.")
        case "press-f9-to-zoom": Text("Press F9 in the game to turn its zoom on or off.")
        default: EmptyView()
        }
    }

    /// Runs `work` away from the main thread; nothing else on the page runs beside it, and it goes on when the
    /// player leaves the page (BepInExBusy).
    private func run(_ first: BepInExStep, _ what: String, _ work: @escaping () async throws -> Void) {
        guard !blocked, busy.mods[game.id] == nil else { return }
        let busy = busy, id = game.id, name = mod.id
        busy.mods[id] = "aspect"
        busy.aspect[id] = first
        problem = nil
        Task { @MainActor in
            var failure: Error?
            do { try await work() } catch { failure = error }
            LogStore.shared.log("[aspect-mods] \(what) \(name): \(failure.map { "failed: \($0.localizedDescription)" } ?? "done")")
            problem = failure
            busy.aspect[id] = nil
            busy.mods[id] = nil   // the page reloads its list when this clears
        }
    }

    private func add() {
        let mod = mod, commit = commit, game = game, store = store, busy = busy
        run(.downloading, "add") { @MainActor in
            let zip = try await ModInstaller.downloadAspect(mod, commit: commit)
            defer { try? FileManager.default.removeItem(at: zip) }
            busy.aspect[game.id] = .installing
            try await Task.detached { try ModInstaller.installAspect(mod, zip: zip, game: game, store: store) }.value
        }
    }

    private func resize() {
        let mod = mod, game = game, store = store
        run(.installing, "size") { try await Task.detached { try AspectMods.resize(mod, game: game, store: store) }.value }
    }
}
