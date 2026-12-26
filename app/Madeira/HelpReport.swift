// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  The player's half of Get Help from Claude's one file (ClaudeHelp.swift):
//  device and build, the session summary, the game's settings and the log
//  lines that explain a problem, instead of the whole log.
//
//  A session log is 1 to 20 MB. Shared whole, it fills a free Claude plan's
//  chat after one message, or the chat app refuses it. Nearly all of it is
//  periodic diagnostics ([xp], [valloc], [thread-stacks], fixme: lines and
//  the like). Over the 122 logs players posted in Discord from Oct 30 to
//  Nov 5, 2026, the lines below came to 20 to 34 KB per log, and they keep
//  what those reports turned on: the [build] and [device] lines, settings
//  that applied, JIT pool trouble, missing DLLs, Windows error codes,
//  "unimplemented function", Madeira Dock's results and how the game ended.
//
//  Key lines: every line with one of `keyTags`, a repeat (numbers and
//  addresses aside) counted as "(xN)" instead of written again. Tail: the
//  last lines before Wine exited, or before the log ended when it didn't.
//  Everything goes through PrivacyScrub before it is shared.
//

import Foundation

enum HelpReport {
    /// Lines worth keeping (matched lower-cased): the tags of the guide's
    /// section 6 "Reading the log", plus plain error words.
    static let keyTags: [String] = [
        "[build]", "[device]", "[library]", "[game-cfg]", "[madeira-env]", "[will-it-run]", "[session-log]",
        "jit pool", "[jit-pool] exhausted", "small jit", "[pool-split]",
        "[dll-missing]", "[dock-", "[steam-env]", "[steam-host]", "[wineproc] target exe", "[wineproc] the main",
        "[wineproc] wine exited", "child exited", "[exit-report]", "unhandled", "unimplemented", "not implemented",
        "c000001d", "c0000005", "c0000017", "c0000018", "c0000135", "c0000409", "c000007b",
        "[wow-window]", "[exec-recover]", "[x64-image]", "[wow-rwx]", "[redeliv]", "[swap]", "[thermal",
        "[bg-run]", "[wine-mono]", "[wine-gecko]", "[hard-error]", "[map-fail]", "[freeze] gap",
        "[err]", " error", "error:", "failed", "fatal", "abort", "crash", "exception",
    ]

    /// Periodic diagnostics: never key lines and never in the tail.
    static let noiseTags: [String] = [
        "[xp]", "[xp-t]", "[xp-api", "[xp-names]", ":fixme:", "[thread-stacks]", "[valloc]", "[vfree]", "[evt-",
        "[srv-stuck]", "[srv-own]", "[srv-queues]", "[mach-deliver]", "[mach_exc]", "[waiters]", "[winios",
        "[placed]", "[thread-sample]", "[xlate-exec]", "[alert-ring]", "[footprint]", "[freeze] alive",
        "[ios_audio]", "[hwinput]", "[bigres-use]", "[draw-dump]", "[fdtrace]", "[x18-", "[cs-life]",
        "[mem-census]", "[span-census]", "[bc-census]", "[rip-profile]", "] [flight] ",
    ]

    /// Wine ended: the tail is taken here, so idle lines after the game don't push the end out.
    static let endMarkers = ["[wineproc] wine exited", "[wineproc] the main process exited"]

    static let maxKeyLines = 200
    static let keptFromStart = 50
    static let maxKeyBytes = 30_000
    static let tailCount = 150
    static let maxTailBytes = 18_000
    static let lineWidth = 220
    /// (crash-capture) The Wine "[crash-report]" block is kept line for line (no number or address
    /// stripping, so stack and backtrace lines stay apart), up to this many lines and bytes.
    /// Off: env.MADEIRA_REPORT_CRASH_BLOCK = 0 in madeira.cfg (the lines then go the old key-line way).
    static let maxCrashLines = 80
    static let maxCrashBytes = 8_000

