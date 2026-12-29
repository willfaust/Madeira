// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  Game details › Mods: the page. The installed mods, each with a switch and Remove,
//  and Add a Mod (a file or a folder, both copied in by the picker). Adding opens a
//  sheet that shows each step as it happens and cannot be swiped away while it
//  works (the old Mods sheet flashed shut): copying, unpacking, a FOMOD installer's
//  pages, "Installs into:", then installing. It closes only with its own buttons.
//  The work itself is ModsArchive.swift and ModsCore.swift.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ModsPage: View {
    let game: ModGame
    @State private var mods: [ModRecord] = []
    @State private var picker: ModPicker?
    @State private var picked: (URL, Bool)?
    @State private var installing: ModInstallRequest?
    @State private var removing: ModRecord?
    /// The mod being turned on or off; like the card's work it outlives this page, so that nothing runs beside it.
    private var working: String? { busy.mods[game.id] }
    @State private var problem: Error?
    @State private var iniNote = false
    @State private var repaired = false
    /// The card's download/install in flight for this game; it outlives this page (BepInExBusy).
    @ObservedObject private var busy = BepInExBusy.shared
    private var bepinexStep: BepInExStep? { busy.steps[game.id] }

    /// The one-tap BepInEx card. env.MADEIRA_BEPINEX_BUTTON = 0 in the global settings file hides it
    /// (a BepInEx already installed then shows as a mod in the list, with Remove).
    private var showsBepInExCard: Bool { MadeiraConfig.flag("MADEIRA_BEPINEX_BUTTON") }   // 0: no BepInEx card on the Mods page
    /// BepInEx 5 (the pinned release) loads in 64-bit Mono Unity games, with the program in the game's folder:
    /// UnityPlayer.dll or a *_Data folder, no GameAssembly.dll (IL2CPP needs BepInEx 6).
    private var looksLikeMonoUnity: Bool {
        if game.program?.contains("/") == true || game.program?.contains("\\") == true { return false }
        let names = ModLayout.names(game.gameFolder).map { $0.lowercased() }
        return (names.contains("unityplayer.dll") || names.contains { $0.hasSuffix("_data") }) && !names.contains("gameassembly.dll")
    }
    /// (aspect-mods) The listed mod for this game, when its files fit this edition of it.
    @State private var aspect: AspectMod?
    private var listed: [ModRecord] {
        let mods = aspect == nil ? mods : mods.filter { $0.aspect == nil }
        return showsBepInExCard ? mods.filter { !BepInExLoader.isLoader($0) } : mods
    }

    private var store: URL { ModInstaller.store(game.id) }
    private var removingName: String { removing?.name ?? "" }
    /// A game right in drive_c has no folder of its own to put mods in.
    private var hasFolder: Bool {
        game.gameFolder.standardizedFileURL.path != game.drive.standardizedFileURL.path
    }

    var body: some View {
        if showsBepInExCard {
            Section {
                bepinexCard
            } footer: {
                if BepInExLoader.loader(in: mods) == nil {
                    Text("Downloads the official 64-bit release into this game's folder. You can remove it later.")
                }
            }
            .disabled(!hasFolder)
        }
        if let aspect, let commit = AspectMods.list?.commit {
            Section {
                AspectCard(game: game, mod: aspect, commit: commit, record: AspectMods.installed(in: mods), store: store,
                           blocked: working != nil || bepinexStep != nil, problem: $problem) { removing = AspectMods.installed(in: mods) }
            } footer: {
                Text("Made by other players and downloaded from their GitHub project. Madeira hasn't tested every one: if the game stops starting, remove it here.")
            }
        }
        WCPSection(game: game)   // wcp-import: hidden with env.MADEIRA_WCP_IMPORT = 0
        Section {
            if listed.isEmpty {
                Text("Mods add to or change a game's files. Add one below; you can turn it off or remove it at any time, and the game's own files come back.")
                    .foregroundStyle(.secondary)
            }
            ForEach(listed) { mod in row(mod) }
        } header: {
            Text("Installed")
        } footer: {
            if listed.count > 1 { Text("When two mods change the same file, the one added later wins.") }
        }
        .navigationTitle("Mods")
        .onAppear(perform: reload)
        .onChange(of: busy.steps[game.id]) { _, step in if step == nil { reload() } }
        .onChange(of: busy.aspect[game.id]) { _, step in if step == nil { reload() } }
        .onChange(of: busy.installSheet) { _, game in if game == nil { reload() } }   // (mod-install-direct)
        Section {
            Button { choose(.file) } label: { Label("Choose a File", systemImage: "doc.zipper") }
                .padRow("mods-choose-a-file", when: hasFolder && working == nil && bepinexStep == nil) { choose(.file) }
                .presents(PresentOnce.on) { addSheets($0, for: .file) }
            Button { choose(.folder) } label: { Label("Choose a Folder", systemImage: "folder") }
                .padRow("mods-choose-a-folder", when: hasFolder && working == nil && bepinexStep == nil) { choose(.folder) }
                .presents(PresentOnce.on) { addSheets($0, for: .folder) }
        } header: {
            Text("Add a Mod")
        } footer: {
            Text("A .zip, .7z, .rar or .fomod file, or a folder with the mod's files in it.")
        }
        .disabled(!hasFolder || working != nil || bepinexStep != nil)
        .presents(!PresentOnce.on) { addSheets($0, for: nil) }
        .confirmationDialog(Text("Remove \(removingName)?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { mod in
            Button("Remove", role: .destructive) { change(mod) { store in try mod.aspect == nil ? store.remove(mod.id) : AspectMods.remove(mod, store: store) } }
        } message: { _ in
            Text("Its files come out of the game and the game's own files come back.")
        }
        if !hasFolder {
            Section { Text("This game has no folder of its own, so mods can't be added to it.").foregroundStyle(.secondary) }
        }
        if let problem {
            Section { ModErrorText(error: problem).foregroundStyle(.red) }
        }
        if iniNote {
            Section {
                Text("Play the game once so it makes its settings file, then turn this mod off and on again. Until then the game may not show the mod's loose files.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Choose a File / Choose a Folder: the Files picker, then the install sheet once the picker is gone.
    private func choose(_ kind: ModPicker) {
        guard ModFilePicker.on else { picker = kind; return }
        ModFilePicker.show(folder: kind == .folder) { url in
            guard let url else { return }
            let request = ModInstallRequest(source: url, folder: kind == .folder)
            if ModInstallWindow.on {
                ModInstallWindow.show(request, game: game, store: store) { notes in
                    if notes.contains("ini-missing") { iniNote = true }
                }
                return
            }
            installing = request
            // SwiftUI can drop a sheet without a word: asked for once more, and the log says so.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard installing?.id == request.id, ModInstallSheet.shown != request.id else { return }
                LogStore.shared.log("[mods] the install sheet did not open: asking again", level: .error)
                installing = nil
                try? await Task.sleep(for: .seconds(0.1))
                installing = request
            }
        }
    }

    /// The Files picker, then the install sheet, for one of the two buttons (each row carries its own, so the
    /// one that was tapped is always on screen); nil: for both.
    private func addSheets(_ row: some View, for kind: ModPicker?) -> some View {
        row
            .sheet(item: Binding(get: { kind == nil || picker == kind ? picker : nil },
                                 set: { if $0 != nil || kind == nil || picker == kind { picker = $0 } }), onDismiss: {
                // The install sheet opens once the picker has gone.
                if let pick = picked { picked = nil; installing = ModInstallRequest(source: pick.0, folder: pick.1) }
            }) { kind in
                ModDocumentPicker(folder: kind == .folder) { url in
                    if let url { picked = (url, kind == .folder) }
                    picker = nil
                }
                .ignoresSafeArea()
            }
            .sheet(item: Binding(get: { kind == nil || installing?.folder == (kind == .folder) ? installing : nil },
                                 set: { if $0 != nil || kind == nil || installing?.folder == (kind == .folder) { installing = $0 } }),
                   onDismiss: reload) { request in
                ModInstallSheet(request: request, game: game, store: store) { notes in
                    if notes.contains("ini-missing") { iniNote = true }
                }
            }
    }

    /// BepInEx: a mod loader for Unity games. Not installed: one blue button downloads the pinned release
    /// and installs it like any mod. Installed: a tag, and a grey Remove that asks first.
    @ViewBuilder private var bepinexCard: some View {
        let loader = BepInExLoader.loader(in: mods)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "puzzlepiece.extension.fill").font(.title2).foregroundStyle(.blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(verbatim: BepInExLoader.name).font(.headline)
                        if loader != nil {
                            Text("Installed").font(.caption2.bold()).foregroundStyle(.green)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.green.opacity(0.18), in: Capsule())
                        }
                    }
                    if loader != nil {
                        Text("Loads automatically when you start this game.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Mod loader for Unity games. Not installed.").font(.caption).foregroundStyle(.secondary)
                        if !looksLikeMonoUnity {
                            Text("This game doesn't look like a 64-bit Mono Unity game, so BepInEx may not work.").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
            if let step = bepinexStep {
                HStack(spacing: 10) {
                    ProgressView()
                    switch step {
                    case .downloading: Text("Downloading BepInEx…").font(.subheadline)
                    case .installing: Text("Installing BepInEx…").font(.subheadline)
                    }
                }
            } else if let loader {
                if working == loader.id { ProgressView() }
                Button { removing = loader } label: { Text("Remove").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).tint(.gray)
                    .disabled(working != nil)
                    .padRow("mods-bepinex-remove", when: hasFolder && working == nil) { removing = loader }
            } else {
                Button { addBepInEx() } label: { Text("Add BepInEx").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.blue)
                    .disabled(working != nil)
                    .padRow("mods-bepinex-add", when: hasFolder && working == nil) { addBepInEx() }
            }
        }
        .padding(.vertical, 4)
    }

    /// Downloads the pinned release, checks it against its hash and installs it, away from the main thread.
    private func addBepInEx() {
        guard bepinexStep == nil, BepInExLoader.loader(in: mods) == nil else { return }
        let busy = busy, id = game.id
        busy.steps[id] = .downloading
        problem = nil
        let folder = store, game = game
        Task { @MainActor in
            var failure: Error?
            var zip: URL?
            do {
                zip = try await ModInstaller.downloadBepInEx()
                busy.steps[id] = .installing
                let file = zip!
                try await Task.detached {
                    try ModInstaller.installBepInEx(zip: file, game: game, store: folder) { _ in }
                }.value
            } catch { failure = error }
            if let zip { try? FileManager.default.removeItem(at: zip) }
            problem = failure
            busy.steps[id] = nil   // the page reloads its list when this clears
        }
    }

    @ViewBuilder private func row(_ mod: ModRecord) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: mod.name).lineLimit(2)
                if working == mod.id, mod.enabled {
                    Text("Turning off…").font(.caption).foregroundStyle(.secondary)
                } else if working == mod.id {
                    Text("Turning on…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Installs into: \(folderName(mod.target))").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if working == mod.id { ProgressView() }
            Toggle(isOn: Binding(get: { mod.enabled }, set: { on in
                change(mod) { store in if on { try store.enable(mod.id) } else { try store.disable(mod.id) } }
            })) { Text(verbatim: mod.name) }
            .labelsHidden()
            Button { removing = mod } label: { Image(systemName: "trash").foregroundStyle(.red) }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Remove"))
        }
        .disabled(working != nil || bepinexStep != nil)
        // The whole row is the item (pad-pages): A turns the mod on or off; Remove stays touch-only.
        .padToggle("mods-on-\(mod.id)", Binding(get: { mod.enabled }, set: { on in
            change(mod) { store in if on { try store.enable(mod.id) } else { try store.disable(mod.id) } }
        }), when: working == nil && bepinexStep == nil)
    }

    /// "Data" or the game's folder, by name.
    private func folderName(_ target: String) -> String {
        target.isEmpty ? game.gameFolder.lastPathComponent : game.gameFolder.lastPathComponent + " › " + target
    }

    private func reload() {
        let now = ModStore(folder: store, game: game)
        mods = now.mods
        aspect = AspectCard.on && hasFolder ? AspectMods.mod(app: game.steamAppID).flatMap { mod in
            AspectMods.installed(in: mods) != nil || AspectMods.isRightEdition(mod, gameFolder: game.gameFolder) ? mod : nil
        } : nil
        // (mods-plan-first) A change that was cut short (Madeira was closed): the game's own files come back.
        if working == nil, bepinexStep == nil, installing == nil, busy.installSheet == nil, !repaired, let mod = now.interrupted.first {
            repaired = true
            change(mod) { try $0.disable(mod.id) }
        }
    }

    /// Turns a mod on or off, or removes it, away from the main thread; the row says what is happening.
    private func change(_ mod: ModRecord, _ work: @escaping (ModStore) throws -> Void) {
        guard working == nil else { return }
        let id = game.id
        busy.mods[id] = mod.id
        problem = nil
        let folder = store, game = game
        Task.detached {
            let store = ModStore(folder: folder, game: game)
            var failure: Error?
            do { try work(store) } catch { failure = error }
            let notes = store.notes, failed = failure
            await MainActor.run {
                BepInExBusy.shared.mods[id] = nil
                problem = failed
                if notes.contains("ini-missing") { iniNote = true }
                reload()
            }
        }
    }
}

