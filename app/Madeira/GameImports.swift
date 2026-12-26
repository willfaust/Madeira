// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 camhawk
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// (game-import) Add a Game › Import a Folder or ZIP: the list of imports and its page. The copying is in
// GameImportCore.swift. The queue and its page are after Playport's (legal/PLAYPORT.txt), brought to Madeira by
// intraducine in willfaust/Madeira#478.
//
// One import runs at a time. A game that starts pauses it, and it goes on when the game has ended. In the
// background it keeps going as long as Madeira may run (background-download minutes), then pauses.
// Off: env.MADEIRA_GAME_IMPORT = 0. Log tag: [game-import] (counts and states only, no names).

import SwiftUI
import UniformTypeIdentifiers

@MainActor final class GameImports: ObservableObject {
    /// Add a Game can copy a game's folder or .zip from Files into Madeira. 0: no Import row, as in 0.3.13.
    nonisolated static let on = MadeiraConfig.flag("MADEIRA_GAME_IMPORT")
    static let shared = GameImports()

    enum State: String, Codable { case waiting, importing, paused, waitingForGame, done }
    struct Job: Codable, Identifiable {
        var id = UUID()
        var name: String
        var bookmark: Data
        /// The Games folder it goes into, relative to drive_c: "Games" or "External/<drive>/Games".
        var games: String
        var folder: String
        var state = State.waiting
        var error: String?
        /// The library entry made for it; nil when Madeira could not tell which program starts the game.
        var entry: UUID?
        var place: String { games + "/" + folder }
    }

    @Published private(set) var jobs: [Job] = []
    /// How far the running import is, 0 to 1.
    @Published private(set) var fraction = 0.0
    @Published var error: String?
    private var active: (id: UUID, task: Task<Void, Never>)?
    private var watching: Task<Void, Never>?
    private var hold: BackgroundRun.Token?
    private var pausedForBackground: UUID?
    /// The saved list could not be read: it is left as it is, and nothing is added.
    private var unreadable = false

    private static var file: URL { LibraryModel.documents.appendingPathComponent("madeira-imports.json") }
    private var busy: Bool { ItchLibrary.shared.sessionRunning }

