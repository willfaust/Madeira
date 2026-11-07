// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  madeira-get-help: the Get Help screens. The talk with the server and what
//  Apply and Undo write are in GetHelp.swift.
//
//  Where it shows:
//  - Game details: a Get Help row under the pages (the controller's ring reaches it).
//  - The library, after a game stopped by itself ([game-end] with a Windows error,
//    a non-zero exit code or no window), or after Madeira itself closed while a game
//    ran ([last-run]): "<game> stopped. Get Help?" once, which opens the same sheet.
//  - Game details › Advanced: Undo Get Help, while lines Get Help added are there.
//  - (fix-check) After Apply, the next time the player ends that game themselves: "Did the
//    fix work for <game>?" Yes / No / Not Sure, once. No opens Get Help for the next step.
//    The answer, with how long the game ran and how it ended, goes to the server's results
//    log (POST /result: the answer's id, nothing else). A crash sends that without asking,
//    since the "<game> Stopped" offer follows anyway.
//  - (get-help-auto) By itself, a second after a launch error: "Madeira Dock stopped" on the
//    starting screen (which also gets a Get Help button), a Windows error when a game
//    stops, or a start that failed. Closing it over the starting screen goes back to the
//    library. The answer is a walkthrough: one short step per screen, an Apply screen,
//    and a last screen with Play Again and Share Log for Discord (a plain .txt).
//
//  The sheet answers at once: the report is made while the first screen shows,
//  a spinner with words says what is going on, and every failure has plain words,
//  Try Again and Get Help from Claude. The first time it says what is sent and lets
//  the player read it; after that it sends straight away.
//
//  env.MADEIRA_GET_HELP = 0 hides all of it; env.MADEIRA_GET_HELP_OFFER = 0 only
//  the offer after a game stopped and the sheet opening by itself after a launch error. The server's key comes from the build (Info.plist
//  MadeiraGetHelpKey, written by the build like MadeiraBuild); without it the sheet
//  says Get Help isn't set up and offers Get Help from Claude.
//

import SwiftUI
import UIKit

enum GetHelp {
    /// Get Help on a game's page and after a game stopped: sends the scrubbed report to Madeira's help
    /// server and shows its answer, with Apply and Undo for setting lines. 0 hides it.
    static let enabled = MadeiraConfig.flag("MADEIRA_GET_HELP")
    /// The "<game> Stopped. Get Help?" offer in the library after a game stopped by itself or Madeira
    /// closed while it ran. 0 hides only the offer.
    static let offers = MadeiraConfig.flag("MADEIRA_GET_HELP_OFFER")