/// What the BepInEx card is doing.
enum BepInExStep: Equatable { case downloading, installing }

/// The card's work in flight, by game: it goes on when the player leaves the page, and the page
/// shows it again (and does not offer a second install) when they come back.
@MainActor final class BepInExBusy: ObservableObject {
    static let shared = BepInExBusy()
    @Published var steps: [String: BepInExStep] = [:]
    /// (mods-plan-first) The mod a change runs for, by game.
    @Published var mods: [String: String] = [:]
    /// (aspect-mods) The aspect ratio card's own step, by game; `mods` holds "aspect" meanwhile.
    @Published var aspect: [String: BepInExStep] = [:]
    /// (mod-install-direct) The game whose install sheet is open.
    @Published var installSheet: String?
}

enum ModPicker: String, Identifiable {
    case file, folder
    var id: String { rawValue }
}

struct ModInstallRequest: Identifiable {
    let id = UUID()
    let source: URL
    let folder: Bool
}

/// The Files picker, copying what is chosen into the app (asCopy) so nothing is read
/// from a folder the app may lose access to halfway.
struct ModDocumentPicker: UIViewControllerRepresentable {
    let folder: Bool
    let done: (URL?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = Self.controller(folder: folder)
        picker.delegate = context.coordinator
        return picker
    }

