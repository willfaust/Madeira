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
//
//  The sheet answers at once: the report is made while the first screen shows,
//  a spinner with words says what is going on, and every failure has plain words,
//  Try Again and Get Help from Claude. The first time it says what is sent and lets
//  the player read it; after that it sends straight away.
//
//  env.MADEIRA_GET_HELP = 0 hides all of it; env.MADEIRA_GET_HELP_OFFER = 0 only
//  the offer after a game stopped. The server's key comes from the build (Info.plist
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
    /// The player has seen what Get Help sends once.
    static var consented: Bool {
        get { defaults.bool(forKey: "get-help-consented") }
        set { defaults.set(newValue, forKey: "get-help-consented") }
    }
    /// "Let the Madeira team keep this report for 7 days": off unless the player turns it on.
    static var keepReports: Bool {
        get { defaults.bool(forKey: "get-help-keep-reports") }
        set { defaults.set(newValue, forKey: "get-help-keep-reports") }
    }

    // MARK: The report

    /// The same player's report as Get Help from Claude (HelpReport.swift), scrubbed.
    /// Reads the log, so it runs off the main thread; `game` and `device` are read on
    /// the main thread first (ClaudeHelp.gameText, ClaudeHelp.deviceLine).
    static func report(game: String?, device: String) -> String {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return "" }
        let log = ClaudeHelp.chosenLog(in: docs).map(HelpReport.read)
        let cfg = try? String(contentsOf: docs.appendingPathComponent(MadeiraConfig.fileName), encoding: .utf8)
        let text = HelpReport.text(build: BuildStamp.text, device: device, log: log, game: game, cfg: cfg)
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
        LogStore.shared.log("[get-help] undo: took \(record.added.filter { !$0.hasPrefix("#") }.count) line(s) out of \(title)'s config")
        return true
    }
}

/// What the sheet is about: a game, by its Windows path (its config's name).
struct GetHelpTarget: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var windowsPath: String
    /// "crash" after a game stopped by itself, "player" from the game's page.
    var reason: String
}

/// The offer after a game stopped by itself, and the sheet it opens from the library.
@MainActor final class GetHelpCenter: ObservableObject {
    static let shared = GetHelpCenter()
    @Published var offer: GetHelpTarget?
    @Published var open: GetHelpTarget?

    /// From LogTrail: a game ended by itself (`why` says how), or Madeira closed while it ran.
    nonisolated static func stopped(title: String, windowsPath: String?, why: String) {
        guard GetHelp.enabled, GetHelp.offers else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                LogStore.shared.log("[get-help] offer: \(title) (\(why))")
                shared.offer = GetHelpTarget(title: title, windowsPath: windowsPath ?? "", reason: "crash")
            }
        }
    }
}

/// The library's offer: an alert once the library shows, then the sheet.
struct GetHelpOffer: ViewModifier {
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
            .sheet(item: $center.open) { target in
                GetHelpSheet(target: target)
                    .modifier(ClaimGamepadEvents())
                    .logScreen("get help: \(target.title)")
            }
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

/// The sheet: what is sent (the first time), then the answer.
struct GetHelpSheet: View {
    let target: GetHelpTarget
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model = LibraryModel.shared

    enum Phase: Equatable { case consent, sending, answer(GetHelpCore.Answer), failed(String) }
    @State private var phase: Phase = GetHelp.consented ? .sending : .consent
    @State private var report: String?
    @State private var keep = GetHelp.keepReports
    @State private var task: URLSessionDataTask?
    @State private var sentAt = Date()
    @State private var applied: GetHelp.Applied?
    @State private var helped: Bool?
    @State private var copied = false

    private var entry: LibraryEntry? {
        model.entries.first { $0.windowsPath.lowercased() == target.windowsPath.lowercased() && !target.windowsPath.isEmpty }
            ?? model.entries.first { $0.title == target.title }
    }
    private var windowsPath: String { target.windowsPath.isEmpty ? (entry?.windowsPath ?? "") : target.windowsPath }