    /// The key the server asks for, from the build's Info.plist; nil when the build has none.
    static var key: String? {
        guard let key = (Bundle.main.infoDictionary?["MadeiraGetHelpKey"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              key.count >= 16, !key.hasPrefix("$(") else { return nil }
        return key
    }

    private static let defaults = UserDefaults.standard
    /// A random id for the server's daily limit (it keeps only a salted hash of it).
    static var installID: String {
        if let id = defaults.string(forKey: "get-help-install-id"), id.count == 36 { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "get-help-install-id")
        return id
    }
    /// The player has seen what Get Help sends, and that reports are kept (keep-reports-30:
    /// a new key, so players who agreed to the old "only if ticked" screen see it once more).
    static var consented: Bool {
        get { defaults.bool(forKey: "get-help-consented-2") }
        set { defaults.set(newValue, forKey: "get-help-consented-2") }
    }
    /// (keep-reports-30) "Don't keep my report": off, so the scrubbed report is kept 30 days
    /// to find fixes (the server's keep_policy 2), unless the player turns it on.
    static var dontKeep: Bool {
        get { defaults.bool(forKey: "get-help-dont-keep") }
        set { defaults.set(newValue, forKey: "get-help-dont-keep") }
    }

    // MARK: The report

    /// The same player's report as Get Help from Claude (HelpReport.swift), scrubbed.
    /// Reads the log, so it runs off the main thread; `game` and `device` are read on
    /// the main thread first (ClaudeHelp.gameText, ClaudeHelp.deviceLine).
    /// `shown` (get-help-auto): what Madeira showed the player (a launch error's words), first.
    static func report(game: String?, device: String, shown: String? = nil) -> String {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return "" }
        let log = ClaudeHelp.chosenLog(in: docs).map(HelpReport.read)
        let cfg = try? String(contentsOf: docs.appendingPathComponent(MadeiraConfig.fileName), encoding: .utf8)
        var text = HelpReport.text(build: BuildStamp.text, device: device, log: log, game: game, cfg: cfg)
        if let shown, !shown.isEmpty {
            text = "## What Madeira showed the player\n" + PrivacyScrub.text(shown) + "\n\n" + text
        }
        return GetHelpCore.clip(text)
    }

    // MARK: The server

    static func send(_ request: GetHelpCore.Request, done: @escaping (GetHelpCore.Outcome, Int) -> Void) -> URLSessionDataTask? {
        guard let key else {
            LogStore.shared.log("[get-help] not set up: this build has no MadeiraGetHelpKey", level: .error)
            done(.failed(L(GetHelpCore.notSetUpMessage)), 0)
            return nil
        }
        let body = GetHelpCore.body(request)
        let started = Date()
        LogStore.shared.log("[get-help] sent: \(request.game) (\(request.reason), \(body.count) bytes, keep \(request.keep_report ? 1 : 0))")
        let task = URLSession.shared.dataTask(with: GetHelpCore.urlRequest("help", key: key, body: body)) { data, response, error in
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if let error = error as? URLError, error.code == .cancelled { return }
            let outcome = GetHelpCore.outcome(data: data, status: (response as? HTTPURLResponse)?.statusCode, error: error)
            switch outcome {
            case .answer(let answer):
                LogStore.shared.log("[get-help] answer: \(answer.kind ?? "?"), confidence \(answer.confidence ?? "?"), "
                                    + "\(answer.steps?.count ?? 0) step(s), \(answer.config?.lines.count ?? 0) setting line(s), \(ms) ms")
            case .failed:
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let code = (try? JSONDecoder().decode(GetHelpCore.Answer.self, from: data ?? Data()))?.error ?? "-"
                LogStore.shared.log("[get-help] failed: HTTP \(status), \(code), \(error.map { String(describing: $0) } ?? "no network error"), \(ms) ms", level: .error)
            }
            DispatchQueue.main.async { done(outcome, ms) }
        }
        task.resume()
        return task
    }

    /// Thumbs up or down; nothing is shown if it fails.
    static func feedback(requestID: String, helped: Bool) {
        guard let key, let body = try? JSONSerialization.data(withJSONObject: ["request_id": requestID, "helped": helped]) else { return }
        URLSession.shared.dataTask(with: GetHelpCore.urlRequest("feedback", key: key, body: body)) { _, _, _ in }.resume()
        LogStore.shared.log("[get-help] feedback: \(helped ? "helped" : "did not help")")
    }

    // MARK: Did the fix work? (fix-check, the server's results log)

    /// An Apply waiting for the next play of that game.
    struct FixCheck: Codable, Equatable, Identifiable {
        var requestID: String
        var title: String
        var windowsPath: String
        var appliedAt: Date
        var id: String { requestID }
    }

    private static let fixChecksKey = "get-help-fix-checks"
    /// Windows path -> the last Apply for that game, waiting for its next play.
    static var fixChecks: [String: FixCheck] {
        get { defaults.data(forKey: fixChecksKey).flatMap { try? JSONDecoder().decode([String: FixCheck].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: fixChecksKey) }
    }

    /// After Apply: ask about it after the next play.
    static func watchFix(requestID: String, windowsPath: String, title: String) {
        var all = fixChecks
        all[windowsPath] = FixCheck(requestID: requestID, title: title, windowsPath: windowsPath, appliedAt: Date())
        fixChecks = all
        LogStore.shared.log("[get-help] fix-check: will ask about \(title) after its next play")
    }

    static func stopWatching(_ windowsPath: String) {
        var all = fixChecks
        guard all.removeValue(forKey: windowsPath) != nil else { return }
        fixChecks = all
    }

    /// POST /result: worked is the player's Yes / No (nil: Not Sure, or not asked after a crash).
    static func sendResult(_ check: FixCheck, worked: Bool?, seconds: Double, ended: String) {
        stopWatching(check.windowsPath)
        guard let key else { return }
        let body: [String: Any] = ["request_id": check.requestID, "worked": worked.map { $0 as Any } ?? NSNull(),
                                   "ran_seconds": Int(max(0, seconds)), "ended": ended]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        URLSession.shared.dataTask(with: GetHelpCore.urlRequest("result", key: key, body: data)) { _, _, _ in }.resume()
        LogStore.shared.log("[get-help] fix-check: \(check.title): \(worked.map { $0 ? "worked" : "did not work" } ?? "not answered"), ran \(Int(seconds)) s, ended \(ended)")
    }

    // MARK: Apply and Undo

    /// Beside the game's own config: <hash>.get-help.json, what Undo takes out.
    static func recordURL(_ windowsPath: String) -> URL? {
        GameProfile(windowsPath: windowsPath).url?.deletingPathExtension().appendingPathExtension("get-help.json")
    }

    static func record(_ windowsPath: String) -> GetHelpCore.Record? {
        guard let url = recordURL(windowsPath), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GetHelpCore.Record.self, from: data)
    }

    private static func save(_ record: GetHelpCore.Record?, _ windowsPath: String) {
        guard let url = recordURL(windowsPath) else { return }
        if let record, let data = try? JSONEncoder().encode(record) { try? data.write(to: url, options: .atomic) }
        else { try? FileManager.default.removeItem(at: url) }
    }

    enum Applied { case added(Int), already, failed }

    /// Adds the lines to the game's own config and keeps what Undo needs.
    static func apply(_ lines: [GetHelpCore.ConfigLine], windowsPath: String, title: String) -> Applied {
        let file = GameProfile(windowsPath: windowsPath)
        let date = Date().formatted(date: .abbreviated, time: .shortened)
        let before = file.text
        guard let change = GetHelpCore.apply(lines, to: before, date: date) else {
            LogStore.shared.log("[get-help] apply: \(title) already has these setting(s)")
            return .already
        }
        file.text = change.text
        guard file.text == change.text else {
            LogStore.shared.log("[get-help] apply: could not write \(title)'s config", level: .error)
            return .failed
        }
        var record = Self.record(windowsPath) ?? GetHelpCore.Record(game: title, date: date, added: [])
        record.added += change.added
        record.date = date
        save(record, windowsPath)
        let keys = change.added.filter { !$0.hasPrefix("#") }
        LogStore.shared.log("[get-help] applied \(keys.count) line(s) to \(title)'s config: \(keys.joined(separator: "; "))")
        return .added(keys.count)
    }

    /// Takes the lines Get Help added out of the game's config again.
    @discardableResult
    static func undo(windowsPath: String, title: String) -> Bool {
        guard let record = record(windowsPath) else { return false }
        let file = GameProfile(windowsPath: windowsPath)
        let after = GetHelpCore.undo(record.added, from: file.text)
        file.text = after
        save(nil, windowsPath)
        stopWatching(windowsPath)
        LogStore.shared.log("[get-help] undo: took \(record.added.filter { !$0.hasPrefix("#") }.count) line(s) out of \(title)'s config")
        return true
    }
}

/// What the sheet is about: a game, by its Windows path (its config's name).
struct GetHelpTarget: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var windowsPath: String
    /// "crash" after a game stopped by itself or a start failed, "player" from the game's page.
    var reason: String
    /// (get-help-auto) What Madeira showed the player (the starting screen's or the alert's
    /// words): the sheet's red line, and the first part of the report.
    var error: String? = nil
    /// (get-help-auto) Opened over the starting screen: closing it goes back to the library.
    var onStartScreen = false
}

/// The offer after a game stopped by itself, the sheet that opens by itself after a launch
/// error, and Play Again.
@MainActor final class GetHelpCenter: ObservableObject {
    static let shared = GetHelpCenter()
    @Published var offer: GetHelpTarget?
    /// The sheet over the library (LibraryView, GetHelpOffer).
    @Published var open: GetHelpTarget?
    /// (get-help-auto) The sheet over the starting screen (LibraryHUD, GetHelpStartScreen).
    @Published var startOpen: GetHelpTarget?
    /// (get-help-auto) Play Again in the sheet: the library starts this game once it shows.
    @Published var playAgain: UUID?
    /// (get-help-auto) The last game Get Help opened for by itself, so the "<game> Stopped"
    /// offer that follows the same failure ([game-end]) does not ask again.
    private var lastShown: (title: String, at: Date)?
    private func shownJustNow(_ title: String) -> Bool {
        guard let lastShown else { return false }
        return lastShown.title == title && Date().timeIntervalSince(lastShown.at) < 300
    }