    private init() {
        if let data = try? Data(contentsOf: Self.file) {
            if let saved = try? JSONDecoder().decode([Job].self, from: data) { jobs = saved } else { unreadable = true }
        }
        // Madeira was closed in the middle: Resume goes on from the files that are there.
        for i in jobs.indices where jobs[i].state != .done { jobs[i].state = .paused }
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredBackground() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        }
    }

    // MARK: the list

    func add(_ source: URL, games: String) {
        guard !unreadable else { error = L("The list of imports could not be read, so nothing can be added to it."); return }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        do {
            let zip = GameImportPlan.isZip(source)
            var job = Job(name: source.lastPathComponent, bookmark: try source.bookmarkData(), games: games, folder: "")
            let picked = source.resolvingSymlinksInPath().standardizedFileURL.path
            if !zip, LibraryModel.drive.path == picked || LibraryModel.drive.path.hasPrefix(picked + "/")
                || ExternalDrives.shared.roots.contains(where: { $0.path == picked || $0.path.hasPrefix(picked + "/") }) {
                throw LibraryError.message(L("Choose one game's own folder, not a whole drive."))
            }
            if !zip, let place = LibraryModel.relativeToDrive(source) {
                // Already where Madeira can start it: nothing to copy.
                job.games = (place as NSString).deletingLastPathComponent
                job.folder = (place as NSString).lastPathComponent
                jobs.append(job)
                finish(job.id, at: source)
                save()
                return
            }
            let there = (try? FileManager.default.contentsOfDirectory(atPath: ExternalDrives.nativeURL(games).path)) ?? []
            job.folder = GameImporter.freeName(zip ? source.deletingPathExtension().lastPathComponent : source.lastPathComponent,
                                               taken: there + jobs.filter { $0.games == games && $0.state != .done }.map(\.folder))
            jobs.append(job)
            save()
            startNext()
        } catch { self.error = error.localizedDescription }
    }

    func resume(_ id: UUID) {
        guard let i = index(id), jobs[i].state == .paused, active?.id != id else { return }
        jobs[i].state = .waiting; jobs[i].error = nil
        save()
        startNext()
    }

    func pause(_ id: UUID) {
        guard let i = index(id), jobs[i].state != .done else { return }
        jobs[i].state = .paused
        if active?.id == id { active?.task.cancel() }
        save()
    }

    /// Takes an import off the list. What it copied so far goes; a finished game and the source stay.
    func remove(_ id: UUID) {
        guard let i = index(id) else { return }
        let job = jobs.remove(at: i)
        save()
        guard job.state != .done else { return }
        let running = active?.id == id ? active?.task : nil
        running?.cancel()
        Task {
            await running?.value
            guard let games = try? ExternalDrives.nativeURL(job.games, write: true) else { return }
            let stage = Self.stage(job, games: games)
            await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stage) }.value
        }
    }

    /// The program the player picked for a game Madeira could not tell it for.
    func chose(_ entry: LibraryEntry, for id: UUID) {
        guard let i = index(id) else { return }
        jobs[i].entry = entry.id
        save()
    }

    private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }

    private func save() {
        guard !unreadable else { return }
        do { try JSONEncoder().encode(jobs).write(to: Self.file, options: .atomic) } catch { self.error = error.localizedDescription }
    }

    // MARK: the running import

    private nonisolated static func stage(_ job: Job, games: URL) -> URL {
        games.appendingPathComponent(".madeira-import/" + job.id.uuidString, isDirectory: true)
    }

    private func startNext() {
        guard active == nil, let i = jobs.firstIndex(where: { $0.state == .waiting }) else { return }
        if busy {
            for i in jobs.indices where jobs[i].state == .waiting { jobs[i].state = .waitingForGame }
            save(); watch()
            return
        }
        jobs[i].state = .importing
        fraction = 0
        save()
        let job = jobs[i]
        LogStore.shared.log("[game-import] started zip=\(job.name.lowercased().hasSuffix(".zip") ? 1 : 0) external=\(job.games.hasPrefix("External/") ? 1 : 0)")
        active = (job.id, Task { await run(job) })
        watch()
    }

    private func run(_ job: Job) async {
        let since = Date()
        do {
            var stale = false
            let source = try URL(resolvingBookmarkData: job.bookmark, bookmarkDataIsStale: &stale)
            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }
            if stale, let fresh = try? source.bookmarkData(), let i = index(job.id) { jobs[i].bookmark = fresh }
            let copying = Task.detached(priority: .utility) { () throws -> URL in
                let games = try ExternalDrives.nativeURL(job.games, write: true)
                try FileManager.default.createDirectory(at: games, withIntermediateDirectories: true)
                let importer = GameImporter(source: source, stage: Self.stage(job, games: games), games: games, folder: job.folder,
                                            freeSpace: { ItchLibrary.freeSpace(at: $0) })
                var shown = Date.distantPast
                let final = try importer.run { done, total in
                    guard Date().timeIntervalSince(shown) >= 0.3 else { return }
                    shown = Date()
                    let part = total == 0 ? 0 : Double(done) / Double(total)
                    Task { @MainActor in if GameImports.shared.active?.id == job.id { GameImports.shared.fraction = part } }
                }
                // Goes only when no other import is in it.
                rmdir(games.appendingPathComponent(".madeira-import").path)
                return final
            }
            let final = try await withTaskCancellationHandler { try await copying.value } onCancel: { copying.cancel() }
            finish(job.id, at: final)
            LogStore.shared.log("[game-import] done seconds=\(Int(Date().timeIntervalSince(since))) program=\(index(job.id).map { jobs[$0].entry != nil ? 1 : 0 } ?? 0)")
        } catch {
            // Paused, set aside for a game, or stopped by an error; what is copied stays for the next try.
            if let i = index(job.id), jobs[i].state == .importing {
                jobs[i].state = .paused
                if !(error is CancellationError) { jobs[i].error = error.localizedDescription }
            }
            LogStore.shared.log("[game-import] stopped cancelled=\(error is CancellationError ? 1 : 0) kind=\(Self.kind(error))")
        }
        active = nil
        save()
        // A Resume pressed while this one was still stopping.
        startNext()
        if active == nil { endHold() }
    }

    private static func kind(_ error: Error) -> String {
        if let known = error as? ItchArchiveError { return known.reason }
        if let known = error as? GameImportError { return String(String(describing: known).prefix { $0 != "(" }) }
        return (error as NSError).domain + "-" + String((error as NSError).code)
    }

    /// The game is in place: add it to the library when it is clear which program starts it.
    private func finish(_ id: UUID, at folder: URL) {
        guard let i = index(id) else { return }
        jobs[i].state = .done; jobs[i].error = nil
        guard let program = ItchProgram.find(in: folder, title: jobs[i].folder),
              var entry = try? LibraryModel.inspect(folder.appendingPathComponent(program)) else { return }
        if let known = LibraryModel.shared.entries.first(where: { $0.relativePath.caseInsensitiveCompare(entry.relativePath) == .orderedSame }) {
            jobs[i].entry = known.id
            return
        }
        entry.title = jobs[i].folder
        LibraryModel.shared.save(entry)
        jobs[i].entry = entry.id
    }

    // MARK: games and the background

    /// Looks every few seconds, while an import runs or waits, whether a game has started or ended.
    private func watch() {
        guard watching == nil else { return }
        watching = Task {
            while !Task.isCancelled, active != nil || jobs.contains(where: { $0.state == .waitingForGame }) {
                try? await Task.sleep(for: .seconds(2))
                if busy {
                    if let id = active?.id, let i = index(id), jobs[i].state == .importing {
                        jobs[i].state = .waitingForGame
                        active?.task.cancel()
                        save()
                    }
                } else if active == nil, jobs.contains(where: { $0.state == .waitingForGame }) {
                    for i in jobs.indices where jobs[i].state == .waitingForGame { jobs[i].state = .waiting }
                    startNext()
                }
            }
            watching = nil
        }
    }

    private func enteredBackground() {
        guard active != nil, hold == nil else { return }
        hold = BackgroundRun.shared.beginTask("game import") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let id = self.active?.id { self.pausedForBackground = id; self.pause(id) }
                self.endHold()
            }
        }
    }

    private func becameActive() {
        endHold()
        guard let id = pausedForBackground else { return }
        pausedForBackground = nil
        guard let i = index(id), jobs[i].state == .paused else { return }
        // It may still be stopping; run() starts the next one when it has.
        jobs[i].state = .waiting
        save()
        startNext()
    }

    private func endHold() {
        guard let token = hold else { return }
        hold = nil
        BackgroundRun.shared.endTask(token)
    }
}