    static func controller(folder: Bool) -> UIDocumentPickerViewController {
        let types: [UTType] = folder ? [.folder]
            : [.zip, .archive, .data] + ["7z", "rar", "fomod"].compactMap { UTType(filenameExtension: $0) }
        // A folder cannot be opened with asCopy (the picker crashed on Choose a Folder, Test 8):
        // it is opened in place and copied in the delegate while its access is open.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: !folder)
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(folder: folder, done: done) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let folder: Bool
        let done: (URL?) -> Void
        init(folder: Bool, done: @escaping (URL?) -> Void) { self.folder = folder; self.done = done }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { done(nil); return }
            guard folder else { done(url); return }
            // The chosen folder is copied into the app's temp area, then the copy is used.
            let opened = url.startAccessingSecurityScopedResource()
            defer { if opened { url.stopAccessingSecurityScopedResource() } }
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("mod-folder-\(UUID().uuidString)", isDirectory: true)
            var failure: NSError?
            var copied = false
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { source in
                do {
                    try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
                    let target = copy.appendingPathComponent(source.lastPathComponent, isDirectory: true)
                    try FileManager.default.copyItem(at: source, to: target)
                    copied = true
                } catch {
                    LogStore.shared.log("[mods] copying the chosen folder failed: \(error.localizedDescription)", level: .error)
                }
            }
            if let failure { LogStore.shared.log("[mods] reading the chosen folder failed: \(failure.localizedDescription)", level: .error) }
            done(copied ? copy.appendingPathComponent(url.lastPathComponent, isDirectory: true) : nil)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(nil) }
    }
}

