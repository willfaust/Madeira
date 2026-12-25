// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
// Portions copyright 2026 thebcd69 (BCD): the "Steam client" build choice in this sheet follows BCD 0.1.1023's
// Settings > Dock section (app/Madeira/BCDDock.swift, https://github.com/thebcd69/bcd-games), GPL-3.0-only,
// rewritten for Madeira's sheet in December 2026. See LICENSE-BCD.md.

import SwiftUI

/// State of the Madeira Dock sheet: sign-in, Valve's client components, the
/// installed games and the last Dock result.
/// installscript-scan-light: counting a game's install-script programs walks its folder. The Dock
/// sheet's refresh did that for every installed game, on a drive library too, and kept doing it while
/// a game was starting and running (seen in every stack sample of a Megabonk start on 0.2.197).
/// With the switch: one walk at a time, each game counted once per app run, and no walk of a drive
/// library while a session is up (that game shows no count until the next refresh without one).
/// The installs a start itself runs are read elsewhere and are not changed.
/// env.MADEIRA_INSTALLSCRIPT_SCAN_LIGHT = 0 turns it off.
actor DockInstallCounts {
    private static let shared = DockInstallCounts()
    private var known: [String: Int] = [:]
    private var skipLogged = false

    static func count(_ game: DockGame, drive: URL) async -> Int {
        guard MadeiraConfig.flag("MADEIRA_INSTALLSCRIPT_SCAN_LIGHT", fallback: false) else {
            return DockInstallers.programCount(game, drive: drive)
        }
        return await shared.light(game, drive: drive)
    }

    private func light(_ game: DockGame, drive: URL) async -> Int {
        let key = "\(game.id)|\(game.library)|\(game.installDir)"
        if let count = known[key] { return count }
        if game.library.lowercased().hasPrefix("external/") {
            var busy = wine_process_is_running() != 0 || wineserver_is_running() != 0
            if !busy { busy = await MainActor.run { LibraryModel.shared.current != nil } }
            if busy {
                if !skipLogged {
                    skipLogged = true
                    await MainActor.run { LogStore.shared.log("[installscript-scan] light: a session is up, drive games are not walked") }
                }
                return 0
            }
            if let count = known[key] { return count }
        }
        // No suspension between here and the return: the actor runs one walk at a time.
        let count = DockInstallers.programCount(game, drive: drive)
        known[key] = count
        return count
    }
}

@MainActor
final class MadeiraDockModel: ObservableObject {
    static let shared = MadeiraDockModel()

    @Published private(set) var games: [DockGame] = []
    @Published private(set) var clientInstalled = false
    @Published private(set) var preparing = false
    @Published private(set) var progress = ""
    @Published var error: String?
    /// The last Dock launch's outcome, from the host report.
    @Published var status: String?
    /// Opt-in per launch: a 512 MB JIT pool instead of the standard one.
    @Published var compactPool = SteamSignIn.flag("MADEIRA_DOCK_COMPACT_POOL", default: false)
    /// App ID -> number of one-time install programs in the game's Steam install scripts.
    @Published private(set) var installPrograms: [Int: Int] = [:]
    /// App ID -> the game's One-time installs choice (true: Run at next start).
    @Published private(set) var installRunNext: [Int: Bool] = [:]
    /// App ID -> the Record as done / Reset request its next Dock start applies.
    @Published private(set) var installRequest: [Int: DockInstallRequest] = [:]
    /// (dock-client-choice) The supported client build in the prefix (202601, 202609, 202611); nil: none, or not a known one.
    @Published private(set) var installedBuild: Int?
    /// (dock-client-choice) The build Settings chose; a download or a switch installs it.
    @Published private(set) var chosenBuild = SteamRuntimeFiles.selected.id

    private var watch: Task<Void, Never>?