    /// (report-rule-lines) What Get Help's log rules (fixbook/log-rules.json) look for and `keyTags` leaves out or
    /// `lineWidth` cuts: the first `rulePerTag` lines with each of these go in a part of their own, up to
    /// `ruleWidth` characters. Their bytes come out of the key lines' budget, so the report does not grow.
    /// Off: env.MADEIRA_REPORT_RULE_LINES = 0 in madeira.cfg.
    static let ruleTags: [String] = [
        "[game-fixes-auto]", "[fixes] build", "[steam-start]", "[child-end]", "[child-ntdll]", "[child-desktop]",
        "[hard-error-log]", "hooking api", "[wild-exec] #", "holds fexlock", "replace overlapping entry",
        "module not found for forward", "unable to find an entry point", "no class object {",
        "vulkan-off-icd", "unable to initialize vulkan", "dxvk: no adapters found", "is required for blending",
        "video mode", "is not an adapter mode", "couldn't get screen dc", "[optin-dlls]", "[jumbo-fit]", "[jumbo-half]",
        "[jumbo#", "[bigres] tid", "[short-map-wow]", "[heal-host-prot]", "[exe-window]", "first blocker in",
        "[win-occupants]", "shares its section with another view", "[jit-copy] ml634", "[pool-child-reserve]",
        "[pool-reserve-lend]", "[sc-cef]", "[woa-lost]", "(stalled", "[mem-bd]", "ios memory warning #",
        "no steamutils011", "session-client-adapter", "[getctx-null]", "[pad-auto]", "patchlocation",
        "m_pregiontogentableimmediate",
    ]
    static let rulePerTag = 6
    static let ruleWidth = 600
    static let maxRuleBytes = 8_000

    /// (keep-lines) Lines that explain a freeze, an end by iOS, a wrong picture or dead controls. Every full log had
    /// them and most reports did not: some are noise tags, the others match no key tag or are folded into one "(xN)"
    /// line. The first `head` and the last `tail` lines of each kind are kept as written, in their own part. What does
    /// not fit in `maxKeptBytes` is left out from the end of this list, and their bytes come out of the key lines'
    /// budget, so the report does not grow. Off: env.MADEIRA_REPORT_KEEP_LINES = 0 in madeira.cfg.
    static let keptKinds: [(tag: String, head: Int, tail: Int)] = [
        // (dxmt-dyn-fast) a fix that is off and would have helped; the line comes once, often long before the end
        ("[off-fix]", 6, 2),
        // how it ended, and what it was like until then
        ("[session-summary]", 0, 1), ("ios memory warning", 0, 2), ("[footprint] rev=ml358", 0, 3), ("[mem-bd] #", 0, 14),
        ("[last-run]", 1, 0), ("[hang]", 1, 2), ("[hitch]", 0, 3), ("[child-end]", 0, 12), ("[metal-bg]", 0, 2), ("[cpu-clamp]", 0, 2),
        // who ended the program, or where it crashed
        ("[exit-callers]", 0, 4), ("[exit-args]", 0, 4), ("[self-write]", 2, 6), ("[ow2-quit-trace]", 6, 14), ("[last-files]", 0, 14), ("[wild-exec]", 0, 16), ("[fatal-probe]", 0, 16),
        ("[unwind] term ml661", 0, 12), ("[term-stack] ml660", 0, 12), ("] ml1200", 0, 12), ("[guest-bytes]", 0, 6), ("[wintrust]", 0, 8),
        // what the threads did, and what they waited for
        ("[thread-sample] ml876 b", 0, 16), ("[srv-stuck]", 0, 16), ("[srv-queues]", 0, 4), ("[rip-profile] ml1111 running", 0, 4),
        ("[vm-fault-", 0, 6), ("[fexlock]", 0, 4), ("[real-susp]", 1, 3), ("thread suspension:", 1, 0), ("[srv-suspend]", 0, 4),
        ("[paused-ran]", 0, 8), ("[ctx-sp]", 0, 8), ("[apc-requeue]", 0, 3), ("[subfloor] ml1055", 0, 2), ("[srv-req]", 0, 2),
        // the picture
        ("[compat] library launch", 1, 0), ("dxmt config", 0, 2), ("[d3d9-modes]", 1, 2), ("using feature level", 1, 0), ("[gfx-start]", 4, 2),
        ("d3d12createdevice(", 1, 0), ("queryinterface refused", 4, 0), ("sm5/dxbc", 2, 0), ("[black-probe]", 0, 4),
        ("[gpu-caps]", 1, 0), ("[swap-init]", 1, 1), ("gpu fault encoders", 0, 4), ("[d3d9-caps] getadapteridentifier", 1, 0),
        ("[d3d9-last]", 0, 8), ("[winios-gl]", 14, 6), ("[promote]", 1, 2), ("nextdrawable #", 0, 2), ("[present_gap]", 0, 3),
        ("records bundles", 1, 0),
        // controls, sound, movies, network, code memory
        ("[input-sum]", 0, 6), ("[pad-owner]", 0, 6), ("[xinput] ml2114", 2, 0), ("[xinput] ml2180", 0, 2), ("[pad-auto]", 1, 1),
        ("[hid-pad]", 1, 1), ("[menu-pad]", 0, 2), ("[ios_audio] ml1026", 0, 6), ("[ios_audio] ml1230", 0, 3), ("[ios_audio] ml1065", 0, 3),
        ("[wg-parser]", 2, 4), ("[wg-avc]", 1, 4), ("[dns]", 0, 6), ("[sc-rph]", 2, 0), ("[thin]", 0, 3), ("[fex-stats]", 0, 1),
        ("exec alloc degraded", 1, 1), ("tail cap", 1, 1), ("[console-busy]", 0, 2), ("[guest-log]", 6, 10),
    ]
    static let maxKeptBytes = 10_000
    static let keptWidth = 320   // "left=" stands late in a [footprint] line