/// Add a Game's row for it.
struct GameImportRow: View {
    var select: (LibraryEntry) -> Void
    var body: some View {
        Section {
            NavigationLink { GameImportsView(select: select) } label: {
                Label("Import a Folder or ZIP", systemImage: "square.and.arrow.down.on.square")
            }
        } footer: {
            Text("Copies a game you have in Files into Madeira.")
        }
    }
}

struct GameImportsView: View {
    var select: (LibraryEntry) -> Void
    @ObservedObject private var imports = GameImports.shared
    @ObservedObject private var drives = ExternalDrives.shared
    @ObservedObject private var library = LibraryModel.shared
    @State private var picking = false
    @State private var games = "Games"
    @State private var removing: GameImports.Job?

    var body: some View {
        List {
            Section {
                if !drives.folders.isEmpty {
                    Picker("Copy to", selection: $games) {
                        Text(ExternalDrives.thisDevice).tag("Games")
                        ForEach(drives.folders) { drive in Text(drive.name).tag("External/\(drive.name)/Games") }
                    }
                }
                Button { picking = true } label: { Label("Choose a Folder or ZIP", systemImage: "folder.badge.plus") }
            } footer: {
                Text("Choose a game's whole folder, or a ZIP of it. Your copy stays where it is. An installer isn't run.")
            }
            ForEach(imports.jobs) { job in
                Section { row(job) } header: { Text(job.name) }
            }
        }
        .navigationTitle("Import a Game")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder, .zip]) { result in
            switch result {
            case .success(let url): imports.add(url, games: games)
            case .failure(let error): imports.error = error.localizedDescription
            }
        }
        .alert("Import a Game", isPresented: Binding(get: { imports.error != nil }, set: { if !$0 { imports.error = nil } })) {
            Button("OK", role: .cancel) { imports.error = nil }
        } message: { Text(imports.error ?? "") }
        .confirmationDialog("Cancel this import?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { job in
            Button("Cancel Import", role: .destructive) { imports.remove(job.id) }
            Button("Keep", role: .cancel) {}
        } message: { _ in Text("What was copied so far is deleted. The game you picked stays where it is.") }
    }

    @ViewBuilder private func row(_ job: GameImports.Job) -> some View {
        switch job.state {
        case .importing:
            ProgressView(value: min(max(imports.fraction, 0), 1)) { Text("Copying…") }
            Button("Pause") { imports.pause(job.id) }
        case .waiting:
            Text("Waiting for the import before it").foregroundStyle(.secondary)
            Button("Pause") { imports.pause(job.id) }
        case .waitingForGame:
            Text("Paused until the game you're playing ends").foregroundStyle(.secondary)
        case .paused:
            if let error = job.error { Text(error).foregroundStyle(.red) } else { Text("Paused").foregroundStyle(.secondary) }
            Button("Resume") { imports.resume(job.id) }
        case .done:
            if let entry = library.entries.first(where: { $0.id == job.entry }) {
                Button("Open \(entry.title)") { select(entry) }
            } else if let folder = try? ExternalDrives.nativeURL(job.place) {
                Text("Copied. Madeira can't tell which program starts this game.").foregroundStyle(.secondary)
                NavigationLink("Choose the Program") {
                    ExecutableBrowser(folder: folder) { entry in imports.chose(entry, for: job.id); select(entry) }
                }
            } else {
                Text("Copied. Connect its drive to open it.").foregroundStyle(.secondary)
            }
            Button("Remove from This List") { imports.remove(job.id) }
        }
        if job.state != .done { Button("Cancel Import", role: .destructive) { removing = job } }
    }
}