    /// From LogTrail: a game ended by itself (`why` says how), or Madeira closed while it ran.
    nonisolated static func stopped(title: String, windowsPath: String?, why: String) {
        guard GetHelp.enabled, GetHelp.offers else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if shared.shownJustNow(title) {
                    LogStore.shared.log("[get-help] offer: \(title) (\(why)): Get Help already opened for this")
                    return
                }
                LogStore.shared.log("[get-help] offer: \(title) (\(why))")
                shared.offer = GetHelpTarget(title: title, windowsPath: windowsPath ?? "", reason: "crash")
            }
        }
    }

    /// (get-help-auto) A launch error: the Dock stopped on the starting screen, a Windows
    /// error, or a start that failed. Get Help opens by itself a second later, with the
    /// error's words; false when it is off (env.MADEIRA_GET_HELP or _OFFER = 0), and the
    /// caller shows its own alert.
    @discardableResult
    nonisolated static func launchError(title: String, windowsPath: String, error: String, onStartScreen: Bool) -> Bool {
        guard GetHelp.enabled, GetHelp.offers else { return false }
        // At once: the "<game> Stopped" offer for the same failure ([game-end]) stays away.
        DispatchQueue.main.async { MainActor.assumeIsolated { shared.lastShown = (title, Date()); shared.offer = nil } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                guard shared.open == nil, shared.startOpen == nil else { return }
                if onStartScreen, !LibraryModel.shared.startingScreen { return }   // the player closed it already
                shared.offer = nil
                LogStore.shared.log("[get-help] auto-open: \(title) (\(LogTrail.clip(error, 120)))\(onStartScreen ? " on the starting screen" : "")")
                let target = GetHelpTarget(title: title, windowsPath: windowsPath, reason: "crash", error: error, onStartScreen: onStartScreen)
                if onStartScreen { shared.startOpen = target } else { shared.open = target }
            }
        }
        return true
    }

    /// (fix-check) "Did the fix work for <game>?", after the player ended a game played
    /// since Apply.
    @Published var fixAsk: FixAsk?
    struct FixAsk: Identifiable, Equatable {
        var check: GetHelp.FixCheck
        var seconds: Double
        var ended: String
        var id: String { check.requestID }
    }

    /// (fix-check) From LogTrail's [game-end]: a game run that started after an Apply ended.
    /// ended: "crash" (stopped by itself), "quit" (the player ended it) or "normal".
    nonisolated static func gameFinished(windowsPath: String?, started: Date, seconds: Double, ended: String) {
        guard GetHelp.enabled, let windowsPath else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let check = GetHelp.fixChecks[windowsPath], started > check.appliedAt else { return }
                if ended == "crash" {
                    GetHelp.sendResult(check, worked: nil, seconds: seconds, ended: ended)   // the "<game> Stopped" offer follows
                } else {
                    shared.fixAsk = FixAsk(check: check, seconds: seconds, ended: ended)
                }
            }
        }
    }

    /// (get-help-auto) The starting screen's Get Help button.
    func openOnStartScreen(_ entry: LibraryEntry, error: String?) {
        lastShown = (entry.title, Date())
        startOpen = GetHelpTarget(title: entry.title, windowsPath: entry.windowsPath, reason: "crash", error: error, onStartScreen: true)
    }
}

