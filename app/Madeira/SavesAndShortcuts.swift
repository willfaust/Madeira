// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Two things players of other Windows game launchers expect:
//
// * Save backups. A game's progress lives in the Wine prefix (C:\users\...),
//   which a prefix reset, an experiment or a reinstall under another bundle
//   id takes with it. Settings › Saves writes every Windows user's Documents,
//   Saved Games and AppData (caches, and Valve's client and web caches, left
//   out) into one zip to keep in Files or iCloud Drive, and puts one back.
// * Home Screen shortcuts. madeira://play?exe=<Windows path> starts that game
//   if it is in the library (after JIT, like Play on its details page). Game
//   details copies the link; the Shortcuts app turns it into a Home Screen icon.

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Compression
import CryptoKit
import zlib

// MARK: - Shortcut links

final class ShortcutRouter: ObservableObject {
    static let shared = ShortcutRouter()

    /// A Windows path waiting for the library to launch it.
    @Published var pendingExe: String?
    /// (ipad-test-hooks) A Steam app id waiting for the library (madeira://launch?steam=<appid>).
    @Published var pendingSteam: Int?

    static func link(for windowsPath: String) -> String {
        var c = URLComponents()
        c.scheme = "madeira"
        c.host = "play"
        c.queryItems = [URLQueryItem(name: "exe", value: windowsPath)]
        return c.string ?? "madeira://play"
    }

    func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "madeira", url.host?.lowercased() == "play",
              let exe = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "exe" })?.value, !exe.isEmpty else { return }
        LogStore.shared.log("[shortcut] asked to start \(exe)")
        pendingExe = exe
    }
}

// MARK: - iPad test hooks

/// (ipad-test-hooks) Two hooks so the PC can keep the iPad test sweep going without touching the screen
/// (Touch ID prompts, a dropped WebDriverAgent). Only the iPad test build runs them: the build thread
/// restamps one binary for iPhone, iPad and public, so everyone ships this code but it returns at once
/// unless the bundle id is the iPad test id AND env.MADEIRA_IPAD_TEST_HOOKS = 1 in madeira.cfg (off by default).
///  1. madeira://launch?steam=<appid> starts that library game like Play (after JIT).
///  4. The same hooks from a file, Documents/test-hooks/command.txt (startCommandFile).
///  3. madeira://status writes Documents/test-hooks/status.json; madeira://quit[?force=1]; madeira://relaunch?steam=<appid>;
///     previous run logs kept in Documents/test-hooks/runs/ (see the functions below).
///  2. The game's own log files (the same ones Get Help shares: GameOwnLogs, LogsView.swift), including games on an
///     external drive, are copied to Documents/test-hooks/own-logs/<program>/ where the PC reads them over AFC
///     (house_arrest, UIFileSharingEnabled). Done at every app start for the last game played, and on
///     madeira://export-logs[?steam=<appid>]. Documents/test-hooks/own-logs/<program>/done.txt is written last.
/// Nothing leaves the device. The files are copies; the originals are untouched.
enum IPadTestHooks {
    /// SHA-256 of the iPad test build's bundle id (hex): the id itself is not kept in the source or the binary.
    static let iPadBundleIDHash = "de3316d7ba9e6e69b0af41f1e03f43e84560763c385738eaeaa13328e339e18f"
    private static let isIPadTestBuild: Bool = Bundle.main.bundleIdentifier.map {
        SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() == iPadBundleIDHash
    } ?? false
    static var enabled: Bool {
        isIPadTestBuild && MadeiraConfig.flag("MADEIRA_IPAD_TEST_HOOKS", fallback: false)
    }
    static let maxFiles = 20
    static let perFileCap: UInt64 = 2 * 1024 * 1024