    /// `keptKinds` by the "[name]" a line carries; the few kinds without one are looked for in the whole line.
    private static let keptByName: [String: [Int]] = {
        var out: [String: [Int]] = [:]
        for (i, k) in keptKinds.enumerated() where k.tag.hasPrefix("[") {
            guard let close = k.tag.firstIndex(of: "]") else { continue }
            out[String(k.tag[...close]), default: []].append(i)
        }
        return out
    }()
    private static let keptAnywhere = keptKinds.indices.filter { !(keptKinds[$0].tag.hasPrefix("[") && keptKinds[$0].tag.contains("]")) }

    /// Which entry of `keptKinds` a lower-cased line belongs to. Only the first four "[...]" of a line are looked at.
    static func keptKind(_ lower: String) -> Int? {
        var rest = Substring(lower)
        for _ in 0..<4 {
            guard let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") else { break }
            if let found = keptByName[String(rest[open...close])]?.first(where: { lower.contains(keptKinds[$0].tag) }) { return found }
            rest = rest[rest.index(after: close)...]
        }
        return keptAnywhere.first { lower.contains(keptKinds[$0].tag) }
    }

    struct LogPart {
        var name = ""
        var key: [String] = []
        var tail: [String] = []
        /// (crash-capture) the "[crash-report]" block Wine writes at a crash, kept as written.
        var crash: [String] = []
        var crashDropped = 0
        /// (report-rule-lines) lines with one of `ruleTags`, longer than a key line may be.
        var rules: [String] = []
        /// (keep-lines) the first and last lines of each of `keptKinds`, in that order.
        var kept: [String] = []
        var tailEndsAtExit = false
        var lines = 0
        var noise = 0
        var keyFound = 0
        var facts = LogSummary.Facts()
        /// (engine-choice) "Wine Linux, picked by the player. Automatic uses Wine iOS for this game. ...": the run's own
        /// [engine-choice] line (LogTrail.began), the newest one. nil in logs of builds without the choice.
        var engine: String?
    }
    static let engineMark = "[engine-choice] engine in this run: "

