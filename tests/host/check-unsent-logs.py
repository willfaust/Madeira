#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""launch-logs: a player who opens Madeira and closes it again within seconds does not lose the log of the game that
just crashed. Builds the real KeptLogs, LaunchLogs and LogOutbox's sendRun / sendAppLog / sendKept with small stand-ins
and starts that program again and again, as Madeira is: "quick" ends before the library shows, "full" stays open.
The outbox stand-in writes one line per log it was given: kind, id, what the zip holds."""
from pathlib import Path
import json, os, re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


outbox, crash, store = read('LogOutbox.swift'), read('CrashReports.swift'), read('LogStore.swift')
begin = crash[crash.index('@MainActor static func start()'):crash.index('/// The switch went off')]
stop = crash[crash.index('@MainActor static func stop()'):]; stop = stop[:stop.index('\n    }')]
check(begin.index('if !on { KeptLogs.dropAll() }') < begin.index('guard on,'), 'a start with Send crash reports off deletes what was kept')
check('KeptLogs.dropAll()' in stop, 'so does turning it off')
check(begin.index('KeptLogs.keep(kind: "app-log"') < begin.index('LaunchLogs.whenShown') < begin.index('LogOutbox.sendKept()'),
      'the app log is kept at once, what an earlier start left goes after the library')
check('sendAppLog(previous, ended: ended, kept: keptAppLog)' in crash, "the scan's app log is the kept one")

SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
if not Path(SWIFTC).exists():
    print('SKIP: Swift compiler unavailable locally'); print('PASS' if not failures else f'FAIL ({failures})'); sys.exit(bool(failures))

runs = outbox[outbox.index('extension LogOutbox {\n    /// Logs of a game that stopped'):outbox.index('/// (log-every-run) A little time from iOS')]
launch = store[store.index('enum LaunchLogs {'):store.index('final class LogStore: ObservableObject {')]
stubs = r'''
import Foundation
let arg = CommandLine.arguments, mode = arg[1], docs = URL(fileURLWithPath: arg[2])
let env = ProcessInfo.processInfo.environment
enum LogWords { static let on = env["FIX"] != "0" }
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { n == "MADEIRA_LOG_EVERY_RUN" ? env["EVERY"] != "0" : n == "MADEIRA_KEPT_LOG_RUN" ? env["RUNFIX"] != "0" : fallback } }
enum CrashReports { static let on = env["SEND"] != "0" }
enum GetHelp { static let key: String? = "k"
    static func report(game: String?, title: String?, device: String, run: URL? = nil) -> String { "report" } }
enum BuildStamp { static let text = "0" }
typealias UIBackgroundTaskIdentifier = Int
enum BackgroundTime { static func begin(_ n: String) -> Int { 0 }; static func end(_ i: Int) {} }
final class UIApplication { enum State { case active, background }; static let shared = UIApplication(); var applicationState = State.active }
final class LogStore { static let shared = LogStore(); enum Level { case info, error }
    func log(_ s: String, level: Level = .info) { print(s) } }
enum LogFiles { static var shareFolder: URL { FileManager.default.temporaryDirectory } }
enum LogLines { static func contains(in u: URL, where m: (String) -> Bool) -> Bool { ((try? String(contentsOf: u, encoding: .utf8)) ?? "").components(separatedBy: "\n").contains(where: m) } }
enum ClaudeHelp { static var documents: URL? { docs }
    static func sessionLogs(in d: URL) -> [URL] {   // newest first
        func at(_ u: URL) -> Date { (try! FileManager.default.attributesOfItem(atPath: u.path))[.modificationDate] as! Date }
        return ((try? FileManager.default.contentsOfDirectory(at: d.appendingPathComponent("logs"), includingPropertiesForKeys: nil)) ?? []).sorted { at($0) > at($1) } }
    static func deviceLine() -> String { "device" }
    static func logFor(title: String?, in f: URL) -> URL? {
        for n in ["madeira-log.txt", "madeira-log.prev.txt"] {
            let u = f.appendingPathComponent(n)
            if let t = try? String(contentsOf: u, encoding: .utf8), t.contains("[run-start] #1 " + title! + "\n") { return u }
        }
        return nil } }
final class LogSlim {}
final class LogZip { let url: URL; init(url: URL) throws { self.url = url }
    func add(name: String, data: Data) throws { if name == "madeira-log.txt" { try data.write(to: url) } }; func finish() throws {} }
enum GetHelpUpload { static let firstLogCap: UInt64 = 1, slimLogs = false, slimTailBytes: UInt64 = 0
    static func scrubbedTail(_ log: URL, cap: UInt64, slim: LogSlim?, keepTail: UInt64) -> Data { (try? Data(contentsOf: log)) ?? Data() }
    static func make(title: String, windowsPath: String, report: String, gameText: String?, device: String, runOnly: Bool = false, keptRun: URL? = nil, late: Bool = false) -> URL? {
        guard env["ZIP"] != "0", let run = keptRun ?? ClaudeHelp.logFor(title: title, in: docs) else { return nil }
        let u = LogFiles.shareFolder.appendingPathComponent(UUID().uuidString); try! Data(contentsOf: run).write(to: u); return u } }
final class LogOutbox { static let shared = LogOutbox(); static let enabled = true, maxBody = 1 << 30
    static var everyRun: Bool { autoSend && MadeiraConfig.flag("MADEIRA_LOG_EVERY_RUN") }
    func enqueue(kind: String, fileAt u: URL, game: String = "", id: String = UUID().uuidString) -> String? {
        let text = (try? String(contentsOf: u, encoding: .utf8)) ?? "?"
        let out = docs.appendingPathComponent("sent.txt"), old = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
        try! (old + "\(kind)\t\(id)\t\(text.split(separator: "\n").last ?? "")\n").write(to: out, atomically: true, encoding: .utf8)
        if env["DIE"] == "1" { exit(0) }   // Madeira ends right after the outbox has it
        return id } }
'''
driver = r'''
// One start of Madeira: LogStore rotates, LogTrail sends the run that was killed, CrashReports the app log.
let fm = FileManager.default, now = docs.appendingPathComponent("madeira-log.txt"), prev = docs.appendingPathComponent("madeira-log.prev.txt")
if fm.fileExists(atPath: now.path) { try? fm.removeItem(at: prev); try! fm.moveItem(at: now, to: prev) }
let last = (try? String(contentsOf: prev, encoding: .utf8)) ?? ""
if mode != "wake", (last + "\n").contains("[run-start] #1 Crash Game\n") || env["MARK"] == "1" {
    LogOutbox.sendRun(kind: "run-logs-killed", title: "Crash Game", windowsPath: "C:\\g", runOnly: true, atLaunch: true)
}
try! arg[3].replacingOccurrences(of: "|", with: "\n").write(to: now, atomically: true, encoding: .utf8)   // this session's own log
if arg[3].contains("[run-start]") {   // LogStore.startSessionLog: the game's log under its own name too
    try? fm.createDirectory(at: docs.appendingPathComponent("logs"), withIntermediateDirectories: true)
    try! fm.linkItem(at: now, to: docs.appendingPathComponent("logs/" + UUID().uuidString + ".txt"))
}
if mode == "wake" { exit(0) }   // iOS started Madeira without a screen
if !CrashReports.on { KeptLogs.dropAll() } else {
    let kept = LogOutbox.everyRun ? KeptLogs.keep(kind: "app-log", device: "device") : nil
    LaunchLogs.whenShown { LogOutbox.sendAppLog(prev, ended: Date(), kept: kept); LogOutbox.sendKept() }
}
if mode == "quick" { exit(0) }
LaunchLogs.libraryShown()
RunLoop.main.run(until: Date().addingTimeInterval(3))
'''
with tempfile.TemporaryDirectory(prefix='madeira-unsent-') as directory:
    d = Path(directory)
    (d / 'main.swift').write_text(stubs + launch + runs + driver, encoding='utf-8')
    built = subprocess.run([SWIFTC, '-swift-version', '5', str(d / 'main.swift'), '-o', str(d / 'check')], capture_output=True, text=True)
    check(built.returncode == 0, 'KeptLogs and the senders build' + '\n'.join([''] + [l for l in built.stderr.splitlines() if 'error' in l] if built.returncode else []))
    if built.returncode: print(f'FAIL ({failures})'); sys.exit(1)

    class Phone:
        def __init__(self, name): self.home = d / name; self.docs = self.home / 'docs'; self.docs.mkdir(parents=True)
        def start(self, mode, log, **env):
            r = subprocess.run([str(d / 'check'), mode, str(self.docs), log], capture_output=True, text=True, timeout=60,
                               env={**os.environ, 'HOME': str(self.home), 'XDG_DATA_HOME': str(self.home / 'data'), **env})
            if r.returncode: print(r.stdout, r.stderr[-1500:]); check(False, 'the program ran')
            return self
        def sent(self):
            f = self.docs / 'sent.txt'
            return [l.split('\t') for l in f.read_text().splitlines()] if f.exists() else []
        def kept(self): return [json.loads(n.read_text()) for n in self.home.glob('data/**/unsent-logs/*/note.json')]
        def folders(self): return list(self.home.glob('data/**/unsent-logs/*'))

    crashed = '[run-start] #1 Crash Game|the crash'
    p = Phone('a').start('quick', crashed).start('quick', 'short 0')
    check(not p.sent() and sorted(n['kind'] for n in p.kept()) .count('run-logs-killed') == 1, 'closed before the library: nothing sent yet, the crashed run is kept')
    for i in range(1, 9): p.start('quick', f'short {i}')
    kinds = [n['kind'] for n in p.kept()]
    check(kinds.count('run-logs-killed') == 1 and kinds.count('app-log') == 5, 'eight more quick starts: the crashed run is still there, five app logs at most')
    p.start('full', 'long')
    sent = p.sent()
    check([s[2] for s in sent if s[0] == 'run-logs-killed'] == ['the crash'], "the next start that stays open sends the crashed run's own log")
    check(sorted(s[2] for s in sent if s[0] == 'app-log') == [f'short {i}' for i in range(4, 9)], 'and the app logs that were kept')
    check(len({s[1] for s in sent}) == len(sent) and not p.folders(), 'each once, and nothing is left on disk')
    p.start('full', 'long 2')
    check([s[2] for s in p.sent()[len(sent):]] == ['long'], 'the start after that sends only the last session')

    p = Phone('b').start('quick', crashed).start('quick', '[run-start] #1 Crash Game|played again').start('full', 'x')
    check(sorted(s[2] for s in p.sent() if s[0] != 'app-log') == ['played again', 'the crash'], 'two crashes of one game: each run is sent, not the newer one twice')

    p = Phone('c').start('quick', crashed)
    for i in range(7): p.start('quick', f'[run-start] #1 Crash Game|crash {i}')
    p.start('full', 'x')
    check(sorted(s[2] for s in p.sent() if s[0] != 'app-log') == [f'crash {i}' for i in range(2, 7)], 'no more than five runs are kept, the newest')

    p = Phone('d').start('quick', crashed).start('quick', 'x').start('full', 'y', SEND='0')
    check(not p.sent() and not p.folders(), 'Send crash reports off: nothing sent, what was kept is deleted')
    p.start('full', 'z')
    check(not any(s[2] == 'the crash' for s in p.sent()), 'and it stays unsent when the switch comes back on')
    p = Phone('e').start('quick', crashed, SEND='0').start('quick', 'x', SEND='0')
    check(not p.folders(), 'with it off nothing is kept')

    p = Phone('f').start('quick', crashed).start('full', 'x', DIE='1').start('full', 'y')
    ids = [s[1] for s in p.sent() if s[0] == 'run-logs-killed']
    check(len(set(ids)) == 1, f'Madeira ends between the outbox and the clean-up: it goes again under the same id ({len(ids)} times)')

    p = Phone('g').start('quick', crashed).start('quick', 'x')
    for i in range(6): p.start('full', f'y{i}', ZIP='0')
    check(not any(n['kind'] == 'run-logs-killed' for n in p.kept()), 'a log that never makes a zip is dropped after five tries')

    for fix in '1', '0':
        p = Phone('i' + fix).start('quick', '[run-start] #1 Crash Game|older run').start('full', '[run-start] #1 Crash Game Two|another game').start('quick', crashed)
        before = len(p.sent())
        p.start('wake', 'no screen').start('quick', 'x', MARK='1').start('quick', '[run-start] #1 Crash Game|newer run').start('full', 'y', RUNFIX=fix)
        runs_sent = sorted(s[2] for s in p.sent()[before:] if s[0] == 'run-logs-killed')
        if fix == '1': check(runs_sent == ['newer run', 'the crash'], "a start without a screen took the game's log away: the run is found in Documents/logs, not an older or newer one")
        else: check(runs_sent == ['newer run'], 'env.MADEIRA_KEPT_LOG_RUN = 0: that run is dropped, as before')
        check(not p.folders(), 'and nothing is left on disk')

    p = Phone('h').start('quick', crashed, FIX='0').start('quick', 'x', FIX='0')
    check(not p.folders(), 'env.MADEIRA_LAUNCH_LOGS = 0: nothing is kept, as before')
print('PASS' if not failures else f'FAIL ({failures})')
sys.exit(bool(failures))
