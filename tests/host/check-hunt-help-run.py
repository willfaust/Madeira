#!/usr/bin/env python3
"""hunt-help-run: every game run keeps its own end and its own log lines, and Get Help's A button does what the screen offers.

Runs the real code, cut out of LogTrail.swift, ClaudeHelp.swift, LogSlim.swift and GetHelpView.swift by text markers
and compiled with small stand-ins:
  E1  Play pressed while the last game's Wine is still ending (LogTrail.play, backInLibrary, finished)
  E2  a Play that was held before its session, followed by another game (ClaudeHelp.lastRun, LogRuns.slice, LogSlim)
  E3  A on Get Help's "no log of this game" screen (GetHelpSheet.primary)
"""
import os, pathlib, shutil, subprocess, sys, tempfile

swiftc = shutil.which("swiftc") or os.path.expanduser("~/sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc")
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(0)
APP = pathlib.Path(__file__).resolve().parents[2] / "app/Madeira"
trail, claude, view, slim = ((APP / f).read_text() for f in ("LogTrail.swift", "ClaudeHelp.swift", "GetHelpView.swift", "LogSlim.swift"))


def cut(text, start, end, keep_end=True):
    i = text.index(start)
    j = text.index(end, i)
    return text[i:j + (len(end) if keep_end else 0)]


def func(text, start, indent="    "):
    return cut(text, start, "\n" + indent + "}\n")


STUBS = r"""
import Foundation
func L(_ s: String) -> String { s }
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool {
    ProcessInfo.processInfo.environment[n].map { $0 != "0" } ?? fallback } }
struct LibraryEntry { var title: String; var windowsPath = "C:\\g\\g.exe"; var steamAppID: Int?; var epicAppName: String?
    var gogProductID: String?; var itchGameID: Int?; var eaOfferID: String?; var amazonProductID: String? }
var wineRuns: Int32 = 0, serverRuns: Int32 = 0
func wine_process_is_running() -> Int32 { wineRuns }
func wineserver_is_running() -> Int32 { serverRuns }
func wine_crash_exit_status(_ s: UnsafeMutablePointer<UInt32>) -> Int32 { 0 }
func wine_launched_exit_code(_ s: UnsafeMutablePointer<UInt32>) -> Int32 { 0 }
var logged: [String] = []
var badges: [String] = [], offers: [String] = [], judged: [String] = []
final class LogStore { static let shared = LogStore(); enum Level { case info, error }
    func log(_ s: String, level: Level = .info) { logged.append(s) } }
enum JITPoolMeter { struct C { var sizeMB: Int?; var used: UInt64 = 0; var exhausted = 0 }; static var current = C() }
enum Memory { static var footprintMB = 1, peakMB = 1 }
enum GetHelp { static let stoppedSmart = true; static var key: String? = "k"; static let reportButton = false }   // (report-button) off here: the old walkthrough is what this checks
enum GetHelpCenter {
    struct StopVerdict { var crashed: Bool; var words: String? }
    @@VERDICT@@
    static func sessionStarted(title: String) {}
    static func stopped(title: String, windowsPath: String?, why: String, cause: String? = nil) { offers.append(title) }
    static func gameFinished(windowsPath: String?, started: Date, seconds: Double, ended: String) {}
    static func ratePrompt(title: String, windowsPath: String?, seconds: Double) {}
}
enum GameOwnLogs { static func logTail(windowsPath: String?, started: Date) {} }   // (game-log-tail)
enum RunBadge { static func lastRun(windowsPath: String?, stopped: Bool?) { badges.append("\(LogTrail.session.title ?? "-") \(stopped.map(String.init(describing:)) ?? "nil")") } }
enum AutoTuneCore { enum Ending { case crashed, played } }
enum AutoTune { static func play() {}
    static func markerLines() -> [String] { [] }
    static func ended(title: String, windowsPath: String?, started: Date, seconds: Double, windowShown: Bool, ending: AutoTuneCore.Ending) { judged.append("\(title) \(ending)") } }
enum AutoTest { static let enabled = false }
final class AutoTestRunner { static let shared = AutoTestRunner(); func gameEnded(why: String, code: String, reason: String?) {} }
enum LogOutbox { static let everyRun = false; static let autoSend = false; static func sendRun(kind: String, title: String, windowsPath: String, runOnly: Bool = false) {} }
enum RunLedger { static func settingsText(_ e: LibraryEntry) -> String { "" } }
enum LogRuns {
    static let firstLine = "=== first", lastLine = "=== last"
    @@HUNT@@
    static var number = 0, open: Int?
    static func start(title: String, store: String, windowsPath: String, settings: String) { number += 1; open = number; logged.append("[run-start] #\(number) \(title)") }
    static func stepped(_ n: String, seconds: Double) {}
    static func ended(_ w: String, seconds: Double, quit: String) { if let n = open { logged.append("[run-end] #\(n)"); open = nil } }
    @@SLICE@@
}
enum LogTrail {
    enum Kind { case step }
    static let enabled = true
    static let lock = NSLock()
    static var warnings = 0
    static var lastTitle: String?
    static func write(_ k: Kind, _ s: String) { logged.append(s) }
    static func clock(_ d: Date) -> String { "0" }
    static func gameChildEnd(windowsPath: String?, within: TimeInterval) -> String? { nil }
    static let endBeforeStop = false   // (end-before-stop) its own test: check-end-before-stop.py
    static func childEndedFirst(windowsPath: String?, within: TimeInterval, tapAgo: Double) -> (name: String, ago: Double)? { nil }
    @@TRAIL@@
}
enum BuildStamp { static let text = "0" }             // these two: (last-run-end), called by the pieces above
enum LastRunEnd { static func forget(game: String) {} }
enum ClaudeHelp {
    @@LASTRUN@@
}
final class Sheet {
    struct Answer: Equatable { var kind = ""; var config: Cfg? = nil }   // (report-button) the pieces primary() reads
    struct Cfg: Equatable { var lines: [Int] = [] }
    enum Phase: Equatable { case consent, compose, sending, answer(Answer), failed(String) }
    enum Page { case step(String), apply([Int], Int?), last, noFix([String]) }
    enum Applied { case failed, done }
    struct Target { var live = false }
    var phase = Phase.consent, report: String? = "r", noRun = false, page = 0, windowsPath = "", applied: Applied?, target = Target()
    var did: [String] = [], typing = false, entry: Int? = nil
    func send() { did.append("send") }
    func sendReport() { did.append("sendReport") }
    func steamStarts(_ a: Answer) -> Int? { nil }
    func close() { did.append("close") }
    func next() {}; func playAgain() {}
    func pages(_ a: Answer) -> [Page] { [.last] }
    func apply(_ l: [Int], _ p: Int?) -> Applied { .done }
    @@PRIMARY@@
}
"""