    func refresh() {
        clientInstalled = MadeiraDock.clientInstalled
        let drive = MadeiraDock.drive, prefix = MadeiraDock.prefix
        Task.detached(priority: .userInitiated) {
            let found = MadeiraDock.games(drive: drive)
            let build = SteamRuntimeFiles.installedBuild(drive: drive)?.id
            await MainActor.run { self.installedBuild = build; self.chosenBuild = SteamRuntimeFiles.selected.id }
            var programs: [Int: Int] = [:], runNext: [Int: Bool] = [:], requests: [Int: DockInstallRequest] = [:]
            if DockInstallers.choiceEnabled {
                let ledger = DockInstallLedger.load(prefix: prefix)
                for game in found where game.installed {
                    let count = await DockInstallCounts.count(game, drive: drive)
                    if count > 0 { programs[game.id] = count; runNext[game.id] = ledger.runsNext(game.id) }
                    if count > 0, let request = ledger.request(game.id) { requests[game.id] = request }
                }
            }
            let counts = programs, choices = runNext, pendingRequests = requests
            await MainActor.run {
                self.games = found; self.installPrograms = counts; self.installRunNext = choices
                self.installRequest = pendingRequests
            }
        }
    }

    /// The game's One-time installs choice, saved next to the prefix's registry files.
    func setRunsInstallers(_ appID: Int, _ run: Bool) {
        DockInstallers.setRunsNext(appID, run, prefix: MadeiraDock.prefix)
        installRunNext[appID] = run
    }

    /// Saves (nil: cancels) the game's Record as done / Reset request; its next Dock start
    /// applies it while no session runs.
    func setInstallRequest(_ appID: Int, _ request: DockInstallRequest?) {
        DockInstallers.setRequest(appID, request, prefix: MadeiraDock.prefix)
        installRequest[appID] = request
    }

    /// Downloads and unpacks Valve's client components (no Wine session).
    func prepareClient() {
        guard !preparing else { return }
        preparing = true; error = nil; progress = "Starting…"
        Task { @MainActor in
            do {
                try await SteamRuntimeInstaller.shared.prepare(prefix: MadeiraDock.prefix) { text in
                    await MainActor.run { self.progress = text }
                }
                SteamLog.event("[dock-setup] client components ready")
            } catch {
                self.error = error.localizedDescription
                SteamLog.event("[dock-setup] client components failed: \(error.localizedDescription)"
                               + (SteamRuntimeFiles.lastConflict.map { " (at \($0))" } ?? ""))
            }
            preparing = false
            refresh()
        }
    }

    /// (dock-client-choice) Saves the choice of client build. Nothing is downloaded or moved here: the Download or
    /// Switch button does that.
    func setClientBuild(_ id: Int) {
        let build = SteamRuntimeFiles.build(id: id)
        UserDefaults.standard.set(build.id, forKey: SteamRuntimeFiles.buildKey)
        chosenBuild = SteamRuntimeFiles.selected.id
        SteamLog.event("[dock-client] chosen build \(chosenBuild) (Madeira Dock sheet)")
    }

    /// (dock-client-choice) True when a known client build is installed and Settings chose another one.
    var canSwitchClient: Bool { clientInstalled && installedBuild != nil && installedBuild != chosenBuild }

    /// (dock-client-choice) Replaces the installed client build with the chosen one; games, saves and sign-in stay.
    func switchClient() { reseedClient(switching: true) }

    /// (dock-client-need) Chooses `id` and replaces the installed client with it. nil when it is in place; else why not,
    /// with the old client back (SteamRuntimeInstaller.reseed) and the old choice kept.
    func switchClient(to id: Int) async -> String? {
        guard !preparing else { return "Steam's components are being prepared. Try again when that is done." }
        let before = UserDefaults.standard.object(forKey: SteamRuntimeFiles.buildKey)
        setClientBuild(id)
        preparing = true; error = nil; progress = "Starting…"
        defer { preparing = false; refresh() }
        do {
            try await SteamRuntimeInstaller.shared.reseed(prefix: MadeiraDock.prefix, switching: true) { text in
                await MainActor.run { self.progress = text }
            }
            SteamLog.event("[dock-client-need] build \(id) in place")
            return nil
        } catch {
            if let before { UserDefaults.standard.set(before, forKey: SteamRuntimeFiles.buildKey) }
            else { UserDefaults.standard.removeObject(forKey: SteamRuntimeFiles.buildKey) }
            chosenBuild = SteamRuntimeFiles.selected.id
            SteamLog.event("[dock-client-need] switch failed: \(error.localizedDescription)"
                           + (SteamRuntimeFiles.lastConflict.map { " (at \($0))" } ?? ""))
            return error.localizedDescription
        }
    }

