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
//    and a last screen with Play Again and Save copy for Discord (a plain .txt).
//
//  The sheet answers at once: the report is made while the first screen shows,
//  a spinner with words says what is going on, and every failure has plain words,
//  Try Again and Save copy for Discord. The first time it says what is sent and lets
//  the player read it; after that it sends straight away.
//
//  env.MADEIRA_GET_HELP = 0 hides all of it; env.MADEIRA_GET_HELP_OFFER = 0 only
//  the offer after a game stopped and the sheet opening by itself after a launch error. The server's key comes from the build (Info.plist
//  MadeiraGetHelpKey, written by the build like MadeiraBuild); without it the sheet
//  says Get Help isn't set up and offers Save copy for Discord.
//

import SwiftUI
import CryptoKit
import UIKit

enum GetHelp {
    /// Get Help on a game's page and after a game stopped: sends the scrubbed report to Madeira's help
    /// server and shows its answer, with Apply and Undo for setting lines. 0 hides it.
    static let enabled = MadeiraConfig.flag("MADEIRA_GET_HELP")
    /// The "<game> Stopped. Get Help?" offer in the library after a game stopped by itself or Madeira
    /// closed while it ran. 0 hides only the offer.
    static let offers = MadeiraConfig.flag("MADEIRA_GET_HELP_OFFER")
    /// (stopped-smart) The "Stopped" offer only for a real crash, never for an installer, a helper program or a game's
    /// own exit; its words say why; it names the game on the library's stage; an older offer goes when a new game starts.
    /// env.MADEIRA_STOPPED_SMART = 0: the old rule and text.
    static let stoppedSmart = MadeiraConfig.flag("MADEIRA_STOPPED_SMART")
    /// (get-help-remove) The server's `remove` lines are shown on the Apply screen and taken out of the game's own config
    /// by Apply, each left behind as a "# Get Help removed ..." comment row. env.MADEIRA_GET_HELP_REMOVE = 0: `remove` is ignored.
    static let removeEnabled = MadeiraConfig.flag("MADEIRA_GET_HELP_REMOVE")
    /// (get-help-froze) "Game stuck? Get Help" in the in-game Session menu: Get Help reads the log so far while the game
    /// is still running. env.MADEIRA_GET_HELP_FROZE_ROW = 0 hides the row.
    static let frozeRow = MadeiraConfig.flag("MADEIRA_GET_HELP_FROZE_ROW")
    /// (get-help-words) The "tell us in your own words" box under "Not what you saw?" (120 words at most).
    /// env.MADEIRA_GET_HELP_WORDS = 0: no box, nothing typed is sent.
    static let wordsEnabled = MadeiraConfig.flag("MADEIRA_GET_HELP_WORDS")
    /// (report-button) Get Help as a Report button: the sheet asks "What happened?" (optional words), sends, and says
    /// "Report sent" with a known fix if the server knows one. Nothing is written back to the player.
    /// env.MADEIRA_REPORT_BUTTON = 0: the old Get Help screens and answer walkthrough.
    static let reportButton = MadeiraConfig.flag("MADEIRA_REPORT_BUTTON")
    /// (report-button) The name of the button that opens the sheet.
    static var buttonTitle: String { L(reportButton ? "Report" : "Get Help") }
    /// (rate-after-run) The one-tap "How did <game> go?" card after a clean run of 60 s or more.
    /// env.MADEIRA_RATE_PROMPT = 0: the card never shows and nothing is recorded or sent.
    static let rateEnabled = MadeiraConfig.flag("MADEIRA_RATE_PROMPT") && enabled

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
    // MARK: Player ID (player-id)
    /// Off switch: `env.MADEIRA_PLAYER_ID = 0` in madeira.cfg hides the ID and stops sending it.
    static var playerIDOn: Bool { MadeiraConfig.flag("MADEIRA_PLAYER_ID") }
    private static let idAlphabet = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")   // no 0 O 1 I L
    /// A short code a player can read out ("MD-7K3F-Q2"), made from the random install id above:
    /// no hardware identifier, so it is not tied to the device or a person. nil when switched off.
    static var playerID: String? {
        guard playerIDOn, let u = UUID(uuidString: installID)?.uuid else { return nil }
        let bytes = [u.0, u.1, u.2, u.3, u.4, u.5]
        let c = bytes.map { idAlphabet[Int($0) % idAlphabet.count] }
        return "MD-" + String(c[0...3]) + "-" + String(c[4...5])
    }
    /// The Reset ID button is hidden (the maintainer: players would press it over and over);
    /// `env.MADEIRA_PLAYER_ID_RESET = 1` in madeira.cfg brings it back.
    static var playerResetOn: Bool { MadeiraConfig.flag("MADEIRA_PLAYER_ID_RESET", fallback: false) }
    /// Reset ID: a fresh install id, so the short code changes with it.
    static func resetPlayerID() { defaults.set(UUID().uuidString, forKey: "get-help-install-id") }

    /// The player has seen what Get Help sends, and that reports are kept (keep-reports-30:
    /// a new key, so players who agreed to the old "only if ticked" screen see it once more).
    /// (log-outbox) a new key while logs also go to the team, so the new wording is seen once.
    private static var consentKey: String { LogOutbox.enabled ? "get-help-consented-3" : "get-help-consented-2" }
    static var consented: Bool {
        get { defaults.bool(forKey: consentKey) }
        set { defaults.set(newValue, forKey: consentKey) }
    }

    // MARK: The report

    /// The same player's report as Get Help from Claude (HelpReport.swift), scrubbed.
    /// Reads the log, so it runs off the main thread; `game` and `device` are read on
    /// the main thread first (ClaudeHelp.gameText, ClaudeHelp.deviceLine).
    /// `shown` (get-help-auto): what Madeira showed the player (a launch error's words), first.
    /// `title` (game-log-pick): only that game's last run is read; with no run of it in any
    /// log, the report says there is no log (and `foundRun` tells the sheet).
    /// `run` (launch-logs): the game's run, when the caller already has it.
    static func report(game: String?, title: String?, device: String, shown: String? = nil, run: URL? = nil) -> String {
        reportAndRun(game: game, title: title, device: device, shown: shown, run: run).text
    }