    /// true when the link is one of ours (so no other handler sees it), whether or not the hooks are on.
    static func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "madeira", let host = url.host?.lowercased(),
              ["launch", "export-logs", "status", "quit", "relaunch"].contains(host) else { return false }
        guard enabled else {
            LogStore.shared.log("[ipad-hooks] \(host) ignored: not the iPad test build, or env.MADEIRA_IPAD_TEST_HOOKS is off")
            return true
        }
        LogStore.shared.log("[ipad-hooks] link received: \(host)")   // (reached-gameplay) proves the URL reached the app
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let app = items?.first(where: { $0.name == "steam" })?.value.flatMap { Int($0) }
        if host == "status" { writeStatus(); return true }
        if host == "quit" {
            let force = items?.first(where: { $0.name == "force" })?.value == "1"
            quit(force: force); return true
        }
        if host == "relaunch" {
            guard let app, app > 0, app <= Int(UInt32.max) else {
                LogStore.shared.log("[ipad-hooks] relaunch needs steam=<appid>", level: .error); return true
            }
            relaunch(steam: app); return true
        }
        if host == "launch" {
            guard let app, app > 0, app <= Int(UInt32.max) else {
                LogStore.shared.log("[ipad-hooks] launch needs steam=<appid>", level: .error); return true
            }
            LogStore.shared.log("[ipad-hooks] launch asked for Steam app \(app)")
            ShortcutRouter.shared.pendingSteam = app
        } else {
            export(steam: app)
        }
        return true
    }

    /// At app start: the last game's logs, after the external drives mounted.
    static func exportAtStart() {
        guard enabled else { return }
        keepPreviousRunLog()
        startCommandFile()
        startGameplayWatch()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { export(steam: nil); writeStatus() }
    }

    // MARK: status, quit, relaunch, run logs (test-hooks)

    private static var testDir: URL? { LogFiles.documents?.appendingPathComponent("test-hooks", isDirectory: true) }
    private static let started = Date()

    /// The last `bytes` of a file as text lines (the log is appended to by several writers, so read it plainly).
    private static func tailLines(_ url: URL, bytes: UInt64) -> [String] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > bytes ? size - bytes : 0)
        let text = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// madeira://status: Documents/test-hooks/status.json (the PC reads it over AFC). Also written 15 s after app start.
    /// "frames_in_tail" adds the "present N/s" figures of the [frame] lines in the last 512 KB of madeira-log.txt (one per second,
    /// so it is a frame count only while env.MADEIRA_FRAME_STATS is on); "present_fps" is the newest of them.
    static func writeStatus() {
        guard enabled, let dir = testDir, let docs = LogFiles.documents else { return }
        DispatchQueue.main.async {
            let model = LibraryModel.shared
            let entry = model.activeEntry
            let game: [String: Any] = [
                "running": model.current != nil,
                "title": entry?.title ?? "",
                "steam_app": entry?.steamAppID ?? 0,
                "sessions_this_run": LibraryModel.sessionsThisRun,
            ]
            DispatchQueue.global(qos: .utility).async {
                let tail = tailLines(docs.appendingPathComponent("madeira-log.txt"), bytes: 512 * 1024)
                var presentFPS: Double?
                var frames = 0.0
                for line in tail where line.contains("[frame] ") {
                    guard let r = line.range(of: "present ") else { continue }
                    let num = line[r.upperBound...].prefix { "0123456789.".contains($0) }
                    if let v = Double(num) { presentFPS = v; frames += v }
                }
                let sessions = ((try? FileManager.default.contentsOfDirectory(atPath: docs.appendingPathComponent("logs").path)) ?? [])
                    .filter { $0.hasSuffix(".txt") }.sorted().suffix(5)
                let out: [String: Any] = [
                    "time": ISO8601DateFormatter().string(from: Date()),
                    "app_uptime_s": Int(Date().timeIntervalSince(started)),
                    "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                    "game": game,
                    "present_fps": presentFPS.map { $0 as Any } ?? NSNull(),
                    "frames_in_tail": Int(frames),
                    "last_log_lines": Array(tail.suffix(40)),
                    "newest_session_logs": Array(sessions),
                ]
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: dir.appendingPathComponent("status.json"), options: .atomic)
                }
                LogStore.shared.log("[ipad-hooks] status written to Documents/test-hooks/status.json")
            }
        }
    }

    /// madeira://quit asks the running game to close (Alt+F4, same as the in-game Quit); with no game it closes Madeira.
    /// madeira://quit?force=1 closes Madeira at once (exit(0), the same exit as Close Madeira).
    static func quit(force: Bool) {
        guard enabled else { return }
        DispatchQueue.main.async {
            let model = LibraryModel.shared
            if !force, model.current != nil {
                LogStore.shared.log("[ipad-hooks] quit: asking the game to close")
                model.requestQuit()
            } else {
                LogStore.shared.log("[ipad-hooks] quit: closing Madeira")
                exit(0)
            }
        }
    }

    /// madeira://relaunch?steam=<appid>: closes the game, then Madeira closes with that game queued (NextSteamApp), so the
    /// next app run starts it by itself. iOS cannot reopen an app that exited: the PC opens Madeira again
    /// (e.g. madeira://launch?steam=<appid> or just the app). Waits up to 20 s for the game to end, then closes anyway.
    static func relaunch(steam app: Int) {
        guard enabled else { return }
        DispatchQueue.main.async {
            let model = LibraryModel.shared
            LogStore.shared.log("[ipad-hooks] relaunch: Steam app \(app) queued, closing Madeira")
            NextSteamApp.set(app)
            if model.current != nil { model.requestQuit() }
            func closeWhenDone(_ left: Int) {
                if model.current == nil || left <= 0 { exit(0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { closeWhenDone(left - 1) }
            }
            closeWhenDone(20)
        }
    }


    // MARK: reached gameplay (reached-gameplay)

    /// Automatic "the game got past loading" check for iPad test sweeps. Once a second (main queue) it samples the
    /// shown-present counter of the running game. When the game has shown at least 5 frames a second for 20 s in a row it
    /// logs `[ipad-hooks] reached-gameplay: ...`, saves a screenshot and a small JSON file in
    /// Documents/test-hooks/reached-gameplay/ (latest.json is always the newest) and never fires again for that game run.
    /// Later, 20 s of fewer than 1 shown frame a second logs `[ipad-hooks] gameplay-lost` (and a recovery line).
    /// HEURISTIC, not proof: a main menu that animates also presents frames, so the line is a candidate pass and the
    /// screenshot is the human check. Off: env.MADEIRA_REACHED_GAMEPLAY = 0. Same gate as every hook (iPad ID + hooks flag).
    private static var gpTimer: DispatchSourceTimer?
    private static var gpGame: UUID?
    private static var gpStart = Date()
    private static var gpSamples: [(Date, UInt64)] = []
    private static var gpDone = false
    private static var gpLost = false
    private static var gpTries = 0
    private static var gpNextTry = Date.distantPast
    private static let gpWindow: TimeInterval = 20
    private static let gpMinFPS = 5.0
    private static let gpMaxPictureTries = 6

    static func startGameplayWatch() {
        guard enabled, MadeiraConfig.flag("MADEIRA_REACHED_GAMEPLAY", fallback: true), gpTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        t.schedule(deadline: .now() + 5, repeating: 1)
        t.setEventHandler { gameplayTick() }
        t.resume()
        gpTimer = t
        LogStore.shared.log("[ipad-hooks] reached-gameplay watch armed (env.MADEIRA_REACHED_GAMEPLAY = 0 turns it off)")
    }

    private static func gameplayTick() {
        let model = LibraryModel.shared
        guard let cur = model.current else { gpGame = nil; return }
        let now = Date()
        if cur != gpGame {
            gpGame = cur; gpStart = now; gpSamples = []; gpDone = false; gpLost = false; gpTries = 0; gpNextTry = .distantPast
        }
        let shown = madeira_shown_frame_count()
        gpSamples.append((now, shown))
        gpSamples.removeAll { now.timeIntervalSince($0.0) > gpWindow + 10 }
        // The newest sample that is at least one full window old.
        guard let base = gpSamples.last(where: { now.timeIntervalSince($0.0) >= gpWindow }) else { return }
        let secs = now.timeIntervalSince(base.0)
        let fps = Double(shown &- base.1) / max(secs, 1)
        if gpDone {
            if !gpLost, fps < 1 {
                gpLost = true
                LogStore.shared.log("[ipad-hooks] gameplay-lost: \(gameTitle(cur)) shows \(String(format: "%.1f", fps)) frames/s over the last \(Int(secs)) s")
            } else if gpLost, fps >= gpMinFPS {
                gpLost = false
                LogStore.shared.log("[ipad-hooks] gameplay-back: \(gameTitle(cur)) shows \(String(format: "%.1f", fps)) frames/s again")
            }
            return
        }
        guard fps >= gpMinFPS, now >= gpNextTry else { return }
        // Frames are sustained. Take the picture; a black picture is retried every 10 s (the capture may also be black
        // because UIKit cannot read a Metal layer: then after the last try the line says picture=black, frames only).
        gpTries += 1
        gpNextTry = now.addingTimeInterval(10)
        let pic = captureScreen()
        if let pic, pic.black, gpTries < gpMaxPictureTries { return }
        gpDone = true
        let run = now.timeIntervalSince(gpStart)
        let entry = model.entries.first { $0.id == cur }
        let app = entry?.steamAppID
        let verdict: String
        if let pic { verdict = pic.black ? "black (frames only)" : "ok (luma \(String(format: "%.2f", pic.mean)), spread \(String(format: "%.2f", pic.spread)))" }
        else { verdict = "not captured (frames only)" }
        LogStore.shared.log("[ipad-hooks] reached-gameplay: \(entry?.title ?? "?") (steam \(app.map(String.init) ?? "-")) "
            + "\(String(format: "%.1f", fps)) frames/s over \(Int(secs)) s, \(Int(run)) s after start, picture \(verdict)")
        guard let dir = testDir?.appendingPathComponent("reached-gameplay", isDirectory: true) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        let stem = "\(app.map(String.init) ?? "game")-\(f.string(from: now))"
        var shot: String?
        if let jpeg = pic?.jpeg {
            do { try jpeg.write(to: dir.appendingPathComponent(stem + ".jpg")); shot = stem + ".jpg" } catch { shot = nil }
        }
        let info: [String: Any] = [
            "result": "reached-gameplay", "heuristic": true,
            "note": "5+ shown frames/s for 20 s with the game running; a menu can pass too, check the screenshot",
            "time": ISO8601DateFormatter().string(from: now), "title": entry?.title ?? "?",
            "steam_app": app.map { $0 as Any } ?? NSNull(), "seconds_since_start": Int(run), "shown_fps": (fps * 10).rounded() / 10,
            "picture": verdict, "mean_luma": pic.map { ($0.mean * 100).rounded() / 100 as Any } ?? NSNull(),
            "screenshot": shot.map { $0 as Any } ?? NSNull(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent(stem + ".json"))
            try? data.write(to: dir.appendingPathComponent("latest.json"))
        }
        // Keep the newest 60 files.
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent != "latest.json" }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                    > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        for old in files.dropFirst(60) { try? FileManager.default.removeItem(at: old) }
    }

    private static func gameTitle(_ id: UUID) -> String { LibraryModel.shared.entries.first { $0.id == id }?.title ?? "?" }

    /// The key window as a JPEG plus a 16x16 brightness check (mean and spread, 0...1). `black` = nearly uniform and dark.
    /// UNPROVEN on device: drawHierarchy may leave a CAMetalLayer out, which would read as black.
    private static func captureScreen() -> (jpeg: Data, mean: Double, spread: Double, black: Bool)? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first, window.bounds.width > 0 else { return nil }
        // Scale 1 (points, not pixels): a full-scale 2732x2048 render plus JPEG cost a frame or more on the main queue.
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        guard let cg = image.cgImage, let jpeg = image.jpegData(compressionQuality: 0.6) else { return nil }
        var px = [UInt8](repeating: 0, count: 16 * 16)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        guard ok else { return nil }
        let vals = px.map { Double($0) / 255 }
        let mean = vals.reduce(0, +) / Double(vals.count)
        let spread = (vals.max() ?? 0) - (vals.min() ?? 0)
        return (jpeg, mean, spread, mean < 0.03 && spread < 0.05)
    }

    // MARK: command file (no links needed)

    private static var commandTimer: DispatchSourceTimer?

    /// The PC cannot always open madeira:// links on the iPad, so the same hooks run from a file: it writes
    /// Documents/test-hooks/command.txt over AFC (house_arrest), one command on the first line:
    ///   launch <appid> | quit | quit force | relaunch <appid> | status | export-logs [appid]
    ///   | key <name>[+<name>] | tap <x>,<y> | config <appid> <key> = <value> | config <appid> unset <key>   (see runExtra)
    /// Polled every 2 s on a background timer (so it works while a game runs); the file is deleted when read and the
    /// outcome is written to Documents/test-hooks/command-result.txt ("<time> <command>: done" or an error).
    /// A file older than 120 s is deleted unread. launch while a game is running is a relaunch (one game per app run).
    /// Same gate as the links (iPad ID + env.MADEIRA_IPAD_TEST_HOOKS = 1): startCommandFile returns at once otherwise.
    static func startCommandFile() {
        guard enabled, commandTimer == nil, let dir = testDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("command.txt"), result = dir.appendingPathComponent("command-result.txt")
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 3, repeating: 2)
        t.setEventHandler {
            let fm = FileManager.default
            guard fm.fileExists(atPath: file.path) else { return }
            let age = ((try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? Date()).timeIntervalSinceNow
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? fm.removeItem(at: file)
            let line = (text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
            let words = line.split(separator: " ").map(String.init)
            func report(_ m: String) {
                LogStore.shared.log("[ipad-hooks] command file: \(line): \(m)")
                try? "\(ISO8601DateFormatter().string(from: Date())) \(line): \(m)\n".write(to: result, atomically: true, encoding: .utf8)
            }
            if age < -120 { report("ignored, file older than 120 s"); return }
            switch words.first?.lowercased() {
            case "key", "tap", "config":
                // Input to the running game and per-game config edits (test-hooks); each returns what happened.
                DispatchQueue.main.async { report(runExtra(words, line: line)) }
                return
            default: break
            }
            var link: String?
            switch (words.first?.lowercased(), words.count) {
            case ("launch", 2), ("relaunch", 2): if let a = Int(words[1]), a > 0 { link = "relaunch?steam=\(a)" }
            case ("quit", 1): link = "quit"
            case ("quit", 2) where words[1].lowercased() == "force": link = "quit?force=1"
            case ("status", 1): link = "status"
            case ("export-logs", 1): link = "export-logs"
            case ("export-logs", 2): if let a = Int(words[1]), a > 0 { link = "export-logs?steam=\(a)" }
            default: break
            }
            guard var host = link else { report("not understood"); return }
            DispatchQueue.main.async {
                // launch: a plain launch link when no game runs, else the relaunch path (a second game needs a new app run).
                if words[0].lowercased() == "launch", LibraryModel.shared.current == nil { host = "launch?steam=\(words[1])" }
                if let url = URL(string: "madeira://" + host) { _ = handle(url) }
                report("done")
            }
        }
        t.resume()
        commandTimer = t
        LogStore.shared.log("[ipad-hooks] command file armed: Documents/test-hooks/command.txt")
    }

    private static let keyCodes: [String: Int32] = [
        "enter": 0x0D, "return": 0x0D, "esc": 0x1B, "escape": 0x1B, "space": 0x20, "tab": 0x09, "backspace": 0x08,
        "up": 0x26, "down": 0x28, "left": 0x25, "right": 0x27, "ctrl": 0x11, "alt": 0x12, "shift": 0x10,
    ]
    /// Also reads the Apple Pencil's key names (ContentView.swift, PencilAction).
    static func vk(_ name: String) -> Int32? {
        let n = name.lowercased()
        if let v = keyCodes[n] { return v }
        if n.count >= 2, n.hasPrefix("f"), let k = Int(n.dropFirst()), (1...12).contains(k) { return Int32(0x6F + k) }
        if n.count == 1, let c = n.uppercased().unicodeScalars.first, c.isASCII,
           ("A"..."Z").contains(Character(c)) || ("0"..."9").contains(Character(c)) { return Int32(c.value) }
        return nil
    }

    /// key <name>[+<name>...]  (e.g. key enter, key esc, key alt+f4)   tap <x>,<y>   (game coordinates, as winios_post_touch_*)
    /// config <appid> <key> = <value>   config <appid> unset <key>   (the game's own config, GameProfiles.swift; applies at its next start).
    /// Main thread. key and tap need a running game; the config file is copied to
    /// Documents/test-hooks/config-backups/<appid>-<time>.cfg first, and the change is logged.
    private static func runExtra(_ w: [String], line: String) -> String {
        let model = LibraryModel.shared
        switch w[0].lowercased() {
        case "key":
            guard w.count == 2, model.current != nil else { return "needs a running game: key <name>" }
            let codes = w[1].split(separator: "+").map { vk(String($0)) }
            guard !codes.isEmpty, !codes.contains(where: { $0 == nil }) else { return "unknown key" }
            let keys = codes.compactMap { $0 }
            for k in keys { SessionInput.key(k, 1) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { for k in keys.reversed() { SessionInput.key(k, 0) } }
            return "done"
        case "tap":
            let xy = (w.count == 2 ? w[1] : "").split(separator: ",").compactMap { Int32($0) }
            guard xy.count == 2, model.current != nil else { return "needs a running game: tap <x>,<y>" }
            SessionInput.touchDown(xy[0], xy[1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { SessionInput.touchUp(xy[0], xy[1]) }
            return "done"
        default:
            return editConfig(line)
        }
    }

    private static func editConfig(_ line: String) -> String {
        // "config <appid> <key> = <value>" or "config <appid> unset <key>"; the value may contain spaces.
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, let app = Int(parts[1]), app > 0 else { return "not understood: config <appid> <key> = <value>" }
        guard let entry = LibraryModel.shared.entries.first(where: { $0.steamAppID == app }) else { return "Steam app \(app) is not in the library" }
        var key: String, value: String?
        if parts[2].lowercased().hasPrefix("unset ") {
            key = String(parts[2].dropFirst(6)).trimmingCharacters(in: .whitespaces); value = nil
        } else if let eq = parts[2].firstIndex(of: "=") {
            key = parts[2][..<eq].trimmingCharacters(in: .whitespaces)
            value = parts[2][parts[2].index(after: eq)...].trimmingCharacters(in: .whitespaces)
        } else { return "not understood: config <appid> <key> = <value>" }
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace || $0 == "#" || $0 == "=" }),
              !(value ?? "").contains(where: { $0.isNewline }) else { return "bad key or value" }
        let file = GameProfile(windowsPath: entry.windowsPath)
        let old = file.text
        if let dir = testDir?.appendingPathComponent("config-backups", isDirectory: true) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = DateFormatter(); stamp.dateFormat = "yyyyMMdd-HHmmss"
            try? old.write(to: dir.appendingPathComponent("\(app)-\(stamp.string(from: Date())).cfg"), atomically: true, encoding: .utf8)
        }
        // Drop every line that sets this key (the native reader lets the last one win), then add the new one.
        var lines = old.components(separatedBy: "\n").filter { l in
            let t = l.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return true }
            return t[..<eq].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        if let value { lines.append("\(key) = \(value)") }
        file.text = lines.joined(separator: "\n")
        LogStore.shared.log("[ipad-hooks] config \(entry.title) (\(app)): \(value.map { "\(key) = \($0)" } ?? "unset \(key)"); backup in test-hooks/config-backups")
        return "done"
    }

    /// Per-run logs: Documents/logs/ already keeps the newest 40 session logs (LogStore.startSessionLog). At every app start
    /// this also copies the previous run's madeira-log.prev.txt (written by LogStore at launch) to
    /// Documents/test-hooks/runs/<time>-prev.txt, newest 20 kept, so one finished run is never lost to the next start.
    static func keepPreviousRunLog() {
        guard let dir = testDir, let docs = LogFiles.documents else { return }
        let fm = FileManager.default
        let prev = docs.appendingPathComponent("madeira-log.prev.txt")
        guard fm.fileExists(atPath: prev.path) else { return }
        let runs = dir.appendingPathComponent("runs", isDirectory: true)
        try? fm.createDirectory(at: runs, withIntermediateDirectories: true)
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let mod = (try? fm.attributesOfItem(atPath: prev.path)[.modificationDate] as? Date) ?? Date()
        let dest = runs.appendingPathComponent(stamp.string(from: mod) + "-prev.txt")
        if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: prev, to: dest) }
        let old = ((try? fm.contentsOfDirectory(atPath: runs.path)) ?? []).sorted().dropLast(20)
        for f in old { try? fm.removeItem(at: runs.appendingPathComponent(f)) }
    }

    private static func export(steam: Int?) {
        let entry = steam.flatMap { app in LibraryModel.shared.entries.first { $0.steamAppID == app } }
        guard steam == nil || entry != nil else {
            LogStore.shared.log("[ipad-hooks] export: Steam app \(steam ?? 0) is not in the library", level: .error); return
        }
        let game = GameOwnLogs.game(for: entry)   // main thread
        DispatchQueue.global(qos: .utility).async { run(game) }
    }

    private static func run(_ game: GameOwnLogs.Game?) {
        let fm = FileManager.default
        guard let game, let exe = LibraryEntry.hostURL(ofWindowsPath: game.windowsPath), let docs = LogFiles.documents else {
            LogStore.shared.log("[ipad-hooks] export: no game to export logs for"); return
        }
        let driveURL = LibraryEntry.hostDrive.resolvingSymlinksInPath()
        let drive = driveURL.path.hasSuffix("/") ? driveURL.path : driveURL.path + "/"
        let notDrive = "/\u{0}/"   // walk() then shows the file name only (a game on an external drive is outside drive_c)
        var found: [GameOwnLogs.Found] = []
        var folder = GetHelpUpload.listFolder(of: exe, ownFolder: true).resolvingSymlinksInPath()
        if folder.lastPathComponent.lowercased().hasPrefix("win"), folder.deletingLastPathComponent().lastPathComponent.lowercased() == "binaries" {
            folder = folder.deletingLastPathComponent().deletingLastPathComponent()
        }
        var walked = Set<String>()
        // The game's own folder (skipped when it is a shared one such as Program Files), a day back.
        let rel = GameOwnLogs.relative(folder.path, drive: drive)
        if rel == nil || !GameOwnLogs.sharedFolders.contains(rel!) {
            var budget = GameOwnLogs.gameVisits
            walked.insert(folder.path)
            GameOwnLogs.walk(folder, depth: 4, since: Date().addingTimeInterval(-24 * 3600), drive: rel == nil ? notDrive : drive, budget: &budget, into: &found)
        }
        // Steam's logs and the Windows user folders: what this game's last run wrote.
        let since = (GameOwnLogs.lastLaunch(in: docs, exe: game.exe) ?? Date().addingTimeInterval(-3600)).addingTimeInterval(-120)
        var roots: [(URL, Int)] = [(driveURL.appendingPathComponent("Program Files (x86)/Steam/logs", isDirectory: true), 1)]
        let users = driveURL.appendingPathComponent("users", isDirectory: true)
        for user in (try? fm.contentsOfDirectory(atPath: users.path)) ?? [] {
            let home = users.appendingPathComponent(user, isDirectory: true)
            for (sub, depth) in [("AppData/Local", 5), ("AppData/LocalLow", 5), ("AppData/Roaming", 5), ("Documents", 4), ("Saved Games", 4)] {
                roots.append((home.appendingPathComponent(sub, isDirectory: true), depth))
            }
        }
        var budget = GameOwnLogs.otherVisits
        for (root, depth) in roots {
            let real = root.resolvingSymlinksInPath()
            guard fm.fileExists(atPath: real.path), !walked.contains(where: { real.path == $0 || real.path.hasPrefix($0 + "/") }) else { continue }
            walked.insert(real.path)
            GameOwnLogs.walk(real, depth: depth, since: since, drive: GameOwnLogs.relative(real.path, drive: drive) == nil ? notDrive : drive, budget: &budget, into: &found)
        }
        var seen = Set<String>()
        let files = found.sorted { $0.modified > $1.modified }
            .filter { seen.insert($0.url.resolvingSymlinksInPath().path).inserted }.prefix(maxFiles)
        let program = String((game.exe ?? "game").map { "/\\:*?\"<>|".contains($0) ? "_" : $0 })
        let dest = docs.appendingPathComponent("test-hooks/own-logs/\(program)", isDirectory: true)
        try? fm.removeItem(at: dest)   // this game's previous export only
        do { try fm.createDirectory(at: dest, withIntermediateDirectories: true) } catch {
            LogStore.shared.log("[ipad-hooks] export: cannot create \(dest.path): \(error.localizedDescription)", level: .error); return
        }
        let stamp = ISO8601DateFormatter()
        var index = "game: \(game.windowsPath)\nexported: \(stamp.string(from: Date()))\nfiles: \(files.count)\n"
        for (i, f) in files.enumerated() {
            let name = String(format: "%02d-%@", i + 1, f.url.lastPathComponent)
            let out = dest.appendingPathComponent(name)
            guard let h = try? FileHandle(forReadingFrom: f.url) else { index += "\(name)\tUNREADABLE\t\(f.url.path)\n"; continue }
            defer { try? h.close() }
            let from = f.size > perFileCap ? f.size - perFileCap : 0
            try? h.seek(toOffset: from)
            let data = (try? h.readToEnd()) ?? Data()
            try? data.write(to: out)
            index += "\(name)\t\(f.size) bytes\(from > 0 ? " (newest \(perFileCap / 1024) KB)" : "")\t\(stamp.string(from: f.modified))\t\(f.url.path)\n"
        }
        try? index.write(to: dest.appendingPathComponent("index.txt"), atomically: true, encoding: .utf8)
        try? stamp.string(from: Date()).write(to: dest.appendingPathComponent("done.txt"), atomically: true, encoding: .utf8)
        LogStore.shared.log("[ipad-hooks] export: \(files.count) file(s) for \(program) in Documents/test-hooks/own-logs/\(program)")
    }
}