/// (mod-picker-direct) The Files picker over the page itself, not inside a SwiftUI sheet: there the first pick on the
/// Mods page came to nothing (the maintainer, Dec 25 2026, 0.3.11: the picker closed and no install sheet followed). The
/// delegate is kept here until it has answered (UIKit holds it weakly), and `done` runs only once the picker is gone,
/// in whichever order iOS closes it and names the file.
@MainActor final class ModFilePicker {
    static let on = MadeiraConfig.flag("MADEIRA_MOD_PICKER_DIRECT")   // 0: the Files picker of the Mods page opens inside a sheet again, as in 0.3.11
    private static var current: ModFilePicker?
    private var picker: UIDocumentPickerViewController?
    private var delegate: ModDocumentPicker.Coordinator?
    private var answered = false

    /// What is in front in the app's window.
    static var top: UIViewController? {
        guard var top = UIApplication.shared.phoneScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: { $0.isKeyWindow })?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    static func show(folder: Bool, done: @escaping (URL?) -> Void) {
        // Still up, or its answer is on its way: a second tap does nothing.
        if let open = current, open.answered || open.picker?.presentingViewController != nil { return }
        guard let top else { return }
        let me = ModFilePicker(), picker = ModDocumentPicker.controller(folder: folder)
        let delegate = ModDocumentPicker.Coordinator(folder: folder) { url in me.finish(url, done) }
        picker.delegate = delegate
        me.picker = picker; me.delegate = delegate
        current = me
        LogStore.shared.log("[mods] file picker opened")
        top.present(picker, animated: true)
    }