    /// (dock-web-helper) Downloads the web helper that belongs to the installed client. nil when it is in place, else why not.
    func prepareWebHelper(build: Int) async -> String? {
        guard !preparing else { return "Steam's components are being prepared. Try again when that is done." }
        preparing = true; progress = "Starting…"
        defer { preparing = false }
        do {
            try await SteamRuntimeInstaller.shared.prepareWebHelper(prefix: MadeiraDock.prefix, build: build) { text in
                await MainActor.run { self.progress = text }
            }
            return nil
        } catch {
            SteamLog.event("[dock-web-helper] failed: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// (dock-client-reseed) Opt-in: replaces a client Dock does not support with the pinned build.
    func reseedClient(switching: Bool = false) {
        guard !preparing else { return }
        preparing = true; error = nil; progress = "Starting…"
        Task { @MainActor in
            do {
                try await SteamRuntimeInstaller.shared.reseed(prefix: MadeiraDock.prefix, switching: switching) { text in
                    await MainActor.run { self.progress = text }
                }
                SteamLog.event("[dock-client-reseed] pinned client in place")
            } catch {
                self.error = error.localizedDescription
                SteamLog.event("[dock-client-reseed] failed: \(error.localizedDescription)"
                               + (SteamRuntimeFiles.lastConflict.map { " (at \($0))" } ?? ""))
            }
            preparing = false
            refresh()
        }
    }

    /// (hunt-launch-end) The session got no JIT memory and never ran: its watch ends, the app's own Steam connection
    /// comes back, and what startDock set for that session alone does not reach the next game of this app run.
    func startFailed() {
        watch?.cancel(); watch = nil
        status = "The Dock session did not start. See the log."
        MadeiraDock.cleanup()
        for name in ["MADEIRA_DOCK_INSTALLS_SESSION", "MADEIRA_DOCK_GAME_SCM", "MADEIRA_MADSYNC_SESSION", "MADEIRA_FASTSYNC",
                     "MADEIRA_WOW_HOLD_WINDOWS", "MADEIRA_WOW_HOLD_FOR", "MADEIRA_SWAP_X64_TITLE", "MADEIRA_GDI_SHARED_SECTION",
                     "MADEIRA_BEPINEX_DIRS", "MADEIRA_JIT_IMAGE_RETIRE", "MADEIRA_IMAGE_MAP_GUARD"]
            + DockInstallers.sharedLauncherSessionNames { unsetenv(name) }
        SteamOwnedLibrary.shared.dockEnded()
    }

    /// Follows the host's report until it records a result, or the session ends
    /// without one, then removes any unconsumed sign-in transfer.
    func watchReport() {
        watch?.cancel()
        let starting = DockInstallers.installsOnly ? "Running this game's one-time installs…"
                                                   : "Madeira Dock is starting. Valve's client signs in and checks the license."
        let plan = DockInstallers.note
        status = plan.map { $0 + "\n" + starting } ?? starting
        if let plan { LogStore.shared.log("[dock-installers] " + plan) }
        watch = Task { @MainActor in
            var idle = 0, started = false, offered = false, hostWaited = 0, hostLate = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if HuntLaunchEnd.on, Task.isCancelled { return }   // (hunt-launch-end) a newer start took over: the sign-in transfer is that start's now
                let report = MadeiraDock.pollReport()
                DockOffline.observe(report.fields)
                // The game's one-time installs run before the host writes its first field.
                if DockInstallers.script != nil {
                    let progress = DockInstallers.poll(drive: MadeiraDock.drive)
                    if report.fields["probe-start-bits"] == nil, report.result == nil, let progress { status = progress }
                }
                if report.result != nil {
                    if let failure = report.failure {
                        status = failure
                        LogStore.shared.log("[madeira-dock] " + failure, level: .error)
                    } else {
                        status = "Madeira Dock finished normally."
                        LogStore.shared.log("[madeira-dock] host finished (result 0)")
                    }
                    break
                }
                // Steam still counts another session of this account as playing
                // (launch refusal 35); the host asks again for up to three minutes.
                if report.fields["launch-session-wait"] != nil, report.fields["launch-client-error"] == "35" {
                    status = "Steam says this account is still playing in another session. Waiting for Steam to end it (up to 3 minutes)…"
                }
                // The session starts after the JIT pool is set up; count only once it ran.
                let running = wine_process_is_running() != 0 || wineserver_is_running() != 0
                if running { started = true; idle = 0 } else { idle += 1 }
                if !started && idle >= 150 {
                    status = "The Dock session did not start. See the log."
                    break
                }
                // madeira-bcd: a program an installer started (a launcher, a helper) can keep a
                // session of one-time installs open after its batch ended. The wineserver writes
                // the registry to disk every 30 s, so 45 s after the batch a restart loses nothing.
                if DockInstallers.installsOnly, running, !offered, let finished = DockInstallers.finishedAt,
                   Date().timeIntervalSince(finished) >= 45 {
                    offered = true
                    #if !MADEIRA_WEB_ENGINE
                    let ended = DockInstallers.poll(drive: MadeiraDock.drive) ?? "One-time installs finished."
                    status = ended + "\n" + DockInstallers.restartWords
                    LogStore.shared.log("[dock-installers] the session still runs 45 s after the installs ended (a program they started); the restart is offered now")
                    LibraryModel.shared.restartNotice = DockInstallers.restartNotice(ended)
                    LibraryModel.shared.installsRestartReady = true
                    #else
                    LogStore.shared.log("[dock-installers] the session still runs 45 s after the installs ended (a program they started): ending it")
                    WineSession.shared.stop()
                    #endif
                }
                // A start that runs installs first starts the host from the same cmd. If that host died at
                // its start (the session itself keeps running), no field ever appears: say so, after 2 min.
                if DockInstallers.script != nil, !DockInstallers.installsOnly, report.fields.isEmpty, report.result == nil,
                   running, DockInstallers.installsIdle {
                    hostWaited += 1
                    if hostWaited >= 60 {   // kept on every pass: the installs poll above rewrites status each time
                        status = "Madeira Dock's host did not start after the one-time installs. Press Stop and start the game again; the installs are skipped next time. Export the log if it repeats."
                        if !hostLate {
                            hostLate = true
                            LogStore.shared.log("[madeira-dock] no host report 120 s after the one-time installs step; the host most likely died at its start", level: .error)
                        }
                    }
                } else { hostWaited = 0 }
                if started && idle >= 5 {
                    #if !MADEIRA_WEB_ENGINE
                    if DockInstallers.installsOnly {
                        // madeira-bcd: a session of one-time installs ends after its batch, and the
                        // game starts in the next app run (DockInstallers.installsOnly). The
                        // wineserver has stopped by now, so the registry is on disk.
                        let ended = DockInstallers.poll(drive: MadeiraDock.drive) ?? "One-time installs ended."
                        status = ended + "\n" + DockInstallers.restartWords
                        LogStore.shared.log("[dock-installers] the installs-only session ended; the game starts after Madeira is restarted")
                        LibraryModel.shared.restartNotice = DockInstallers.restartNotice(DockInstallers.poll(drive: MadeiraDock.drive))
                        LibraryModel.shared.installsRestartReady = true
                    } else {
                        status = "Madeira Dock stopped before reporting a result. Export the log."
                        LogStore.shared.log("[madeira-dock] session ended without a host result", level: .error)
                    }
                    #else
                    if DockInstallers.installsOnly {
                        // madeira-bcd: a session of one-time installs ends after its batch, and the
                        // game starts in the next app run (DockInstallers.installsOnly). The
                        // wineserver has stopped by now, so the registry is on disk.
                        let ended = DockInstallers.poll(drive: MadeiraDock.drive) ?? "One-time installs ended."
                        status = ended + "\n" + DockInstallers.restartWords
                        LogStore.shared.log("[dock-installers] the installs-only session ended; the game starts with the next Play")
                        LibraryModel.shared.error = DockInstallers.finishedNotice(DockInstallers.poll(drive: MadeiraDock.drive))
                    } else {
                        status = "Madeira Dock stopped before reporting a result. Export the log."
                        LogStore.shared.log("[madeira-dock] session ended without a host result", level: .error)
                    }
                    #endif
                    break
                }
            }
            // (hunt-launch-end) A newer start took over: the sign-in transfer is that start's now.
            if HuntLaunchEnd.on, Task.isCancelled { return }
            MadeiraDock.cleanup()
            // The host is done with the sign-in: the app's own Steam connection may come
            // back once no session runs (SteamOwnedLibrary).
            SteamOwnedLibrary.shared.dockEnded()
        }
    }
}

/// (dock-client-need) A game Play held because the installed Steam client lacks an interface it asks for.
struct SteamClientNeed: Identifiable {
    let entry: LibraryEntry
    var id: UUID { entry.id }
}

/// (dock-client-need) Offers the newer client before the game starts: the switch can only run while no session does.
struct SteamClientNeedSheet: ViewModifier {
    @Binding var need: SteamClientNeed?
    let play: (LibraryEntry) -> Void

    func body(content: Content) -> some View {
        content.sheet(item: $need) { item in
            SteamClientNeedView(title: item.entry.title) { start in
                need = nil
                if start { Task { @MainActor in play(item.entry) } }
            }
        }
    }
}

private struct SteamClientNeedView: View {
    let title: String
    let done: (Bool) -> Void
    @ObservedObject private var dock = MadeiraDockModel.shared
    @State private var failure: String?

    var body: some View {
        let build = SteamRuntimeFiles.newest
        NavigationStack {
            Form {
                Section {
                    Text("\(title) needs a newer Steam client than the one Madeira is using. Without it, the game can't connect to Steam and may close.")
                    Text("All your Steam games then use the \(build.title) client. Your games, saves and sign-in stay. If another game stops working, switch back in Settings › Steam › Madeira Dock.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if dock.preparing {
                        HStack(spacing: 12) { ProgressView(); Text(dock.progress).foregroundStyle(.secondary) }
                    } else {
                        Button("Switch and play (about \(MadeiraDockView.megabytes(build.id)) MB)") {
                            failure = nil
                            Task { @MainActor in
                                if let why = await dock.switchClient(to: build.id) { failure = why } else { done(true) }
                            }
                        }
                        Button("Play without switching") { done(true) }
                    }
                } footer: {
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Newer Steam client needed").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done(false) }.disabled(dock.preparing) }
            }
        }
        .interactiveDismissDisabled(dock.preparing)
    }
}

/// (dock-web-helper) A game Play held because it needs Steam's web component, which is not in the drive yet.
struct SteamWebHelperNeed: Identifiable {
    let entry: LibraryEntry
    let build: Int
    var id: UUID { entry.id }
}

/// (dock-web-helper) Offers the download before the game starts: files can only be put in place while no session runs.
struct SteamWebHelperNeedSheet: ViewModifier {
    @Binding var need: SteamWebHelperNeed?
    let play: (LibraryEntry) -> Void

    func body(content: Content) -> some View {
        content.sheet(item: $need) { item in
            SteamWebHelperNeedView(title: item.entry.title, build: item.build) { start in
                need = nil
                if start { Task { @MainActor in play(item.entry) } }
            }
        }
    }
}

private struct SteamWebHelperNeedView: View {
    let title: String
    let build: Int
    let done: (Bool) -> Void
    @ObservedObject private var dock = MadeiraDockModel.shared
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("\(title) needs Steam's web component, which Madeira Dock doesn't have yet. Without it, the game closes while it starts.")
                    Text("It comes from Valve's own server and takes about 400 MB on this device. Your games, saves and sign-in don't change.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if dock.preparing {
                        HStack(spacing: 12) { ProgressView(); Text(dock.progress).foregroundStyle(.secondary) }
                    } else {
                        Button("Download and play (about \(SteamWebHelper.megabytes(build)) MB)") {
                            failure = nil
                            Task { @MainActor in
                                if let why = await dock.prepareWebHelper(build: build) { failure = why } else { done(true) }
                            }
                        }
                        Button("Play without it") { done(true) }
                    }
                } footer: {
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Steam's web component needed").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done(false) }.disabled(dock.preparing) }
            }
        }
        .interactiveDismissDisabled(dock.preparing)
    }
}