/// The Steam game a game in the last Dock session asked to start (LibraryModel.steamRunRequest).
/// The next app run starts it once, if that run begins within 30 minutes.
enum NextSteamApp {
    private static let key = "madeira.nextSteamApp"
    static func set(_ appID: Int) {
        UserDefaults.standard.set(["app": appID, "at": Date().timeIntervalSince1970], forKey: key)
    }
    static func take() -> Int? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key) else { return nil }
        UserDefaults.standard.removeObject(forKey: key)
        guard let app = saved["app"] as? Int, app > 0, app <= Int(UInt32.max),
              let at = saved["at"] as? Double else { return nil }
        let age = Date().timeIntervalSince1970 - at
        guard age >= 0, age < 30 * 60 else { return nil }
        return app
    }
}

/// The library game whose Play was held because a session already ran in that app run
/// (LibraryModel.holdForRestart). The Restart Madeira alert's Close Madeira keeps it, and the
/// next app run starts it once, if that run begins within 30 minutes.
enum NextLibraryGame {
    private static let key = "madeira.nextLibraryGame"
    static func set(_ id: UUID) {
        UserDefaults.standard.set(["id": id.uuidString, "at": Date().timeIntervalSince1970], forKey: key)
    }
    static func take() -> UUID? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key) else { return nil }
        UserDefaults.standard.removeObject(forKey: key)
        guard let text = saved["id"] as? String, let id = UUID(uuidString: text),
              let at = saved["at"] as? Double else { return nil }
        let age = Date().timeIntervalSince1970 - at
        guard age >= 0, age < 30 * 60 else { return nil }
        return id
    }
}

