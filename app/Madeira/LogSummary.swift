// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// A short "what went wrong" report for one session, written to
/// Documents/madeira-summary.txt beside madeira-log.txt.
///
/// A session log runs to tens of MB and the lines that explain a failure are
/// buried in it: CS2 at the Valve logo (2026-10-25) was a JIT pool shrunk to
/// 560 MB at launch, `[jit-pool] EXHAUSTED` for v8.dll 15,000 lines later and
/// cs2.exe ending with exit code 1, between thousands of `[xp]` and
/// `[dll-missing]` lines, most of which are harmless. The summary reads the log
/// once, line by line, and keeps only those facts: the programs started, how
/// they ended, missing DLLs that may matter, the JIT pool and Madeira Dock's
/// result in words.
///
/// It is written when a session returns to the library (LibraryModel.finish)
/// and, for a session that never got there (a crash, Force close), at the next
/// app launch from madeira-log.prev.txt. Reading the log changes nothing.
enum LogSummary {
    static let fileName = "madeira-summary.txt"

    /// DLLs a session looks for and runs fine without (docs: the plan's "harmless
    /// warnings" list): Wine's other display drivers, Windows' sign-in packages,
    /// Steam's optional modules, and debugging tools games probe for.
    static let harmlessDLLs: Set<String> = [
        "winemac.drv", "winex11.drv", "winewayland.drv",
        "kerberos.dll", "msv1_0.dll",
        "video64.dll", "steamservice.dll", "sdl3.dll",
        "windisc.dll", "wow64cpu.dll",
        "renderdoc.dll", "dbgcore.dll",
    ]

    /// Helper programs Steam and Wine start around a game; the game is the
    /// program `[session-log]` names, else the last program started that is not one of these.
    static let helperPrograms: Set<String> = [
        "explorer.exe", "dockhost.exe", "conhost.exe", "services.exe", "winedevice.exe",
        "plugplay.exe", "rpcss.exe", "svchost.exe", "steam.exe", "steamwebhelper.exe",
        "steamerrorreporter.exe", "steamerrorreporter64.exe", "steamservice.exe",
        "vulkandriverquery.exe", "vulkandriverquery64.exe", "gldriverquery.exe",
        "gldriverquery64.exe", "crs-handler.exe", "crs-video.exe", "rundll32.exe", "start.exe",
        // (log-fixes) crash reporters and anti-cheat services: never the game (Sentry, Nov 9:
        // 10 of 97 reports named one of these instead of the game).
        "unitycrashhandler64.exe", "unitycrashhandler32.exe", "pnkbstra.exe", "pnkbstrb.exe",
        "crashreportclient.exe", "crashpad_handler.exe", "werfault.exe",
        // (game-end-names) a command prompt a game opens for a moment (World Tamer): never the game.
        "cmd.exe",
    ]

    struct Process {
        var image: String
        var pid: String?
        var exitCode: UInt32?
        var endedAt: String?
    }

    struct Missing {
        var name: String
        var status: String
        var program: String?
    }

    struct Crash: Equatable {
        var what: String      // "page fault on write access to 00000000"
        var address: String   // "00B57AA9"
        var program: String?
    }

    /// Everything the summary says, gathered in one pass over the log.
    struct MessageBox: Equatable {
        var title: String
        var text: String
    }

    struct Facts {
        var sawSession = false
        var firstTime: String?
        var lastTime: String?
        var target: String?
        var steamGame: String?
        var processes: [Process] = []
        var missing: [Missing] = []
        var harmlessMissing = 0
        var unhandled: [String] = []
        /// Wine's "Unhandled page fault ..." lines: where a program crashed.
        var crashes: [Crash] = []
        /// iPadOS refused to make a program's code executable (mprotect errno 13) and
        /// Madeira ended the process it could not recover.
        var execRefused = false
        /// Madeira Dock's "Steam starts" could not put the chosen program in place.
        var startProgramFailed: String?
        var madeiraEnded = false
        var exitReport: String?
        var quitAsked: String?
        var handedToSteam = false
        /// (steam-not-found-hint) What steam_api said when it did not reach Steam.
        var steamMiss: SteamMiss?
        var forceClosed = false
        var poolWantedMB: Int?
        var poolMB: Int?
        var smallPool = false
        var poolAllocationFailed = false
        var guestWindowFailed = false
        var poolPeak: UInt64 = 0
        var poolTotal: UInt64 = 0
        var exhausted = 0
        var exhaustedWant: UInt64 = 0
        var tailGrants: [UInt64] = []
        var dock: [String: String] = [:]
        /// (error-box-report) Message boxes a program showed (a dialog with only text and buttons): title and text.
        var messageBoxes: [MessageBox] = []

        var game: String? {
            if let steamGame, !LogSummary.helperPrograms.contains(steamGame.lowercased()) { return steamGame }
            let names = processes.map(\.image)
            return names.last { !LogSummary.helperPrograms.contains($0.lowercased()) }
                ?? target.flatMap { LogSummary.helperPrograms.contains($0.lowercased()) ? nil : $0 }
        }
    }

    // MARK: Reading