MAIN = r'''
func say(_ ok: Bool, _ name: String, _ got: Any = "") { print((ok ? "PASS " : "FAIL ") + name + (ok ? "" : "  got: \(got)")) }
func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func end(_ title: String) -> [String] { logged.filter { $0.hasPrefix("[game-end] " + title) } }

MainActor.assumeIsolated {
    // Quit game in Alpha; its Wine takes a moment to end. Play on Beta (held: one session per app run).
    LogTrail.play(LibraryEntry(title: "Alpha")); LogTrail.session.began = true
    LogTrail.step("game shown (present)")
    LogTrail.ending("Quit game")
    serverRuns = 1
    LogTrail.backInLibrary()
    wait(0.2)
    LogTrail.play(LibraryEntry(title: "Beta"))
    wait(0.7); serverRuns = 0; wait(1.2)
    say(end("Alpha").count == 1, "E1 the quit game still gets its [game-end]", logged)
    say(end("Beta").isEmpty && !offers.contains("Beta") && !judged.contains("Beta crashed"), "E1 the next game is not called stopped before it ran", end("Beta") + offers + judged)
    let marks = logged.filter { $0.hasPrefix("[run-") }
    say(Array(marks.prefix(3)) == ["[run-start] #1 Alpha", "[run-end] #1", "[run-start] #2 Beta"], "E1 the run marks are in order", marks)
    // Without a Play in between nothing changes: one end, after Wine is done.
    logged = []; offers = []
    LogTrail.session.title = nil; LogTrail.session.backAt = nil
    LogTrail.play(LibraryEntry(title: "Gamma")); LogTrail.step("game shown (present)"); LogTrail.ending("Quit game")
    serverRuns = 1; LogTrail.backInLibrary(); wait(0.7)
    let early = end("Gamma").count
    serverRuns = 0; wait(1)
    say(early == 0 && end("Gamma").count == 1 && offers.isEmpty, "kept: an end without another Play waits for Wine", logged)
}

let log = """
[10:00:00.000] [INFO] [run-start] #1 Alpha
[10:00:01.000] [INFO] Running full Wine sequence
alpha worked
[10:00:09.000] [INFO] [run-end] #1
[10:01:00.000] [INFO] [run-start] #2 Alpha
[10:01:00.100] [INFO] held
[10:02:00.000] [INFO] [run-start] #3 Beta
[10:02:01.000] [INFO] Running full Wine sequence
beta's own line
wine: Unhandled page fault in beta
[10:02:09.000] [INFO] [run-end] #3
after
""".split(separator: "\n", omittingEmptySubsequences: false)
let run = ClaudeHelp.lastRun(of: "Alpha", in: log)!
say(!run.lines.contains { $0.contains("beta") } && !run.started, "E2 a held Play's log has no line of the next game", run.lines)
say(ClaudeHelp.lastRun(of: "Beta", in: log)!.lines.count == 5, "kept: a run with its end")
let text = LogRuns.slice(log, game: "Alpha", maxBytes: 200_000, tailLines: 200, wineErrors: 300)!
say(!text.contains("beta"), "E2 the short report's run has no line of the next game", text)
let slim = LogSlim(skipStarts: [String(log[4])])
let out = log.flatMap { slim.take(String($0)) } + slim.finish()
say(out.contains("beta's own line") && out.contains("after") && !out.contains { $0.contains("held") }, "E2 the upload's full log keeps the next game's run", out)
// A run that reached Wine and was cut off keeps everything after it, as before.
let cut = ["[run-start] #1 Alpha", "Running full Wine sequence", "x", "[run-start] #2 Beta", "y"].map { Substring($0) }
say(ClaudeHelp.lastRun(of: "Alpha", in: cut)!.lines.count == 5, "kept: a run that reached Wine, without an end")

let sheet = Sheet()
sheet.noRun = true; sheet.phase = .failed("no log"); sheet.primary()
say(sheet.did == ["close"], "E3 A on the screen without Try Again closes it", sheet.did)
sheet.did = []; sheet.noRun = false; sheet.primary()
say(sheet.did == ["send"], "kept: A on the screen with Try Again tries again", sheet.did)
'''