    private static let numbers = try! NSRegularExpression(
        pattern: #"0x[0-9A-Fa-f]+|\b(?=[0-9A-Fa-f]*[0-9])[0-9A-Fa-f]{4,}\b|[0-9]+"#)

    /// A line with its time stamp, thread id, numbers and addresses taken out:
    /// repeats of one message differ only in those.
    static func normalized(_ line: String) -> String {
        var s = Substring(line)
        if s.hasPrefix("["), let close = s.firstIndex(of: "]"), s.distance(from: s.startIndex, to: close) <= 14 {
            s = s[s.index(after: close)...].drop { $0 == " " }
        }
        let text = String(s)
        if LogWords.on, let out = LogWords.withoutNumbers(text, mark: 0x23) { return out }
        return numbers.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "#")
    }

    static func clipped(_ line: String) -> String { clipped(line, to: lineWidth) + (line.count > lineWidth ? " ..." : "") }

    /// Cuts a long line. Personal details go out first: half an e-mail address or token at the cut is no longer recognised.
    static func clipped(_ line: String, to width: Int) -> String {
        line.count > width ? String(PrivacyScrub.line(line).prefix(width)) : line
    }

    /// (launch-logs) Everything `read` looks for, found in one walk over a line.
    private static let words = LogWords(Array(Set([engineMark.lowercased(), "[crash-report]"] + keptKinds.map(\.tag) + noiseTags + ruleTags
                                                  + endMarkers + keyTags)).sorted(), ignoringCase: true)
    private static let keptSet = words.set(keptKinds.map(\.tag)), noiseSet = words.set(noiseTags), ruleSet = words.set(ruleTags),
                       endSet = words.set(endMarkers), keySet = words.set(keyTags)

