// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import SwiftUI

// Game Jolt games (docs/GAMEJOLT.md): Settings › Game Jolt › Add a game takes a game's
// link, reads its Windows downloads from Game Jolt's website API (GameJoltAPI.swift),
// downloads the best one (a .zip or .7z unpacks into C:\gamejolt\<title>, a lone .exe goes
// there as it is) and adds the game to the library (under Other games). Only games anyone
// can download: there is no sign-in, and Game Jolt's own client is not used. An installer
// is not handled: the download must be the game itself. The download is one foreground
// task (not paused for game sessions). `env.MADEIRA_GAMEJOLT = 0` turns it all off.
// Log tag: [gamejolt] (game ids, counts and short reason codes).

struct GameJoltInstalledGame: Codable, Identifiable, Sendable {
    var id: Int
    var title: String
    var folder: String
    var launchExe: String
    var buildID: Int
    var version: String
    var installBytes: Int64
    /// (store-update-keep) When its files were complete: what is newer is the player's.
    var installedAt: Date? = nil
    var programPath: String { folder + "/" + launchExe }
}

@MainActor final class GameJoltLibrary: ObservableObject {
    static let shared = GameJoltLibrary()
    /// Off with `env.MADEIRA_GAMEJOLT = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_GAMEJOLT", default: true) }

    @Published private(set) var installed: [Int: GameJoltInstalledGame] = [:]
    @Published private(set) var status: String?
    @Published private(set) var busy = false
    @Published private(set) var fraction: Double = 0
    @Published var failure: String?

    private static let installRoot = "gamejolt"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var installedURL: URL { support.appendingPathComponent("gamejolt-installed.json") }
    private static var downloadsFolder: URL { support.appendingPathComponent("gamejolt-downloads", isDirectory: true) }
    private var task: Task<Void, Never>?