/// The library's offer: an alert once the library shows, then the sheet; and Play Again.
struct GetHelpOffer: ViewModifier {
    /// LibraryView.play: Play Again in the sheet starts the game through the usual Play.
    var play: (LibraryEntry) -> Void = { _ in }
    @ObservedObject private var center = GetHelpCenter.shared
    @ObservedObject private var model = LibraryModel.shared
    func body(content: Content) -> some View {
        content
            // On a view of its own, so it does not take the place of the library's other alerts.
            .background {
                Color.clear
                    .alert(String(format: L("%@ Stopped"), center.offer?.title ?? ""),
                           isPresented: Binding(get: { center.offer != nil && model.error == nil && model.current == nil && center.open == nil },
                                                set: { if !$0 { center.offer = nil } })) {
                        Button("Get Help") {
                            center.open = center.offer
                            center.offer = nil
                        }
                        Button("Not Now", role: .cancel) {
                            LogStore.shared.log("[get-help] offer: not now")
                            center.offer = nil
                        }
                    } message: {
                        Text("It closed unexpectedly. Get Help looks at what happened and tells you what to try. It takes a few seconds.")
                    }
            }
            // (fix-check) "Did the fix work?" after the next play since Apply.
            .background {
                Color.clear
                    .alert(String(format: L("Did the fix work for %@?"), center.fixAsk?.check.title ?? ""),
                           isPresented: Binding(get: { center.fixAsk != nil && center.offer == nil && model.error == nil && model.current == nil && center.open == nil },
                                                set: { if !$0 { center.fixAsk = nil } })) {
                        Button("Yes") { answerFix(true) }
                        Button("No") { answerFix(false) }
                        Button("Not Sure", role: .cancel) { answerFix(nil) }
                    } message: {
                        Text("Get Help changed this game's settings last time. Your answer helps us give the next player the right fix.")
                    }
            }
            .sheet(item: $center.open, onDismiss: startPlayAgain) { target in
                GetHelpSheet(target: target)
                    .modifier(ClaimGamepadEvents())
                    .logScreen("get help: \(target.title)")
            }
            // (get-help-auto) Play Again from the starting screen's sheet or the game page's: the
            // library shows again (the session ended), then the game starts.
            .onAppear(perform: startPlayAgain)
            .onChange(of: center.playAgain) { _, _ in if center.open == nil { startPlayAgain() } }
    }

    /// (fix-check) Yes / No / Not Sure. No opens Get Help again for the next step.
    private func answerFix(_ worked: Bool?) {
        guard let ask = center.fixAsk else { return }
        center.fixAsk = nil
        GetHelp.sendResult(ask.check, worked: worked, seconds: ask.seconds, ended: ask.ended)
        if worked == false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                MainActor.assumeIsolated {
                    center.open = GetHelpTarget(title: ask.check.title, windowsPath: ask.check.windowsPath, reason: "player")
                }
            }
        }
    }

    private func startPlayAgain() {
        guard let id = center.playAgain else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated {
                guard center.playAgain == id, model.current == nil, center.open == nil else { return }
                center.playAgain = nil
                guard let entry = model.entries.first(where: { $0.id == id }) else { return }
                LogStore.shared.log("[get-help] play again: \(entry.title)")
                play(entry)
            }
        }
    }
}