    /// One pass over the log: key lines, the tail and LogSummary's facts.
    static func read(_ url: URL) -> LogPart {
        var part = LogPart(name: url.lastPathComponent)
        let keepCrash = MadeiraConfig.flag("MADEIRA_REPORT_CRASH_BLOCK")   // 0: Get Help and shared logs treat Wine's [crash-report] lines like any other line (no Crash report section), as before
        let keepRules = MadeiraConfig.flag("MADEIRA_REPORT_RULE_LINES")   // 0: Get Help reports have no "Lines the fix rules look for" part, as before
        let keepLines = MadeiraConfig.flag("MADEIRA_REPORT_KEEP_LINES")   // 0: Get Help reports have no "Kept lines" part (how it ended, threads, picture, controls, sound), as before
        var keptHead = [[String]](repeating: [], count: keptKinds.count)
        var keptTail = [[String]](repeating: [], count: keptKinds.count)
        var keptSeen = [Int](repeating: 0, count: keptKinds.count)
        var sawHang = false
        var crashBytes = 0
        var ruleBytes = 0
        var ruleSeen: [String: Int] = [:]
        var reader = LogSummary.Reader()
        var entries: [(text: String, count: Int)] = []
        var index: [String: Int] = [:]
        var ring: [(text: String, whole: Bool)] = []
        ring.reserveCapacity(tailCount)
        var ringStart = 0
        var atExit: [(text: String, whole: Bool)]?
        let harmless = LogSummary.harmlessDLLs

        // (launch-logs) The last lines are kept as read and cut at the end: most of them never make it into the tail.
        func last(_ line: String) -> (text: String, whole: Bool) { LogWords.on && line.utf8.count < 4096 ? (line, true) : (clipped(line), false) }
        func keepLast(_ line: String) {
            if ring.count < tailCount { ring.append(last(line)) } else { ring[ringStart] = last(line); ringStart = (ringStart + 1) % tailCount }
        }

        LogLines.forEach(in: url) { line in
            part.lines += 1
            reader.feed(line)
            let found = LogWords.on ? words.find(line) : nil
            if let found, found.isEmpty { keepLast(line); return }
            func holds(_ set: LogWords.Found) -> Bool { found?.any(set) ?? true }
            if let mark = line.range(of: engineMark) { part.engine = String(line[mark.upperBound...]); return }
            let lower = line.lowercased()
            func has(_ set: LogWords.Found, _ tags: [String]) -> Bool { found?.any(set) ?? tags.contains { lower.contains($0) } }
            if keepCrash, lower.contains("[crash-report]") {
                if part.crash.count < maxCrashLines, crashBytes < maxCrashBytes {
                    let text = clipped(line, to: 300)
                    part.crash.append(text)
                    crashBytes += text.utf8.count + 1
                } else {
                    part.crashDropped += 1
                }
                part.keyFound += 1
                return
            }
            if keepLines, holds(keptSet), let i = keptKind(lower) {
                if lower.contains("[hang]") { sawHang = true }
                // A sleeping thread says nothing in a running game, and everything in a hang.
                let idle = !sawHang && lower.contains("[thread-sample]") && lower.contains(" cpu=0% ")
                if !idle, !lower.contains("[winios-gl] perf hwnd") {
                    let text = clipped(line, to: keptWidth) + (line.count > keptWidth ? " ..." : "")   // (hunt2-report-files)
                    keptSeen[i] += 1
                    if keptHead[i].count < keptKinds[i].head {
                        keptHead[i].append(text)
                    } else if keptKinds[i].tail > 0 {
                        keptTail[i].append(text)
                        if keptTail[i].count > keptKinds[i].tail { keptTail[i].removeFirst() }
                    }
                }
            }
            if has(noiseSet, noiseTags) { part.noise += 1; return }
            if keepRules, holds(ruleSet), ruleBytes < maxRuleBytes,
               let tag = ruleTags.first(where: { lower.contains($0) && ruleSeen[$0, default: 0] < rulePerTag }) {
                ruleSeen[tag, default: 0] += 1
                let text = clipped(line, to: ruleWidth)   // (hunt2-report-files)
                if ruleBytes + text.utf8.count < maxRuleBytes {
                    part.rules.append(text)
                    ruleBytes += text.utf8.count + 1
                }
            }

            keepLast(line)
            if has(endSet, endMarkers) {
                atExit = Array(ring[ringStart...] + ring[..<ringStart])
            }

            guard has(keySet, keyTags) else { return }
            if lower.contains("[dll-missing]"), harmless.contains(where: { lower.contains($0) }) { return }
            part.keyFound += 1
            let key = normalized(line)
            if let i = index[key] {
                entries[i].count += 1
            } else if entries.count < 50_000 {
                index[key] = entries.count
                entries.append((clipped(line), 1))
            }
        }

        let inRules = Set(part.rules)
        var keptBytes = 0
        for i in keptKinds.indices where keptSeen[i] > 0 {
            var lines = keptHead[i]
            let skipped = keptSeen[i] - keptHead[i].count - keptTail[i].count
            if skipped > 0 { lines.append("... \(skipped) more \(keptKinds[i].tag) lines left out here ...") }
            lines = (lines + keptTail[i]).filter { !inRules.contains($0) }
            let size = lines.reduce(0) { $0 + $1.utf8.count + 1 }
            guard keptBytes + size <= maxKeptBytes else { continue }
            keptBytes += size
            part.kept += lines
        }

        var key = entries.map { $0.count > 1 ? "\($0.text) (x\($0.count))" : $0.text }
        if key.count > maxKeyLines {
            let skipped = key.count - maxKeyLines
            key = Array(key.prefix(keptFromStart)) + ["... \(skipped) more key lines left out here ..."]
                + Array(key.suffix(maxKeyLines - keptFromStart))
        }
        // Over the byte budget: drop from the middle, keeping the start (device,
        // settings) and the end (how it failed).
        var bytes = key.reduce(0) { $0 + $1.utf8.count + 1 }
        var dropped = 0
        while bytes > maxKeyBytes - ruleBytes - keptBytes, key.count > keptFromStart + 2 {
            bytes -= key[keptFromStart + 1].utf8.count + 1
            key.remove(at: keptFromStart + 1)
            dropped += 1
        }
        if dropped > 0 { key.insert("... \(dropped) more key lines left out here ...", at: keptFromStart + 1) }
        part.key = key

        var tail = (atExit ?? Array(ring[ringStart...] + ring[..<ringStart])).map { $0.whole ? clipped($0.text) : $0.text }
        var tailBytes = tail.reduce(0) { $0 + $1.utf8.count + 1 }
        while tailBytes > maxTailBytes, !tail.isEmpty { tailBytes -= tail.removeFirst().utf8.count + 1 }
        part.tail = tail
        part.tailEndsAtExit = atExit != nil
        part.facts = reader.facts
        return part
    }