// MARK: - Zip writing (stored)

/// Uncompressed zip (saves are small, and many are compressed already). No
/// zip64: the backup stops before 3.5 GB or 65,535 files.
final class SaveZipWriter {
    /// (hunt2-files-back) Off: env.MADEIRA_HUNT2_FILES_BACK = 0.
    static let full = MadeiraConfig.flag("MADEIRA_HUNT2_FILES_BACK")
    static let maxEntries = full ? 0xFFFE : 0xFFFF      // 0xFFFF in the end record means "see the zip64 record"
    private let handle: FileHandle
    private var central = Data()
    private(set) var count = 0
    private(set) var offset: UInt64 = 0

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    private static func le16(_ v: Int) -> Data { var x = UInt16(truncatingIfNeeded: v).littleEndian; return Data(bytes: &x, count: 2) }
    private static func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }

    func add(name: String, data: Data) throws {
        let n = Data(name.utf8)
        let crc = data.withUnsafeBytes { raw -> UInt32 in
            UInt32(crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count)))
        }
        let size = UInt32(data.count)
        // Version 2.0, UTF-8 names (bit 11), stored, 1980-01-01 00:00.
        var local = Data()
        local += Self.le32(0x0403_4b50); local += Self.le16(20); local += Self.le16(0x0800)
        local += Self.le16(0); local += Self.le16(0); local += Self.le16(0x21)
        local += Self.le32(crc); local += Self.le32(size); local += Self.le32(size)
        local += Self.le16(n.count); local += Self.le16(0); local += n
        var cd = Data()
        cd += Self.le32(0x0201_4b50); cd += Self.le16(20); cd += Self.le16(20); cd += Self.le16(0x0800)
        cd += Self.le16(0); cd += Self.le16(0); cd += Self.le16(0x21)
        cd += Self.le32(crc); cd += Self.le32(size); cd += Self.le32(size)
        cd += Self.le16(n.count); cd += Self.le16(0); cd += Self.le16(0)
        cd += Self.le16(0); cd += Self.le16(0); cd += Self.le32(0)
        cd += Self.le32(UInt32(offset)); cd += n
        try handle.write(contentsOf: local)
        try handle.write(contentsOf: data)
        offset += UInt64(local.count + data.count)
        central += cd
        count += 1
    }

    func finish() throws {
        var end = Data()
        end += Self.le32(0x0605_4b50); end += Self.le16(0); end += Self.le16(0)
        end += Self.le16(count); end += Self.le16(count)
        end += Self.le32(UInt32(central.count)); end += Self.le32(UInt32(offset)); end += Self.le16(0)
        try handle.write(contentsOf: central)
        try handle.write(contentsOf: end)
        try handle.close()
    }
}