/// (get-help-auto) The starting screen's sheet (LibraryHUD): it opens by itself a second after
/// "Madeira Dock stopped", or from the screen's Get Help button. Closing it closes the
/// starting screen too, back to the library, so the player never hunts for Stop.
struct GetHelpStartScreen: ViewModifier {
    @ObservedObject private var center = GetHelpCenter.shared
    @ObservedObject private var model = LibraryModel.shared
    @ObservedObject private var dockStart = DockStartScreen.shared
    func body(content: Content) -> some View {
        content
            .sheet(item: $center.startOpen, onDismiss: closed) { target in
                GetHelpSheet(target: target)
                    .modifier(ClaimGamepadEvents())
                    .logScreen("get help: \(target.title)")
            }
            .onChange(of: dockStart.failure) { _, failure in
                guard let failure, let entry = model.startingEntry else { return }
                GetHelpCenter.launchError(title: entry.title, windowsPath: entry.windowsPath, error: failure, onStartScreen: true)
            }
    }

    private func closed() {
        guard model.current != nil, model.startingScreen else { return }
        LogStore.shared.log("[get-help] closed on the starting screen: back to the library")
        model.stopStartToLibrary()
    }
}

/// Game details: the Get Help row. LibraryDetail presents the sheet (getHelpSheet).
struct GetHelpRow: View {
    var open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Label { Text("Get Help").foregroundStyle(.primary) } icon: { Image(systemName: "lifepreserver").foregroundStyle(Color.accentColor) }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
    }
}

extension View {
    /// The Get Help sheet for one game (Game details); `closed` runs when it goes away.
    func getHelpSheet(_ open: Binding<Bool>, entry: LibraryEntry, closed: @escaping () -> Void) -> some View {
        sheet(isPresented: open, onDismiss: closed) {
            GetHelpSheet(target: GetHelpTarget(title: entry.title, windowsPath: entry.windowsPath, reason: "player"))
                .modifier(ClaimGamepadEvents())
                .logScreen("get help: \(entry.title)")
        }
    }
}

/// Game details › Advanced: Undo Get Help, while its lines are in the game's config.
struct GetHelpUndoSection: View {
    let windowsPath: String
    let title: String
    var undone: () -> Void
    /// Bumped by Undo, so the section reads the record again and goes.
    @State private var undoCount = 0
    var body: some View {
        let _ = undoCount
        if let record = GetHelp.record(windowsPath) {
            Section {
                Button("Undo Get Help", systemImage: "arrow.uturn.backward") {
                    GetHelp.undo(windowsPath: windowsPath, title: title)
                    undoCount += 1
                    undone()
                }
            } footer: {
                Text(String(format: L("Takes out the settings Get Help added to this game on %@."), record.date))
            }
        }
    }
}

/// (get-help-auto) "Share Log for Discord": the same short, scrubbed report Get Help sends, as one
/// plain "<game> log.txt" (about 30 KB; Discord shows a .txt and its bot deletes a .zip).
/// Also Settings › Logs and Game details › Advanced (ShareLogsButton, LogsView.swift).
enum DiscordLog {
    /// Writes the report to a temporary "<game> log.txt". Off the main thread.
    static func file(title: String?, report: String) -> URL? {
        let safe = (title ?? "Madeira").map { "/\\:?*\"<>|".contains($0) ? "-" : $0 }
        let name = String(String(safe).prefix(60)).trimmingCharacters(in: .whitespaces) + " log.txt"
        let url = LogFiles.shareFolder.appendingPathComponent(name)
        do { try report.write(to: url, atomically: true, encoding: .utf8) } catch {
            LogStore.shared.log("[logs] could not write \(name): \(error)", level: .error)
            return nil
        }
        LogStore.shared.log("[logs] share \(name) (\(report.utf8.count) bytes, scrubbed report)")
        return url
    }
}

/// (get-help-auto) The button that makes and shares DiscordLog's file. `report` is the one the sheet
/// already made; without it the button makes its own.
struct DiscordLogButton: View {
    let entry: LibraryEntry?
    var report: String? = nil
    var shown: String? = nil
    var big = false
    var title = "Share Log for Discord"
    @State private var file: DiscordLogFile?
    @State private var busy = false
    var body: some View {
        Button(action: make) {
            HStack(spacing: 8) {
                if busy { ProgressView() } else { Image(systemName: "doc.text") }
                Text(L(title)).fontWeight(big ? .bold : .semibold)
            }
            .frame(maxWidth: big ? .infinity : nil, minHeight: big ? 52 : nil)
        }
        .modifier(GetHelpButtonStyle(prominent: big))
        .disabled(busy)
        .sheet(item: $file) { ActivitySheet(items: [$0.url]) }
    }
    private func make() {
        guard !busy else { return }
        busy = true
        let entry = entry, made = report, shown = shown
        let game = entry.map(ClaudeHelp.gameText)
        let device = ClaudeHelp.deviceLine()
        DispatchQueue.global(qos: .userInitiated).async {
            let text = made ?? GetHelp.report(game: game, device: device, shown: shown)
            let url = DiscordLog.file(title: entry?.title, report: text)
            DispatchQueue.main.async {
                busy = false
                if let url { file = DiscordLogFile(url: url) }
            }
        }
    }
}

