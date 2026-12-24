#!/usr/bin/env python3
"""hunt-log-files: the log's times can be read back whatever the device's clock setting is, and a cleared log keeps working.

Runs the real code, cut out of LogStore.swift, LogTail.swift, LogTrail.swift, LogsView.swift and CrashReportsCore.swift by
text markers and compiled with small stand-ins:
  E4  24-Hour Time switched against the region's own setting. The stand-in DateFormatter does what Apple's QA1480 says
      iOS does then: it rewrites "HH" to "h ... a" unless the locale is en_US_POSIX.
  E5  Clear Log while Madeira's log reader and Wine's stderr have the file open (LogStore.clear, LogTail)
"""
import os, pathlib, shutil, subprocess, sys, tempfile

swiftc = shutil.which("swiftc") or os.path.expanduser("~/sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc")
if not os.path.exists(swiftc):
    print("SKIP: no swiftc"); sys.exit(0)
APP = pathlib.Path(__file__).resolve().parents[2] / "app/Madeira"
store, tail, trail, logs, crash = ((APP / f).read_text() for f in
                                   ("LogStore.swift", "LogTail.swift", "LogTrail.swift", "LogsView.swift", "CrashReportsCore.swift"))


def cut(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i) + len(end)]


def func(text, start):
    return cut(text, start, "\n    }\n")