// MARK: - Zip reading (stored and deflate, zip64 aware)

/// Reads the backup back, or a zip of the same files made elsewhere (the
/// Files app's Compress writes deflate). The file is memory-mapped, not read.
struct SaveZipReader {
    struct Entry { let name: String; let method: Int; let compressedSize: Int; let size: Int; let localOffset: Int }

    private let data: Data
    let entries: [Entry]

    init(url: URL) throws {
        let b = try Data(contentsOf: url, options: .alwaysMapped)
        data = b
        func fail(_ m: String) -> Error { LibraryError.message(m) }
        func u16(_ o: Int) throws -> Int {
            guard o >= 0, o + 2 <= b.count else { throw fail("The zip is truncated.") }
            return Int(b[b.startIndex + o]) | Int(b[b.startIndex + o + 1]) << 8
        }
        func u32(_ o: Int) throws -> Int { let lo = try u16(o), hi = try u16(o + 2); return lo | hi << 16 }
        func u64(_ o: Int) throws -> Int {
            let lo = try u32(o), hi = try u32(o + 4)
            guard hi < 0x10000 else { throw fail("The zip is too large.") }
            return lo | hi << 32
        }
        guard b.count >= 22 else { throw fail("Not a zip file.") }
        var eocd = -1
        var p = b.count - 22
        let lowest = max(0, b.count - 22 - 65_535)
        while p >= lowest {
            if try u32(p) == 0x0605_4b50 { eocd = p; break }
            p -= 1
        }
        guard eocd >= 0 else { throw fail("Not a zip file.") }
        var count = try u16(eocd + 10)
        var cdOffset = try u32(eocd + 16)
        let loc = eocd - 20
        // A backup of exactly 65,535 files from an earlier build has no zip64 record: its count is meant as it is (hunt2-files-back).
        let plain = try SaveZipWriter.full && cdOffset != 0xFFFF_FFFF && (loc < 0 || u32(loc) != 0x0706_4b50)
        if (count == 0xFFFF || cdOffset == 0xFFFF_FFFF) && !plain {
            guard try u32(loc) == 0x0706_4b50 else { throw fail("Broken zip64 record.") }
            let z = try u64(loc + 8)
            guard try u32(z) == 0x0606_4b50 else { throw fail("Broken zip64 record.") }
            count = try u64(z + 32)
            cdOffset = try u64(z + 48)
        }
        var list: [Entry] = []
        var q = cdOffset
        for _ in 0..<count {
            guard try u32(q) == 0x0201_4b50 else { throw fail("Broken zip directory.") }
            let method = try u16(q + 10)
            var csize = try u32(q + 20)
            var usize = try u32(q + 24)
            let nlen = try u16(q + 28), elen = try u16(q + 30), clen = try u16(q + 32)
            var loff = try u32(q + 42)
            guard q + 46 + nlen <= b.count else { throw fail("The zip is truncated.") }
            let start = b.startIndex + q + 46
            let name = String(decoding: b[start..<(start + nlen)], as: UTF8.self)
            // zip64 extra field: the 0xFFFFFFFF fields, in this order.
            var x = q + 46 + nlen
            let xend = x + elen
            while x + 4 <= xend {
                let id = try u16(x), len = try u16(x + 2)
                if id == 0x0001 {
                    var f = x + 4
                    if usize == 0xFFFF_FFFF { usize = try u64(f); f += 8 }
                    if csize == 0xFFFF_FFFF { csize = try u64(f); f += 8 }
                    if loff == 0xFFFF_FFFF { loff = try u64(f) }
                }
                x += 4 + len
            }
            list.append(Entry(name: name, method: method, compressedSize: csize, size: usize, localOffset: loff))
            q += 46 + nlen + elen + clen
        }
        entries = list
    }