/// Madeira Dock sheet, opened from the developer interface.
struct MadeiraDockView: View {
    @ObservedObject private var dock = MadeiraDockModel.shared
    @ObservedObject private var signIn = SteamSignInModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showSignIn = false
    let start: (DockGame, Bool) -> Void

    /// (dock-client-choice) The download size of a client build, in whole megabytes, rounded up.
    static func megabytes(_ id: Int) -> Int {
        (SteamRuntimeFiles.build(id: id).packages.reduce(0) { $0 + $1.bytes } + 999_999) / 1_000_000
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Madeira Dock starts an installed Steam game through Valve's own Steam client, without the Steam desktop window. Valve's client signs in with your account and decides whether the game may run.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Steam account") {
                    if let name = signIn.accountName {
                        LabeledContent("Signed in", value: name)
                    } else {
                        Button("Sign in to Steam") { showSignIn = true }
                    }
                }
                Section {
                    if SteamRuntimeFiles.choiceEnabled {
                        Picker("Client build", selection: Binding(get: { dock.chosenBuild }, set: { dock.setClientBuild($0) })) {
                            ForEach(SteamRuntimeFiles.builds, id: \.id) { Text($0.short).tag($0.id) }
                        }
                        .pickerStyle(.segmented)
                        .disabled(dock.preparing)
                        Text(SteamRuntimeFiles.build(id: dock.chosenBuild).detail).font(.footnote).foregroundStyle(.secondary)
                    }
                    if dock.clientInstalled {
                        if dock.preparing {
                            HStack(spacing: 12) { ProgressView(); Text(dock.progress).foregroundStyle(.secondary) }
                        } else {
                            Label(dock.installedBuild.map { "Valve's client components are installed (\(SteamRuntimeFiles.build(id: $0).title))" }
                                    ?? "Valve's client components are installed", systemImage: "checkmark.circle")
                            if SteamRuntimeFiles.choiceEnabled, dock.canSwitchClient {
                                Button("Switch to the \(SteamRuntimeFiles.build(id: dock.chosenBuild).title) client (about \(Self.megabytes(dock.chosenBuild)) MB)") {
                                    dock.switchClient()
                                }
                            }
                            if MadeiraConfig.flag("MADEIRA_DOCK_CLIENT_RESEED", fallback: false) {
                                Button("Repair Steam client (replace with the supported build)") { dock.reseedClient() }
                            }
                        }
                    } else if dock.preparing {
                        HStack(spacing: 12) { ProgressView(); Text(dock.progress).foregroundStyle(.secondary) }
                    } else {
                        Button("Download Valve's client components (about \(Self.megabytes(dock.chosenBuild)) MB)") { dock.prepareClient() }
                    }
                } header: { Text("Steam client") } footer: {
                    Text("Downloaded from Valve's update servers and checked against pinned SHA-256 sums. Existing Steam files are kept."
                         + (SteamRuntimeFiles.choiceEnabled ? " Switching the client build keeps your games, saves and sign-in; close any running game first." : ""))
                }
                Section {
                    if dock.games.isEmpty {
                        Text("No installed Steam games were found in the Steam library in drive_c.").foregroundStyle(.secondary)
                    }
                    ForEach(dock.games) { game in
                        Button { start(game, dock.compactPool); dismiss() } label: {
                            HStack {
                                Text(game.name)
                                Spacer()
                                if !game.installed { Text("Not fully installed").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        .disabled(!game.installed || !dock.clientInstalled || !signIn.signedIn || dock.preparing)
                    }
                    #if !MADEIRA_WEB_ENGINE
                    Toggle("Smaller JIT pool (512 MB) for this launch", isOn: $dock.compactPool)
                    #endif
                } header: { Text("Installed games") } footer: {
                    Text("Games Steam's client has installed in this prefix. Only Steam's default launch option is used.")
                }
                if !dock.installPrograms.isEmpty {
                    Section {
                        ForEach(dock.games.filter { dock.installPrograms[$0.id] != nil }) { game in
                            Picker(game.name, selection: Binding(get: { dock.installRunNext[game.id] ?? true },
                                                                 set: { dock.setRunsInstallers(game.id, $0) })) {
                                Text("Run at next start").tag(true)
                                Text("Skip").tag(false)
                            }
                            .pickerStyle(.menu)
                            DockInstallRequestRows(dock: dock, appID: game.id, name: game.name)
                        }
                    } header: { Text("One-time installs") } footer: {
                        Text("Programs from a game's Steam install script, such as runtime setups, that Steam's desktop client runs before a first start. A Dock start runs the ones not yet recorded as done before Valve's client starts; the choice then changes to Skip. Record as done and Reset take effect at the game's next Dock start.")
                    }
                }
                if let status = dock.status {
                    Section("Dock status") { Text(status) }
                }
                if let error = dock.error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
            }
            .navigationTitle("Madeira Dock").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .onAppear { dock.refresh(); signIn.refresh() }
            .sheet(isPresented: $showSignIn) { SteamSignInView() }
        }
    }
}