    /// Reads `url` in 1 MB chunks (a log can be larger than is sensible to load at once).
    static func facts(fromFileAt url: URL) -> Facts? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var reader = Reader()
        var carry = Data()
        var droppingLongLine = false
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            carry.append(chunk)
            var start = carry.startIndex
            while let nl = carry[start...].firstIndex(of: 0x0A) {
                if !droppingLongLine { reader.feed(String(decoding: carry[start..<nl], as: UTF8.self)) }
                droppingLongLine = false
                start = carry.index(after: nl)
            }
            carry = Data(carry[start...])
            if carry.count > 1 << 20 { carry.removeAll(keepingCapacity: true); droppingLongLine = true }
        }
        if !droppingLongLine && !carry.isEmpty { reader.feed(String(decoding: carry, as: UTF8.self)) }
        return reader.facts
    }

    static func facts<S: Sequence>(lines: S) -> Facts where S.Element: StringProtocol {
        var reader = Reader()
        for line in lines { reader.feed(String(line)) }
        return reader.facts
    }

    /// One pass over the log. Wine's lines start with the calling thread's id
    /// ("00ac:err:..."); the wineserver's `[srv-own] new_thread` lines tie a thread
    /// to its process, and a new process's first thread is created by the thread
    /// that called NtCreateUserProcess, which is how an exit is tied to a program.
    struct Reader {
        var facts = Facts()
        private var threadPid: [String: String] = [:]
        private var pidProcess: [String: Int] = [:]
        private var pendingSpawn: [String: Int] = [:]   // requester thread -> process index
        private var harmlessSeen = Set<String>()
        // (error-box-report) the dialog being read from [win-name] lines: its title, text, and what its controls are.
        private var boxTitle: String?
        private var boxText = ""
        private var boxHasButton = false
        private var boxLinesLeft = 0

        /// (error-box-report) Reads `[win-name] #n hwnd=... class='C' text="T" rev=...` (win32u driver_ios.c).
        /// A dialog (class #32770) followed only by Static and Button controls is a message box; any other
        /// control (an edit field, a list) means a settings or sign-in window, which is not reported.
        /// Logs older than the class fix carry class='' on every line, so nothing is read from them.
        private mutating func feedWindowName(_ line: String) {
            guard let c = line.range(of: " class='"),
                  let t = line.range(of: "' text=\"", range: c.upperBound..<line.endIndex),
                  let e = line.range(of: "\" rev=", options: .backwards), t.upperBound <= e.lowerBound else { return }
            let cls = String(line[c.upperBound..<t.lowerBound])
            let text = String(line[t.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespaces)
            if cls == "#32770" {
                boxTitle = text; boxText = ""; boxHasButton = false; boxLinesLeft = 24
                return
            }
            guard let title = boxTitle, boxLinesLeft > 0 else { return }
            boxLinesLeft -= 1
            let before = LogSummary.MessageBox(title: title, text: boxText)
            switch cls {
            case "Static": if text.count > boxText.count { boxText = text }
            case "Button": boxHasButton = true
            case "Edit", "ComboBox", "ComboBoxEx32", "ListBox", "SysListView32", "SysTreeView32", "SysTabControl32",
                 "msctls_progress32", "msctls_trackbar32", "RichEdit20W", "RichEdit20A", "RICHEDIT50W", "ScrollBar":
                facts.messageBoxes.removeAll { $0 == before }
                boxTitle = nil
                return
            default: return
            }
            guard boxHasButton, !boxText.isEmpty else { return }
            let now = LogSummary.MessageBox(title: title, text: boxText)
            if now != before { facts.messageBoxes.removeAll { $0 == before } }
            if !facts.messageBoxes.contains(now) {
                facts.messageBoxes.append(now)
                if facts.messageBoxes.count > 3 { facts.messageBoxes.removeFirst() }
            }
        }

        /// (launch-logs) The words `feed` looks for, each as short as the longest text every use of it starts with. An
        /// ASCII line with none of them can only move the clock. A new `if` in `feed` needs its word here.
        static let words = LogWords(["] [flight] ", "Running full Wine sequence", "[win-name] ", "[WineProc] ", "[session-log] Steam game ",
            ":err:process:NtCreateUserProcess ", "[srv-own] new_thread ", ":err:process:NtTerminateProcess ", "[child-end] ",
            "[dll-missing]", "Unhandled ", "[exec-recover] ", "[redeliv] terminating process", "[dock-start-program] ",
            "[exit-report] status=", "[frontend] ", "JIT pool allocation FAILED", "[wow-window] ", "no hole fits a ",
            "SMALL JIT POOL", "JIT pool: RX=", "[jit-pool] ", "[dock-report] "] + SteamMiss.words)

        mutating func feed(_ raw: String) {
            if LogWords.on, let found = Self.words.find(raw), found.isEmpty {
                if let time = LogWords.time(raw) {
                    if facts.firstTime == nil { facts.firstTime = time }
                    facts.lastTime = time
                }
                return
            }
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if line.contains("] [flight] ") { return }   // (flight-recorder) Wine's copied traces are no new facts (literal = FlightRecorder.tag, so check-help-report needs no LogTrail.swift)
            if let time = LogSummary.timestamp(line) {
                if facts.firstTime == nil { facts.firstTime = time }
                facts.lastTime = time
            }
            if line.contains("Running full Wine sequence") { facts.sawSession = true }
            if line.hasPrefix("[win-name] ") || line.contains("] [win-name] ") { feedWindowName(line) }
            if let r = line.range(of: "[WineProc] Target exe: ") {
                facts.sawSession = true
                // "C:\Program Files\...\Game.exe (bundle=...)": the path has spaces, so the
                // name is the last path part before the bundle note.
                var path = line[r.upperBound...]
                if let note = path.range(of: " (bundle=") { path = path[..<note.lowerBound] }
                facts.target = String(path.split(separator: "\\").last ?? path)
            }
            if let r = line.range(of: "[session-log] Steam game ") {
                facts.steamGame = String(line[r.upperBound...].prefix { $0 != ":" })
            }
            if line.contains(":err:process:NtCreateUserProcess "), let image = LogSummary.quoted(line, after: "image=L\"") {
                facts.sawSession = true
                facts.processes.append(Process(image: LogSummary.baseName(image)))
                if let tid = LogSummary.threadID(line) { pendingSpawn[tid] = facts.processes.count - 1 }
            }
            if let r = line.range(of: "[srv-own] new_thread ") {
                let fields = LogSummary.fields(String(line[r.upperBound...]))
                if let tid = fields["tid"], let pid = fields["pid"] {
                    threadPid[tid] = pid
                    if let requester = fields["requester"], let index = pendingSpawn[requester],
                       pidProcess[pid] == nil, threadPid[requester] != pid {
                        pidProcess[pid] = index
                        facts.processes[index].pid = pid
                        pendingSpawn[requester] = nil
                    }
                }
            }
            if line.contains(":err:process:NtTerminateProcess "), line.contains("handle=0xffffffffffffffff"),
               let tid = LogSummary.threadID(line), let r = line.range(of: "exit_code=0x") {
                let hex = line[r.upperBound...].prefix { $0.isHexDigit }
                if let code = UInt32(hex, radix: 16), let pid = threadPid[tid], let index = pidProcess[pid],
                   facts.processes[index].exitCode == nil {
                    facts.processes[index].exitCode = code
                    facts.processes[index].endedAt = facts.lastTime
                }
            }
            // "[child-end] upc.exe status=0xdeadc0de lived=12.34s" (process_ios.c): written once for every program that
            // ends, also when NtTerminateProcess had no line left (it writes 24 in a session) or the thread's pid is unknown.
            if let r = line.range(of: "[child-end] "), let s = line.range(of: " status=0x", range: r.upperBound..<line.endIndex),
               let code = UInt32(line[s.upperBound...].prefix { $0.isHexDigit }, radix: 16),
               let index = facts.processes.firstIndex(where: {
                   $0.exitCode == nil && $0.image.lowercased() == line[r.upperBound..<s.lowerBound].lowercased() }) {
                facts.processes[index].exitCode = code
                facts.processes[index].endedAt = facts.lastTime
            }
            if line.contains("[dll-missing]"), let path = LogSummary.quoted(line, after: "L\"") {
                let name = LogSummary.baseName(path).lowercased()
                let status = line.range(of: "status=").map { String(line[$0.upperBound...].prefix { $0.isHexDigit }) } ?? ""
                if LogSummary.harmlessDLLs.contains(name) && status != "c0000017" {
                    if harmlessSeen.insert(name).inserted { facts.harmlessMissing += 1 }
                } else if !facts.missing.contains(where: { $0.name == name && $0.status == status }) {
                    let program = LogSummary.threadID(line).flatMap { threadPid[$0] }.flatMap { pidProcess[$0] }
                        .map { facts.processes[$0].image }
                    facts.missing.append(Missing(name: name, status: status, program: program))
                }
            }
            if let r = line.range(of: "wine: Unhandled "), let at = line.range(of: " at address ", range: r.upperBound..<line.endIndex) {
                // "wine: Unhandled page fault on write access to 00000000 at address 00B57AA9 (thread 0108), ..."
                let address = String(line[at.upperBound...].prefix { $0.isHexDigit })
                let program = line.range(of: "(thread ").flatMap { t -> String? in
                    let tid = String(line[t.upperBound...].prefix { $0.isHexDigit })
                    return threadPid[tid].flatMap { pidProcess[$0] }.map { facts.processes[$0].image }
                }
                let crash = Crash(what: String(line[r.upperBound..<at.lowerBound]).lowercased(), address: address, program: program)
                if facts.crashes.count < 3, !facts.crashes.contains(crash) { facts.crashes.append(crash) }
            } else if line.contains("Unhandled "), !line.contains(":fixme:"), facts.unhandled.count < 3 {
                // Wine's "fixme: ... Unhandled flags" notes are not exceptions.
                facts.unhandled.append(String(line.prefix(200)))
            }
            if line.hasPrefix("[exec-recover] "), line.contains("mprotect_rx=-1(errno=13)") { facts.execRefused = true }
            if line.hasPrefix("[redeliv] terminating process") { facts.madeiraEnded = true }
            if let r = line.range(of: "[dock-start-program] "), let f = line.range(of: " failed: ", range: r.upperBound..<line.endIndex) {
                facts.startProgramFailed = String(line[f.upperBound...].prefix(160))
            }
            if let r = line.range(of: "[exit-report] status=") { facts.exitReport = String(line[r.upperBound...]) }
            if line.contains("[frontend] graceful close requested"), facts.quitAsked == nil {
                facts.quitAsked = facts.lastTime ?? "?"
            }
            if line.contains("[frontend] force close") { facts.forceClosed = true }
            if line.contains("[WineProc] the main process exited while"), line.contains("(steam.exe)") { facts.handedToSteam = true }
            if let miss = SteamMiss.read(line) { facts.steamMiss = SteamMiss.worse(facts.steamMiss, miss) }
            if line.contains("JIT pool allocation FAILED — not starting Wine.") {
                facts.sawSession = true
                facts.poolAllocationFailed = true
            }
            if line.contains("[wow-window] main-process reserve FAILED ")
                || line.contains("[wow-window] refused: map too small") {
                facts.sawSession = true
                facts.guestWindowFailed = true
            }
            if let r = line.range(of: "no hole fits a ") {
                facts.poolWantedMB = Int(line[r.upperBound...].prefix { $0.isNumber })
                facts.smallPool = true
            }
            if line.contains("SMALL JIT POOL") { facts.smallPool = true }
            if let r = line.range(of: "JIT pool: RX="), let s = line[r.upperBound...].range(of: "size=") {
                facts.poolMB = Int(line[s.upperBound...].prefix { $0.isNumber })
            }
            if line.hasPrefix("[jit-pool] ") {
                if let used = LogSummary.hexPair(line, after: "used=0x") ?? LogSummary.hexPair(line, after: "bump=0x") {
                    facts.poolPeak = max(facts.poolPeak, used.0)
                    if used.1 > 0 { facts.poolTotal = used.1 }
                }
                if line.contains("EXHAUSTED") {
                    facts.exhausted += 1
                    if let r = line.range(of: "want=0x"), let want = UInt64(line[r.upperBound...].prefix { $0.isHexDigit }, radix: 16) {
                        facts.exhaustedWant = max(facts.exhaustedWant, want)
                    }
                }
                if let r = line.range(of: "tail BIG: granting 0x"),
                   let size = UInt64(line[r.upperBound...].prefix { $0.isHexDigit }, radix: 16) {
                    facts.tailGrants.append(size)
                }
            }
            if let r = line.range(of: "[dock-report] ") {
                let pair = line[r.upperBound...]
                if let eq = pair.firstIndex(of: "=") {
                    facts.dock[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
                }
            }
        }
    }

    // MARK: Writing

    static func text(_ f: Facts, source: String) -> String {
        var out = ["=== Madeira session summary ===",
                   "From \(source)" + (f.firstTime.map { ", \($0)" } ?? "") + (f.lastTime.map { " to \($0)" } ?? "")
                   + ". The full log has the details; this lists what usually explains a problem.", ""]
        if let game = f.game { out.append("Program: \(game)" + (f.dock.isEmpty ? "" : " (Steam, through Madeira Dock)")) }
        if !f.processes.isEmpty {
            var counts: [(String, Int)] = []
            for p in f.processes {
                if let i = counts.firstIndex(where: { $0.0 == p.image }) { counts[i].1 += 1 } else { counts.append((p.image, 1)) }
            }
            out.append("Programs started: " + counts.map { $0.1 > 1 ? "\($0.0) (\($0.1)x)" : $0.0 }.joined(separator: ", "))
        }

        var problems: [String] = []
        if f.poolAllocationFailed {
            problems.append("The JIT pool could not be allocated, so Wine was not started. See the JIT pool lines in the full log for the reason.")
        }
        if f.guestWindowFailed {
            problems.append("A 32-bit program could not reserve its 4 GB guest-memory window. See the [wow-window] lines in the full log for the reservation failure.")
        }
        if f.smallPool, let mb = f.poolMB {
            problems.append("The JIT pool (the memory games' code runs from) got \(mb) MB"
                + (f.poolWantedMB.map { " instead of \($0) MB" } ?? "")
                + ": iPadOS had no larger free space at launch. Big games may run out of it."
                + " Relaunching Madeira can give a bigger one; `pool-split = 1` in the game's config lets Madeira join two free spaces.")
        }
        if f.exhausted > 0 {
            problems.append("The JIT pool ran out \(f.exhausted)x" + (f.exhaustedWant > 0 ? " (largest request \(mb(f.exhaustedWant)) MB)" : "")
                + ": a DLL could not be loaded, and the program usually stops right after.")
        }
        for m in f.missing where m.status == "c0000017" {
            problems.append("\(m.name) could not be loaded: out of memory" + (m.program.map { " (in \($0))" } ?? "") + ".")
        }
        if let report = f.exitReport {
            // The log line is "[exit-report] status=0xc0000005".
            let hex = report.hasPrefix("0x") ? String(report.dropFirst(2)) : report
            let words = UInt32(hex.prefix { $0.isHexDigit }, radix: 16).flatMap { code in
                CrashWords.oneLine(code).map { " (\(CrashWords.name(code) ?? "")). \($0)" } }
            problems.append("The program stopped with Windows error \(report)" + (words ?? "."))
        }
        if f.handedToSteam, f.dock.isEmpty {
            problems.append("The game started Steam and closed itself: it only runs when Steam starts it. Start it with Madeira Dock (Game details > Steam > Start with).")
        }
        switch f.steamMiss {   // (steam-not-found-hint)
        case .notRunning where f.dock.isEmpty && !f.handedToSteam:
            problems.append("The game looked for Steam and did not find it: Steam was not running, because the game was started without Madeira Dock."
                            + " For a game bought on Steam, use Game details > Steam > Start with > Madeira Dock.")
        case .notRunning where !f.dock.isEmpty:
            problems.append("The game looked for Steam and did not find it, although Madeira Dock had started it.")
        case .tooOld(let interface):
            problems.append("The game asked Steam for \(interface), which this Steam client does not have: the game needs a newer Steam client.")
        default: break
        }
        for crash in f.crashes {
            problems.append("\(crash.program ?? "A program") crashed: \(crash.what) at address \(crash.address)."
                            + (CrashWords.pageFault(crash.what).map { " " + $0 } ?? "")
                            + " Searching the address with the game's name often finds a known fix.")
        }
        if f.madeiraEnded, f.execRefused {
            let started = f.processes.last.map { " The last program started was \($0.image)." } ?? ""
            problems.append("Madeira closed: iPadOS refused to run a program's code. Madeira can start only one 32-bit program"
                            + " per session, so this usually means a launcher started the game.\(started)"
                            + " For a Steam game, pick the game's own program in Game details > Steam > Steam starts.")
        }
        if let why = f.startProgramFailed {
            problems.append("Steam starts: the chosen program was not put in place (\(why)), so Steam started its own.")
        }
        problems += f.unhandled.map { "Unhandled exception: \($0)" }
        if let words = dockWords(f.dock) { problems.append("Madeira Dock: \(words)") }
        // (eac-stop-words) Easy Anti-Cheat's starter gave up: exit code 60105 = 0xEAC9.
        if let p = f.processes.last(where: { $0.exitCode == LogSummary.eacExitCode }) {
            problems.append("\(p.image) stopped itself: \(LogSummary.eacStopWords)")
        }
        for box in f.messageBoxes.suffix(2) {   // (error-box-report)
            problems.append("A program showed its own message box" + (box.title.isEmpty ? "" : " \"\(box.title)\"")
                            + ": \"\(box.text)\". If the game stopped there, this is the reason the game itself gave.")
        }
        out.append("")
        out.append(problems.isEmpty ? "Problems found: none of the known signs." : "Problems found:")
        out += problems.map { "  ! " + $0 }

        let ends = f.processes.filter { $0.exitCode != nil }
        if !ends.isEmpty || f.quitAsked != nil || f.forceClosed {
            out.append("")
            out.append("How it ended:")
            for p in ends {
                let code = p.exitCode!
                let words = code == 0 ? "exit code 0 (normal)" : code >= 0xC0000000
                    ? String(format: "Windows error 0x%08X", code)
                        + (CrashWords.oneLine(code).map { " (\(CrashWords.name(code) ?? "")). \($0)" }
                           ?? LogSummary.errorMeanings[code].map { " (\($0))" } ?? "")
                    : "exit code \(code)" + (code == LogSummary.eacExitCode ? " (Easy Anti-Cheat could not start)" : "")
                out.append("  \(p.image) ended itself with \(words)" + (p.endedAt.map { " around \($0)" } ?? ""))
            }
            if let asked = f.quitAsked { out.append("  Quit game was pressed at \(asked)") }
            if f.forceClosed { out.append("  Madeira was force-closed") }
        }

        let other = f.missing.filter { $0.status != "c0000017" }
        out.append("")
        if other.isEmpty {
            out.append("Missing DLLs: none that matter" + (f.harmlessMissing > 0 ? " (\(f.harmlessMissing) known harmless ones skipped)." : "."))
        } else {
            out.append("Missing DLLs (may be harmless: programs often look for optional ones; \(f.harmlessMissing) known harmless ones skipped):")
            out += other.prefix(20).map {
                "  \($0.name)" + ($0.status == "c000007b" ? " (wrong architecture)" : "") + ($0.program.map { " - \($0)" } ?? "")
            }
            if other.count > 20 { out.append("  ... and \(other.count - 20) more") }
        }

        if f.poolMB != nil || f.poolPeak > 0 {
            out.append("")
            var pool = "JIT pool: " + (f.poolMB.map { "\($0) MB" } ?? "size not logged")
            if f.poolPeak > 0 { pool += ", peak use \(mb(f.poolPeak)) MB" + (f.poolTotal > 0 ? " of \(mb(f.poolTotal)) MB" : "") }
            if let tail = f.tailGrants.max() { pool += ", largest code cache \(mb(tail)) MB" }
            out.append(pool)
        }
        if let launch = f.dock["launch-client-error"] {
            out.append("Steam launch: " + (launch == "0" ? "accepted" : "refused, error \(launch)")
                + (f.dock["probe-result"].map { ", Madeira Dock result \($0)" } ?? ""))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// (steam-not-found-hint) The SteamMiss in the part of the log at `url` from byte `offset` on (this run), nil when
    /// the game reached Steam or never asked. Read in 1 MB pieces cut at line ends.
    static func steamMiss(in url: URL, from offset: UInt64) -> SteamMiss? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard (try? handle.seek(toOffset: offset <= size ? offset : 0)) != nil else { return nil }
        var left = size - (offset <= size ? offset : 0)
        var found: SteamMiss?
        var carry = Data()
        while left > 0, let chunk = try? handle.read(upToCount: Int(min(left, 1 << 20))), !chunk.isEmpty {
            left -= UInt64(chunk.count)
            carry.append(chunk)
            let cut = left == 0 ? carry.endIndex : carry.lastIndex(of: 0x0A).map { carry.index(after: $0) } ?? carry.startIndex
            // Few logs hold any of the words; only then are the lines looked at one by one.
            let piece = carry[carry.startIndex..<cut]
            if SteamMiss.words.contains(where: { piece.range(of: Data($0.utf8)) != nil }) {
                for line in piece.split(separator: 0x0A) {
                    if let miss = SteamMiss.read(String(decoding: line, as: UTF8.self)) { found = SteamMiss.worse(found, miss) }
                }
            }
            carry = carry.count - piece.count > 4 << 20 ? Data() : Data(carry[cut...])
        }
        return found
    }

    static func dockWords(_ fields: [String: String]) -> String? {
        if fields["probe-result"] != nil { return MadeiraDock.Report(fields: fields).failure }
        // No result yet (the log ended first): Steam's refusal is still worth naming.
        if let error = fields["launch-client-error"].flatMap(Int.init), error != 0 {
            return MadeiraDock.Report.launchRefusal(error, waited: false)
        }
        return nil
    }

    /// Summarizes `log` into Documents/madeira-summary.txt. A log with no session
    /// in it (the app was opened and closed) leaves the last summary in place.
    @discardableResult
    static func write(from log: URL, source: String) -> Bool {
        let size = bytes(log)
        guard let f = facts(fromFileAt: log) else { return false }
        guard f.sawSession else { read(size); return false }
        let out = log.deletingLastPathComponent().appendingPathComponent(fileName)
        do {
            try text(f, source: source).write(to: out, atomically: true, encoding: .utf8)
            keepGameLog(log)
            read(size)
            return true
        } catch {
            fputs("[log-summary] could not write \(fileName): \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    /// (launch-logs) How long the running log was when it was last summarized.
    private static let readKey = "log-summary-read"
    private static func bytes(_ log: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? NSNumber)?.intValue ?? -1 }
    private static func read(_ size: Int) { UserDefaults.standard.set(size, forKey: readKey) }
    /// At the start, for the log that was just put aside: nothing came after its last summary. Asked once: from here
    /// on the number belongs to the new log.
    static func wasRead(_ log: URL) -> Bool {
        let size = UserDefaults.standard.object(forKey: readKey) as? Int
        UserDefaults.standard.removeObject(forKey: readKey)
        return size != nil && size == bytes(log)
    }

    /// Documents/madeira-last-game-log.txt: a copy of the last log that had a game
    /// session in it, which Get Help from Claude shares (ClaudeHelp.swift). Without
    /// it, opening Madeira twice after a game leaves only logs with no game in them.
    static let gameLogName = "madeira-last-game-log.txt"
    static func keepGameLog(_ log: URL) {
        guard log.lastPathComponent != gameLogName else { return }
        let fm = FileManager.default
        let target = log.deletingLastPathComponent().appendingPathComponent(gameLogName)
        let temp = log.deletingLastPathComponent().appendingPathComponent(gameLogName + ".part")
        try? fm.removeItem(at: temp)
        guard (try? fm.copyItem(at: log, to: temp)) != nil else { return }
        // The copy is complete before it takes the old one's place.
        try? fm.removeItem(at: target)
        if (try? fm.moveItem(at: temp, to: target)) == nil { try? fm.removeItem(at: temp) }
    }

    /// In the background: logs never block the UI.
    static func writeLater(from log: URL, source: String) {
        DispatchQueue.global(qos: .utility).async {
            if write(from: log, source: source) { fputs("[log-summary] wrote \(fileName) from \(source)\n", stderr) }
        }
    }

    // MARK: Helpers

    /// (eac-stop-words) What Easy Anti-Cheat's starter (start_protected_game.exe, Back4Blood.exe, Halo's mcclauncher.exe)
    /// ends with when it cannot start: 60105 = 0xEAC9. In the 231 logs of Back 4 Blood and Helldivers 2 it first asks for
    /// ten pages at 0x700100000000 to 0x700A00000000, above the 512 GB (0x8000000000) an iOS app's addresses end at.
    static let eacExitCode: UInt32 = 0xEAC9
    static let eacStopWords = "Easy Anti-Cheat could not start. On the Wine iOS engine it needs memory addresses that iOS does not give apps. It can only run on the Wine Linux engine."

    /// What the common Windows error codes mean, in plain words.
    #if !MADEIRA_WEB_ENGINE
    static let errorMeanings: [UInt32: String] = [
        0xC0000005: "a crash: the program used memory it may not",
        0xC000001D: "an instruction this CPU lacks: try Game details > Compatibility > AVX and AVX2",
        0xC0000135: "a DLL it needs is missing: see Missing DLLs",
        0xC0000142: "a DLL failed to start",
        0xC0000409: "the program stopped itself after finding damaged memory",
        0xC0000374: "damaged memory (heap corruption)",
        0xC00000FD: "a stack overflow",
        0xC0000017: "out of memory",
        0xC000041D: "a crash inside a window callback",
    ]
    #else
    static let errorMeanings: [UInt32: String] = [
        0xC0000005: "a crash: the program used memory it may not",
        0xC000001D: "an instruction this CPU lacks",
        0xC0000135: "a DLL it needs is missing: see Missing DLLs",
        0xC0000142: "a DLL failed to start",
        0xC0000409: "the program stopped itself after finding damaged memory",
        0xC0000374: "damaged memory (heap corruption)",
        0xC00000FD: "a stack overflow",
        0xC0000017: "out of memory",
        0xC000041D: "a crash inside a window callback",
    ]
    #endif

    static func mb(_ bytes: UInt64) -> UInt64 { (bytes >> 20) + (bytes & ((1 << 20) - 1) >= 1 << 19 ? 1 : 0) }

    /// "[22:02:40.902] ..." -> "22:02:40"
    static func timestamp(_ line: String) -> String? {
        guard line.hasPrefix("["), line.count > 10 else { return nil }
        let t = line.dropFirst().prefix(8)
        guard t.count == 8, t.allSatisfy({ $0.isNumber || $0 == ":" }), t.filter({ $0 == ":" }).count == 2 else { return nil }
        return String(t)
    }

    /// Wine's "00ac:err:..." thread id.
    static func threadID(_ line: String) -> String? {
        let id = line.prefix(4)
        guard id.count == 4, id.allSatisfy(\.isHexDigit), line.dropFirst(4).hasPrefix(":") else { return nil }
        return String(id)
    }

    /// The text between `marker` and the next unescaped quote, with Wine's `\\` undone.
    static func quoted(_ line: String, after marker: String) -> String? {
        guard let r = line.range(of: marker) else { return nil }
        var out = "", escaped = false
        for c in line[r.upperBound...] {
            if escaped { out.append(c); escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { return out } else { out.append(c) }
        }
        return out
    }

    static func baseName(_ path: String) -> String {
        String(path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last ?? Substring(path))
    }

    /// "tid=00ac pid=00a8 requester=008c rev=ml586" -> fields
    static func fields(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for word in text.split(separator: " ") {
            guard let eq = word.firstIndex(of: "=") else { continue }
            out[String(word[..<eq])] = String(word[word.index(after: eq)...])
        }
        return out
    }

    /// "used=0x78000/0x23000000" -> (0x78000, 0x23000000)
    static func hexPair(_ line: String, after marker: String) -> (UInt64, UInt64)? {
        guard let r = line.range(of: marker) else { return nil }
        let rest = line[r.upperBound...]
        let a = rest.prefix { $0.isHexDigit }
        guard let used = UInt64(a, radix: 16) else { return nil }
        let after = rest.dropFirst(a.count)
        guard after.hasPrefix("/0x") else { return (used, 0) }
        return (used, UInt64(after.dropFirst(3).prefix { $0.isHexDigit }, radix: 16) ?? 0)
    }
}

/// (steam-not-found-hint) What Valve's steam_api told a game that did not reach Steam. Foundation only.
enum SteamMiss: Equatable {
    case notRunning              // no Steam in this session
    case tooOld(String)          // Steam answered, without the interface the game asked for ("SteamUtils011")

    static let words = ["SteamAPI_Init() failed", "client install directory", "No Steam"]

    /// steam_api's own words in one log line, nil for any other line. "did not locate a running instance" alone is
    /// not one: steam_api says it, then loads the client, and the game may run without Steam.
    static func read(_ line: String) -> SteamMiss? {
        // [guest-log] mirrors the game's own text log; Godot first copies its previous run's log, so its lines can be an earlier run's.
        guard !line.contains("[guest-log]") else { return nil }
        if let r = line.range(of: "No Steam") {
            let name = "Steam" + line[r.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }
            if name.count > 8, name.suffix(3).allSatisfy(\.isNumber) { return .tooOld(name) }
        }
        if line.contains("[S_API"), line.contains("Could not determine Steam client install directory") { return .notRunning }
        guard line.contains("[S_API FAIL] SteamAPI_Init() failed") else { return nil }   // a full JIT pool or a missing App ID says something else after it
        return ["create pipe failed", "unable to locate a running instance", "IsSteamRunning() failed"].contains(where: line.contains) ? .notRunning : nil
    }

    /// The one to tell: a client that is too old answers for the whole run.
    static func worse(_ a: SteamMiss?, _ b: SteamMiss) -> SteamMiss {
        if case .tooOld? = a { return a! }
        return b
    }
}

/// (launch-logs) Finds many words in a line in one walk over its bytes, in place of one search of the line per word:
/// a killed session's log is read at the next start, and it can hold hundreds of thousands of lines.
/// It answers for ASCII lines only (nil otherwise): there a byte is a character, so its answer is the one
/// String.contains gives. Other lines take the old way. Off: env.MADEIRA_LAUNCH_LOGS = 0.
struct LogWords {
    static let on = MadeiraConfig.flag("MADEIRA_LAUNCH_LOGS")

    /// Which words a line holds, by their place in the list.
    struct Found {
        fileprivate(set) var bits: SIMD8<UInt64> = .zero
        var isEmpty: Bool { bits == .zero }
        func any(_ other: Found) -> Bool { (bits & other.bits) != .zero }
        fileprivate mutating func insert(_ i: Int) { bits[i >> 6] |= 1 << UInt64(i & 63) }
    }

    let words: [String]
    private var classOf = [UInt8](repeating: 0, count: 256)
    private var classes = 1
    private var next: [UInt16] = []   // state * classes + class -> state
    private var ends: [Found] = []    // the words that end in a state
    private var hot: [Bool] = []

    /// `ignoringCase`: the words are lower-case, a line's A-Z count as a-z.
    init(_ words: [String], ignoringCase: Bool = false) {
        self.words = words
        precondition(words.count <= 512 && words.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { $0 < 128 } })
        for b in words.joined().utf8 where classOf[Int(b)] == 0 { classOf[Int(b)] = UInt8(classes); classes += 1 }
        if ignoringCase { for b in 0x41...0x5A { classOf[b] = classOf[b + 0x20] } }
        // Aho-Corasick: a tree of the words, then each missing step goes where the longest matching end leads.
        var tree: [[Int]] = [[Int](repeating: -1, count: classes)]
        ends = [Found()]
        for (i, word) in words.enumerated() {
            var s = 0
            for b in word.utf8 {
                let c = Int(classOf[Int(b)])
                if tree[s][c] < 0 { tree[s][c] = tree.count; tree.append([Int](repeating: -1, count: classes)); ends.append(Found()) }
                s = tree[s][c]
            }
            ends[s].insert(i)
        }
        precondition(tree.count <= 65536)
        var back = [Int](repeating: 0, count: tree.count)
        var queue: [Int] = []
        for c in 0..<classes { if tree[0][c] < 0 { tree[0][c] = 0 } else { queue.append(tree[0][c]) } }
        var at = 0
        while at < queue.count {
            let s = queue[at]; at += 1
            ends[s].bits |= ends[back[s]].bits
            for c in 0..<classes {
                if tree[s][c] < 0 { tree[s][c] = tree[back[s]][c] } else { back[tree[s][c]] = tree[back[s]][c]; queue.append(tree[s][c]) }
            }
        }
        next = tree.flatMap { $0.map { UInt16($0) } }
        hot = ends.map { !$0.isEmpty }
    }

    /// The set of some of the words, to ask `any` with.
    func set(_ some: [String]) -> Found {
        var out = Found()
        for word in some { out.insert(words.firstIndex(of: word)!) }
        return out
    }

    func find(_ line: String) -> Found? { Self.bytes(of: line) { find($0) } ?? nil }

    func find(_ line: UnsafeBufferPointer<UInt8>) -> Found? {
        var out = Found()
        var all: UInt8 = 0
        classOf.withUnsafeBufferPointer { classOf in next.withUnsafeBufferPointer { next in hot.withUnsafeBufferPointer { hot in
            var s = 0
            for b in line {
                all |= b
                s = Int(next[s &* classes &+ Int(classOf[Int(b)])])
                if hot[s] { out.bits |= ends[s].bits }
            }
        } } }
        return all < 128 ? out : nil
    }

    /// The line's bytes in place; nil for a string that is not stored as UTF-8.
    static func bytes<R>(of line: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R? {
        line.utf8.withContiguousStorageIfAvailable(body)
    }

    /// LogSummary.timestamp for an ASCII line that may still end in "\r".
    static func time(_ line: String) -> String? {
        bytes(of: line) { b -> String? in
            guard b.count - (b.last == 0x0D ? 1 : 0) > 10, b[0] == 0x5B else { return nil }
            var colons = 0
            for c in b[1...8] {
                if c == 0x3A { colons += 1 } else if c < 0x30 || c > 0x39 { return nil }
            }
            return colons == 2 ? String(decoding: b[1...8], as: UTF8.self) : nil
        } ?? nil
    }

    /// What `0x[0-9A-Fa-f]+|\b(?=[0-9A-Fa-f]*[0-9])[0-9A-Fa-f]{4,}\b|[0-9]+` replaced with `mark` gives, for an ASCII
    /// line; nil for any other line.
    static func withoutNumbers(_ line: String, from start: Int = 0, mark: UInt8) -> String? {
        bytes(of: line) { b -> String? in
            guard b.allSatisfy({ $0 < 128 }) else { return nil }
            func digit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
            func hex(_ c: UInt8) -> Bool { digit(c) || (c | 0x20 >= 0x61 && c | 0x20 <= 0x66) }
            func word(_ c: UInt8) -> Bool { digit(c) || (c | 0x20 >= 0x61 && c | 0x20 <= 0x7A) || c == 0x5F }
            var out: [UInt8] = []
            out.reserveCapacity(b.count)
            var i = start
            while i < b.count {
                let c = b[i]
                guard hex(c) else { out.append(c); i += 1; continue }
                if c == 0x30, i + 2 < b.count, b[i + 1] == 0x78, hex(b[i + 2]) {
                    i += 2
                    while i < b.count, hex(b[i]) { i += 1 }
                    out.append(mark); continue
                }
                if i == start || !word(b[i - 1]) {
                    var end = i, digits = false
                    while end < b.count, hex(b[end]) { digits = digits || digit(b[end]); end += 1 }
                    if digits, end - i >= 4, end == b.count || !word(b[end]) { out.append(mark); i = end; continue }
                }
                if digit(c) {
                    while i < b.count, digit(b[i]) { i += 1 }
                    out.append(mark); continue
                }
                out.append(c); i += 1
            }
            return String(decoding: out, as: UTF8.self)
        } ?? nil
    }
}

/// Plain words for Windows crash codes and Wine's "Unhandled page fault" lines,
/// shown NEXT TO the code (never instead of it), so a player who sees
/// "0xC0000005" knows roughly what happened and does not panic.
///
/// A code says HOW a program stopped, not WHY: every "Probably" here is the usual
/// cause, never a proven one. Codes: Microsoft's NTSTATUS list (MS-ERREF 2.3.1,
/// learn.microsoft.com/openspecs/windows_protocols/ms-erref) and Wine's ntstatus.h.
///
/// Off: env.MADEIRA_CRASH_WORDS = 0 (back to the code with its old short name).
enum CrashWords {
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_CRASH_WORDS") }

    struct Entry {
        let name: String      // the code's usual short name, e.g. "access violation"
        let meaning: String   // what it means, in plain words
        let probably: String  // the usual cause, worded as a guess
    }

    static let table: [UInt32: Entry] = [
        0xC0000005: Entry(name: "access violation",
                          meaning: "The game tried to use a part of memory it isn't allowed to. This is the most common crash code: it says how the game stopped, not why.",
                          probably: "a mod or add-on, or Madeira or the game may need a fix."),
        0xC0000006: Entry(name: "in-page error",
                          meaning: "The game couldn't read part of one of its files from storage.",
                          probably: "an external drive that was unplugged, went to sleep or is too slow."),
        0xC000001D: Entry(name: "illegal instruction",
                          meaning: "The game used a processor instruction that Madeira couldn't run.",
                          probably: "the game needs AVX. Try Game details > Compatibility > AVX and AVX2."),
        0xC0000096: Entry(name: "privileged instruction",
                          meaning: "The game tried a step that only Windows itself is allowed to do.",
                          probably: "copy protection or anti-cheat."),
        0xC0000094: Entry(name: "divide by zero",
                          meaning: "The game divided a number by zero.",
                          probably: "a game bug, or Madeira or the game may need a fix."),
        0xC00000FD: Entry(name: "stack overflow",
                          meaning: "The game ran out of its short-term working space.",
                          probably: "a loop that never ends inside the game or a mod."),
        0xC0000017: Entry(name: "out of memory",
                          meaning: "The device ran out of memory for the game.",
                          probably: "the game is too big for this device's memory. Closing other apps first can help."),
        0xC0000135: Entry(name: "DLL not found",
                          meaning: "A file the game needs (a DLL) is missing.",
                          probably: "a missing runtime such as Visual C++ or DirectX, or a mod file. The log's Missing DLLs list names it."),
        0xC0000139: Entry(name: "entry point not found",
                          meaning: "A file the game needs is there, but it's the wrong version.",
                          probably: "a DLL from a mod, or an older runtime."),
        0xC0000142: Entry(name: "DLL failed to start",
                          meaning: "A part the game loads at start failed to start.",
                          probably: "a mod loader, an overlay, or a runtime Madeira doesn't fully support yet."),
        0xC000007B: Entry(name: "bad image format",
                          meaning: "One of the game's files is the wrong type (32-bit vs 64-bit) or is damaged.",
                          probably: "a mod or runtime file for the other bit size."),
        0xC0000374: Entry(name: "heap corruption",
                          meaning: "The game's memory got scrambled, so it was stopped.",
                          probably: "a mod, or a game bug that only shows up under emulation."),
        0xC0000409: Entry(name: "stack buffer overrun",
                          meaning: "The game found something wrong with itself and closed on purpose.",
                          probably: "a check the game runs at start, or Madeira or the game may need a fix."),
        0xC0000602: Entry(name: "fail fast",
                          meaning: "The game found something wrong with itself and closed on purpose.",
                          probably: "a check the game runs at start, or Madeira or the game may need a fix."),
        0xC0000420: Entry(name: "assertion failure",
                          meaning: "One of the game's own safety checks failed, so it stopped.",
                          probably: "something the game expected was different from Windows."),
        0xC000041D: Entry(name: "crash in a callback",
                          meaning: "The game crashed while handling a window or input event.",
                          probably: "a game bug, or a window feature Madeira handles differently."),
        0x80000003: Entry(name: "breakpoint",
                          meaning: "The game hit a stop that is meant for developers.",
                          probably: "the game found a problem and stopped itself, or copy protection."),
        0xE06D7363: Entry(name: "C++ exception",
                          meaning: "The game hit an error it didn't handle.",
                          probably: "the lines just before it in the log say what."),
        0xE0434352: Entry(name: ".NET exception",
                          meaning: "A C#/.NET error happened that the game didn't handle.",
                          probably: "Madeira or the game may need a fix."),
        0x40000015: Entry(name: "abort",
                          meaning: "The game closed itself on purpose.",
                          probably: "it found a problem; the lines just before it in the log say what."),
        0xC0000022: Entry(name: "access denied",
                          meaning: "The game was refused access to a file or setting.",
                          probably: "a file it wants to change is read-only, or a launcher check."),
    ]

    /// "access violation", or nil for a code not in the table.
    static func name(_ code: UInt32) -> String? { table[code]?.name }

    /// "What it means: ... Probably: ...", or nil when off or unknown.
    static func plain(_ code: UInt32) -> String? {
        guard enabled, let e = table[code] else { return nil }
        return "What it means: \(e.meaning)\nProbably: \(e.probably)"
    }

    /// The same on one line, for madeira-summary.txt.
    static func oneLine(_ code: UInt32) -> String? {
        plain(code)?.replacingOccurrences(of: "\n", with: " ")
    }

    /// Wine's "page fault on read access to 00000000" (LogSummary.Crash.what) in
    /// plain words, or nil when off or the words are not that shape.
    static func pageFault(_ what: String) -> String? {
        guard enabled, what.hasPrefix("page fault on ") else { return nil }
        let words = what.split(separator: " ")
        guard let to = words.firstIndex(of: "to"), to + 1 < words.count,
              let target = UInt64(words[to + 1], radix: 16) else { return nil }
        let verb = what.contains(" write access") ? "write to" : what.contains(" execute access") ? "run code at" : "read from"
        if target < 0x10000 {
            return "In plain words: the game tried to \(verb) address \(words[to + 1]), which is empty (\"nothing\"),"
                + " so something it expected to be loaded or set up was missing."
                + " Probably: a mod or mod loader, or Madeira or the game may need a fix."
        }
        switch verb {
        case "write to":
            return "In plain words: the game tried to change memory that isn't there or is read-only."
                + " Probably: a mod, a game bug, or something Madeira can't run correctly yet."
        case "run code at":
            return "In plain words: the game tried to run code from memory that has no code in it."
                + " Probably: copy protection, a mod, or a code-translation problem in Madeira."
        default:
            return "In plain words: the game tried to read memory that isn't there."
                + " Probably: a mod, or Madeira or the game may need a fix."
        }
    }
}