    var body: some View {
        NavigationStack {
            Form { content }
                .navigationTitle("Get Help").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { close() } }
                }
        }
        .onAppear(perform: prepare)
        .onDisappear { task?.cancel() }
        // The sheet claims the controller (ClaimGamepadEvents): B closes, A does the main button.
        .onReceive(LibraryController.shared.commands) { command in
            if command == "back" { close() }
            if command == "accept" { primary() }
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .consent: consent
        case .sending: sending
        case .answer(let answer): answerView(answer)
        case .failed(let message): failed(message)
        }
    }

    // MARK: Phases

    @ViewBuilder private var consent: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Label("Get help with \(target.title)", systemImage: "lifepreserver").font(.headline)
                Text("Madeira sends a short report about this game to Madeira's helper, which uses Claude by Anthropic to find a fix. You get an answer here in a few seconds.")
                Text("The report has your device model, your settings and the important lines of the game's log. Your name, accounts and other personal details are taken out first.")
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        Section {
            Toggle("Let the Madeira team keep this report for 7 days to make answers better", isOn: $keep)
        }
        Section {
            Button(action: send) {
                HStack {
                    Spacer()
                    if report == nil { ProgressView().padding(.trailing, 6); Text("Getting the report ready…") }
                    else { Text("Send Report").fontWeight(.semibold) }
                    Spacer()
                }
            }
            .disabled(report == nil)
            NavigationLink("See What's Sent") { reportPage }.disabled(report == nil)
        }
    }

    @ViewBuilder private var sending: some View {
        Section {
            TimelineView(.periodic(from: sentAt, by: 1)) { context in
                HStack(spacing: 14) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(report == nil ? "Reading the game's log…" : "Looking at what happened…").font(.headline)
                        Text(context.date.timeIntervalSince(sentAt) > 12 ? "Still working. Almost there." : "This usually takes about 5 seconds.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        Section { Button("Cancel", role: .cancel) { close() } }
    }

    @ViewBuilder private func answerView(_ answer: GetHelpCore.Answer) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(answer.answer ?? "")
                if answer.confidence == "low" {
                    Text("This is our best guess.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } header: { Text("What happened") }

        if let steps = answer.steps, !steps.isEmpty {
            Section {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                        Text(step)
                    }
                }
            } header: { Text("Try this") }
        }

        if let config = answer.config, !config.lines.isEmpty {
            Section {
                ForEach(config.lines, id: \.self) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.plain.isEmpty ? line.key : line.plain)
                        Text(line.line).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                applyRow(config.lines)
            } header: { Text("Settings for this game") } footer: {
                Text(windowsPath.isEmpty
                     ? "Copy these into the game's config on its Game details page (Advanced › This game's config)."
                     : "Apply adds these lines to this game's own config only. Your other games don't change.")
            }
        }

        if let id = answer.request_id {
            Section {
                if let helped {
                    Label(helped ? "Thanks! Glad it helped." : "Thanks for telling us. Get Help from Claude below can look deeper.",
                          systemImage: helped ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Text("Did this help?")
                        Spacer()
                        Button { rate(id, true) } label: { Image(systemName: "hand.thumbsup") }.buttonStyle(.bordered)
                        Button { rate(id, false) } label: { Image(systemName: "hand.thumbsdown") }.buttonStyle(.bordered)
                    }
                }
            }
        }
        stillStuck
    }

    @ViewBuilder private func applyRow(_ lines: [GetHelpCore.ConfigLine]) -> some View {
        if windowsPath.isEmpty {
            Button(copied ? "Copied" : "Copy Settings", systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = lines.map(\.line).joined(separator: "\n")
                copied = true
            }
        } else {
            switch applied {
            case .added?, .already?:
                Label(applied == .already ? "This game already has these settings." : "Added. They're used the next time you play.",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if case .added? = applied {
                    Button("Undo", systemImage: "arrow.uturn.backward") {
                        GetHelp.undo(windowsPath: windowsPath, title: target.title)
                        applied = nil
                    }
                }
            case .failed?:
                Label("Madeira couldn't save the settings. Try again.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                applyButton(lines)
            case nil:
                applyButton(lines)
            }
        }
    }

    private func applyButton(_ lines: [GetHelpCore.ConfigLine]) -> some View {
        Button { apply(lines) } label: {
            HStack { Spacer(); Text("Apply to \(target.title)").fontWeight(.semibold).lineLimit(1); Spacer() }
        }
    }

    @ViewBuilder private func failed(_ message: String) -> some View {
        Section {
            Label { Text(message) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                .padding(.vertical, 4)
        }
        if GetHelp.key != nil {
            Section { Button("Try Again", systemImage: "arrow.clockwise", action: send) }
        }
        stillStuck
    }

    @ViewBuilder private var stillStuck: some View {
        Section {
            ClaudeHelpButton(entry: entry)
            if report != nil { NavigationLink("See What Was Sent") { reportPage } }
        } header: { Text("Still stuck?") } footer: {
            Text("Get Help from Claude makes one small file you can give to Claude or post in the Madeira Discord.")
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
        let sendWhenReady = phase == .sending
        DispatchQueue.global(qos: .userInitiated).async {
            let text = GetHelp.report(game: game, device: device)
            DispatchQueue.main.async {
                report = text
                if sendWhenReady { send() }
            }
        }
    }

    private func send() {
        guard let report else { phase = .sending; return }
        GetHelp.consented = true
        GetHelp.keepReports = keep
        phase = .sending
        sentAt = Date()
        applied = nil; helped = nil
        let request = GetHelpCore.Request(install_id: GetHelp.installID, game: target.title, app_version: BuildStamp.text,
                                          reason: target.reason, report: report, keep_report: keep)
        task?.cancel()
        task = GetHelp.send(request) { outcome, _ in
            switch outcome {
            case .answer(let answer):
                if answer.kind == "not_madeira" {
                    var shown = answer; shown.answer = L(GetHelpCore.notMadeiraAnswer); shown.config = nil
                    phase = .answer(shown)
                } else {
                    phase = .answer(answer)
                }
            case .failed(let message):
                phase = .failed(L(message))   // the app's own messages are translated; the server's stay as sent
            }
        }
    }

    private func apply(_ lines: [GetHelpCore.ConfigLine]) {
        applied = GetHelp.apply(lines, windowsPath: windowsPath, title: target.title)
    }

    private func rate(_ id: String, _ value: Bool) {
        helped = value
        GetHelp.feedback(requestID: id, helped: value)
    }

    /// What A does: Send, Apply, or close.
    private func primary() {
        switch phase {
        case .consent: if report != nil { send() }
        case .answer(let answer):
            if let lines = answer.config?.lines, !lines.isEmpty, !windowsPath.isEmpty, applied == nil || applied == .failed { apply(lines) }
            else { close() }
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