    /// (log-fixes) "The Escapists 2 (TheEscapists2.exe)"; without a game program in the log, says so.
    static func gameLine(title: String, program: String?, hasLog: Bool) -> String {
        if let program { return "\(title) (\(program))" }
        return title + (hasLog ? " (its program did not start in this log)" : " (no log yet)")
    }

    /// madeira.cfg without comments and blank lines.
    static func settingLines(_ cfg: String) -> String {
        let lines = cfg.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix(";") }
        return lines.isEmpty ? "(no settings: all defaults)" : lines.joined(separator: "\n")
    }

    /// The player's report, scrubbed. `game` is the game's settings text (ClaudeHelp.gameText).
    /// `title` (log-fixes): the Library game the player asked about, named in the header even when
    /// its program never started (the log then only has Madeira's start steps or a helper program).
    /// `endLine` (last-run-end): how the game's last run ended, from LastRunEnd.reportLine; nil leaves it out.
    static func text(build: String, device: String, log: LogPart?, game: String?, cfg: String?, title: String? = nil,
                     endLine: String? = nil) -> String {
        var out: [String] = [
            "==========================================================================",
            "PLAYER'S REPORT",
            "==========================================================================",
            "Madeira build: \(build)",
            "Device: \(device)",
        ]
        if let title, !title.isEmpty {
            out.append("Game in this report: " + gameLine(title: PrivacyScrub.text(title), program: log?.facts.game, hasLog: log != nil))
            if let log { out.append("Log: \(log.name), \(log.lines) lines. Only the lines that usually explain a problem are below.") }
        } else if let log {
            out.append("Game in this report: \(log.facts.game ?? "none (this log has no game in it)")")
            out.append("Log: \(log.name), \(log.lines) lines. Only the lines that usually explain a problem are below.")
        } else {
            out.append("Game in this report: none (no log yet)")
        }
        // (engine-choice) The server's rules engine-picked-* read this line; keep its words in step with them.
        if let engine = log?.engine { out.append("Engine in this run: " + clipped(engine)) }
        if let endLine { out.append(PrivacyScrub.text(endLine)) }   // (last-run-end) the server's last-run-end-* rules read it
        out.append("Personal details were replaced with <user>, <email>, <ip>, <steam-id>, <hidden> and similar markers.")
        out.append("")
        if let log, log.facts.sawSession {
            out.append("## Session summary")
            out.append(LogSummary.text(log.facts, source: log.name).trimmingCharacters(in: .newlines))
            out.append("")
        }
        if let game {
            out.append(game.trimmingCharacters(in: .newlines))
            out.append("")
        }
        out.append("## madeira.cfg (global settings; comments left out)")
        out.append(cfg.map(settingLines) ?? "(no madeira.cfg)")
        out.append("")
        if let log {
            out.append("## Key log lines (\(log.keyFound) found, repeats counted as xN; \(log.noise) periodic diagnostic lines skipped)")
            out += log.key.isEmpty ? ["(none)"] : log.key
            out.append("")
            if !log.crash.isEmpty {
                out.append("## Crash report (Wine's own block from the log, kept as written; backtrace entries marked (scan) are guesses)")
                out += log.crash
                if log.crashDropped > 0 { out.append("[crash-report] ... \(log.crashDropped) more lines left out here ...") }
                out.append("")
            }
            if !log.rules.isEmpty {
                out.append("## Lines the fix rules look for (kept longer than the key lines; some are in both)")
                out += log.rules
                out.append("")
            }
            if !log.kept.isEmpty {
                out.append("## Kept lines (the first and last of each kind, as written: how it ended, threads, picture, controls, sound)")
                out += log.kept
                out.append("")
            }
            out.append(log.tailEndsAtExit ? "## Last lines before Wine exited" : "## Last lines of the log")
            out += log.tail
        }
        return PrivacyScrub.text(out.joined(separator: "\n")) + "\n"
    }
}