CODE = r"""
import Foundation
import Dispatch
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool {
    ProcessInfo.processInfo.environment[n].map { $0 != "0" } ?? fallback } }
/// iOS with 24-Hour Time off in a 24-hour region (Apple QA1480: the format string is rewritten).
final class DateFormatter: Foundation.DateFormatter, @unchecked Sendable {
    override var dateFormat: String! {
        get { super.dateFormat }
        set { super.dateFormat = locale.identifier == "en_US_POSIX" ? newValue : newValue.replacingOccurrences(of: "HH", with: "h") + " a" }
    }
}
/// kqueue file watching is not on Linux: this one never fires, the reader's own 250 ms poll does the work.
protocol DispatchSourceFileSystemObject: AnyObject { func resume(); func suspend(); func cancel() }
struct FileEvents: OptionSet { let rawValue: Int
    static let write = FileEvents(rawValue: 1), extend = FileEvents(rawValue: 2), delete = FileEvents(rawValue: 4), rename = FileEvents(rawValue: 8) }
final class Watch: DispatchSourceFileSystemObject {
    let queue: DispatchQueue; var done: (() -> Void)?; var held = 1
    init(_ q: DispatchQueue) { queue = q }
    func setEventHandler(_ h: @escaping () -> Void) {}
    func setCancelHandler(_ h: @escaping () -> Void) { done = h }
    func resume() { held -= 1 }
    func suspend() { held += 1 }
    func cancel() { queue.async { precondition(self.held == 0, "cancelled while suspended"); self.done?() } }
}
enum DispatchSource {
    static func makeFileSystemObjectSource(fileDescriptor: Int32, eventMask: FileEvents, queue: DispatchQueue) -> Watch { Watch(queue) }
    static func makeTimerSource(queue: DispatchQueue) -> DispatchSourceTimer { Dispatch.DispatchSource.makeTimerSource(queue: queue) }
}
enum LogRuns { static func initialHeader() -> String { "HEADER\n" } }
enum LogTrail {
@@TIME@@
}
enum GameOwnLogs {
@@LAUNCH@@
}
enum CrashReportsCore {
@@PARSE@@
}
final class LogStore {
    static let shared = LogStore()
    @@SWITCH@@
    struct LogEntry { enum Level: String { case info = "INFO", error = "ERR" } }
    let logFileURL = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("madeira-log.txt")
    let stateLock = NSLock(); var sigToIndex: [String: Int] = [:], pendingNew: [Int] = [], pendingUpdates: [Int] = [], entries: [Int] = []
    static let viaStderr = true
    func log(_ m: String, level: LogEntry.Level = .info) { appendToFile(m, level: level) }
@@STORE@@
}
func say(_ ok: Bool, _ name: String, _ got: Any = "") { print((ok ? "PASS " : "FAIL ") + name + (ok ? "" : "  got: \(got)")) }

let s = LogStore.shared, docs = s.logFileURL.deletingLastPathComponent()
try! "HEADER\n".write(to: s.logFileURL, atomically: true, encoding: .utf8)
func text() -> String { (try? String(contentsOf: s.logFileURL, encoding: .utf8)) ?? "" }

s.log("something broke", level: .error)
let line = String(text().split(separator: "\n").last!)
say(CrashReportsCore.parse(line)?.level == "ERR", "E4 the error is found by the crash reports", line)
say(LogTrail.time(of: line).map { abs($0.timeIntervalSinceNow) < 5 } == true, "E4 the line's time can be read", line)
s.startSessionLog(program: "game.exe")
say(GameOwnLogs.lastLaunch(in: docs, exe: "game.exe").map { abs($0.timeIntervalSinceNow) < 5 } == true, "E4 the game's launch time is found from its log's name",
    (try? FileManager.default.contentsOfDirectory(atPath: docs.path + "/logs")) ?? [])

// Wine's start: stderr goes to the log file (WineProcessBridge.m).
func wineStart() { let fd = open(s.logFileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644); dup2(fd, 2); close(fd) }
let seenLock = NSLock(); var seen: [String] = []
let reader = LogTail(path: s.logFileURL.path) { l in seenLock.lock(); seen.append(l); seenLock.unlock() }
func saw(_ t: String) -> Bool { for _ in 0..<40 { seenLock.lock(); let y = seen.contains { $0.contains(t) }; seenLock.unlock(); if y { return true }; usleep(50_000) }; return false }
reader.start()
wineStart(); fputs("wine one\n", stderr)
say(saw("wine one"), "kept: Wine's lines are read")
s.clear()
fputs("wine two\n", stderr)
s.log("app two")
say(text().contains("wine two"), "E5 after Clear Log Wine's lines still reach the log file", text())
say(!text().contains("wine one"), "kept: the cleared log is empty of older lines")
say(saw("app two") , "E5 after Clear Log the live log still shows new lines")
wineStart(); fputs("wine three\n", stderr)
say(saw("wine three"), "E5 the next game's lines are read after Clear Log")
// The same with the live log hidden, twice.
reader.setDisplayPaused(true); usleep(100_000)
s.clear(); usleep(1_300_000); s.clear(); fputs("wine four\n", stderr)
say(saw("wine four"), "E5 also while the live log is hidden")
reader.setDisplayPaused(false); fputs("wine five\n", stderr)
say(saw("wine five") && seen.filter { $0.contains("wine five") }.count == 1, "kept: each line is read once")
let stillOpen = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd"))?.filter { ((try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + $0)) ?? "").contains("madeira-log.txt") } ?? []
say(stillOpen.count <= 2, "kept: the old files are closed", stillOpen)
"""
parts = {
    "TIME": func(trail, "    static func time(of line"),
    "LAUNCH": func(logs, "    static func lastLaunch("),
    "PARSE": func(crash, "    static func parse(_ line"),
    "SWITCH": next((l for l in store.splitlines() if "static let huntLogFiles" in l), ""),
    "STORE": cut(store, "    private let dateFormatter", "    }()\n") + func(store, "    func startSessionLog(") + func(store, "    private static func stderrIsFile(")
             + func(store, "    func clear()") + func(store, "    private func appendToFile("),
}
code = CODE
for k, v in parts.items():
    code = code.replace(f"@@{k}@@", v)
with tempfile.TemporaryDirectory() as tmp:
    pathlib.Path(tmp, "main.swift").write_text(code)
    pathlib.Path(tmp, "LogTail.swift").write_text(tail)
    exe = pathlib.Path(tmp, "t")
    built = subprocess.run([swiftc, "-swift-version", "5", "-o", str(exe), str(pathlib.Path(tmp, "main.swift")), str(pathlib.Path(tmp, "LogTail.swift"))],
                           capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-6000:]); print("FAIL: did not compile"); sys.exit(1)
    docs = pathlib.Path(tmp, "docs"); docs.mkdir()
    result = subprocess.run([str(exe), str(docs)], capture_output=True, text=True, timeout=60)
print(result.stdout, end="")
bad, good = result.stdout.count("FAIL "), result.stdout.count("PASS ")
print(f"hunt-log-files: {good} passed, {bad} failed")
if result.returncode: print(result.stderr[-2000:], result.returncode)
sys.exit(1 if bad or result.returncode or good + bad != 11 else 0)