private struct DiscordLogFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// Big filled buttons for the sheet's main action, grey ones for the rest.
struct GetHelpButtonStyle: ViewModifier {
    var prominent: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if prominent { content.buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 14)) }
        else { content.buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 14)) }
    }
}

/// The sheet: what is sent (the first time), then the answer as a walkthrough: one short
/// step per screen in big type, an Apply screen for setting lines, and a last screen with
/// Play Again and Share Log for Discord. Players barely read, so each screen says one thing.
struct GetHelpSheet: View {
    let target: GetHelpTarget
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model = LibraryModel.shared

    enum Phase: Equatable { case consent, sending, answer(GetHelpCore.Answer), failed(String) }
    /// One screen of the walkthrough.
    enum Page: Equatable { case step(String), apply([GetHelpCore.ConfigLine]), last }
    @State private var phase: Phase = GetHelp.consented ? .sending : .consent
    @State private var report: String?
    @State private var dontKeep = GetHelp.dontKeep
    @State private var task: URLSessionDataTask?
    @State private var sentAt = Date()
    @State private var applied: GetHelp.Applied?
    @State private var helped: Bool?
    @State private var copied = false
    @State private var page = 0
    @State private var seeReport = false

    private var entry: LibraryEntry? {
        model.entries.first { $0.windowsPath.lowercased() == target.windowsPath.lowercased() && !target.windowsPath.isEmpty }
            ?? model.entries.first { $0.title == target.title }
    }
    private var windowsPath: String { target.windowsPath.isEmpty ? (entry?.windowsPath ?? "") : target.windowsPath }