    private func finish(_ url: URL?, _ done: @escaping (URL?) -> Void) {
        guard !answered else { return }
        answered = true
        let early = picker?.presentingViewController != nil
        LogStore.shared.log("[mods] file picker: \(url == nil ? "nothing chosen" : "a file came back"), \(early ? "picker still up" : "picker already gone")")
        Task { @MainActor in
            for _ in 0..<40 where picker?.presentingViewController != nil { try? await Task.sleep(for: .milliseconds(50)) }
            if let picker, picker.presentingViewController != nil {   // iOS closes it by itself; if not, it is closed here
                await withCheckedContinuation { gone in picker.dismiss(animated: true) { gone.resume() } }
            }
            picker = nil; delegate = nil
            if Self.current === self { Self.current = nil }
            done(url)
        }
    }
}

// MARK: The install sheet

/// (mod-install-direct) The install sheet over the whole app, opened by UIKit and not by a row of the Mods page. As a
/// SwiftUI sheet it came up twice 0.7 s apart and then closed with no tap, so the file had to be chosen again (the maintainer,
/// Dec 27 2026, 0.3.26). If something still takes it down before one of its buttons does, the same sheet, with the work
/// it has done, is put back.
@MainActor final class ModInstallWindow {
    static let on = MadeiraConfig.flag("MADEIRA_MOD_INSTALL_DIRECT")   // 0: the install sheet of the Mods page is opened by its row again, as in 0.3.26
    private static var current: ModInstallWindow?
    private let sheet: UIViewController
    private var closed = false

    private init(_ sheet: UIViewController) { self.sheet = sheet }

    static func show(_ request: ModInstallRequest, game: ModGame, store: URL, finished: @escaping ([String]) -> Void) {
        guard current == nil else { return }
        let view = ModInstallSheet(request: request, game: game, store: store, close: { current?.close() }, finished: finished)
        let me = ModInstallWindow(UIHostingController(rootView: view))
        me.sheet.isModalInPresentation = true   // never swiped away
        current = me
        BepInExBusy.shared.installSheet = game.id
        me.watch()
    }