    private init() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([Int: GameJoltInstalledGame].self, from: data) else { return }
        if ItchLibrary.updateKeep { for record in records.values { ItchKeep.recover(LibraryModel.drive.appendingPathComponent(record.folder, isDirectory: true)) } }
        installed = records.filter { FileManager.default.fileExists(atPath: LibraryModel.drive.appendingPathComponent($0.value.programPath).path) }
    }

    private func writeInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(installed).write(to: Self.installedURL, options: .atomic)
    }

    /// Adds (or updates) the game at a Game Jolt link.
    func add(link: String) {
        guard !busy else { return }
        guard let id = GameJoltFormat.gameID(link: link) else { failure = GameJoltAPIError.badLink.localizedDescription; return }
        failure = nil; busy = true; fraction = 0; status = "Looking up the game…"
        task = Task { await run(id) }
    }

    func cancel() { task?.cancel() }

    private func run(_ id: Int) async {
        defer { busy = false; status = nil; task = nil }
        var fetched: URL?, made: URL?   // (itch-download-safe) the archive; a first install's folder, when it was not there before
        do {
            let game = try await GameJoltAPI.shared.game(id: id)
            guard let build = GameJoltFormat.choose(game.builds) else { throw GameJoltAPIError.noWindowsBuild }
            let name = build.filename.lowercased()
            let isExe = name.hasSuffix(".exe")
            let fm = FileManager.default
            let keep = ItchLibrary.updateKeep, old = keep ? installed[id] : nil
            let plain = Self.installRoot + "/" + ItchLibrary.safeName(game.title)
            // Another installed game with the same title has this folder: this one gets its own.
            let taken = keep && installed.values.contains { $0.id != id && $0.folder.caseInsensitiveCompare(plain) == .orderedSame }
            let folder = old?.folder ?? (taken ? plain + " (\(id))" : plain)
            let target = LibraryModel.drive.appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: Self.downloadsFolder, withIntermediateDirectories: true)
            let archive = Self.downloadsFolder.appendingPathComponent("\(id)-\(build.id)." + ((build.filename as NSString).pathExtension.isEmpty ? "bin" : (build.filename as NSString).pathExtension))
            let resumeFile = Self.downloadsFolder.appendingPathComponent("\(id).resume")
            if let free = ItchLibrary.freeSpace(at: URL.documentsDirectory), build.size > 0 {
                let needed = build.size * (isExe ? 1 : 3) - min(build.size, ItchDownloadSafe.fetched(archive, resumeFile: resumeFile)) - free
                if needed > 0 { throw ItchInstallError.diskSpace(needed: needed) }
            }
            if !ItchDownloadSafe.on { try? fm.removeItem(at: archive) }
            fetched = archive
            status = "Downloading \(game.title)…"
            ItchLog.event("[gamejolt] download start id=\(id) build=\(build.id) bytes=\(build.size)")
            let request = try await GameJoltAPI.shared.downloadRequest(build: build.id)
            let transfer = ItchTransfer(destination: archive, resumeFile: resumeFile) { done, total in
                Task { @MainActor in
                    let total = total > 0 ? total : UInt64(max(0, build.size))
                    GameJoltLibrary.shared.fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
                }
            }
            // Whole since a Cancel during unpacking: not downloaded again.
            if !fm.fileExists(atPath: archive.path) { try await transfer.run(request) }
            try Task.checkCancellation()
            status = "Unpacking…"
            let title = game.title
            if ItchDownloadSafe.on, installed[id] == nil, !fm.fileExists(atPath: target.path) { made = target }
            defer { if keep { ItchKeep.undo(target) } }   // (store-update-keep) nothing is there once finish() ran
            let unpacking = Task.detached(priority: .userInitiated) { () throws -> Int64 in
                if keep { ItchKeep.recover(target) }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let unpacked = try ItchArchive.unpackAny(archive, to: target, keepOld: keep) {
                    let nested = ItchProgram.find(in: target, title: title) == nil
                    if !nested || !ItchDownloadSafe.canWait(archive) { try? fm.removeItem(at: archive) }
                    if nested {
                        let inner = try ItchArchive.unpackInner(in: target)
                        try? fm.removeItem(at: archive)
                        if inner.rar { throw ItchInstallError.innerRar }
                        return Int64(unpacked - min(unpacked, inner.removed) + inner.unpacked)
                    }
                    return Int64(unpacked)
                }
                guard isExe else { throw ItchArchiveError.notZip }
                // An installer is not handled: the download must be the game.
                if ItchSetup.kind(of: archive, fileName: build.filename) != nil { throw ItchInstallError.unsupportedFile(build.filename) }
                let staging = target.deletingLastPathComponent().appendingPathComponent("." + target.lastPathComponent + ".unpacking", isDirectory: true)
                try? fm.removeItem(at: staging)
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                try fm.moveItem(at: archive, to: staging.appendingPathComponent(ItchLibrary.safeName(build.filename)))
                try ItchKeep.replace(target, with: staging, keepOld: keep)
                return build.size
            }
            // A detached task does not hear Cancel on its own.
            let bytes = try await withTaskCancellationHandler { try await unpacking.value } onCancel: { unpacking.cancel() }
            guard let program = await Task.detached(priority: .utility, operation: { ItchProgram.find(in: target, title: title) }).value else {
                throw ItchInstallError.noProgram
            }
            var record = GameJoltInstalledGame(id: id, title: title, folder: folder, launchExe: program, buildID: build.id,
                                               version: build.version, installBytes: bytes)
            if keep {
                record.installedAt = Date()
                let kept = await Task.detached(priority: .userInitiated) { ItchKeep.finish(target, installed: old?.installedAt, oldProgram: old?.launchExe) }.value
                if kept > 0 { ItchLog.event("[gamejolt] kept id=\(id) files=\(kept)") }
            }
            let previous = installed[id]?.programPath
            installed[id] = record
            writeInstalled()
            await LibraryModel.shared.upsertGameJolt(title: title, programPath: record.programPath, previous: GameMover.keepsSettings ? previous : nil, installBytes: bytes, cover: game.cover)
            ItchLog.event("[gamejolt] download done id=\(id) bytes=\(bytes)")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if let made { try? FileManager.default.removeItem(at: made) }
                ItchLog.event("[gamejolt] cancelled id=\(id)")
                return
            }
            // A file that does not unpack is downloaded anew; one that found no room is kept.
            let useless = (error as? ItchArchiveError).map { $0.reason != "damaged-write" } ?? (error as? ItchInstallError).map { $0.reason != "disk-space" } ?? false
            if ItchDownloadSafe.on, useless, let fetched { try? FileManager.default.removeItem(at: fetched) }
            failure = error.localizedDescription
            let reason = (error as? GameJoltAPIError)?.reason ?? (error as? ItchInstallError)?.reason ?? (error as? URLError).map { "url-\($0.code.rawValue)" } ?? "error"
            ItchLog.event("[gamejolt] failed id=\(id) reason=\(reason)")
        }
    }

    func uninstall(_ id: Int) {
        guard let record = installed[id], !busy else { return }
        installed[id] = nil
        writeInstalled()
        LibraryModel.shared.removeGameJolt(programPath: record.programPath)
        let folder = LibraryModel.drive.appendingPathComponent(record.folder, isDirectory: true)
        Task.detached(priority: .utility) { ItchKeep.remove(folder) }
        ItchLog.event("[gamejolt] uninstalled id=\(id)")
    }
}

/// Settings › Game Jolt: paste a game's link to add it.
struct GameJoltSettingsSection: View {
    @ObservedObject private var library = GameJoltLibrary.shared
    @State private var link = ""

    var body: some View {
        Section {
            TextField("Game link (gamejolt.com/games/…)", text: $link)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            if library.busy {
                if let status = library.status { Text(status).foregroundStyle(.secondary) }
                ProgressView(value: library.fraction)
                Button("Cancel", role: .cancel) { library.cancel() }
            } else {
                Button { library.add(link: link); link = "" } label: { Label("Add a game", systemImage: "plus.circle") }
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let failure = library.failure { Text(failure).foregroundStyle(.red) }
            ForEach(library.installed.values.sorted { $0.title < $1.title }) { game in
                HStack {
                    Text(game.title)
                    Spacer()
                    Button("Uninstall", role: .destructive) { library.uninstall(game.id) }.disabled(library.busy)
                }
            }
        } header: {
            Text("Game Jolt")
        } footer: {
            Text("Paste a game's address from gamejolt.com. Madeira downloads its free Windows build and adds it under Other games. Game Jolt has no sign-in here, and games that only come as an installer are not supported yet.")
        }
    }
}