parts = {
    "VERDICT": func(view, "    nonisolated static func verdict(").replace("nonisolated ", "")
               + func(view, "    private nonisolated static func quiet(").replace("nonisolated ", ""),
    "HUNT": next((l for l in trail.splitlines() if "static let huntHelpRun" in l), ""),
    "SLICE": (func(trail, "    static func heldEnd(") if "static func heldEnd(" in trail else "") + func(trail, "    static func slice(_ lines"),
    "TRAIL": func(trail, "    final class Session {") + "    static let session = Session()\n"
             + "    static func clip(_ s: String, _ n: Int) -> String { String(s.prefix(n)) }\n"
             + "".join(func(trail, s) for s in ("    static func play(_ entry", "    static func step(_ name", "    static func ending(_ reason",
                                                "    @MainActor static func backInLibrary()", "    private static func finished(")),
    "LASTRUN": func(claude, "    static func lastRun(of title"),
    "PRIMARY": func(view, "    private func primary()").replace("private func", "func"),
}
code = STUBS
for k, v in parts.items():
    code = code.replace(f"@@{k}@@", v)
summary = (APP / "LogSummary.swift").read_text()
if "struct LogWords {" in summary: code += cut(summary, "struct LogWords {", "\n}\n")   # (launch-logs)
code += slim[slim.index("import Foundation"):] + MAIN
with tempfile.TemporaryDirectory() as tmp:
    main = pathlib.Path(tmp, "main.swift")
    main.write_text(code)
    exe = pathlib.Path(tmp, "t")
    built = subprocess.run([swiftc, "-swift-version", "5", "-o", str(exe), str(main)], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-6000:]); print("FAIL: did not compile"); sys.exit(1)
    env = dict(os.environ, HOME=tmp)
    result = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60, env=env)
print(result.stdout, end="")
bad = result.stdout.count("FAIL ")
good = result.stdout.count("PASS ")
print(f"hunt-help-run: {good} passed, {bad} failed")
if result.returncode: print(result.stderr[-2000:])
sys.exit(1 if bad or result.returncode or good + bad != 11 else 0)