    /// `linuxLog` (help-linux-log rev 2): also the end of the Wine Linux game log, for the report the server gets.
    static func reportAndRun(game: String?, title: String?, device: String, shown: String? = nil,
                             linuxLog: Bool = false, run: URL? = nil) -> (text: String, foundRun: Bool) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return ("", false) }
        let log = (run ?? ClaudeHelp.logFor(title: title, in: docs)).map(HelpReport.read)
        let cfg = MadeiraConfig.readText(docs.appendingPathComponent(MadeiraConfig.fileName))  // [cfg-lossy-help] upstream PR 629
        var text = HelpReport.text(build: BuildStamp.text, device: device, log: log, game: game, cfg: cfg, title: title,
                                   endLine: LastRunEnd.reportLine(title: title))   // (last-run-end)
        if let shown, !shown.isEmpty {
            text = "## What Madeira showed the player\n" + PrivacyScrub.text(shown) + "\n\n" + text
        }
        let clipped = GetHelpCore.clip(text)
        return (linuxLog ? withLinuxLog(clipped) : clipped, log != nil)
    }

    /// (help-linux-log rev 2) Adds RunLedger.linuxGameLog() in the room the report leaves under maxReport, so only
    /// the Linux log is ever cut for it (its newest end stays). 400 is kept free for the "What the player saw" line
    /// added later. Off: env.MADEIRA_HELP_LINUX_LOG = 0.
    /// (help-linux-log-run) Not for a run that says it used another engine: the newest Linux log is then an older
    /// run's, and Get Help answered about that one.
    private static func withLinuxLog(_ report: String) -> String {
        if report.contains("\nEngine in this run: "), !report.contains("\nEngine in this run: Wine Linux") { return report }
        let room = GetHelpCore.maxReport - report.utf16.count - 400
        // Scrubbing can make the text longer than the bytes asked for: ask for less until it fits.
        for cap in [room - 200, room / 2, room / 4] where cap >= 1024 {
            let log = RunLedger.linuxGameLog(cap: cap)
            guard !log.isEmpty else { return report }
            if log.utf16.count <= room {
                LogStore.shared.log("[get-help] Wine Linux game log: \(log.utf16.count) characters added to the report")
                return report + log
            }
        }
        return report
    }

    /// (get-help-files) Where GetHelpFiles finds this game's files: the Dock Steam client, the
    /// game's folder and its last run. Read on the main thread (the library), cheap.
    static func places(for entry: LibraryEntry?, title: String, hasRun: Bool) -> GetHelpFiles.Places {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let drive = LibraryModel.drive
        return GetHelpFiles.Places(
            steamRoot: MadeiraDock.clientRoot,
            gameFolder: entry.flatMap { GetHelpFiles.gameFolder(drive: drive, relativePath: $0.relativePath,
                                                                ownFolder: MadeiraConfig.flag("MADEIRA_GET_HELP_OWN_FOLDER")) }
                .flatMap { GetHelpUpload.gameOnly($0, drive: drive) ? $0 : nil },
            runLog: { docs.flatMap { ClaudeHelp.gameRunLog(title: title, in: $0) } },
            hasRun: hasRun)
    }

    /// (game-log-pick) No log has this game's run: play it first.
    static let noRunMessage = "We couldn't find a log of this game. Play it once until it goes wrong, then tap Get Help again."

    // MARK: The server

    static func send(_ request: GetHelpCore.Request, done: @escaping (GetHelpCore.Outcome, Int) -> Void) -> URLSessionDataTask? {
        guard let key else {
            LogStore.shared.log("[get-help] not set up: this build has no MadeiraGetHelpKey", level: .error)
            done(.failed(L(GetHelpCore.notSetUpMessage)), 0)
            return nil
        }
        let body = GetHelpCore.body(request)
        LogOutbox.shared.enqueue(kind: "help-report", data: body, game: request.game, contentType: "application/json")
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

    // MARK: Works now (a game that had a Get Help report and runs well afterwards)

    /// A game this player sent a Get Help report for, until they answer "Does it work now?" once.
    struct Reported: Codable, Equatable, Identifiable {
        var title: String
        var windowsPath: String
        var at: Date
        var asked: Bool
        var id: String { windowsPath }
    }

    private static let reportedKey = "get-help-reported"
    /// Windows path -> the game's last report from this player.
    static var reported: [String: Reported] {
        get { defaults.data(forKey: reportedKey).flatMap { try? JSONDecoder().decode([String: Reported].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: reportedKey) }
    }

    /// A report was sent for this game: ask "Does it work now?" after a good play (once).
    static func noteReport(title: String, windowsPath: String) {
        var all = reported
        all[windowsPath] = Reported(title: title, windowsPath: windowsPath, at: Date(), asked: false)
        reported = all
    }

    /// The question was answered (or its logs sent): stop asking until the next report.
    static func closeReport(_ windowsPath: String) {
        var all = reported
        guard all.removeValue(forKey: windowsPath) != nil else { return }
        reported = all
    }

    /// The game's logs, sent as a run that works, and the question closed when they got there.
    @MainActor static func sendWorks(_ report: Reported, done: @escaping (Bool) -> Void) {
        let entry = LibraryModel.shared.entries.first { $0.windowsPath == report.windowsPath }
        GetHelpUpload.sendWorks(title: report.title, windowsPath: report.windowsPath, gameText: entry.map(ClaudeHelp.gameText)) { ok in
            if ok { closeReport(report.windowsPath) }
            done(ok)
        }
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

    /// removed(n): only lines were taken out (get-help-remove); Undo cannot bring them back, so no Undo is offered.
    enum Applied { case added(Int), removed(Int), already, failed
        /// added or removed: the game's config changed (fix-check asks after the next play).
        var changedConfig: Bool { switch self { case .added, .removed: return true; default: return false } }
    }

    /// (get-help-remove) Takes the lines out of the game's own config (never madeira.cfg). Returns how many lines went;
    /// 0 when none matched or the config could not be written. Undo Get Help does not bring them back: the comment
    /// rows say what went, and Reset to Recommended or typing the line again does.
    static func removeLines(_ lines: [GetHelpCore.ConfigLine], windowsPath: String, title: String) -> Int {
        guard removeEnabled, !windowsPath.isEmpty else { return 0 }
        let file = GameProfile(windowsPath: windowsPath)
        let change = GetHelpCore.removeLines(lines, from: file.text, date: Date().formatted(date: .abbreviated, time: .shortened))
        guard !change.removed.isEmpty else { return 0 }
        file.text = change.text
        // The writer may add a final newline, so compare without trailing whitespace.
        guard file.text.trimmingCharacters(in: .whitespacesAndNewlines) == change.text.trimmingCharacters(in: .whitespacesAndNewlines) else {
            LogStore.shared.log("[get-help] remove: could not write \(title)'s config", level: .error)
            return 0
        }
        LogStore.shared.log("[get-help] removed \(change.removed.count) line(s) from \(title)'s config: \(change.removed.joined(separator: "; "))")
        return change.removed.count
    }

    /// Adds the lines to the game's own config (and, get-help-steam-starts, sets Madeira Dock's
    /// "Steam starts" for Steam game `steamApp`) and keeps what Undo needs.
    /// `source` (auto-tune-writer): Get Help, or auto-tune for one rule. Both go through here, so they share one record:
    /// auto-tune never sets a key Get Help set, and Get Help's lines first take out an auto-tune block with the same key.
    static func apply(_ lines: [GetHelpCore.ConfigLine], steamStarts program: String? = nil, steamApp: Int? = nil,
                      windowsPath: String, title: String, source: GetHelpCore.Source = .getHelp) -> Applied {
        let file = GameProfile(windowsPath: windowsPath)
        let date = Date().formatted(date: .abbreviated, time: .shortened)
        let tag = source.isAutoTune ? "[auto-tune]" : "[get-help]"
        var record = Self.record(windowsPath) ?? GetHelpCore.Record(game: title, date: date, added: [])
        let conflicts = GetHelpCore.conflicts(lines, source: source, record: Self.record(windowsPath))
        var lines = lines
        if !conflicts.dropKeys.isEmpty {
            lines.removeAll { conflicts.dropKeys.contains($0.key.trimmingCharacters(in: .whitespaces)) }
            LogStore.shared.log("\(tag) apply: left out \(conflicts.dropKeys.sorted().joined(separator: ", ")) for \(title): Get Help set it")
        }
        var text = file.text
        if !conflicts.autoTuneBlocks.isEmpty {
            let picked = conflicts.autoTuneBlocks
            let removed = GetHelpCore.removing({ picked.contains($0) }, from: record)
            text = GetHelpCore.undo(blocks: GetHelpCore.blocks(of: record), picked: { picked.contains($0) }, from: text)
            record = removed.record ?? GetHelpCore.Record(game: title, date: date, added: [])
            LogStore.shared.log("[get-help] apply: took out \(picked.count) auto-tune block(s) for \(title) that set the same setting(s)")
        }
        let change = lines.isEmpty ? nil : GetHelpCore.apply(lines, to: text, date: date, source: source)
        if let change { text = change.text }
        if text != file.text {
            file.text = text
            guard file.text == text else {
                LogStore.shared.log("\(tag) apply: could not write \(title)'s config", level: .error)
                return .failed
            }
        }
        var count = 0
        if let change {
            record = GetHelpCore.adding(change.added, source: source, date: date, to: record)
            let keys = change.added.filter { !$0.hasPrefix("#") }
            count += keys.count
            LogStore.shared.log("\(tag) applied \(keys.count) line(s) to \(title)'s config: \(keys.joined(separator: "; "))")
        }
        if program != nil, steamApp != nil, source.isAutoTune {
            LogStore.shared.log("[auto-tune] apply: Steam starts is Get Help's only; left as it is for \(title)")
        } else if let program, let steamApp, DockStartProgram.chosen(steamApp) != program {
            let before = DockStartProgram.chosen(steamApp)
            DockStartProgram.setChosen(steamApp, program)
            // A second Apply keeps the choice from before the first, so Undo goes all the way back.
            let kept = record.steamStarts.flatMap { $0.appID == steamApp ? $0 : nil }
            record.steamStarts = .init(appID: steamApp, before: kept.map(\.before) ?? before, set: program)
            count += 1
            LogStore.shared.log("[get-help] applied Steam starts = \(program) to \(title) (app=\(steamApp), was \(before ?? "steam"))")
        }
        guard count > 0 else {
            if !conflicts.autoTuneBlocks.isEmpty { save(record.added.isEmpty && record.steamStarts == nil ? nil : record, windowsPath) }
            LogStore.shared.log("\(tag) apply: \(title) already has these setting(s)")
            return .already
        }
        record.date = date
        save(record, windowsPath)
        return .added(count)
    }

    /// (auto-tune-writer) Whether Get Help has lines (or a Steam starts choice) in this game's record.
    static func hasGetHelp(_ record: GetHelpCore.Record) -> Bool {
        record.steamStarts != nil || GetHelpCore.blocks(of: record).contains { !GetHelpCore.Source(tag: $0.source).isAutoTune }
    }

    /// (auto-tune-writer) When Get Help last added lines (for the Undo Get Help footer), else the record's date.
    static func getHelpDate(_ record: GetHelpCore.Record) -> String {
        GetHelpCore.blocks(of: record).last { !GetHelpCore.Source(tag: $0.source).isAutoTune }?.date ?? record.date
    }

    /// (auto-tune-writer) Takes auto-tune's lines out again: the newest block of `rule`, or every auto-tune block
    /// when `rule` is nil. Get Help's lines stay. False when there was nothing to take out.
    @discardableResult
    static func undoAutoTune(windowsPath: String, title: String, rule: String? = nil) -> Bool {
        guard let record = record(windowsPath) else { return false }
        let all = GetHelpCore.blocks(of: record)
        let mine = all.indices.filter {
            let s = GetHelpCore.Source(tag: all[$0].source)
            return s.isAutoTune && (rule == nil || s == .autoTune(rule!))
        }
        // By position: the newest block of the rule only, even when an older one looks the same.
        let picked = Set(rule == nil ? mine : Array(mine.suffix(1)))
        guard !picked.isEmpty else { return false }
        let removed = GetHelpCore.removing(at: picked, from: record)
        let file = GameProfile(windowsPath: windowsPath)
        file.text = GetHelpCore.undo(blocks: all, pickedAt: { picked.contains($0) }, from: file.text)
        save(removed.record, windowsPath)
        LogStore.shared.log("[auto-tune] undo: took \(removed.lines.filter { !$0.hasPrefix("#") }.count) line(s) out of \(title)'s config")
        return true
    }

    /// Takes the lines Get Help added out of the game's config again (auto-tune's lines stay).
    @discardableResult
    static func undo(windowsPath: String, title: String) -> Bool {
        guard let full = record(windowsPath) else { return false }
        let isHelp: (GetHelpCore.Record.Block) -> Bool = { !GetHelpCore.Source(tag: $0.source).isAutoTune }
        let split = GetHelpCore.removing(isHelp, from: full)
        let record = GetHelpCore.Record(game: full.game, date: full.date, added: split.lines, steamStarts: full.steamStarts)
        if !record.added.isEmpty {
            let file = GameProfile(windowsPath: windowsPath)
            file.text = GetHelpCore.undo(blocks: GetHelpCore.blocks(of: full), picked: isHelp, from: file.text)
        }
        // (get-help-steam-starts) "Steam starts" goes back, unless the player picked another program since.
        if let s = record.steamStarts {
            let current = DockStartProgram.chosen(s.appID)
            if let back = GetHelpCore.undoSteamStarts(s, current: current) {
                DockStartProgram.setChosen(s.appID, back)
                LogStore.shared.log("[get-help] undo: Steam starts = \(back ?? "steam") for \(title) (app=\(s.appID))")
            } else {
                LogStore.shared.log("[get-help] undo: Steam starts left at \(current ?? "steam") for \(title): changed since Get Help set it")
            }
        }
        // Auto-tune's blocks stay in the record; Steam starts went back above.
        var left = split.record
        left?.steamStarts = nil
        save(left.flatMap { $0.added.isEmpty ? nil : $0 }, windowsPath)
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
    /// (stopped-fix) Shown again after auto-tune's scan (GetHelpCenter.autoTuneJudged).
    var reshown = false
    /// (stopped-smart) The plain sentence the "<game> Stopped" alert showed (what Madeira knows
    /// about why it stopped); the sheet shows the same sentence on top.
    var cause: String? = nil
    /// (get-help-froze) Opened from the in-game menu while the game still runs: the report says the player saw it
    /// freeze, the last screen has no Play Again (the game is still up), Done goes back to the game.
    var live = false
    /// (stopped-offer-checks) The game never showed a window: the offer does not say it "closed".
    var noWindow = false
}

/// (get-help-tidy) Plain words for players. The Get Help server and Madeira's own error texts
/// carry program names, "JIT", "Madeira Dock" and "Export the log". `plain` swaps those for words
/// anyone reads; the screens show the original in a collapsed "Details" when it differs.
/// Off: env.MADEIRA_GET_HELP_TIDY = 0 (every screen shows the text as it was).
enum PlainWords {
    static var on: Bool { MadeiraConfig.flag("MADEIRA_GET_HELP_TIDY") }
    static func plain(_ text: String) -> String {
        guard on else { return text }
        var t = text
        let swaps: [(String, String)] = [
            ("Export the log and try again.", "Try again."),
            ("Madeira Dock", "Madeira's game launcher"),
            ("JIT memory", "memory"), ("JIT pool", "memory"),
        ]
        for (a, b) in swaps { t = t.replacingOccurrences(of: a, with: b, options: .caseInsensitive) }
        let regexes: [(String, String)] = [
            (#"\s*Export the (diagnostics? |diagnostic )?log( to report it)?\.?"#, ""),
            (#"Windows error 0x[0-9A-Fa-f]+( \([^)]*\))?"#, "a Windows error"),
            (#"\b0x[0-9A-Fa-f]{5,}\b"#, "an error code"),
            (#"\b[A-Za-z0-9_\-\.]+\.(exe|dll|sys)\b"#, "a program file"),
        ]
        for (pattern, with) in regexes {
            t = t.replacingOccurrences(of: pattern, with: with, options: [.regularExpression, .caseInsensitive])
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// The original text, to show under "Details" when `plain` changed it; nil when there is nothing to add.
    static func details(_ text: String) -> String? { on && plain(text) != text ? text : nil }
    /// A title for an alert: the game's name when the message is about the game, else "Madeira".
    static func alertTitle(for message: String?) -> String {
        guard on else { return L("Library") }
        if let game = LogTrail.lastTitle, let message, message.contains(game) { return game }
        return "Madeira"
    }
}

/// (get-help-tidy) A caption "Details" that opens to the original, technical text.
struct PlainDetails: View {
    let original: String
    var body: some View {
        DisclosureGroup(L("Details")) {
            Text(original).font(.footnote).foregroundStyle(.secondary)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.footnote)
    }
}

/// The offer after a game stopped by itself, the sheet that opens by itself after a launch
/// error, and Play Again.
@MainActor final class GetHelpCenter: ObservableObject {
    static let shared = GetHelpCenter()
    @Published var offer: GetHelpTarget?
    /// (stopped-smart) The game the Library should put on its stage when the "Stopped" box shows,
    /// so the box and the screen behind it are about the same game. The page takes it once (takeFocus).
    struct FocusGame: Equatable { var title: String; var path: String }
    @Published var focus: FocusGame?
    func takeFocus() -> FocusGame? { defer { focus = nil }; return focus }
    /// (stopped-fix) Fix this game in the Stopped box: env.MADEIRA_STOPPED_FIX, and the same switches as Advanced's button.
    static var stoppedFixOn: Bool {
        MadeiraConfig.flag("MADEIRA_STOPPED_FIX") && GetHelp.enabled && AutoTune.enabled && MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON")
    }
    /// (stopped-fix) AutoTune.judge reads the run's log after the Stopped box was set up (LogTrail: stopped, then ended),
    /// so the box first shows without Fix this game. When the scan changed whether a fix is waiting for the game the box
    /// is about, show the box again with the right buttons and first sentence.
    private var stoppedFixShown: [UUID: Bool] = [:]
    func stoppedShown(_ o: GetHelpTarget) {
        if stoppedFixShown[o.id] == nil { stoppedFixShown = [o.id: AutoTune.pendingOffer(o.windowsPath) != nil] }
    }
    func autoTuneJudged(_ windowsPath: String) {
        guard Self.stoppedFixOn, let o = offer, o.windowsPath == windowsPath, open == nil else { return }
        let ready = AutoTune.pendingOffer(windowsPath) != nil
        guard stoppedFixShown[o.id] != ready else { return }
        LogStore.shared.log("[stopped-fix] \(o.title): Fix this game \(ready ? "is ready now" : "is gone"); the Stopped box shows again")
        offer = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            MainActor.assumeIsolated {
                // Not when anything happened in the gap: another game started (stopped-smart), a sheet opened, or a
                // start error took the place of this box.
                guard self.offer == nil, self.open == nil, self.startOpen == nil, LibraryModel.shared.current == nil,
                      !self.shownJustNow(o.title) else { return }
                var n = o
                n.reshown = true
                self.stoppedFixShown = [n.id: ready]
                self.offer = n
            }
        }
    }
    /// (auto-fix-self) The fix Madeira tried by itself did not help and was taken out again: the Stopped box for
    /// that game gives way to Get Help itself, half a second later (the same gap as launchError's auto-open).
    /// Nothing happens when no Stopped box is up for this game, or a sheet is open already.
    func autoFixDidNotHelp(_ windowsPath: String) {
        guard GetHelp.enabled, GetHelp.offers, let o = offer, o.windowsPath == windowsPath, open == nil, startOpen == nil else { return }
        LogStore.shared.log("[auto-fix-self] \(o.title): the fix did not help and is out again; opening Get Help")
        offer = nil
        lastShown = (o.title, Date())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MainActor.assumeIsolated {
                guard self.offer == nil, self.open == nil, self.startOpen == nil, LibraryModel.shared.current == nil else { return }
                self.open = o
            }
        }
    }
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

    /// (stopped-smart) Is this end a crash worth a "Stopped" box, and the plain words for it.
    /// Quiet (not a crash): a helper program (installer, prerequisite, redistributable) that ended
    /// while the game's window showed; a game that showed its window, ran 2 minutes or more and
    /// left with a plain exit code (its own Exit); an installer-like entry (title has install/setup)
    /// that left without a window and without a Windows error. A Windows error or a Wine crash always counts.
    /// Off: env.MADEIRA_STOPPED_SMART = 0 (the old rule: any Windows error, non-zero exit code or no window).
    struct StopVerdict { var crashed: Bool; var words: String? }
    nonisolated static func verdict(reason: String?, code: String, why: String, windowShown: Bool,
                                    seconds: Double, wineCrash: Bool, title: String) -> StopVerdict {
        let winErr = code.hasPrefix("Windows error")
        let badCode = code.hasPrefix("exit code ") && !code.hasPrefix("exit code 0")
        let noWindow = why == "it stopped before its window showed"
        let legacy = reason == nil && (winErr || badCode || noWindow)
        guard GetHelp.stoppedSmart else { return StopVerdict(crashed: legacy, words: nil) }
        guard legacy else { return StopVerdict(crashed: false, words: nil) }
        // (exit-3-crash) 3 is what abort() and Unreal's fatal errors end with: a crash, however long the game ran.
        let hard = winErr || wineCrash || code == "exit code 3" || code.hasPrefix("exit code 3 ")
        let lower = code.lowercased()
        let helper = ["prereq", "vcredist", "vc_redist", "dxsetup", "dotnet", "redist", "setup", "install", "crashhandler",
                      "crashreport", "unins"].contains { lower.contains($0) }
        let titleLower = title.lowercased()
        let installerTitle = ["install", "setup", "redist"].contains { titleLower.contains($0) }
        if !hard, helper, windowShown { return quiet("a helper program's exit code, window showed") }
        if !hard, windowShown, seconds >= 120 { return quiet("its own exit after \(Int(seconds)) s") }
        if !hard, noWindow, installerTitle { return quiet("installer-like entry, no window") }
        // (eac-stop-words) 60105 = 0xEAC9: Easy Anti-Cheat's starter could not start (LogSummary.eacExitCode).
        // Get Help has nothing to try for it, so the box says that instead.
        if code == "exit code 60105" || code.hasPrefix("exit code 60105 ") {
            return StopVerdict(crashed: true, words: String(format: L("%@ opens through Easy Anti-Cheat, which can't run on the Wine iOS engine, so the game stopped. It needs the Wine Linux engine."), title))
        }
        let lead: String
        if winErr || wineCrash { lead = noWindow ? "%@ crashed before its window appeared." : "%@ crashed." }
        else if noWindow { lead = "%@ stopped before its window appeared." }
        else { lead = "%@ closed with an error." }
        return StopVerdict(crashed: true,
                           words: String(format: L(lead), title) + " " + L("Get Help looks at the log and tells you what to try."))
    }
    private nonisolated static func quiet(_ why: String) -> StopVerdict {
        LogStore.shared.log("[get-help] stopped-smart: no offer (\(why))")
        return StopVerdict(crashed: false, words: nil)
    }

    /// (stopped-smart) A new game session started: an offer for an earlier stop is stale, so it goes
    /// (it showed another game's name over the new game's library).
    nonisolated static func sessionStarted(title: String) {
        guard GetHelp.stoppedSmart else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let old = shared.offer {
                    LogStore.shared.log("[get-help] offer for \(old.title) dropped: \(title) started")
                    shared.offer = nil
                }
            }
        }
    }

    /// From LogTrail: a game ended by itself (`why` says how), or Madeira closed while it ran.
    /// `cause`: the plain sentence for the alert (nil: the old fixed text).
    nonisolated static func stopped(title: String, windowsPath: String?, why: String, atLaunch: Bool = false, cause: String? = nil) {
        // (log-outbox) its logs go to the team without a tap (Send crash reports off: not sent).
        if LogOutbox.autoSend, !(offerChecks && isInstaller(windowsPath)) {
            LogOutbox.sendRun(kind: "auto-logs", title: title, windowsPath: windowsPath ?? "", atLaunch: atLaunch)
        }
        guard GetHelp.enabled, GetHelp.offers else { return }
        if offerChecks, isInstaller(windowsPath) {
            LogStore.shared.log("[get-help] offer: \(title) (\(why)): skipped, an installer or setup program")
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if shared.shownJustNow(title) {
                    LogStore.shared.log("[get-help] offer: \(title) (\(why)): Get Help already opened for this")
                    return
                }
                // (stopped-smart) Another game is running now: this stop is old news.
                if GetHelp.stoppedSmart, LibraryModel.shared.current != nil {
                    LogStore.shared.log("[get-help] offer: \(title) (\(why)): not shown, another game is running")
                    return
                }
                LogStore.shared.log("[get-help] offer: \(title) (\(why))")
                shared.offer = GetHelpTarget(title: title, windowsPath: windowsPath ?? "", reason: "crash", cause: cause,
                                             noWindow: offerChecks && why.hasPrefix("it stopped before its window showed"))
                if GetHelp.stoppedSmart { shared.focus = FocusGame(title: title, path: windowsPath ?? "") }
                if let o = shared.offer { shared.stoppedShown(o) }   // (stopped-fix) what the box shows now
            }
        }
    }

    /// (stopped-offer-checks) The "<game> Stopped" offer: not for an installer or setup program, and
    /// "It stopped before its window opened" when no window showed. (A leftover offer from an earlier run is
    /// already dropped when the next game starts: sessionStarted, stopped-smart.)
    /// env.MADEIRA_STOPPED_OFFER_CHECKS = 0 goes back to before.
    nonisolated static let offerChecks = MadeiraConfig.flag("MADEIRA_STOPPED_OFFER_CHECKS")

    /// (launch-error-logs) env.MADEIRA_LAUNCH_ERROR_LOGS = 0 turns it off.
    nonisolated static let launchErrorLogs = MadeiraConfig.flag("MADEIRA_LAUNCH_ERROR_LOGS")

    /// The program's own file name says it installs or removes something (vortex-setup.exe, unins000.exe).
    nonisolated static func isInstaller(_ windowsPath: String?) -> Bool {
        guard let windowsPath else { return false }
        let file = (windowsPath.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? "").lowercased()
        return ["setup", "install", "unins", "redist", "dxsetup"].contains { file.contains($0) }
    }

    /// (get-help-auto) A launch error: the Dock stopped on the starting screen, a Windows
    /// error, or a start that failed. Get Help opens by itself a second later, with the
    /// error's words; false when it is off (env.MADEIRA_GET_HELP or _OFFER = 0), and the
    /// caller shows its own alert.
    @discardableResult
    nonisolated static func launchError(title: String, windowsPath: String, error: String, onStartScreen: Bool) -> Bool {
        // (launch-error-logs) A failed start sends its logs like a crash does, unless [game-end] just sent them.
        if launchErrorLogs, LogOutbox.autoSend, !isInstaller(windowsPath) {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
                guard !LogOutbox.autoSent(title, within: 60) else { return }
                LogOutbox.sendRun(kind: "auto-logs", title: title, windowsPath: windowsPath)
            }
        }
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
    /// (works-now) "Does <game> work now?" after a good play of a game with a report.
    @Published var worksAsk: GetHelp.Reported?
    /// (rate-after-run) "How did <game> go?" card.
    @Published var rateAsk: RateAsk?
    struct RateAsk: Identifiable, Equatable {
        let id = UUID()
        var title: String
        var windowsPath: String
        var steamApp: Int?
        var seconds: Double
    }

    /// (rate-after-run) From LogTrail's [game-end], only for a CLEAN run: the player quit it or it ended
    /// with exit code 0, a window showed, and no Windows error. Never after a crash or failed start
    /// (the "<game> Stopped" offer and Get Help's auto-open own those). Runs after gameFinished (same
    /// queue), so a "Did the fix work?" / "Does it work now?" alert that was just set wins: no second ask.
    /// 60 s or more, once per game per day.
    nonisolated static func ratePrompt(title: String, windowsPath: String?, seconds: Double) {
        guard GetHelp.rateEnabled, let windowsPath, seconds >= 60 else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard shared.fixAsk == nil, shared.worksAsk == nil, shared.offer == nil,
                      shared.open == nil, shared.startOpen == nil, shared.rateAsk == nil else { return }
                let key = "rate.asked." + windowsPath
                let last = UserDefaults.standard.double(forKey: key)
                guard Date().timeIntervalSince1970 - last > 86_400 else { return }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
                let entry = LibraryModel.shared.entries.first { $0.windowsPath == windowsPath }
                shared.rateAsk = RateAsk(title: title, windowsPath: windowsPath, steamApp: entry?.steamAppID, seconds: seconds)
                LogStore.shared.log("[rate] ask: \(title), ran \(Int(seconds)) s")
            }
        }
    }

    /// (rate-after-run) The answer: "worked" or "problems" (with the chips), or nil = skipped / timed out.
    /// Appended to Documents/run-history/answers.txt (tab-separated, scrubbed, newest 300 lines) and
    /// POSTed to /rate. Nothing personal: game title, Steam app id, build, device model, answer, chips,
    /// seconds, a short hash of the game's own config. No name, no path, no log.
    @MainActor func answerRate(_ ask: RateAsk, answer: String?, problems: [String]) {
        guard rateAsk?.id == ask.id else { return }
        rateAsk = nil
        guard let answer else { LogStore.shared.log("[rate] skipped: \(ask.title)"); return }
        let cfg = GameProfile(windowsPath: ask.windowsPath).text
        let hash = SHA256.hash(data: Data(cfg.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let fields: [String] = [ISO8601DateFormatter().string(from: Date()), BuildStamp.text, LogRuns.device, ask.title,
                                ask.steamApp.map(String.init) ?? "", answer, problems.joined(separator: ","),
                                String(Int(ask.seconds)), hash]
        LogStore.shared.log("[rate] \(ask.title): \(answer)\(problems.isEmpty ? "" : " (" + problems.joined(separator: ", ") + ")"), ran \(Int(ask.seconds)) s, config \(hash)")
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let dir = docs.appendingPathComponent("run-history", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("answers.txt")
            let line = PrivacyScrub.line(fields.map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t"))
            var lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            lines.append(line)
            try? (lines.suffix(300).joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        guard let key = GetHelp.key else { return }
        var body: [String: Any] = ["game": ask.title, "steam_app": ask.steamApp.map { $0 as Any } ?? NSNull(), "answer": answer,
                                   "problems": problems, "ran_seconds": Int(ask.seconds), "build": BuildStamp.text,
                                   "device": LogRuns.device, "config_hash": hash]
        // (auto-fix-learn) A "worked" after 60 s or more also sends this game's own config lines ("key = value", at
        // most 12). Filtered here, before anything is sent: only catalogued switch / number / fixed-choice keys with a
        // value of that kind (ConfigCatalog.shareable); free text such as args or paths never leaves the device. Then
        // PrivacyScrub'd as well. install_id is the random per-install UUID Get Help already sends (no hardware id).
        // The server counts this device once toward the shared-configs review. env.MADEIRA_AUTO_FIX_LEARN = 0: not sent.
        if answer == "worked", ask.seconds >= 60, MadeiraConfig.flag("MADEIRA_AUTO_FIX_LEARN") {
            // Not the auto-fixer's own lines (pool-split, NOCOPY...): those are Madeira's, and were once wrong (Cyberpunk).
            let own = Set(AutoTune.addedLines(ask.windowsPath).compactMap { $0.split(separator: "=").first.map { String($0).trimmingCharacters(in: .whitespaces) } })
            let lines = GameProfile.parse(cfg).filter { !own.contains($0.key) && ConfigCatalog.shareable(key: $0.key, value: $0.value) }.sorted { $0.key < $1.key }.prefix(12).map { "\($0.key) = \($0.value)" }
            if !lines.isEmpty { body["lines"] = lines.map { PrivacyScrub.line($0) }; body["install_id"] = GetHelp.installID }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        URLSession.shared.dataTask(with: GetHelpCore.urlRequest("rate", key: key, body: data)) { _, _, _ in }.resume()
    }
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
                guard let check = GetHelp.fixChecks[windowsPath], started > check.appliedAt else {
                    // (works-now) A game with an unanswered report ran 3 minutes and ended normally: ask once.
                    if ended != "crash", seconds >= 180, let report = GetHelp.reported[windowsPath], !report.asked, started > report.at {
                        shared.worksAsk = report
                    }
                    return
                }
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

/// (rate-after-run) "How did <game> go?": Worked / Problems / Skip, then optional chips. Never blocks:
/// no alert, gone by itself after 20 s. Controller: A = Worked (or Send), X = Problems, B = Skip.
/// (stock-apple-stage4) The rate card's buttons: Apple's .borderedProminent tinted, or .bordered.
struct StockRateButton: ViewModifier {
    let prominent: Bool
    let color: Color
    @ViewBuilder func body(content: Content) -> some View {
        if prominent { content.buttonStyle(.borderedProminent).tint(color) } else { content.buttonStyle(.bordered) }
    }
}

struct RateCard: View {
    let ask: GetHelpCenter.RateAsk
    @State private var choosing = false
    @State private var picked: Set<String> = []
    private static let chips = ["Crashed", "Black screen", "Too slow", "No sound", "Controls", "Won't start"]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(choosing ? L("What went wrong?") : String(format: L("How did %@ go?"), ask.title)).font(.headline)
            if choosing {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(Self.chips, id: \.self) { chip in
                        if StockApple.stage4 {
                            // (stock-apple-stage4) Apple's bordered capsule; a picked one is filled.
                            let on = picked.contains(chip)
                            Button { if on { picked.remove(chip) } else { picked.insert(chip) } } label: {
                                Text(L(chip)).font(.subheadline)
                                    .frame(maxWidth: .infinity)
                            }
                            .modifier(StockRateButton(prominent: on, color: .orange))
                            .buttonBorderShape(.capsule)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        } else {
                        Button { if picked.contains(chip) { picked.remove(chip) } else { picked.insert(chip) } } label: {
                            Text(L(chip)).font(.subheadline).padding(.horizontal, 12).padding(.vertical, 7)
                                .background(picked.contains(chip) ? Color.orange : Color.gray.opacity(0.35), in: Capsule())
                        }.buttonStyle(.plain)
                        }
                    }
                }
                HStack(spacing: 8) {
                    button(L("Send"), .orange, prominent: true) { send("problems") }
                    button(L("Skip"), .gray) { send(nil) }
                }
            } else {
                HStack(spacing: 8) {
                    button(L("Worked"), .green, prominent: true) { send("worked") }
                    button(L("Problems"), .orange, prominent: true) { choosing = true }
                    button(L("Skip"), .gray) { send(nil) }
                }
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .task(id: "\(ask.id)\(choosing)\(picked.count)") {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !Task.isCancelled { send(nil) }
        }
        // The controller through PadHighlight's layer (its own onReceive would also let the library act on the press).
        .modifier(PadLayerModifier(name: "rate-card", back: { send(nil) },
                                   play: { if choosing { send("problems") } else { choosing = true } },
                                   accept: { send(choosing ? "problems" : "worked") }))
    }
    @ViewBuilder private func button(_ title: String, _ color: Color, prominent: Bool = false, _ action: @escaping () -> Void) -> some View {
        if StockApple.stage4 {
            // (stock-apple-stage4) Apple's buttons: the answer in its color as a prominent button, Skip plain bordered.
            Button(action: action) {
                Text(title).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity)
            }
            .modifier(StockRateButton(prominent: prominent, color: color))
            .controlSize(.large)
        } else {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                .background(color.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain)
        }
    }
    private func send(_ answer: String?) {
        GetHelpCenter.shared.answerRate(ask, answer: answer, problems: answer == "problems" ? Self.chips.filter(picked.contains) : [])
    }
}

/// The library's offer: an alert once the library shows, then the sheet; and Play Again.
struct GetHelpOffer: ViewModifier {
    /// iOS Reduce Motion: the one-tap card fades in instead of sliding up (env.MADEIRA_REDUCE_MOTION = 0 restores the slide).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// LibraryView.play: Play Again in the sheet starts the game through the usual Play.
    var play: (LibraryEntry) -> Void = { _ in }
    @ObservedObject private var center = GetHelpCenter.shared
    @ObservedObject private var model = LibraryModel.shared
    /// (stopped-fix) First sentence of the Stopped box when Fix this game has a known fix for this game.
    private func stoppedLead(_ o: GetHelpTarget?) -> String {
        guard let o, GetHelpCenter.stoppedFixOn, let offer = AutoTune.pendingOffer(o.windowsPath) else { return "" }
        if offer.players != nil { return offer.reason + " " + L("Fix this game uses those settings. Undo is on the game's page.") + " " }   // (worked-settings)
        return L("It closed the same way twice. Madeira knows one fix to try.") + " "
    }

    /// One of this modifier's alerts is up.
    private var asking: Bool {
        (center.offer != nil || center.fixAsk != nil || center.worksAsk != nil)
            && model.error == nil && model.current == nil && center.open == nil
    }

    func body(content: Content) -> some View {
        content
            // On a view of its own, so it does not take the place of the library's other alerts.
            .background {
                Color.clear
                    .alert(String(format: L("%@ Stopped"), center.offer?.title ?? ""),
                           isPresented: Binding(get: { center.offer != nil && model.error == nil && model.current == nil && center.open == nil },
                                                set: { if !$0 { center.offer = nil } })) {
                        // (stopped-fix) After the same failure twice, when auto-tune has one fix waiting for this game.
                        // env.MADEIRA_STOPPED_FIX = 0: not offered here.
                        if let o = center.offer, GetHelpCenter.stoppedFixOn, AutoTune.pendingOffer(o.windowsPath) != nil {
                            Button("Fix this game") {
                                let r = AutoTune.fixThisGame(windowsPath: o.windowsPath, title: o.title)
                                LogStore.shared.log("[stopped-fix] \(o.title): Fix this game from the Stopped box: \(r)")
                                NotificationCenter.default.post(name: AutoTune.configChanged, object: o.windowsPath)
                                center.offer = nil
                            }
                        }
                        Button("Get Help") {
                            center.open = center.offer
                            center.offer = nil
                        }
                        // (get-help-tidy) Get Help is the bold, default button.
                        .keyboardShortcut(PlainWords.on ? KeyboardShortcut.defaultAction : nil)
                        Button("Not Now", role: .cancel) {
                            LogStore.shared.log("[get-help] offer: not now")
                            center.offer = nil
                        }
                    } message: {
                        // stopped-smart's own sentence first; else (stopped-offer-checks) "before its window opened" when none showed.
                        Text(stoppedLead(center.offer) + (center.offer?.cause ?? (center.offer?.noWindow == true
                             ? L("It stopped before its window opened. Get Help looks at what happened and tells you what to try. It takes a few seconds.")
                             : L("It closed unexpectedly. Get Help looks at what happened and tells you what to try. It takes a few seconds.")))
                             + (LogOutbox.autoSend ? " " + L("Madeira is sending this run's logs to the Madeira team.") : ""))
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
            // (works-now) "Does it work now?": Yes sends that run's logs.
            .background {
                Color.clear
                    .alert(String(format: L("Does %@ work now?"), center.worksAsk?.title ?? ""),
                           isPresented: Binding(get: { center.worksAsk != nil && center.fixAsk == nil && center.offer == nil && model.error == nil && model.current == nil && center.open == nil },
                                                set: { if !$0 { endWorksAsk() } })) {
                        Button("Yes") { answerWorks(true) }
                        Button("No") { answerWorks(false) }
                        Button("Not Sure", role: .cancel) { answerWorks(nil) }
                    } message: {
                        Text("Get Help looked at this game before. If it runs well now, Yes sends its last run's logs, with personal details taken out, so the team can see what fixed it.")
                    }
            }
            // (rate-after-run) The one-tap card. Hidden while any Get Help alert, sheet or error shows.
            .overlay(alignment: .bottom) {
                if let ask = center.rateAsk, center.offer == nil, center.fixAsk == nil, center.worksAsk == nil,
                   model.error == nil, model.current == nil, center.open == nil, center.startOpen == nil {
                    RateCard(ask: ask).padding(.horizontal, 14).padding(.bottom, 24)
                        .transition(reduceMotion && MadeiraConfig.flag("MADEIRA_REDUCE_MOTION") ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: center.rateAsk)
            .sheet(item: $center.open, onDismiss: startPlayAgain) { target in
                GetHelpSheet(target: target)
                    .modifier(ClaimGamepadEvents())
                    // Its own layer, as from the game's page: A, B and X must not reach the library behind it.
                    .padLayer("get-help", back: nil)
                    .logScreen("get help: \(target.title)")
            }
            // The questions above are Apple's popups: B closes them, and A must not play the game behind them.
            .background { NewLookPopupLayer(shown: asking) {
                if center.offer != nil { center.offer = nil } else if center.fixAsk != nil { center.fixAsk = nil } else { endWorksAsk() }
            } }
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

    /// (works-now) Yes sends the logs; No opens Get Help again; Not Sure just ends the question.
    private func answerWorks(_ worked: Bool?) {
        guard let ask = center.worksAsk else { return }
        center.worksAsk = nil
        if worked == true {
            GetHelp.sendWorks(ask) { _ in }
        } else {
            var all = GetHelp.reported
            all[ask.windowsPath]?.asked = true
            GetHelp.reported = all
        }
        if worked == false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                MainActor.assumeIsolated {
                    center.open = GetHelpTarget(title: ask.title, windowsPath: ask.windowsPath, reason: "player")
                }
            }
        }
    }

    /// The alert went away some other way: counts as asked, so it does not come back.
    private func endWorksAsk() {
        guard let ask = center.worksAsk else { return }
        center.worksAsk = nil
        var all = GetHelp.reported
        all[ask.windowsPath]?.asked = true
        GetHelp.reported = all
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
                    // Its own layer: A, B and X must not reach the starting screen's buttons behind it.
                    .padLayer("get-help", back: nil)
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

extension View {
    /// The Get Help sheet for one game (Game details); `closed` runs when it goes away.
    func getHelpSheet(_ open: Binding<Bool>, entry: LibraryEntry, closed: @escaping () -> Void) -> some View {
        sheet(isPresented: open, onDismiss: closed) {
            GetHelpSheet(target: GetHelpTarget(title: entry.title, windowsPath: entry.windowsPath, reason: "player"))
                .modifier(ClaimGamepadEvents())
                // The new look: the sheet takes the controller itself (B closes, A its main button).
                .padLayer("get-help", back: nil)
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
        if let record = GetHelp.record(windowsPath), GetHelp.hasGetHelp(record) {
            Section {
                Button("Undo Get Help", systemImage: "arrow.uturn.backward") {
                    GetHelp.undo(windowsPath: windowsPath, title: title)
                    undoCount += 1
                    undone()
                }
            } footer: {
                Text(String(format: L("Takes out the settings Get Help added to this game on %@."), GetHelp.getHelpDate(record)))
            }
        }
    }
}

/// (auto-fix) Game details › Advanced: one "Fix this game" button. It applies the one known fix auto-tune found for
/// this game's last failed runs (never anything else, never by itself), says what it added, and Undo takes it out.
struct AutoFixSection: View {
    let windowsPath: String
    let title: String
    var changed: () -> Void
    @State private var message = ""
    @State private var bump = 0
    var body: some View {
        let _ = bump
        let offer = AutoTune.pendingOffer(windowsPath)
        let added = AutoTune.addedLines(windowsPath)
        Section {
            Button("Fix this game", systemImage: "wrench.and.screwdriver") {
                switch AutoTune.fixThisGame(windowsPath: windowsPath, title: title) {
                case .applied(let lines):
                    message = String(format: L("Added to this game: %@. Start it again to try it."), lines.joined(separator: "; "))
                    changed()
                case .trying:
                    message = L("A fix is already being tried. Play the game once and Madeira will check it.")
                case .nothing:
                    message = L("Madeira has no known fix to try for this game yet. Get Help (above) can look at it.")
                }
                bump += 1
            }
            if !added.isEmpty {
                ForEach(added, id: \.self) { Text(verbatim: $0).font(.caption.monospaced()) }
                Button("Undo", systemImage: "arrow.uturn.backward") {
                    AutoTune.undoAutoFix(windowsPath: windowsPath, title: title)
                    message = L("Taken out again.")
                    bump += 1
                    changed()
                }
            }
        } footer: {
            if !message.isEmpty { Text(message) }
            else if let offer, offer.players != nil { Text(offer.reason + " " + L("Tap to try them.")) }   // (worked-settings)
            else if let offer { Text(String(format: L("Madeira saw %@ Tap to try its fix."), offer.reason)) }
            else { Text(L("Tries the one known fix Madeira found after this game failed the same way twice.")) }
        }
    }
}

/// (works-now) Game details › Advanced: for a game that had a problem and runs well now. Sends its last
/// run's scrubbed logs to the Madeira team (POST /works), so what fixed it can be seen next to the old reports.
struct GetHelpWorksSection: View {
    let entry: LibraryEntry
    /// 0 ready, 1 sending, 2 sent, 3 failed (tap again to retry).
    @State private var state = 0
    var body: some View {
        Section {
            Button {
                state = 1
                GetHelpUpload.sendWorks(title: entry.title, windowsPath: entry.windowsPath,
                                        gameText: ClaudeHelp.gameText(entry)) { ok in
                                            if ok { GetHelp.closeReport(entry.windowsPath) }
                                            state = ok ? 2 : 3
                                        }
            } label: {
                switch state {
                case 1: Label("Sending…", systemImage: "arrow.up.circle")
                case 2: Label("Sent. Thank you!", systemImage: "checkmark.circle")
                case 3: Label("Couldn't send. Tap to try again", systemImage: "exclamationmark.circle")
                default: Label("This game works now: send its logs", systemImage: "checkmark.seal")
                }
            }
            .disabled(state == 1 || state == 2)
        } footer: {
            Text("For a game that had a problem and runs well now. Its last run's logs, with personal details taken out, go to the Madeira team so they can see what fixed it.")
        }
    }
}

/// (get-help-auto) "Save copy for Discord": the same short, scrubbed report Get Help sends, then
/// (discord-full-log, the maintainer Nov 8: "the full big megabyte file ... under 5 megabytes") the whole
/// log it came from, scrubbed line by line, as one plain "<game> log.txt". A log bigger than the
/// 5 MB cap keeps its newest part. Discord shows a .txt; its bot deletes a .zip.
/// Also Settings › Logs and Game details › Advanced (ShareLogsButton, LogsView.swift).
enum DiscordLog {
    /// The whole file stays under this (Discord's own limit is higher).
    static let maxBytes = 5 * 1024 * 1024
    /// Most of the 5 MB kept back for madeira-log.txt after the game's log.
    static let madeiraShare = 2 * 1024 * 1024

    /// Writes the report and the full log to a temporary "<game> log.txt". Off the main thread.
    /// `gameFolder` (share-game-logs): the game (library path, program, other games), for its own log files (GameOwnLogs, LogsView.swift).
    static func file(title: String?, report: String, gameFolder: GameOwnLogs.Game? = nil) -> URL? {
        let safe = (title ?? "Madeira").map { "/\\:?*\"<>|".contains($0) ? "-" : $0 }
        let name = String(String(safe).prefix(60)).trimmingCharacters(in: .whitespaces) + " log.txt"
        let url = LogFiles.shareFolder.appendingPathComponent(name)
        do { try report.write(to: url, atomically: true, encoding: .utf8) } catch {
            LogStore.shared.log("[logs] could not write \(name): \(error)", level: .error)
            return nil
        }
        // The same log the report was made from: this game's last run, or the chosen log (Settings).
        let log = ClaudeHelp.documents.flatMap { ClaudeHelp.logFor(title: title, in: $0) }
        // (discord-madeira-log) Then madeira-log.txt, Madeira's own log, when it isn't the log above:
        // up to 2 MB of its newest part is kept back for it, so the whole file stays under 5 MB.
        let docs = ClaudeHelp.documents
        let madeira = docs?.appendingPathComponent("madeira-log.txt")
        let madeiraSize = madeira.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
        let wantMadeira = madeira != nil && madeiraSize > 0 && madeira?.standardizedFileURL != log?.standardizedFileURL
        // (log-lastrun, run-ledger, keep-lastgood) After the logs: the run ledger, this game's last good and last
        // failed run, and (a share with no game named, from this launch's log) the previous launch's last game
        // run. Their size is kept back first so the file stays near its cap.
        var extra = RunLedger.extras(title: title, log: log)
        if title == nil, log?.lastPathComponent == "madeira-log.txt" { extra += RunLedger.previousLaunchRun() }
        let extraData = Data(extra.utf8)
        // (share-game-logs) The game's own log files (a launcher's .log, Player.log, Steam's logs), after its run.
        let gameData = Data(GameOwnLogs.section(game: gameFolder).utf8)
        let reserve = (wantMadeira ? min(madeiraSize, madeiraShare) : 0) + extraData.count + gameData.count
        let added = log.map { appendFullLog($0, to: url, after: report.utf8.count, limit: maxBytes - reserve) } ?? 0
        if !gameData.isEmpty, let out = try? FileHandle(forWritingTo: url) {
            _ = try? out.seekToEnd(); try? out.write(contentsOf: gameData); try? out.close()
        }
        var addedMadeira = 0
        if wantMadeira, let madeira {
            addedMadeira = appendFullLog(madeira, to: url, after: report.utf8.count + added + gameData.count, limit: maxBytes - extraData.count)
        }
        if !extraData.isEmpty, let out = try? FileHandle(forWritingTo: url) {
            _ = try? out.seekToEnd(); try? out.write(contentsOf: extraData); try? out.close()
        }
        LogStore.shared.log("[logs] share \(name) (\(report.utf8.count) bytes report + \(added) bytes full log\(gameData.isEmpty ? "" : " + \(gameData.count) bytes game's own logs") + \(addedMadeira) bytes madeira-log.txt + \(extraData.count) bytes run history, scrubbed)")
        return url
    }

    /// Appends "## Full log" and the scrubbed log, newest part only when it would pass maxBytes.
    /// Returns the bytes added; 0 when the file can't be opened (the report alone still shares).
    static func appendFullLog(_ log: URL, to url: URL, after used: Int, limit: Int = maxBytes) -> Int {
        let size = (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? UInt64) ?? 0
        // Room left, with 64 KB spare for scrubbed lines that come out a little longer.
        let room = UInt64(max(0, limit - used - 64 * 1024))
        let from = size > room ? size - room : 0
        guard let out = try? FileHandle(forWritingTo: url) else { return 0 }
        defer { try? out.close() }
        _ = try? out.seekToEnd()
        var head = "\n\n## Full log (\(log.lastPathComponent), personal details taken out)\n"
        if from > 0 { head += "(The start was cut to keep this file under 5 MB; the newest part is below.)\n" }
        var buffer = Data(head.utf8)
        var total = 0
        var first = from > 0 // a cut lands mid-line: drop that half line
        var full = false     // the disk is full: what is there is shared
        LogLines.forEach(in: log, fromByte: from) { raw in
            if first { first = false; return }
            if full { return }
            let clean = PrivacyScrub.line(raw)
            guard used + total + buffer.count + clean.utf8.count + 1 < limit else { return }
            buffer.append(contentsOf: clean.utf8)
            buffer.append(0x0A)
            if buffer.count >= 1 << 20 {
                do { try out.write(contentsOf: buffer); total += buffer.count } catch { full = true }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty, (try? out.write(contentsOf: buffer)) != nil { total += buffer.count }
        return total
    }
}

/// (sentry-full-log, the maintainer Nov 8: "the max upload for Sentry as our limit, i like the zips")
/// After a kept Get Help answer: one .zip to the server (POST /upload), which sends it to Sentry
/// with the report. The player never sees this zip. Everything in it is scrubbed:
/// report.txt (what Get Help read), game-run.txt (the game's whole last run), madeira-log.txt,
/// madeira.cfg.txt, game-config.txt (that game's config and switches), device.txt and
/// files.txt (the game folder's file names and sizes, for missing DLLs or a wrong exe).
/// (late-zip) Until the server answers, the zip and what makes it wait in Application Support/
/// get-help-pending/; the next open sends what Madeira closed before sending (resendLate).
enum GetHelpUpload {
    /// Sentry takes at most 40 MB per compressed upload; this leaves room for the report.
    static let maxZip = 38 * 1024 * 1024
    /// How much of one log goes in before zipping (text packs about 10:1); halved if the zip is too big.
    static let firstLogCap: UInt64 = 64 * 1024 * 1024
    static let maxFiles = 5000
    /// (log-fixes) Seconds the upload waits for a game that is still running to end.
    static let waitForEnd = 120

    /// Called on the main thread right after the answer; the rest runs in the background.
    static func send(requestID: String, title: String, windowsPath: String, report: String, gameText: String?) {
        guard let key = GetHelp.key else { return }
        let device = ClaudeHelp.deviceLine() + "\nMadeira " + BuildStamp.text
        // (late-zip) Claimed before anything else, so the launch resend never sends this id at the same time.
        guard GetHelpCore.Late.safeID(requestID), claim(requestID) else { return }
        let pending = GetHelpCore.Pending(requestID: requestID, title: title, windowsPath: windowsPath, report: report,
                                          gameText: gameText, device: device, created: Date())
        DispatchQueue.global(qos: .utility).async {
            // (late-zip) What make() needs, saved BEFORE any waiting or zipping: if Madeira closes
            // (or iOS ends it) now, the next open makes the zip from this and sends it.
            savePending(pending)
            // (log-fixes) A log taken while Wine still runs (Get Help right after Quit, or a frozen
            // game) has no end: wait for it, up to waitForEnd seconds; still running then, say so.
            var waited = 0
            while LogTrail.isRunning(title), waited < waitForEnd { Thread.sleep(forTimeInterval: 5); waited += 5 }
            let running = LogTrail.isRunning(title)
            if waited > 0 { LogStore.shared.log("[get-help] upload waited \(waited) s for \(title)'s end\(running ? "; still running" : "")") }
            let made = make(title: title, windowsPath: windowsPath, report: report, gameText: gameText, device: device,
                            stillRunning: running)
            // (late-zip) The zip waits in the pending folder until the server has it.
            let zip = made.map { keepZip($0, requestID) }
            if let zip { LogOutbox.shared.enqueue(kind: "help-zip", fileAt: zip, game: title, id: requestID) }
            upload(zip: zip, requestID: requestID, key: key) { status, error in
                let size = zip.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? 0
                LogStore.shared.log("[get-help] upload: \(size) bytes, HTTP \(status)\(error.map { ", \($0)" } ?? "")",
                                    level: status == 200 ? .info : .error)
                settle(requestID, status: status)
            }
        }
    }

    /// POST /upload of one zip (nil: an empty upload, which still sends the report to Sentry).
    /// `done` gets the HTTP status (0: no answer) on URLSession's queue.
    private static func upload(zip: URL?, requestID: String, key: String, done: @escaping (Int, Error?) -> Void) {
        var request = URLRequest(url: GetHelpCore.server.appendingPathComponent("upload"), timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-madeira-key")
        request.setValue(requestID, forHTTPHeaderField: "x-request-id")
        request.setValue("application/zip", forHTTPHeaderField: "content-type")
        let finish: (Data?, URLResponse?, Error?) -> Void = { _, response, error in
            done((response as? HTTPURLResponse)?.statusCode ?? 0, error)
        }
        if let zip { URLSession.shared.uploadTask(with: request, fromFile: zip, completionHandler: finish).resume() }
        else { URLSession.shared.uploadTask(with: request, from: Data(), completionHandler: finish).resume() }
    }

    // MARK: Late zip (late-zip)

    /// (late-zip) Application Support/get-help-pending/: <id>.json and <id>.zip until the server has them.
    static var pendingFolder: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let folder = base.appendingPathComponent(GetHelpCore.Late.folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// (late-zip) The ids being uploaded in this run of Madeira: never two uploads of one id at once.
    private static let inFlightLock = NSLock()
    nonisolated(unsafe) private static var inFlight = Set<String>()
    private static func claim(_ id: String) -> Bool {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return inFlight.insert(id).inserted
    }
    private static func release(_ id: String) {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        inFlight.remove(id)
    }
    private static func claimed(_ id: String) -> Bool {
        inFlightLock.lock(); defer { inFlightLock.unlock() }
        return inFlight.contains(id)
    }

    private static func savePending(_ pending: GetHelpCore.Pending) {
        guard let folder = pendingFolder, let data = GetHelpCore.Late.encode(pending) else { return }
        do { try data.write(to: folder.appendingPathComponent(GetHelpCore.Late.jsonName(pending.requestID)), options: .atomic) }
        catch { LogStore.shared.log("[get-help] could not keep the upload for later: \(error.localizedDescription)", level: .error) }
    }

    /// The made zip moved into the pending folder as <id>.zip; where it was, if it can't be moved.
    private static func keepZip(_ made: URL, _ id: String) -> URL {
        guard let folder = pendingFolder else { return made }
        let target = folder.appendingPathComponent(GetHelpCore.Late.zipName(id))
        try? FileManager.default.removeItem(at: target)
        do { try FileManager.default.moveItem(at: made, to: target); return target } catch { return made }
    }

    private static func removePending(_ id: String) {
        guard let folder = pendingFolder else { return }
        for name in [GetHelpCore.Late.jsonName(id), GetHelpCore.Late.zipName(id)] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// After an upload: a final answer deletes the pending files, no answer keeps them for the next open.
    private static func settle(_ id: String, status: Int) {
        switch GetHelpCore.Late.verdict(status: status) {
        case .done:
            removePending(id)
            LogStore.shared.log("[get-help] upload \(GetHelpCore.Late.short(id)) done (HTTP \(status)): pending files deleted")
        case .keep:
            LogStore.shared.log("[get-help] upload kept for next open")
        }
        release(id)
    }

    /// (late-zip) On app start, a few seconds after launch, in the background: zips that did not
    /// reach the server (Madeira closed or was ended first) go now, made again from the saved
    /// report when there is no zip. At most 3 per launch, one at a time; older than a week or
    /// unreadable: deleted. No key: nothing.
    static func resendLate() { _ = resendOnce }
    /// Once per run of Madeira, even when the window shows again.
    private static let resendOnce: Void = {
        guard GetHelp.enabled, GetHelp.key != nil else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + GetHelpCore.Late.startDelay) { resendLateNow() }
    }()

    private static func resendLateNow() {
        guard let key = GetHelp.key, let folder = pendingFolder,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        var items: [String: GetHelpCore.Pending?] = [:]
        for name in names {
            guard let id = GetHelpCore.Late.id(fromFileName: name) else {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))   // not ours
                continue
            }
            if claimed(id) || items[id] != nil { continue }
            let json = folder.appendingPathComponent(GetHelpCore.Late.jsonName(id))
            items[id] = .some((try? Data(contentsOf: json)).flatMap(GetHelpCore.Late.decode))
        }
        let plan = GetHelpCore.Late.plan(items)
        for id in plan.delete {
            removePending(id)
            LogStore.shared.log("[get-help] late zip \(GetHelpCore.Late.short(id)) deleted: older than a week or unreadable")
        }
        for pending in plan.send {
            let id = pending.requestID
            guard claim(id) else { continue }
            let zipURL = folder.appendingPathComponent(GetHelpCore.Late.zipName(id))
            var zip: URL? = FileManager.default.fileExists(atPath: zipURL.path) ? zipURL : nil
            if zip == nil {
                // Madeira closed while it waited or zipped: make the zip now from what was saved.
                zip = make(title: pending.title, windowsPath: pending.windowsPath, report: pending.report,
                           gameText: pending.gameText, device: pending.device).map { keepZip($0, id) }
            }
            // One at a time: wait for this upload's answer before the next.
            let finished = DispatchSemaphore(value: 0)
            upload(zip: zip, requestID: id, key: key) { status, error in
                LogStore.shared.log("[get-help] resent late zip \(GetHelpCore.Late.short(id)): HTTP \(status)\(error.map { ", \($0)" } ?? "")",
                                    level: GetHelpCore.Late.verdict(status: status) == .done ? .info : .error)
                settle(id, status: status)
                finished.signal()
            }
            finished.wait()
        }
    }

    /// (works-now) "This game works now": the same scrubbed zip, for a run that went well, sent to POST /works
    /// so it sits in Sentry beside the reports from when the game didn't. `done(true)` on HTTP 200.
    /// Call on the main thread (it reads the game's config); the rest runs in the background.
    static func sendWorks(title: String, windowsPath: String, gameText: String?, done: @escaping (Bool) -> Void) {
        guard let key = GetHelp.key else { done(false); return }
        let deviceLine = ClaudeHelp.deviceLine()
        let device = deviceLine + "\nMadeira " + BuildStamp.text
        // (player-id-sentry) The short Player ID from Settings, so Sentry counts this player; nil when
        // env.MADEIRA_PLAYER_ID = 0. The server makes it the event's user (worker/src/sentry.ts).
        let player = GetHelp.playerID
        DispatchQueue.global(qos: .utility).async {
            let report = GetHelp.report(game: gameText, title: title, device: deviceLine)
            let zip = make(title: title, windowsPath: windowsPath, report: report, gameText: gameText, device: device)
            var request = URLRequest(url: GetHelpCore.server.appendingPathComponent("works"), timeoutInterval: 300)
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "x-madeira-key")
            request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "x-request-id")
            request.setValue(title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "", forHTTPHeaderField: "x-game")
            request.setValue(BuildStamp.text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "", forHTTPHeaderField: "x-app-version")
            if let player { request.setValue(player, forHTTPHeaderField: "x-player-id") }
            request.setValue("application/zip", forHTTPHeaderField: "content-type")
            let finish: (Data?, URLResponse?, Error?) -> Void = { _, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                LogStore.shared.log("[get-help] works-now: \(title), HTTP \(status)\(error.map { ", \($0)" } ?? "")",
                                    level: status == 200 ? .info : .error)
                if let zip { try? FileManager.default.removeItem(at: zip) }
                DispatchQueue.main.async { done(status == 200) }
            }
            if let zip { URLSession.shared.uploadTask(with: request, fromFile: zip, completionHandler: finish).resume() }
            else { URLSession.shared.uploadTask(with: request, from: Data(), completionHandler: finish).resume() }
        }
    }

    /// The zip, under maxZip: tries with less of each log until it fits. nil if it can't be written.
    /// (launch-logs) `keptRun`: the run, when the caller already has it. `late`: it is from an earlier start of Madeira,
    /// so madeira-log.txt (another session by now) stays out.
    static func make(title: String, windowsPath: String, report: String, gameText: String?, device: String,
                     stillRunning: Bool = false, runOnly: Bool = false, keptRun: URL? = nil, late: Bool = false) -> URL? {
        guard let docs = ClaudeHelp.documents else { return nil }
        let run = keptRun ?? ClaudeHelp.logFor(title: title, in: docs)
        // (get-help-earlier-run) this game's run before this one, to compare with.
        // (log-every-run) runOnly: not the earlier run (it went up when it ended).
        let earlier = runOnly ? nil : ClaudeHelp.earlierRunLog(title: title, current: run, in: docs)
        let logs: [(String, URL?)] = [("game-run.txt", run), ("earlier-run.txt", earlier),
                                       ("madeira-log.txt", late ? nil : docs.appendingPathComponent("madeira-log.txt"))]
        var texts: [(String, String)] = [("report.txt", report), ("device.txt", device)]
        if let gameText { texts.append(("game-config.txt", PrivacyScrub.text(gameText))) }
        // [cfg-lossy-help] upstream PR 629: lossy, so a non-UTF-8 byte does not leave madeira.cfg out of the help files
        if let cfg = MadeiraConfig.readText(docs.appendingPathComponent(MadeiraConfig.fileName)) {
            texts.append(("madeira.cfg.txt", PrivacyScrub.text(cfg)))
        }
        texts.append(("files.txt", fileList(windowsPath)))
        // Its own name per upload: a second look starts another upload while the first is still
        // writing (a shared name cut the first zip short, Wave 21).
        let url = LogFiles.shareFolder.appendingPathComponent("get-help-upload-\(UUID().uuidString).zip")
        // (log-fixes) madeira-log.txt leaves out the runs that are in the zip as their own file.
        let sentRuns = Set([run, earlier].compactMap { $0.flatMap(firstRunStart) })
        let runningNote = stillRunning
            ? "(The game was still running when these logs were taken, \(waitForEnd) s after Get Help: this run has no end yet.)\n" : nil
        var cap = firstLogCap
        for _ in 0..<6 {
            try? FileManager.default.removeItem(at: url)
            do {
                let zip = try LogZip(url: url)
                for (name, text) in texts { try zip.add(name: name, data: Data(text.utf8)) }
                for (name, log) in logs {
                    guard let log, FileManager.default.fileExists(atPath: log.path) else { continue }
                    // (log-every-run) runOnly: only the end of madeira-log.txt. (log-noise-cut) the run's log keeps its
                    // last slimTailBytes whole: repeats are cut only before that, so what led up to the end is all there.
                    let slim = slimLogs ? LogSlim(skipStarts: name == "madeira-log.txt" ? sentRuns : []) : nil
                    let logCap = runOnly && name == "madeira-log.txt" ? min(cap, runOnlyAppLogCap) : cap
                    try zip.add(name: name, data: scrubbedTail(log, cap: logCap, slim: slim,
                                                                keepTail: name == "madeira-log.txt" ? 0 : slimTailBytes,
                                                                note: name == "game-run.txt" ? runningNote : nil))
                }
                try zip.finish()
            } catch {
                LogStore.shared.log("[get-help] upload zip failed: \(error)", level: .error)
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? Int.max
            if size <= maxZip { return url }
            cap /= 2
        }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    /// (log-fixes) env.MADEIRA_UPLOAD_SLIM = 0 sends every line of each log (LogSlim.swift).
    static let slimLogs = MadeiraConfig.flag("MADEIRA_UPLOAD_SLIM")
    /// (log-every-run) the end of madeira-log.txt that goes with each run (the whole app log goes at the next start).
    static let runOnlyAppLogCap: UInt64 = 4 * 1024 * 1024
    /// (log-noise-cut, Dec 18 2026, the maintainer: "noise we can remove from the logs, like only for sure noise") The
    /// last this-many bytes of a run's log skip LogSlim: every line just before a crash or the end stays.
    /// env.MADEIRA_UPLOAD_SLIM_TAIL_KB (default 2048; 0 = slim the whole log, as in 215).
    /// All cutting off: env.MADEIRA_UPLOAD_SLIM = 0 (every line of every log).
    static var slimTailBytes: UInt64 {
        UInt64(max(0, Int(MadeiraConfig.get("env.MADEIRA_UPLOAD_SLIM_TAIL_KB") ?? "") ?? 2048)) * 1024
    }

    /// A run file's first "[run-start] #N" line (ClaudeHelp copies runs line for line).
    static func firstRunStart(_ url: URL) -> String? {
        var found: String?
        _ = LogLines.contains(in: url) { line in
            guard line.contains("[run-start] #") else { return false }
            found = line
            return true
        }
        return found
    }

    /// The log's newest `cap` bytes, scrubbed line by line (a cut start drops its half line).
    /// `slim` (log-fixes) leaves out repeats; `note` goes first.
    static func scrubbedTail(_ log: URL, cap: UInt64, slim: LogSlim? = nil, keepTail: UInt64 = 0, note: String? = nil) -> Data {
        let size = (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? UInt64) ?? 0
        let from = size > cap ? size - cap : 0
        // (log-noise-cut) lines that start at or after this byte are written whole, never slimmed.
        let wholeFrom = size > keepTail ? size - keepTail : 0
        var at = from
        var out = Data()
        if let note { out.append(Data(note.utf8)) }
        if from > 0 { out.append(Data("(The start of this log was cut to fit Sentry's upload limit.)\n".utf8)) }
        var first = from > 0
        func write(_ line: String) {
            out.append(contentsOf: PrivacyScrub.line(line).utf8)
            out.append(0x0A)
        }
        LogLines.forEach(in: log, fromByte: from) { raw in
            let here = at
            at += UInt64(raw.utf8.count + 1)
            if first { first = false; return }
            if let slim, keepTail == 0 || here < wholeFrom { slim.take(raw).forEach(write) } else { write(raw) }
        }
        slim?.finish().forEach(write)
        return out
    }

    /// The game folder (the exe's folder) a few levels deep: "size  path" per file, at most maxFiles.
    /// (get-help-own-folder) A Steam entry's path is already the game's folder
    /// ("...\steamapps\common\Grim Dawn"), so taking its parent listed every other installed
    /// game and the cap cut the game's own files off (0.2.29 reports: a Grim Dawn list holding
    /// 1949 Stardew Valley lines). The parent is taken only when the path is a file.
    /// Switch: env.MADEIRA_GET_HELP_OWN_FOLDER = 0 (the old behaviour: always the parent).
    static func fileList(_ windowsPath: String) -> String {
        guard let exe = LibraryEntry.hostURL(ofWindowsPath: windowsPath) else { return "(no game folder: \(PrivacyScrub.text(windowsPath)))" }
        let folder = listFolder(of: exe, ownFolder: MadeiraConfig.flag("MADEIRA_GET_HELP_OWN_FOLDER"))
        var lines = ["# \(PrivacyScrub.text(windowsPath)) - files in its folder (bytes, path)"]
        guard gameOnly(folder, drive: LibraryEntry.hostDrive) else {
            let size = (try? FileManager.default.attributesOfItem(atPath: exe.path))?[.size] as? Int ?? 0
            return lines[0] + "\n\(size)  \(PrivacyScrub.text(exe.lastPathComponent))\n(a folder of many programs: only this one is listed)\n"
        }
        let keys: [URLResourceKey] = [.fileSizeKey, .isDirectoryKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else {
            return lines[0] + "\n(the folder can't be read)"
        }
        let base = folder.standardizedFileURL.path
        for case let file as URL in walker {
            if walker.level > 4 { walker.skipDescendants(); continue }
            let values = try? file.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { continue }
            let path = String(file.standardizedFileURL.path.dropFirst(base.count + 1))
            lines.append("\(values?.fileSize ?? 0)  \(PrivacyScrub.text(path))")
            if lines.count > maxFiles { lines.append("(more files left out)"); break }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Whether `folder` (under `drive`) is one game's own: not a drive's top, Program Files, Desktop and the like (hunt2-report-files).
    /// env.MADEIRA_HUNT2_REPORT_FILES = 0: every folder counts as the game's, as before.
    static func gameOnly(_ folder: URL, drive: URL) -> Bool {
        guard MadeiraConfig.flag("MADEIRA_HUNT2_REPORT_FILES"), folder.path.hasPrefix(drive.path) else { return true }
        return !holdsMore(String(folder.path.dropFirst(drive.path.count)))
    }

    /// A folder (under drive_c) that holds more than one game or the player's own files. A program in Windows' own folders counts as before.
    nonisolated static func holdsMore(_ folder: String) -> Bool {
        var parts = folder.lowercased().split(separator: "/").map(String.init)
        if parts.first == "external" { parts = Array(parts.dropFirst(2)) }
        if GameOwnLogs.sharedFolders.contains(parts.joined(separator: "/")) { return true }
        if parts.last == "steamapps" || parts.suffix(2) == ["steamapps", "common"] || parts == ["steamlibrary"] { return true }
        // users/<name>, users/<name>/Desktop, users/<name>/AppData/Local, .../Local/Programs.
        guard parts.first == "users" else { return false }
        if parts.count > 2, parts[2] == "appdata" { return parts.count <= 4 || (parts.count == 5 && parts[4] == "programs") }
        return parts.count <= 3
    }

    /// (get-help-own-folder) The folder fileList walks: `path` itself when it is a folder (a
    /// Steam entry), else the folder that holds it (a program).
    static func listFolder(of path: URL, ownFolder: Bool, files: FileManager = .default) -> URL {
        var isFolder: ObjCBool = false
        if ownFolder, files.fileExists(atPath: path.path, isDirectory: &isFolder), isFolder.boolValue { return path }
        return path.deletingLastPathComponent()
    }
}

/// (get-help-auto) The button that makes and shares DiscordLog's file. `report` is the one the sheet
/// already made; without it the button makes its own.
struct DiscordLogButton: View {
    let entry: LibraryEntry?
    var report: String? = nil
    var shown: String? = nil
    var big = false
    var title = "Save copy for Discord"
    /// A plain row in a Settings list (Settings > Diagnostics), not a bordered button.
    var row = false
    @State private var file: DiscordLogFile?
    @State private var busy = false
    var body: some View {
        Group {
            if row {
                Button(action: make) {
                    HStack {
                        Label(L(title), systemImage: "doc.text")
                        if busy { Spacer(); ProgressView() }
                    }
                }
                .padRow("adv-discord-log", when: !busy, press: { make() })

            } else {
                Button(action: make) {
                    HStack(spacing: 8) {
                        if busy { ProgressView() } else { Image(systemName: "doc.text") }
                        Text(L(title)).fontWeight(big ? .bold : .semibold)
                    }
                    .frame(maxWidth: big ? .infinity : nil, minHeight: big ? 52 : nil)
                }
                .modifier(GetHelpButtonStyle(prominent: big))
            }
        }
        .disabled(busy)
        .sheet(item: $file) { ActivitySheet(items: [$0.url]) }
    }
    private func make() {
        guard !busy else { return }
        busy = true
        let entry = entry, made = report, shown = shown
        let game = entry.map(ClaudeHelp.gameText)
        let device = ClaudeHelp.deviceLine()
        let folder = GameOwnLogs.game(for: entry)   // (share-game-logs) read on main
        DispatchQueue.global(qos: .userInitiated).async {
            let text = made ?? GetHelp.report(game: game, title: entry?.title, device: device, shown: shown)
            let url = DiscordLog.file(title: entry?.title, report: text, gameFolder: folder)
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
/// Play Again and Save copy for Discord. Players barely read, so each screen says one thing.
struct GetHelpSheet: View {
    let target: GetHelpTarget
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model = LibraryModel.shared

    enum Phase: Equatable { case consent, compose, sending, answer(GetHelpCore.Answer), failed(String) }
    /// One screen of the walkthrough.
    enum Page: Equatable { case step(String), apply([GetHelpCore.ConfigLine], GetHelpCore.SteamStarts?), last, noFix([String]) }
    @State private var phase: Phase = GetHelp.reportButton ? .compose : (GetHelp.consented ? .sending : .consent)
    @State private var report: String?
    /// (game-log-pick) No log has this game: no Try Again or Discord log (they would send no log).
    @State private var noRun = false
    @State private var task: URLSessionDataTask?
    @State private var sentAt = Date()
    @State private var applied: GetHelp.Applied?
    @State private var helped: Bool?
    @State private var copied = false
    @State private var page = 0
    @State private var seeReport = false
    /// (get-help-files) The files this device can send, and whether the second round is running.
    @State private var places: GetHelpFiles.Places?
    @State private var lookingCloser = false
    /// Cancel, Close or a swipe: nothing more is sent.
    @State private var gone = false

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
                .navigationTitle(GetHelp.reportButton ? L("Report") : L("Get Help")).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        // (get-help-tidy) While it reads, the one button says Cancel (the second Cancel below it is gone).
                        Button(phase == .consent || phase == .compose || (PlainWords.on && phase == .sending) ? L("Cancel") : L("Close")) { close() }
                    }
                }
                .navigationDestination(isPresented: $seeReport) { reportPage }
        }
        .onAppear { gone = false; prepare() }
        .onDisappear { gone = MadeiraConfig.flag("MADEIRA_HELP_SIGNING_TIDY"); task?.cancel() }   // off: env.MADEIRA_HELP_SIGNING_TIDY = 0
        // The sheet claims the controller (ClaimGamepadEvents): B closes (or goes back a step), A does the big button.
        .onReceive(LibraryController.shared.commands) { command in
            if command == "back" { if case .answer = phase, page > 0 { page -= 1 } else { close() } }
            if command == "accept", !typing { primary() }
        }
    }

    @ViewBuilder private var screen: some View {
        switch phase {
        case .consent: consent
        case .compose: compose
        case .sending: sending
        case .answer(let answer):
            if GetHelp.reportButton { reported(answer) } else { walkthrough(answer) }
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
            Text(String(format: L("%@ didn't start"), target.title) + (error.isEmpty ? "" : ": " + shortError(PlainWords.plain(error))))
                .font(.subheadline.weight(.semibold)).foregroundStyle(.red)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        } else if GetHelp.stoppedSmart, let cause = target.cause {
            // (stopped-smart) The same sentence the "<game> Stopped" alert showed.
            Text(cause)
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

    /// (works-now) "Not what you saw?": what the player picked (sent in English), and the report before it.
    @State private var saw: String?
    @State private var firstReport: String?
    /// (get-help-tidy) The choices a player can tap; sent to the server in English as "What the player saw: <choice>".
    static var sawChoices: [String] {
        PlainWords.on
            ? ["It froze", "Stuck loading", "Black screen", "It crashed", "Controls don't work", "No sound or bad sound",
               "Very slow or choppy", "Graphics look wrong", "Won't download or install", "Steam or sign-in problem"]
            : ["It froze", "It crashed", "Black screen", "Stuck loading", "Graphics look wrong", "Low FPS", "Controls don't work", "No sound"]
    }

    /// (get-help-words) What is in the text box, and the scrubbed words that went with the second ask.
    @State private var typed = ""
    @State private var sentWords: String?
    @FocusState private var typing: Bool

    /// Sends the report again with one line on top saying what the player saw; the server reads it first.
    /// (get-help-words) Words in the text box go along, with a tapped choice or (choice nil) by themselves.
    private func lookAgain(_ choice: String?) {
        guard saw == nil, let base = firstReport ?? report else { return }
        let words = GetHelp.wordsEnabled ? GetHelpCore.cleanWords(typed, scrub: PrivacyScrub.text) : nil
        guard let picked = choice ?? words else { return }
        typing = false
        firstReport = base
        saw = picked
        sentWords = words
        if let choice { report = "What the player saw: " + choice + "\n\n" + base }
        LogStore.shared.log("[get-help] not what you saw: \(choice ?? "no choice")"
                            + (words.map { ", \(GetHelpCore.wordCount($0)) word(s) typed" } ?? ""))
        send()
    }

    /// (get-help-words) The report as the team reads it (the full-log zip, the Discord copy): the typed words first.
    private var teamReport: String? {
        guard let words = sentWords, let text = report else { return report }
        return "The player's own words: " + words + "\n\n" + text
    }

    /// (get-help-words) The text box under the choices.
    @ViewBuilder private var wordsBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Or tell us in your own words").font(.subheadline.weight(.semibold)).padding(.top, 6)
            // The space is kept from the start: a field that grows can shrink on its first focus on iOS 26.
            TextField("For example: the game starts, but my character and the mouse don't show.", text: $typed, axis: .vertical)
                .lineLimit(4, reservesSpace: true)
                .focused($typing)
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                .onChange(of: typed) { _, now in
                    let kept = GetHelpCore.capWords(now)
                    if kept != now { typed = kept }
                }
            HStack {
                Text(String(format: L("%d of %d words"), GetHelpCore.wordCount(typed), GetHelpCore.maxPlayerWords))
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if typing { Button("Done") { typing = false }.buttonStyle(.bordered).controlSize(.small) }
                Button("Send") { lookAgain(nil) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(GetHelpCore.wordCount(typed) == 0)
            }
            Text("Don't type passwords or personal details.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// (works-now) First screen: a game with an unanswered report asks if it works now.
    @State private var worksState = 0   // 0 ask, 1 sending, 2 sent
    @ViewBuilder private var worksCard: some View {
        if worksState == 2 {
            Label("Thanks. Your logs were sent so the team can see what fixed it.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.secondary)
        } else if let report = GetHelp.reported[target.windowsPath] {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(format: L("Does %@ work now?"), target.title)).font(.headline)
                Text("If it runs well now, Yes sends its last run's logs, with personal details taken out, so the team can see what fixed it.")
                    .font(.footnote).foregroundStyle(.secondary)
                greyButton(worksState == 1 ? L("Sending…") : L("Yes, it works now"), "checkmark.circle") {
                    guard worksState == 0 else { return }
                    worksState = 1
                    GetHelp.sendWorks(report) { ok in worksState = ok ? 2 : 0 }
                }
            }
            .padding(14)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    // MARK: Phases

    @ViewBuilder private var consent: some View {
        layout {
            errorLine
            worksCard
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
            logsNote
        }
    }

    /// What is sent and where it goes (the consent and the Report screens say the same words).
    @ViewBuilder private var logsNote: some View {
        Group {
            if LogOutbox.enabled {
                Text(LogOutbox.everyRunLine ? L("Your report and logs are sent to the Madeira team's server on Cloudflare, with all personal details taken out. The logs of every game you play and Madeira's own log are sent without asking; Settings > Logs > Send crash reports turns that off.")
                                            : L("Your report and logs are sent to the Madeira team's server on Cloudflare, with all personal details taken out. If a game stops by itself, its logs are sent without asking; Settings > Logs > Send crash reports turns that off."))
            } else {
                Text("Your logs go to the Madeira team's server on Cloudflare, with all personal details taken out.")
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
    }

    // MARK: (report-button) the Report screens

    /// First screen: what happened (optional), then Report. Nothing is sent before the button.
    @ViewBuilder private var compose: some View {
        layout {
            errorLine
            Text("Report a problem").font(.largeTitle.bold())
            Text("Your name, accounts and other personal details are taken out first. Madeira's helper uses Claude by Anthropic.")
                .font(.body).foregroundStyle(.secondary)
            if GetHelp.wordsEnabled {
                // The space is kept from the start: a field that grows can shrink on its first focus on iOS 26.
                TextField(L("What happened? One or two sentences help us most (optional)"), text: $typed, axis: .vertical)
                    .lineLimit(4, reservesSpace: true)
                    .focused($typing)
                    .padding(10)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    .onChange(of: typed) { _, now in
                        let kept = GetHelpCore.capWords(now)
                        if kept != now { typed = kept }
                    }
                HStack {
                    Text(String(format: L("%d of %d words"), GetHelpCore.wordCount(typed), GetHelpCore.maxPlayerWords))
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    if typing { Button("Done") { typing = false }.buttonStyle(.bordered).controlSize(.small) }
                }
                Text("Don't type passwords or personal details.").font(.footnote).foregroundStyle(.secondary)
            }
        } bottom: {
            if !typing {
                Button(action: sendReport) {
                    HStack(spacing: 8) {
                        if report == nil { ProgressView(); Text("Getting the report ready…") }
                        else { Text("Report").fontWeight(.bold) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                }
                .modifier(GetHelpButtonStyle(prominent: true))
                .disabled(report == nil)
                Button("See What's Sent") { seeReport = true }.disabled(report == nil)
                logsNote
            }
        }
    }

    /// After the server took the report: "Report sent", and only what the player can use. The server's words are not shown.
    /// A setting the server knows is added on one tap (the usual Apply, with Undo); once added: "Madeira will try this on your
    /// next start". A step (update Madeira, install a file) is one short line each.
    @ViewBuilder private func reported(_ answer: GetHelpCore.Answer) -> some View {
        let lines = answer.kind == "not_madeira" ? [] : (answer.config?.lines ?? [])
        let program = steamStarts(answer)
        let canApply = !windowsPath.isEmpty && (!lines.isEmpty || program != nil || !removals(answer).isEmpty)
        let steps = answer.kind == "not_madeira" ? [] : Array((answer.steps ?? []).prefix(2))
        layout {
            errorLine
            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(.green).padding(.top, 24)
            Text("Report sent. Thank you.").font(.largeTitle.bold())
            if !lines.isEmpty {
                if applied != nil && applied != .failed {
                    Text("Madeira will try this on your next start.").font(.title3.weight(.semibold))
                } else {
                    Text("A setting that may help:").font(.title3.weight(.semibold))
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.plain.isEmpty ? line.line : line.plain).font(.body).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                Text(step).font(.body)
            }
        } bottom: {
            if canApply, applied == nil || applied == .failed {
                bigButton(L("Try it on the next start")) { _ = apply(lines, program) }
            }
            if entry != nil && !target.live { bigButton(L("Play Again")) { playAgain() } } else { bigButton(L("Done")) { close() } }
        }
    }

    @ViewBuilder private var sending: some View {
        layout {
            TimelineView(.periodic(from: sentAt, by: 1)) { context in
                VStack(spacing: 18) {
                    ProgressView().controlSize(.large).padding(.top, 80)
                    Text(GetHelp.reportButton ? "Sending your report…" : (report == nil ? "Reading the game's log…" : (lookingCloser ? "Looking closer at your game…" : "Looking at what happened…"))).font(.title2.bold())
                    Text(context.date.timeIntervalSince(sentAt) > 12 ? "Still working. Almost there." : (GetHelp.reportButton ? "This usually takes a few seconds." : "This usually takes about 5 seconds."))
                        .font(.title3).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            }
        } bottom: {
            if !PlainWords.on { greyButton(L("Cancel")) { close() } }
        }
    }

    /// The answer's screens: the server's steps, an Apply screen when it sent setting lines
    /// (and the game's config is known), and the last screen.
    /// (get-help-tidy) The answer says there is no fix yet and has nothing to apply: its steps are only things to try,
    /// so they show once on a "No fix yet" screen, not as "Step 1 of 3".
    private func isNoFix(_ answer: GetHelpCore.Answer) -> Bool {
        guard PlainWords.on, answer.kind != "not_madeira", (answer.config?.lines ?? []).isEmpty, steamStarts(answer) == nil,
              removals(answer).isEmpty else { return false }
        let text = (answer.answer ?? "").lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return ["no fix", "no known fix", "don't have a fix", "doesn't have a fix", "do not have a fix", "not found a fix",
                "cause is not known", "cause isn't known", "not known yet", "don't know the cause", "do not know the cause"]
            .contains { text.contains($0) }
    }

    private func pages(_ answer: GetHelpCore.Answer) -> [Page] {
        if isNoFix(answer) { return [.noFix((answer.steps ?? []).prefix(3).map { $0 })] }
        var out = (answer.steps ?? []).prefix(3).map { Page.step($0) }
        let lines = answer.config?.lines ?? []
        let program = steamStarts(answer)
        if !lines.isEmpty || program != nil || !removals(answer).isEmpty { out.append(.apply(lines, program)) }
        out.append(.last)
        return out
    }

    /// (get-help-remove) The lines the server asks to take out of this game's own config (none for a copy-only sheet).
    private func removals(_ answer: GetHelpCore.Answer) -> [GetHelpCore.ConfigLine] {
        guard GetHelp.removeEnabled, !windowsPath.isEmpty else { return [] }
        return (answer.remove ?? []).filter { GetHelpCore.safe($0) }
    }

    /// (get-help-steam-starts) The answer's "Steam starts", only for a Steam game this sheet can
    /// undo for that starts through Madeira Dock (DockStartProgram is a Dock choice).
    private func steamStarts(_ answer: GetHelpCore.Answer) -> GetHelpCore.SteamStarts? {
        guard let s = answer.steam_starts, let entry, entry.steamAppID != nil, !entry.startsSteamGameDirectly,
              !windowsPath.isEmpty else { return nil }
        return s
    }

    /// (engine-choice) The run in this report used an engine the player picked, and Automatic would have used the
    /// other one: one button puts the game back on Automatic. Not for a game Madeira itself starts on Wine Linux
    /// (Rocket League), where Get Help sends players to Wine iOS.
    @State private var engineBack = false
    private var offersAutomatic: Bool {
        guard LibraryEntry.engineChoiceOn, let entry, let picked = entry.pickedEngine, !entry.defaultsToWineLinux,
              picked != entry.automaticEngine else { return false }
        return report?.contains("\nEngine in this run: \(LibraryEntry.engineName(picked)), picked by the player.") == true
    }
    @ViewBuilder private var engineBackRow: some View {
        if engineBack {
            Label("Engine is back on Automatic. Close Madeira completely and open it again before you play.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.secondary).padding(.bottom, 12)
        } else if offersAutomatic {
            greyButton(L("Set Engine to Automatic"), "arrow.uturn.backward") {
                guard var changed = entry else { return }
                changed.pickEngine("auto")
                if GamePageSave.on { model.changedOutsidePage(changed.id) }   // (hunt2-page-save) the game page under this sheet shows it, and does not save the old one back
                model.save(changed)
                engineBack = true
                LogStore.shared.log("[engine-choice] \(changed.title): set to Automatic from Get Help")
            }
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder private func walkthrough(_ answer: GetHelpCore.Answer) -> some View {
        let all = pages(answer)
        let index = min(page, all.count - 1)
        layout {
            if index == 0 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What happened").font(.subheadline.weight(.semibold))
                    Text(PlainWords.plain(answer.answer ?? "")).font(.body)
                    if let original = PlainWords.details(answer.answer ?? "") { PlainDetails(original: original) }
                    if answer.confidence == "low" {
                        Text("This is our best guess.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                .padding(.bottom, answer.request_id == nil ? 12 : 6)
                engineBackRow
                // (works-now) The report is already with the team: nothing more to send.
                if answer.request_id != nil {
                    Label("Sent to the Madeira team. You don't need to send anything else.", systemImage: "checkmark.circle.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.bottom, 12)
                }
                // (works-now) "Not what you saw?": one tap asks again with what the player saw (once per Get Help).
                if answer.request_id != nil, saw == nil, report != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Not what you saw?").font(.subheadline.weight(.semibold))
                        Text("Tap what happened and Get Help looks again.").font(.footnote).foregroundStyle(.secondary)
                        // (get-help-tidy) The choices wrap onto more lines instead of running off the edge.
                        if PlainWords.on {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8)], alignment: .leading, spacing: 8) {
                                ForEach(Self.sawChoices, id: \.self) { choice in
                                    Button(L(choice)) { lookAgain(choice) }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                        } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Self.sawChoices, id: \.self) { choice in
                                    Button(L(choice)) { lookAgain(choice) }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                        }
                        }
                        if GetHelp.wordsEnabled { wordsBox }
                    }
                    .padding(.bottom, 12)
                }
            }
            // (get-help-tidy) No "Step 1 of 1" over a lone Play Again, and none on the "No fix yet" screen.
            let bare = PlainWords.on && (all == [.last] || isNoFix(answer))
            if !bare {
                Text(String(format: L("Step %d of %d"), index + 1, all.count).uppercased())
                    .font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor)
            }
            pageText(all[index])
            if !bare { dots(all.count, index) }
            // Room under the text so the last line is never hidden behind the buttons.
            if PlainWords.on { Color.clear.frame(height: 12) }
        } bottom: {
            // (get-help-words) Out of the way while typing: with the keyboard up they would cover the text box.
            if !typing { pageButtons(all[index], answer: answer, last: index == all.count - 1) }
            if index > 0 { greyButton(L("Back")) { page = index - 1 } }
        }
        .animation(.easeOut(duration: 0.2), value: page)
    }

    @ViewBuilder private func pageText(_ page: Page) -> some View {
        switch page {
        case .step(let text):
            Text(text).font(.title.bold()).fixedSize(horizontal: false, vertical: true)
        case .apply(let lines, let program):
            Text(windowsPath.isEmpty ? L("Copy the fix into this game's config.") : L("Apply the fix to this game.")).font(.title.bold())
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines, id: \.self) { line in
                    if !line.plain.isEmpty { Text(line.plain).font(.body) }
                    Text(line.line).font(.callout.monospaced()).foregroundStyle(StockApple.stage4 ? Color.primary : Color.green)
                }
                if case .answer(let answer) = phase {
                    ForEach(removals(answer), id: \.self) { line in
                        Text(String(format: L("Remove: %@"), line.line)).font(.callout.monospaced()).foregroundStyle(StockApple.stage4 ? Color.primary : Color.green)
                    }
                }
                if let program {
                    if let plain = program.plain, !plain.isEmpty { Text(plain).font(.body) }
                    Text(verbatim: "Steam starts = \(program.program)").font(.callout.monospaced()).foregroundStyle(StockApple.stage4 ? Color.primary : Color.green)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            // (stock-apple-stage4) The fix lines in a grouped-list cell, not green on black (a terminal's look).
            .background(StockApple.stage4 ? Color(uiColor: .tertiarySystemGroupedBackground) : Color.black.opacity(0.85),
                        in: RoundedRectangle(cornerRadius: 10))
            Text(windowsPath.isEmpty
                 ? L("Game details > Advanced > This game's config.")
                 : String(format: L("Only %@ changes. You can undo it any time."), target.title))
                .font(.subheadline).foregroundStyle(.secondary)
            appliedLine
        case .last:
            Text(target.live ? L("Close Get Help to go back to the game. If it is still stuck, tap Quit game in the menu.")
                 : entry == nil ? L("Close Get Help and play the game again.")
                 : (PlainWords.on ? L("Tap Play Again to try the game again.") : L("Close Get Help and tap Play again.")))
                .font(.title.bold())
            appliedLine
            rating
        case .noFix(let tries):
            // (get-help-tidy) One plain statement, then the things worth trying, with no step numbers.
            Text("No fix yet").font(.title.bold())
            Text("Get Help doesn't have a fix for this one yet. Try again, or ask in the Madeira Discord.")
                .font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !tries.isEmpty {
                Text(L("You can still try").uppercased()).font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor).padding(.top, 8)
                ForEach(tries, id: \.self) { Text("\u{2022} " + PlainWords.plain($0)).font(.body).fixedSize(horizontal: false, vertical: true) }
            }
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
        case .removed(let n)?:
            Label(String(format: L("Removed %d line(s) from %@ (Undo cannot bring them back: see the comment rows)"), n, target.title),
                  systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green)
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
                    Button { rate(id, true) } label: { Image(systemName: "hand.thumbsup") }.buttonStyle(.bordered).iconLabel("This helped")
                    Button { rate(id, false) } label: { Image(systemName: "hand.thumbsdown") }.buttonStyle(.bordered).iconLabel("This did not help")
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
        case .apply(let lines, let program):
            if windowsPath.isEmpty {
                bigButton(copied ? L("Copied") : L("Copy Settings")) {
                    UIPasteboard.general.string = lines.map(\.line).joined(separator: "\n")
                    copied = true
                }
                greyButton(L("Next")) { next() }
            } else if applied == nil || applied == .failed {
                bigButton(String(format: L("Apply to %@"), target.title)) { if apply(lines, program) != .failed { next() } }
                greyButton(L("Skip")) { next() }
            } else {
                bigButton(L("Next")) { next() }
            }
        case .last, .noFix:
            if entry != nil && !target.live { bigButton(L("Play Again")) { playAgain() } } else { bigButton(L("Done")) { close() } }
            DiscordLogButton(entry: entry, report: teamReport, title: "Want to talk about it? Save copy for Discord")
            // (get-help-tidy) The first screen already says the team has the logs.
            if !PlainWords.on {
                Text("Only if you want to chat in the Madeira Discord. The team already has your logs.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    @ViewBuilder private func failed(_ message: String) -> some View {
        layout {
            errorLine
            Text(GetHelp.reportButton ? "Your report couldn't be sent" : "Get Help can't answer right now").font(.largeTitle.bold())
            Text(message).font(.title3).foregroundStyle(.secondary)
            Text("Do this instead".uppercased()).font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor).padding(.top, 24)
            Text("Tap Save copy for Discord and post the file in the Madeira Discord.").font(.title2.bold())
        } bottom: {
            if !noRun {
                DiscordLogButton(entry: entry, report: teamReport, shown: target.error, big: true)
                if GetHelp.key != nil { greyButton(L("Try Again"), "arrow.clockwise", action: send) }
            }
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
        let title = target.title
        let entryNow = entry
        let sendWhenReady = phase == .sending
        DispatchQueue.global(qos: .userInitiated).async {
            let made = GetHelp.reportAndRun(game: game, title: title, device: device, shown: shown, linuxLog: true)
            DispatchQueue.main.async {
                // (get-help-froze) Said first, in English like the other "What the player saw" lines.
                report = (target.live ? "What the player saw: It froze (Get Help was opened from the in-game menu while the game was still running and stuck; the log ends where it is now)\n\n" : "") + made.text
                places = GetHelp.places(for: entryNow, title: title, hasRun: made.foundRun)
                // (game-log-pick) No run of this game in any log: say so instead of sending another game's log.
                if !made.foundRun {
                    LogStore.shared.log("[get-help] log: no run of \(title) in any log")
                    noRun = true
                    phase = .failed(L(GetHelp.noRunMessage))
                    return
                }
                if sendWhenReady, !gone { send() }
            }
        }
    }

    /// (report-button) The Report tap: the typed words (scrubbed, 120 words at most) go with the report, then the usual send.
    private func sendReport() {
        guard report != nil else { return }
        typing = false
        let words = GetHelp.wordsEnabled ? GetHelpCore.cleanWords(typed, scrub: PrivacyScrub.text) : nil
        sentWords = words
        LogStore.shared.log("[get-help] report sent" + (words.map { ", \(GetHelpCore.wordCount($0)) word(s) typed" } ?? ""))
        send()
    }

    private func send() {
        guard let report else { phase = .sending; return }
        GetHelp.consented = true
        phase = .sending
        sentAt = Date()
        applied = nil; helped = nil; page = 0
        lookingCloser = false
        var request = GetHelpCore.Request(install_id: GetHelp.installID, game: target.title, app_version: BuildStamp.text,
                                          reason: target.reason, report: report, keep_report: true)
        request.player_id = GetHelp.playerID   // (player-id) beside install_id, nil when switched off
        request.player_words = sentWords       // (get-help-words) nil unless the player typed something
        if let places { request.can_send = GetHelpFiles.available(places) }
        task?.cancel()
        task = GetHelp.send(request) { outcome, _ in
            switch outcome {
            case .answer(let answer):
                if let need = answer.need, !need.isEmpty, let id = answer.request_id, let places {
                    lookClose(request, need: need, followUp: id, places: places, fallback: answer)
                } else {
                    show(answer)
                }
            case .failed(let message):
                phase = .failed(L(message))   // the app's own messages are translated; the server's stay as sent
            }
        }
    }

    private func show(_ answer: GetHelpCore.Answer) {
        lookingCloser = false
        // (sentry-full-log) The answer shown (round 2's, or round 1's when there was none) sends the
        // full logs to Sentry with that request's kept report, in the background.
        if let id = answer.request_id, let report = teamReport {
            GetHelpUpload.send(requestID: id, title: target.title, windowsPath: windowsPath, report: report,
                               gameText: entry.map(ClaudeHelp.gameText))
            GetHelp.noteReport(title: target.title, windowsPath: windowsPath)
        }
        if answer.kind == "not_madeira" {
            var shown = answer; shown.answer = L(GetHelpCore.notMadeiraAnswer); shown.config = nil; shown.steps = []
            phase = .answer(shown)
        } else {
            phase = .answer(answer)
        }
    }

    /// (get-help-files) The answer asked for files: read them in the background and ask once more,
    /// with nothing for the player to do. Any failure shows the first answer instead.
    private func lookClose(_ first: GetHelpCore.Request, need: [String], followUp: String,
                           places: GetHelpFiles.Places, fallback: GetHelpCore.Answer) {
        lookingCloser = true
        DispatchQueue.global(qos: .userInitiated).async {
            let files = GetHelpFiles.collect(need, at: places, scrub: PrivacyScrub.text)
            LogStore.shared.log("[get-help] looking closer: asked \(need.joined(separator: ",")), sending "
                                + "\(files.map { "\($0.kind) \($0.text.utf8.count) B" }.joined(separator: ", "))")
            DispatchQueue.main.async {
                guard phase == .sending, lookingCloser, !gone else { return }   // closed or tried again meanwhile
                guard !files.isEmpty else { show(fallback); return }
                var again = first
                again.can_send = nil
                again.follow_up = followUp
                again.files = files
                task = GetHelp.send(again) { outcome, _ in
                    if case .answer(let answer) = outcome { show(answer) } else { show(fallback) }
                }
            }
        }
    }

    private func next() {
        guard case .answer(let answer) = phase else { return }
        page = min(page + 1, pages(answer).count - 1)
    }

    @discardableResult
    private func apply(_ lines: [GetHelpCore.ConfigLine], _ program: GetHelpCore.SteamStarts? = nil) -> GetHelp.Applied {
        // (get-help-remove) Lines the server proved wrong go first, then the new ones.
        var gone = 0
        if case .answer(let answer) = phase { gone = GetHelp.removeLines(removals(answer), windowsPath: windowsPath, title: target.title) }
        var result = GetHelp.apply(lines, steamStarts: program?.program, steamApp: entry?.steamAppID,
                                   windowsPath: windowsPath, title: target.title)
        // 183 review fix: a removal with nothing added is reported as .removed, not .added: "Undo" would not bring
        // the removed lines back, and would reverse an older, unrelated Get Help record instead.
        if gone > 0 { switch result { case .already, .failed: result = .removed(gone); default: break } }
        applied = result
        // (fix-check) Ask after the next play whether it worked.
        if result.changedConfig, case .answer(let answer) = phase, let id = answer.request_id {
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
        case .compose: if report != nil, !typing { sendReport() }
        case .answer(let answer) where GetHelp.reportButton:
            if answer.kind != "not_madeira", !windowsPath.isEmpty, applied == nil || applied == .failed,
               !(answer.config?.lines ?? []).isEmpty { _ = apply(answer.config?.lines ?? [], steamStarts(answer)) }
            else if target.live || entry == nil { close() } else { playAgain() }
        case .answer(let answer):
            let all = pages(answer)
            switch all[min(page, all.count - 1)] {
            case .step: next()
            case .apply(let lines, let program):
                if windowsPath.isEmpty || (applied != nil && applied != .failed) || apply(lines, program) != .failed { next() }
            case .last, .noFix: if target.live { close() } else { playAgain() }
            }
        case .failed: if GetHelp.key != nil, !(noRun && LogRuns.huntHelpRun) { send() } else { close() }   // (hunt-help-run) the same choice as on screen
        case .sending: break
        }
    }

    private func close() {
        gone = MadeiraConfig.flag("MADEIRA_HELP_SIGNING_TIDY")
        task?.cancel()
        dismiss()
    }
}

extension GetHelp.Applied: Equatable {}