    /// Opens the sheet, and opens it again (three times at most) if it goes away before its own buttons close it.
    private func watch() {
        Task { @MainActor in
            var opened = 0
            while !closed {
                if sheet.presentingViewController == nil {
                    if opened > 0 { LogStore.shared.log("[mods] the install sheet went away by itself: opening it again (\(opened))", level: .error) }
                    if opened == 4 { return ended() }
                    ModFilePicker.top?.present(sheet, animated: true)
                    opened += 1
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        LogStore.shared.log("[mods] install sheet closed with its button")
        guard sheet.presentingViewController != nil else { return ended() }
        sheet.dismiss(animated: true) { self.ended() }
    }

    private func ended() {
        closed = true
        Self.current = nil
        BepInExBusy.shared.installSheet = nil   // the Mods page reads its list again
    }
}

@MainActor
final class ModInstallModel: ObservableObject {
    enum Stage {
        case working(ModInstaller.Phase)
        case choosing(Int)
        case confirm
        case done
        case failed(Error)
    }

    @Published var stage: Stage = .working(.copying)
    @Published var choices: FomodChoices?
    private(set) var prepared: ModPrepared?
    private var task: Task<Void, Never>?
    private var installing = false
    let game: ModGame
    let store: URL
    var notes: [String] = []

    init(game: ModGame, store: URL) {
        self.game = game
        self.store = store
    }

    var busy: Bool { if case .working = stage { return true } else { return false } }
    /// Unpacking can stop; installing (files going into the game) is never left half done.
    var canCancel: Bool { !installing }

    /// Progress from the work: shown only while the sheet is still on a working step.
    private func report(_ phase: ModInstaller.Phase) {
        if busy { stage = .working(phase) }
    }

    private var started = false

    func start(_ source: URL) {
        guard !started else { return }
        started = true
        stage = .working(.copying)
        let store = store
        let progress: (ModInstaller.Phase) -> Void = { [weak self] phase in
            Task { @MainActor in self?.report(phase) }
        }
        task = Task.detached {
            do {
                let prepared = try ModInstaller.prepare(source, store: store, progress: progress)
                // A folder copy cannot stop halfway: what it made goes once it is done.
                if Task.isCancelled { ModInstaller.discard(prepared, store: store); throw CancellationError() }
                await MainActor.run { self.ready(prepared) }
            } catch is CancellationError {
            } catch {
                await MainActor.run { self.stage = .failed(error) }
            }
            // The picker's copy is not needed any more; only ever a copy in the app's own temporary folder.
            if ModInstaller.isPickerCopy(source) { try? FileManager.default.removeItem(at: source) }
        }
    }

    private func ready(_ prepared: ModPrepared) {
        self.prepared = prepared
        if let config = prepared.config, !config.steps.isEmpty {
            var choices = FomodChoices(config, fileState: fileState)
            if let first = choices.next(after: -1) {
                choices.prepare(first)
                self.choices = choices
                stage = .choosing(first)
                return
            }
            self.choices = choices
        } else if let config = prepared.config {
            choices = FomodChoices(config, fileState: fileState)
        }
        stage = .confirm
    }

    /// A FOMOD's file conditions: a plugin is "active" when the game's Data folder has it.
    private var fileState: (String) -> String {
        let data = ModPath.child("Data", of: game.gameFolder) ?? game.gameFolder
        return { name in
            guard let clean = ModPath.clean(name) else { return "missing" }
            return FileManager.default.fileExists(atPath: data.appendingPathComponent(ModPath.existing(clean, under: data)).path) ? "active" : "missing"
        }
    }

    func next(from step: Int) {
        guard var choices else { return }
        if let next = choices.next(after: step) {
            choices.prepare(next)
            self.choices = choices
            stage = .choosing(next)
        } else {
            stage = .confirm
        }
    }

    func back(from step: Int?) {
        guard let choices else { return }
        let current = step ?? choices.config.steps.count
        if let previous = choices.previous(before: current) { stage = .choosing(previous) }
    }

    var target: String {
        guard let prepared else { return "" }
        let into = ModInstaller.target(prepared, game: game)
        return into.isEmpty ? game.gameFolder.lastPathComponent : game.gameFolder.lastPathComponent + " › " + into
    }

    func install() {
        guard let prepared else { return }
        installing = true
        stage = .working(.installing(0, 0))
        let game = game, store = store, picks = prepared.config == nil ? nil : choices
        let progress: (ModInstaller.Phase) -> Void = { [weak self] phase in
            Task { @MainActor in self?.report(phase) }
        }
        task = Task.detached {
            do {
                let (_, notes) = try ModInstaller.install(prepared, choices: picks, game: game, store: store, progress: progress)
                await MainActor.run { self.notes = notes; self.installing = false; self.stage = .done }
            } catch {
                await MainActor.run { self.installing = false; self.stage = .failed(error) }
            }
        }
    }

    /// Cancel or a failure: an unpacked mod that was not installed goes.
    func discard() {
        task?.cancel()
        if let prepared, !installing { ModInstaller.discard(prepared, store: store) }
    }
}

struct ModInstallSheet: View {
    /// The request whose sheet last came on screen (ModsPage.choose).
    @MainActor static var shown: UUID?
    let request: ModInstallRequest
    /// Closes it when UIKit opened it (ModInstallWindow); nil: SwiftUI did.
    let closeWindow: (() -> Void)?
    let finished: ([String]) -> Void
    @StateObject private var model: ModInstallModel
    @Environment(\.dismiss) private var dismiss

    init(request: ModInstallRequest, game: ModGame, store: URL, close: (() -> Void)? = nil, finished: @escaping ([String]) -> Void) {
        self.request = request
        closeWindow = close
        self.finished = finished
        _model = StateObject(wrappedValue: ModInstallModel(game: game, store: store))
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add a Mod").navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        // Never swiped away: it closes with its own buttons only.
        .interactiveDismissDisabled(true)
        .onAppear {
            Self.shown = request.id
            LogStore.shared.log("[mods] install sheet opened")
            model.start(request.source)
        }
    }

    private func close() { if let closeWindow { closeWindow() } else { dismiss() } }

    @ViewBuilder private var content: some View {
        switch model.stage {
        case .working(let phase):
            VStack(spacing: 16) {
                switch phase {
                case .copying:
                    ProgressView()
                    Text("Copying the mod…")
                case .unpacking(let done, let total):
                    if total > 0 {
                        ProgressView(value: Double(min(done, total)), total: Double(total))
                    } else {
                        ProgressView()
                    }
                    Text("Unpacking…")
                    if done > 0 {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(done), countStyle: .file)).font(.footnote).foregroundStyle(.secondary)
                    }
                case .reading:
                    ProgressView()
                    Text("Looking inside the mod…")
                case .installing(let done, let total):
                    if total > 0 { ProgressView(value: Double(min(done, total)), total: Double(total)) } else { ProgressView() }
                    Text("Installing…")
                    Text("Keep Madeira open until this finishes.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .choosing(let step):
            if let choices = model.choices { FomodStepView(model: model, choices: choices, step: step) }
        case .confirm:
            Form {
                Section {
                    Text(verbatim: model.prepared?.name ?? "").font(.headline)
                    Text("Installs into: \(model.target)")
                } footer: {
                    Text("Files the mod replaces are kept, and come back when you turn the mod off or remove it.")
                }
            }
        case .done:
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(.green)
                Text("Installed and turned on.").font(.headline)
                Text("Installs into: \(model.target)").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let error):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                Text("The mod was not added.").font(.headline)
                ModErrorText(error: error).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) { leftButton }
        ToolbarItem(placement: .confirmationAction) { rightButton }
    }

    @ViewBuilder private var leftButton: some View {
        switch model.stage {
        case .working: Button("Cancel") { model.discard(); close() }.disabled(!model.canCancel)
        case .choosing, .confirm: Button("Cancel") { model.discard(); close() }
        case .done, .failed: EmptyView()
        }
    }

    @ViewBuilder private var rightButton: some View {
        switch model.stage {
        case .working: EmptyView()
        case .choosing(let step): Button("Next") { model.next(from: step) }
        case .confirm: Button("Install") { model.install() }.bold()
        case .done: Button("Done") { finished(model.notes); close() }
        case .failed: Button("OK") { model.discard(); close() }
        }
    }
}

/// One page of a FOMOD installer: its groups, each a list of round buttons (one
/// choice) or check boxes (several), with Back below.
struct FomodStepView: View {
    @ObservedObject var model: ModInstallModel
    let choices: FomodChoices
    let step: Int

    var body: some View {
        let page = choices.config.steps[step]
        Form {
            Section {
                if !choices.config.moduleName.isEmpty { Text(verbatim: choices.config.moduleName).font(.headline) }
                if !page.name.isEmpty { Text(verbatim: page.name).foregroundStyle(.secondary) }
            }
            ForEach(Array(page.groups.enumerated()), id: \.offset) { g, group in
                Section {
                    ForEach(Array(group.plugins.enumerated()), id: \.offset) { p, plugin in
                        option(g, p, plugin, single: group.kind.single)
                    }
                } header: {
                    Text(verbatim: group.name)
                } footer: {
                    switch group.kind {
                    case .exactlyOne: Text("Pick one.")
                    case .atMostOne: Text("Pick one, or none.")
                    case .atLeastOne: Text("Pick one or more.")
                    case .any: Text("Pick any you want.")
                    case .all: Text("All of these are installed.")
                    }
                }
            }
            if choices.previous(before: step) != nil {
                Section { Button("Back") { model.back(from: step) } }
            }
        }
    }

    private func option(_ g: Int, _ p: Int, _ plugin: FomodPlugin, single: Bool) -> some View {
        let on = choices.selected[step][g].contains(p)
        let locked = choices.locked(step, g, p)
        let kind = choices.kind(step, g, p)
        return Button {
            var updated = choices
            updated.toggle(step, g, p)
            model.choices = updated
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: single ? (on ? "largecircle.fill.circle" : "circle") : (on ? "checkmark.square.fill" : "square"))
                    .foregroundStyle(locked ? Color.secondary : Color.accentColor)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: plugin.name).foregroundStyle(kind == .notUsable ? .secondary : .primary)
                    if kind == .notUsable { Text("Can't be used with this game.").font(.caption).foregroundStyle(.secondary) }
                    else if kind == .recommended { Text("Recommended").font(.caption).foregroundStyle(.green) }
                    if !plugin.description.isEmpty {
                        Text(verbatim: plugin.description).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let image = image(plugin) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
    }

    private func image(_ plugin: FomodPlugin) -> UIImage? {
        guard let path = plugin.image.flatMap(ModPath.clean), let root = model.prepared?.root else { return nil }
        return UIImage(contentsOfFile: root.appendingPathComponent(ModPath.existing(path, under: root)).path)
    }
}

/// A Mods error in plain words, in the device's language.
struct ModErrorText: View {
    let error: Error

    var body: some View {
        if let mod = error as? ModError {
            switch mod {
            case .valveFile(let name): Text("This mod tries to replace \(name), a Steam file Madeira never changes. Nothing was changed.")
            case .gameProgram(let name): Text("This mod tries to replace the game's program (\(name)). Madeira never changes it, so nothing was changed.")
            case .outside(let name): Text("This mod has a file that would land outside the game's folder (\(name)). Nothing was changed.")
            case .link(let name): Text("This mod has a shortcut file Madeira will not copy (\(name)). Nothing was changed.")
            case .noFiles: Text("There are no files in this mod.")
            case .badInstaller(let why): Text("This mod's installer could not be read (\(why)).")
            case .missingSource(let name): Text("This mod's installer names a file the mod does not have (\(name)).")
            case .unknownFile(let name): Text("Madeira can't open \(name). Choose a .zip, .7z, .rar or .fomod file, or a folder.")
            case .rar: Text("This .rar file can't be opened on this device. Unpack it on a computer and choose the folder, or get the mod as a .zip or .7z.")
            case .encrypted: Text("This archive has a password. Madeira can't open it.")
            case .bepinexDownload: Text("BepInEx couldn't be downloaded. Check your connection and try again.")
            case .bepinexHash: Text("The download was not the expected BepInEx file, so nothing was installed.")
            }
        } else if let aspect = error as? AspectModError {
            switch aspect {
            case .download: Text("The mod couldn't be downloaded. Check your connection and try again.")
            case .wrongFile: Text("The download was not the expected file, so nothing was installed.")
            case .otherEdition: Text("This mod is for another edition of the game, so nothing was installed.")
            case .noSize: Text("The size in this mod's settings file couldn't be changed.")
            case .clash(let name): Text("\(name) uses the same files. Turn it off first, then add this mod.")
            }
        } else if let archive = error as? ItchArchiveError {
            switch archive {
            case .notZip, .damaged: Text("This file is damaged. Get it again and try once more.")
            case .unsupported(let what): Text("Madeira can't open this archive (\(what)).")
            case .unsafeName(let name): Text("This archive has a file Madeira will not unpack (\(name)).")
            }
        } else if (error as NSError).domain == NSCocoaErrorDomain, (error as NSError).code == NSFileWriteOutOfSpaceError {
            Text("There isn't enough free space on this device for this mod.")
        } else {
            Text(verbatim: error.localizedDescription)
        }
    }
}
