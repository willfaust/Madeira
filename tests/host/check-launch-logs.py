#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""(launch-logs) Reading the last session's log at the start: later, one job at a time, and with less work per line.

Compiles the real PrivacyScrub, LogSummary, HelpReport and LogSlim twice in one program, with env.MADEIRA_LAUNCH_LOGS
on and off, and compares what they give for every line: check-privacy-scrub.py's own sample lines (names made up),
lines put together from pieces of them, lines shaped like the words each part looks for, and any log named as an
argument. Then LaunchLogs itself: nothing runs before the library is on screen, then one job after the other.
"""
from pathlib import Path
import ast, os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


store, trail, outbox, crash, start = map(read, ['LogStore.swift', 'LogTrail.swift', 'LogOutbox.swift', 'CrashReports.swift', 'MadeiraApp.swift'])
check('static let on = MadeiraConfig.flag("MADEIRA_LAUNCH_LOGS")' in read('LogSummary.swift'), 'one off line: env.MADEIRA_LAUNCH_LOGS = 0')
check('LaunchLogs.libraryShown()' in start[start.index('.onAppear {'):], 'the window tells LaunchLogs that the library appeared')
last = trail[trail.index('private static func reportLastRun()'):trail.index('/// Play in the library (ContentView')]
check(last.count('LogOutbox.sendRun(') == last.count('runOnly: true, atLaunch: true)') == 2 and 'atLaunch: true,' in last,
      "the last session's zips wait for the library")
check('LaunchLogs.run {' in outbox[outbox.index('static func sendAppLog'):], 'so does the app log')
check(crash.count('LaunchLogs.whenShown {') == 2, "so do the crash reports' own reads")

# Every text `feed` looks for holds one of the words that let a line through to it.
summary = read('LogSummary.swift')
feed = summary[summary.index('        mutating func feed('):summary.index('    // MARK: Writing')]
words = re.findall(r'"((?:[^"\\]|\\.)*)"', summary[summary.index('static let words = LogWords(['):summary.index('] + SteamMiss.words)')])
gates = re.findall(r'^ {12}(?:if|\} else if|\|\|) .*?line\.(?:contains|hasPrefix|range\(of:)\(? ?"((?:[^"\\]|\\.)*)"', feed, re.M)
loose = [g for g in gates if not any(w in g for w in words)]
check(len(gates) >= 20 and not loose, f'every line LogSummary looks for has its word ({len(gates)} looked at{", missing: " + str(loose) if loose else ""})')

SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
if not Path(SWIFTC).exists():
    if '--require-swift' in sys.argv: check(False, 'Swift compiler available')
    else: print('SKIP: Swift compiler unavailable locally')
    print('PASS' if not failures else f'FAIL ({failures})'); sys.exit(1 if failures else 0)

samples = []
for node in ast.walk(ast.parse((root / 'tests/host/check-privacy-scrub.py').read_text(encoding='utf-8'))):
    if isinstance(node, ast.Constant) and isinstance(node.value, str) and 3 < len(node.value) < 700:
        samples += [l for l in node.value.split('\n') if l]
samples += ['[22:02:40.902] [INFO] x\r', '[22:02:40]', '[22:02:40]\r', '[22:02:40] ', '[2:2:02:400', '\r', '', '[1:2] 0x', '0x0x12 0xg', 'ab12_ ab12 AB12- a0x12',
            'g1234 1234g _1234 12.34.56.78', 'éa1234 日 [22:02:40.902] user=Ann', 'user\u017fecret=\u212aim', 'a' * 47 + '1', 'a' * 48, 'x' * 5000 + ' user=Ann',
            '1.2.3.4', '1..2.3.4.5', 'v1.2.3.4', '1:2:3:4:5:6:7:8', '00:11-22:33-44:55', '-00:11:22:33:44:55']
summary_words = [w.encode().decode('unicode_escape') for w in words]

dock = read('MadeiraDock.swift')
report = dock[dock.index('    struct Report {'):dock.index('    @MainActor private static var lastReport =')]
launch = store[store.index('enum LaunchLogs {'):store.index('final class LogStore: ObservableObject {')]
strip = lambda s: s.replace('import Foundation\n', '', 1)
driver = r'''
struct Random: RandomNumberGenerator { var s: UInt64 = 42; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }
var random = Random()
func both<T: Equatable>(_ f: () -> T) -> (T, T) { LogWords.on = true; let a = f(); LogWords.on = false; let b = f(); return (a, b) }
func dump(_ part: HelpReport.LogPart) -> String {
    let f = part.facts
    return "\(part.name)|\(part.key)|\(part.tail)|\(part.crash)|\(part.crashDropped)|\(part.rules)|\(part.kept)|\(part.tailEndsAtExit)|\(part.lines)|\(part.noise)|\(part.keyFound)|\(part.engine ?? "-")|\(facts(f))"
}
func facts(_ f: LogSummary.Facts) -> String {
    var f = f; let dock = f.dock.sorted { $0.key < $1.key }.map { "\($0)" }; f.dock = [:]; return "\(f) \(dock)"
}
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func whole(_ file: URL, _ what: String) {
    let r = both { dump(HelpReport.read(file)) }
    precondition(r.0 == r.1, "report differs: \(what)")
    let s = both { LogSummary.facts(fromFileAt: file).map(facts) }
    precondition(s.0 == s.1, "summary differs: \(what)")
    let z = both { () -> [String] in let slim = LogSlim(); var out: [String] = []; LogLines.forEach(in: file) { out += slim.take($0) }; return out + slim.finish() }
    precondition(z.0 == z.1, "slim differs: \(what)")
}
var changed = 0
func line(_ l: String) {
    let a = both { PrivacyScrub.line(l) }
    precondition(a.0 == a.1, "scrub differs:\n\(l)\n\(a.0)\n\(a.1)")
    if a.0 != l { changed += 1 }
    let b = both { LogSlim.shape(l) + "|" + HelpReport.normalized(l) + "|\(LogSlim.keeps(l))" }
    precondition(b.0 == b.1, "shape differs:\n\(l)\n\(b.0)\n\(b.1)")
}
let samples = try String(contentsOf: dir.appendingPathComponent("samples.txt"), encoding: .utf8).components(separatedBy: "\n")
let tags = try String(contentsOf: dir.appendingPathComponent("words.txt"), encoding: .utf8).components(separatedBy: "\n").filter { !$0.isEmpty }
    + HelpReport.keyTags + HelpReport.noiseTags + HelpReport.ruleTags + HelpReport.endMarkers + HelpReport.keptKinds.map(\.tag) + LogSlim.keptTags
    + [HelpReport.engineMark, "[crash-report] ", "[srv-own] new_thread tid=0030 pid=0028 requester=0020", "0020:err:process:NtCreateUserProcess x image=L\"C:\\\\g\\\\a.exe\"",
       "0030:err:process:NtTerminateProcess x(handle=0xffffffffffffffff, exit_code=0x1)", " class='Static' text=\"hello\" rev=1", " class='#32770' text=\"T\" rev=1", " class='Button' text=\"OK\" rev=1",
       "used=0x10/0x20", "SteamUtils011", "[S_API FAIL] SteamAPI_Init() failed; create pipe failed."]
samples.forEach(line)
precondition(changed > 40, "the samples hold personal details")
var made: [String] = []
let bits = ["0", "7", ".", ":", "-", "::", "a", "F", "x", "0x", "_", " ", "=", "\"", "\\", "/", "@", "\r", "é", "192.0.2.7", "00:11:22:33:44:55", "2a02:6b8:a::12:fe2", "deadbeef", "[22:02:40.902] "]
for _ in 0..<60_000 {
    var l = ""
    for _ in 0..<Int.random(in: 1...7, using: &random) {
        switch Int.random(in: 0..<5, using: &random) {
        case 0:
            let s = samples.randomElement(using: &random)!
            l += s.dropFirst(Int.random(in: 0...s.count, using: &random)).prefix(Int.random(in: 1...60, using: &random))
        case 1: let t = tags.randomElement(using: &random)!; l += Bool.random(using: &random) ? t : t.uppercased()
        default: l += bits.randomElement(using: &random)!
        }
    }
    line(l); made.append(l)
}
let file = dir.appendingPathComponent("made.txt")
for (i, part) in stride(from: 0, to: made.count, by: 6000).enumerated() {
    let lines = made[part..<min(part + 6000, made.count)].map { Bool.random(using: &random) ? "[12:0\(i % 10):00.000] [INFO] " + $0 : $0 }
    try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    whole(file, "made-up log \(i)")
}
for path in CommandLine.arguments.dropFirst(2) {
    let url = URL(fileURLWithPath: path)
    whole(url, path)
    LogLines.forEach(in: url) { line($0) }
    print("PASS: \(url.lastPathComponent): the same old way and new way")
}
print("PASS: \(samples.count) sample lines and \(made.count) made-up ones give the same, old way and new way")

// LaunchLogs
LogWords.on = true
let lock = NSLock(); var ran: [String] = []
func did(_ s: String) { lock.lock(); ran.append(s); lock.unlock() }
for n in ["a", "b", "c"] { LaunchLogs.run { Thread.sleep(forTimeInterval: n == "a" ? 0.2 : 0); did(n) } }
LaunchLogs.whenShown { did("shown") }
RunLoop.main.run(until: Date().addingTimeInterval(0.5))
precondition(ran.isEmpty, "nothing runs before the library is on screen")
LaunchLogs.libraryShown()
Thread.sleep(forTimeInterval: 2.5)   // the main thread is busy: still nothing
precondition(ran.isEmpty, "nothing runs while the main thread is busy")
RunLoop.main.run(until: Date().addingTimeInterval(3))
precondition(ran == ["shown", "a", "b", "c"], "then each once, in order: \(ran)")
LaunchLogs.run { did("later") }
Thread.sleep(forTimeInterval: 0.5)
precondition(ran.last == "later", "after that at once")
print("PASS: the jobs wait for the library, then run one after the other")
'''
with tempfile.TemporaryDirectory(prefix='madeira-launch-logs-') as directory:
    d = Path(directory)
    (d / 'samples.txt').write_text('\n'.join(samples), encoding='utf-8', newline='')
    (d / 'words.txt').write_text('\n'.join(summary_words), encoding='utf-8')
    source = ('import Foundation\nenum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool { fallback } }\n'
              'final class UIApplication { enum State { case active, background }; static let shared = UIApplication(); var applicationState = State.active }\n'
              'enum MadeiraDock {\n' + report + '\n}\n' + strip(summary) + strip(read('PrivacyScrub.swift')) + strip(read('HelpReport.swift'))
              + strip(read('LogSlim.swift')) + launch.rsplit('}\n', 1)[0] + '}\n' + driver)
    source = source.replace('static let on = MadeiraConfig.flag("MADEIRA_LAUNCH_LOGS")', 'nonisolated(unsafe) static var on = true')
    (d / 'main.swift').write_text(source, encoding='utf-8')
    built = subprocess.run([SWIFTC, '-O', '-swift-version', '5', str(d / 'main.swift'), '-o', str(d / 'check')], capture_output=True, text=True)
    check(built.returncode == 0, 'the four files and LaunchLogs compile together' + ('' if built.returncode == 0 else '\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error' in l)))
    if built.returncode == 0:
        logs = [a for a in sys.argv[1:] if not a.startswith('--')]
        check(subprocess.run([str(d / 'check'), directory] + logs).returncode == 0, 'the Swift checks pass')
print('PASS' if not failures else f'FAIL ({failures})')
sys.exit(1 if failures else 0)