    func extract(_ e: Entry) throws -> Data {
        let b = data
        let o = e.localOffset
        guard o >= 0, o + 30 <= b.count,
              b[b.startIndex + o] == 0x50, b[b.startIndex + o + 1] == 0x4b,
              b[b.startIndex + o + 2] == 0x03, b[b.startIndex + o + 3] == 0x04 else {
            throw LibraryError.message("Broken zip entry \(e.name).")
        }
        let nlen = Int(b[b.startIndex + o + 26]) | Int(b[b.startIndex + o + 27]) << 8
        let elen = Int(b[b.startIndex + o + 28]) | Int(b[b.startIndex + o + 29]) << 8
        let start = o + 30 + nlen + elen
        guard e.compressedSize >= 0, start + e.compressedSize <= b.count else { throw LibraryError.message("The zip is truncated.") }
        let src = b.subdata(in: (b.startIndex + start)..<(b.startIndex + start + e.compressedSize))
        switch e.method {
        case 0:
            return src
        case 8:
            if e.size == 0 { return Data() }
            var out = Data(count: e.size)
            let written: Int = out.withUnsafeMutableBytes { dst in
                src.withUnsafeBytes { s in
                    guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                          let sp = s.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(d, e.size, sp, s.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == e.size else { throw LibraryError.message("\(e.name) could not be decompressed.") }
            return out
        default:
            throw LibraryError.message("\(e.name) uses zip method \(e.method), which is not supported.")
        }
    }
}

// MARK: - Save backups

enum SaveBackup {
    /// (hunt-save-restore) A failed backup leaves no half zip; a restore reaches the profile games use. Off: env.MADEIRA_HUNT_SAVE_RESTORE = 0.
    static var huntOn: Bool { MadeiraConfig.flag("MADEIRA_HUNT_SAVE_RESTORE", fallback: true) }
    /// Folders under each C:\users\<name> that hold saves and settings.
    static let roots = ["Documents", "Saved Games", "AppData/Roaming", "AppData/LocalLow", "AppData/Local"]
    /// Folder names that are caches or Windows' own files, never saves.
    /// "steam" and "htmlcache": the Steam client Madeira Dock runs keeps its sign-in
    /// state (local.vdf) and web cookies under AppData\Local\Steam; never in a backup.
    static let skipped: Set<String> = ["madeira", "temp", "shadercache", "d3dscache", "nvidia", "microsoft",
                                       "cache", "caches", "crashdumps", "logs", "webcache", "steam", "htmlcache"]
    /// (save-backup-deep) The names above hold saves further down: Saved Games\Remnant2\Steam\<id>. A folder goes only
    /// directly under an AppData root, or anywhere under one when its name says cache or log. Documents and Saved Games
    /// are the player's: all of them. Off: env.MADEIRA_SAVE_BACKUP_DEEP = 0 (these names are left out everywhere).
    static let caches: Set<String> = ["temp", "shadercache", "d3dscache", "cache", "caches", "crashdumps", "logs", "webcache", "htmlcache"]
    static func skips(_ rel: String, root: String, deep: Bool) -> Bool {
        let name = (rel as NSString).lastPathComponent.lowercased()
        guard deep else { return skipped.contains(name) }
        guard root.hasPrefix("AppData") else { return false }
        return (rel.contains("/") ? caches : skipped).contains(name)
    }
    static let maxFile = 256 << 20
    static let maxTotal: UInt64 = 3_500 << 20

    struct BackupResult { let url: URL; let files: Int; let bytes: UInt64; let leftOut: Int }

    /// Writes the zip into the temporary directory; entries are named from
    /// drive_c ("users/<name>/Documents/..."), which is where restore puts them.
    static func backup() throws -> BackupResult {
        let fm = FileManager.default
        let drive = LibraryModel.drive
        let users = drive.appendingPathComponent("users", isDirectory: true)
        guard fm.fileExists(atPath: users.path) else { throw LibraryError.message("There is no Windows drive yet.") }
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd_HH-mm"
        let out = fm.temporaryDirectory.appendingPathComponent("Madeira-saves-\(stamp.string(from: Date())).zip")
        try? fm.removeItem(at: out)
        var finished = false
        defer { if !finished, huntOn { try? fm.removeItem(at: out) } }   // (hunt-save-restore) no space: up to 3.5 GB stayed
        let zip = try SaveZipWriter(url: out)
        var leftOut = 0
        let deep = MadeiraConfig.flag("MADEIRA_SAVE_BACKUP_DEEP", fallback: true)
        for user in (try? fm.contentsOfDirectory(atPath: users.path)) ?? [] {
            for root in roots {
                let base = "users/\(user)/\(root)"
                let dir = drive.appendingPathComponent(base, isDirectory: true)
                // Relative paths, so entry names never depend on how the
                // container path is spelled (/var or /private/var).
                guard let e = fm.enumerator(atPath: dir.path) else { continue }
                while let rel = e.nextObject() as? String {
                    let type = e.fileAttributes?[.type] as? FileAttributeType
                    if type == .typeDirectory {
                        if skips(rel, root: root, deep: deep) { e.skipDescendants() }
                        continue
                    }
                    guard type == .typeRegular else { continue }   // links are not followed
                    if (rel as NSString).lastPathComponent.lowercased() == "local.vdf" { continue }   // Steam's sign-in, wherever it is
                    let size = (e.fileAttributes?[.size] as? NSNumber)?.intValue ?? 0
                    if size > maxFile || zip.offset + UInt64(size) > maxTotal || zip.count >= SaveZipWriter.maxEntries { leftOut += 1; continue }
                    guard let data = try? Data(contentsOf: dir.appendingPathComponent(rel)) else { leftOut += 1; continue }
                    try zip.add(name: base + "/" + rel, data: data)
                }
            }
        }
        try zip.finish()
        finished = true
        LogStore.shared.log("[saves] backup: \(zip.count) files, \(zip.offset) bytes, \(leftOut) left out")
        return BackupResult(url: out, files: zip.count, bytes: zip.offset, leftOut: leftOut)
    }

    /// (hunt-save-restore) The folders under users/ a backup's file goes to. `user` is its folder in the zip, `own` the
    /// unix user's, which every prefix ends up with (ProfileUnification), and `profile` the registry's, another one until
    /// Madeira is opened again after a prefix was made. A file only the zip's old profile has goes to both of these too;
    /// one that is also in the zip's `own` folder is an older copy (ProfileUnification keeps the old folder) and stays there.
    static func targets(user: String, own: String, profile: String?, newerInOwn: Bool) -> [String] {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        if same(user, "Public") { return [user] }
        var live = [own]
        if let profile, !same(profile, own) { live.append(profile) }
        if same(user, own) { return live }
        if newerInOwn { return live.contains { same($0, user) } ? [] : [user] }
        return live.contains { same($0, user) } ? live : live + [user]
    }

    /// Puts a backup's files back (overwriting). Only entries under users/.
    static func restore(from url: URL) throws -> Int {
        let drive = LibraryModel.drive
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let zip = try SaveZipReader(url: url)
        let fm = FileManager.default
        var n = 0
        // (hunt-save-restore) No prefix yet (Madeira was just installed): made now, as its first start would, so its profile is known.
        let prefix = MadeiraDock.prefix
        let own = huntOn ? ProfileUnification.unixUser() : nil
        if own != nil, SteamCloudPaths.profileName(prefix: prefix) == nil, wine_process_is_running() == 0, wineserver_is_running() == 0 {
            madeira_seed_prefix_if_needed(prefix.path)
        }
        let profile = own == nil ? nil : SteamCloudPaths.profileName(prefix: prefix)
        let ownPrefix = "users/\((own ?? "").lowercased())/"
        let ownFiles = Set(zip.entries.map { $0.name.lowercased() }.filter { $0.hasPrefix(ownPrefix) }.map { $0.dropFirst(ownPrefix.count) })
        for e in zip.entries where !e.name.hasSuffix("/") {
            let parts = e.name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3, parts[0].lowercased() == "users",
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { continue }
            var users = [parts[1]]
            if let own, parts.count > 3 {   // (hunt-save-restore)
                users = targets(user: parts[1], own: own, profile: profile,
                                newerInOwn: ownFiles.contains(parts.dropFirst(2).joined(separator: "/").lowercased()[...]))
            }
            if users.isEmpty { continue }
            let data = try zip.extract(e)
            for user in users {
                let dst = ([parts[0], user] + parts.dropFirst(2)).reduce(drive) { $0.appendingPathComponent($1) }
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dst, options: .atomic)
            }
            n += 1
        }
        if n == 0 { throw LibraryError.message("That zip holds no saves (nothing under users/).") }
        LogStore.shared.log("[saves] restored \(n) files from \(url.lastPathComponent)")
        return n
    }
}

struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// Settings › Saves.
struct SavesSection: View {
    @State private var busy = false
    @State private var message: String?
    @State private var shareURL: URL?
    @State private var importing = false
    @State private var pendingRestore: URL?

    private func backUp() {
        busy = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Swift.Result { try SaveBackup.backup() }
            DispatchQueue.main.async {
                busy = false
                switch r {
                case .success(let b):
                    message = "\(b.files) files, \(ByteCountFormatter.string(fromByteCount: Int64(b.bytes), countStyle: .file))"
                        + (b.leftOut > 0 ? "; \(b.leftOut) very large files left out" : "")
                    shareURL = b.url
                case .failure(let e):
                    message = e.localizedDescription
                }
            }
        }
    }

    /// The finished backup's share sheet, on the Back up row (PresentOnce).
    private func shareSheet(_ row: some View) -> some View {
        row
        // The zip is a copy made for sharing: removed once the share sheet closes.
        .sheet(item: Binding(get: { shareURL.map { SharedFile(url: $0) } }, set: {
            if $0 == nil {
                if let url = shareURL { try? FileManager.default.removeItem(at: url) }
                shareURL = nil
            }
        })) { f in
            ActivitySheet(items: [f.url])
        }
    }
    /// The Files picker of Restore, on that row.
    private func importer(_ row: some View) -> some View {
        row
        .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { r in
            if case .success(let url) = r { pendingRestore = url }
        }
    }

    var body: some View {
        Section {
            Button(action: backUp) {
                HStack {
                    Label("Back up saves", systemImage: "externaldrive.badge.icloud")
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy)
            .padRow("saves-backup", when: !busy, press: { backUp() })
            .presents(PresentOnce.on) { shareSheet($0) }
            Button { importing = true } label: {
                Label("Restore saves from a backup…", systemImage: "arrow.uturn.backward.circle")
            }
            .disabled(busy)
            .padRow("saves-restore", when: !busy) { importing = true }
            .presents(PresentOnce.on) { importer($0) }

            if let m = message { Text(m).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Saves")
        } footer: {
            Text("A backup is one zip of every Windows user's Documents, Saved Games and AppData (caches left out), "
                 + "to keep in Files or iCloud Drive. Restoring puts those files back and overwrites saves with "
                 + "the same names.")
        }
        .presents(!PresentOnce.on) { importer(shareSheet($0)) }
        .confirmationDialog("Restore saves from \(pendingRestore?.lastPathComponent ?? "the backup")?",
                            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                            titleVisibility: .visible) {
            Button("Restore", role: .destructive) {
                guard let url = pendingRestore else { return }
                pendingRestore = nil
                busy = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Swift.Result { try SaveBackup.restore(from: url) }
                    DispatchQueue.main.async {
                        busy = false
                        switch r {
                        case .success(let n): message = "\(n) files restored."
                        case .failure(let e): message = e.localizedDescription
                        }
                    }
                }
            }
        } message: {
            Text("Files with the same names in C:\\users are overwritten.")
        }
    }
}