    var body: some View {
        NavigationStack {
            screen
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
                .navigationTitle("Get Help").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(phase == .consent ? L("Cancel") : L("Close")) { close() } }
                }
                .navigationDestination(isPresented: $seeReport) { reportPage }
        }
        .onAppear(perform: prepare)
        .onDisappear { task?.cancel() }
        // The sheet claims the controller (ClaimGamepadEvents): B closes (or goes back a step), A does the big button.
        .onReceive(LibraryController.shared.commands) { command in
            if command == "back" { if case .answer = phase, page > 0 { page -= 1 } else { close() } }
            if command == "accept" { primary() }
        }
    }

    @ViewBuilder private var screen: some View {
        switch phase {
        case .consent: consent
        case .sending: sending
        case .answer(let answer): walkthrough(answer)
        case .failed(let message): failed(message)
        }
    }

    /// The parts every screen has: the text at the top, the buttons at the bottom.
    private func layout<Top: View, Bottom: View>(@ViewBuilder top: () -> Top, @ViewBuilder bottom: () -> Bottom) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { top() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 24)
            }
            VStack(spacing: 10) { bottom() }
                .padding(.horizontal, 24).padding(.bottom, 20).padding(.top, 8)
        }
    }

    /// The red line: what went wrong, when Madeira showed an error.
    @ViewBuilder private var errorLine: some View {
        if let error = target.error {
            Text(String(format: L("%@ didn't start"), target.title) + (error.isEmpty ? "" : ": " + shortError(error)))
                .font(.subheadline.weight(.semibold)).foregroundStyle(.red)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        }
    }
    /// The error's first sentence, without "Export the diagnostic log" (Get Help does that now).
    private func shortError(_ error: String) -> String {
        let first = error.components(separatedBy: ". ").first ?? error
        return first.hasSuffix(".") ? first : first + "."
    }

    private func bigButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.bold).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .modifier(GetHelpButtonStyle(prominent: true))
    }
    private func greyButton(_ title: String, _ symbol: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol) }
                Text(title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 46)
        }
        .modifier(GetHelpButtonStyle(prominent: false))
    }

    // MARK: Phases

    @ViewBuilder private var consent: some View {
        layout {
            errorLine
            Text("Let's find out why").font(.largeTitle.bold())
            Text("Madeira sends a short report about this game and gets you an answer in a few seconds.")
                .font(.title3).foregroundStyle(.secondary)
            Text("Your name, accounts and other personal details are taken out first. Madeira's helper uses Claude by Anthropic.")
                .font(.body).foregroundStyle(.secondary)
        } bottom: {
            Button(action: send) {
                HStack(spacing: 8) {
                    if report == nil { ProgressView(); Text("Getting the report ready…") }
                    else { Text("Send Report").fontWeight(.bold) }
                }
                .frame(maxWidth: .infinity, minHeight: 52)
            }
            .modifier(GetHelpButtonStyle(prominent: true))
            .disabled(report == nil)
            Button("See What's Sent") { seeReport = true }.disabled(report == nil)
            Text("Madeira keeps this report for 30 days, with personal details taken out, to find fixes.")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Don't keep my report", isOn: $dontKeep)
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var sending: some View {
        layout {
            TimelineView(.periodic(from: sentAt, by: 1)) { context in
                VStack(spacing: 18) {
                    ProgressView().controlSize(.large).padding(.top, 80)
                    Text(report == nil ? "Reading the game's log…" : "Looking at what happened…").font(.title2.bold())
                    Text(context.date.timeIntervalSince(sentAt) > 12 ? "Still working. Almost there." : "This usually takes about 5 seconds.")
                        .font(.title3).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            }
        } bottom: {
            greyButton(L("Cancel")) { close() }
        }
    }

    /// The answer's screens: the server's steps, an Apply screen when it sent setting lines
    /// (and the game's config is known), and the last screen.
    private func pages(_ answer: GetHelpCore.Answer) -> [Page] {
        var out = (answer.steps ?? []).prefix(3).map { Page.step($0) }
        if let lines = answer.config?.lines, !lines.isEmpty { out.append(.apply(lines)) }
        out.append(.last)
        return out
    }

    @ViewBuilder private func walkthrough(_ answer: GetHelpCore.Answer) -> some View {
        let all = pages(answer)
        let index = min(page, all.count - 1)
        layout {
            if index == 0 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What happened").font(.subheadline.weight(.semibold))
                    Text(answer.answer ?? "").font(.body)
                    if answer.confidence == "low" {
                        Text("This is our best guess.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                .padding(.bottom, 12)
            }
            Text(String(format: L("Step %d of %d"), index + 1, all.count).uppercased())
                .font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor)
            pageText(all[index])
            dots(all.count, index)
        } bottom: {
            pageButtons(all[index], answer: answer, last: index == all.count - 1)
            if index > 0 { greyButton(L("Back")) { page = index - 1 } }
        }
        .animation(.easeOut(duration: 0.2), value: page)
    }

    @ViewBuilder private func pageText(_ page: Page) -> some View {
        switch page {
        case .step(let text):
            Text(text).font(.title.bold()).fixedSize(horizontal: false, vertical: true)
        case .apply(let lines):
            Text(windowsPath.isEmpty ? L("Copy the fix into this game's config.") : L("Apply the fix to this game.")).font(.title.bold())
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines, id: \.self) { line in
                    if !line.plain.isEmpty { Text(line.plain).font(.body) }
                    Text(line.line).font(.callout.monospaced()).foregroundStyle(.green)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            Text(windowsPath.isEmpty
                 ? L("Game details > Advanced > This game's config.")
                 : String(format: L("Only %@ changes. You can undo it any time."), target.title))
                .font(.subheadline).foregroundStyle(.secondary)
            appliedLine
        case .last:
            Text(entry == nil ? L("Close Get Help and play the game again.") : L("Close Get Help and tap Play again."))
                .font(.title.bold())
            appliedLine
            rating
        }
    }

    /// "Applied to <game> · Undo", once Apply ran.
    @ViewBuilder private var appliedLine: some View {
        switch applied {
        case .added?:
            HStack(spacing: 6) {
                Label(String(format: L("Applied to %@"), target.title), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text(verbatim: "·").foregroundStyle(.secondary)
                Button("Undo") {
                    GetHelp.undo(windowsPath: windowsPath, title: target.title)
                    applied = nil
                }
            }
            .font(.subheadline)
        case .already?:
            Label("This game already has these settings.", systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green)
        case .failed?:
            Label("Madeira couldn't save the settings. Try again.", systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder private var rating: some View {
        if case .answer(let answer) = phase, let id = answer.request_id {
            if let helped {
                Label(helped ? L("Thanks! Glad it helped.") : L("Thanks for telling us."),
                      systemImage: helped ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("Did this help?").font(.subheadline).foregroundStyle(.secondary)
                    Button { rate(id, true) } label: { Image(systemName: "hand.thumbsup") }.buttonStyle(.bordered)
                    Button { rate(id, false) } label: { Image(systemName: "hand.thumbsdown") }.buttonStyle(.bordered)
                }
                .padding(.top, 8)
            }
        }
    }

    private func dots(_ count: Int, _ index: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { i in
                Circle().fill(i == index ? Color.primary : Color.secondary.opacity(0.35)).frame(width: 9, height: 9)
            }
        }
        .frame(maxWidth: .infinity).padding(.top, 18)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func pageButtons(_ page: Page, answer: GetHelpCore.Answer, last: Bool) -> some View {
        switch page {
        case .step:
            bigButton(L("Next")) { next() }
        case .apply(let lines):
            if windowsPath.isEmpty {
                bigButton(copied ? L("Copied") : L("Copy Settings")) {
                    UIPasteboard.general.string = lines.map(\.line).joined(separator: "\n")
                    copied = true
                }
                greyButton(L("Next")) { next() }
            } else if applied == nil || applied == .failed {
                bigButton(String(format: L("Apply to %@"), target.title)) { if apply(lines) != .failed { next() } }
                greyButton(L("Skip")) { next() }
            } else {
                bigButton(L("Next")) { next() }
            }
        case .last:
            if entry != nil { bigButton(L("Play Again")) { playAgain() } } else { bigButton(L("Done")) { close() } }
            DiscordLogButton(entry: entry, report: report, title: "Still stuck? Share Log for Discord")
            Text("Makes one small text file. Post it in the Madeira Discord.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    @ViewBuilder private func failed(_ message: String) -> some View {
        layout {
            errorLine
            Text("Get Help can't answer right now").font(.largeTitle.bold())
            Text(message).font(.title3).foregroundStyle(.secondary)
            Text("Do this instead".uppercased()).font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor).padding(.top, 24)
            Text("Tap Share Log for Discord and post the file in the Madeira Discord.").font(.title2.bold())
        } bottom: {
            DiscordLogButton(entry: entry, report: report, shown: target.error, big: true)
            if GetHelp.key != nil { greyButton(L("Try Again"), "arrow.clockwise", action: send) }
            // Get Help from Claude: the messages above name it as the other way.
            ClaudeHelpButton(entry: entry).font(.subheadline)
        }
    }

    private var reportPage: some View {
        ScrollView {
            Text(report ?? "")
                .font(.caption2.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("What's Sent").navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Actions

    /// The report is made at once, in the background (it reads the log).
    private func prepare() {
        guard report == nil else { return }
        sentAt = Date()
        let game = entry.map(ClaudeHelp.gameText)
        let device = ClaudeHelp.deviceLine()
        let shown = target.error
        let sendWhenReady = phase == .sending
        DispatchQueue.global(qos: .userInitiated).async {
            let text = GetHelp.report(game: game, device: device, shown: shown)
            DispatchQueue.main.async {
                report = text
                if sendWhenReady { send() }
            }
        }
    }

    private func send() {
        guard let report else { phase = .sending; return }
        GetHelp.consented = true
        GetHelp.dontKeep = dontKeep
        phase = .sending
        sentAt = Date()
        applied = nil; helped = nil; page = 0
        let request = GetHelpCore.Request(install_id: GetHelp.installID, game: target.title, app_version: BuildStamp.text,
                                          reason: target.reason, report: report, keep_report: !dontKeep)
        task?.cancel()
        task = GetHelp.send(request) { outcome, _ in
            switch outcome {
            case .answer(let answer):
                if answer.kind == "not_madeira" {
                    var shown = answer; shown.answer = L(GetHelpCore.notMadeiraAnswer); shown.config = nil; shown.steps = []
                    phase = .answer(shown)
                } else {
                    phase = .answer(answer)
                }
            case .failed(let message):
                phase = .failed(L(message))   // the app's own messages are translated; the server's stay as sent
            }
        }
    }

    private func next() {
        guard case .answer(let answer) = phase else { return }
        page = min(page + 1, pages(answer).count - 1)
    }

    @discardableResult
    private func apply(_ lines: [GetHelpCore.ConfigLine]) -> GetHelp.Applied {
        let result = GetHelp.apply(lines, windowsPath: windowsPath, title: target.title)
        applied = result
        // (fix-check) Ask after the next play whether it worked.
        if case .added = result, case .answer(let answer) = phase, let id = answer.request_id {
            GetHelp.watchFix(requestID: id, windowsPath: windowsPath, title: target.title)
        }
        return result
    }

    private func rate(_ id: String, _ value: Bool) {
        helped = value
        GetHelp.feedback(requestID: id, helped: value)
    }

    /// Play Again: the sheet closes (over the starting screen, the session closes too), and
    /// the library starts the game again through the usual Play (GetHelpOffer).
    private func playAgain() {
        guard let entry else { close(); return }
        GetHelpCenter.shared.playAgain = entry.id
        close()
    }

    /// What A does: the screen's big button.
    private func primary() {
        switch phase {
        case .consent: if report != nil { send() }
        case .answer(let answer):
            let all = pages(answer)
            switch all[min(page, all.count - 1)] {
            case .step: next()
            case .apply(let lines):
                if windowsPath.isEmpty || (applied != nil && applied != .failed) || apply(lines) != .failed { next() }
            case .last: playAgain()
            }
        case .failed: if GetHelp.key != nil { send() } else { close() }
        case .sending: break
        }
    }

    private func close() {
        task?.cancel()
        dismiss()
    }
}

extension GetHelp.Applied: Equatable {}