/// A game's One-time installs requests, under its Run at next start / Skip choice: Record as
/// done (an installer that did its work but never closed, so it was never recorded) and
/// Reset (remove what they installed and forget the records, so the installers run again;
/// madeira-bcd: DockReset.swift). Each is saved now and applied at
/// the game's next Dock start, while no session runs (DockInstallers.applyRequest); until
/// then it can be cancelled.
struct DockInstallRequestRows: View {
    @ObservedObject var dock: MadeiraDockModel
    let appID: Int
    let name: String
    @State private var confirmRecord = false
    @State private var confirmReset = false

    var body: some View {
        Group {
            if let request = dock.installRequest[appID] {
                HStack {
                    Text(request == .record ? "Next start: one-time installs recorded as done."
                         : request == .resetSignOut ? "Next start: one-time installs and Rockstar sign-in removed, then installed again."
                         : "Next start: one-time installs removed, then installed again.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { dock.setInstallRequest(appID, nil) }.font(.caption)
                        .padItem("st-install-request-cancel", cornerRadius: 12, when: PadSettingsRows.on, inset: -6) { dock.setInstallRequest(appID, nil) }  // no row fill: it sits beside a Spacer
                }
            } else {
                Button("Record as done…") { confirmRecord = true }
                    .padRow("st-record-done") { confirmRecord = true }
                Button("Reset one-time installs…", role: .destructive) { confirmReset = true }
                    .padRow("st-reset-installs") { confirmReset = true }

            }
        }
        .confirmationDialog("Record \(name)'s one-time installs as done?", isPresented: $confirmRecord, titleVisibility: .visible) {
            Button("Record as done") { dock.setInstallRequest(appID, .record) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("For an installer that finished its work but never closed, so Madeira never saw it end. At the next start the game's own install-script programs are recorded as done, as a finished run would be, and are not run again. Nothing is installed or removed.")
        }
        // madeira-bcd: a reset removes what the installers put in (DockReset.swift), into a backup.
        .confirmationDialog("Reset \(name)'s one-time installs?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset at next start", role: .destructive) { dock.setInstallRequest(appID, .reset) }
            Button("Reset and sign out of Rockstar", role: .destructive) { dock.setInstallRequest(appID, .resetSignOut) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("At the next start Madeira removes what the one-time installs put into Wine: the Rockstar Games Launcher, Social Club, the Visual C++ 2015-2022 runtimes (x86 and x64) and the Vulkan runtime. That start then runs only the installers again, as on a new device; after it, restart Madeira and start the game. Games sharing these installs (GTA V, Red Dead Redemption 2) install them again at their next start too. The game files and saves stay. Everything removed is kept in the madeira-reset-backup folder in Madeira's Documents. Sign out also removes the Rockstar sign-in.")
        }
    }
}
