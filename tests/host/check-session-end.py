#!/usr/bin/env python3
"""When a session is over and what the app says of it (engine/host/WineSession.swift).

Compiles the production WineSession.program, which hears of every Windows
program that starts or ends, with the production Launch.isMain and isHelper and
a session around them, and checks:
  - the session ends when its program does, a moment later;
  - a launcher that leaves its game running doesn't end it (MADEIRA_WAIT_CHILDREN
    = 0: it does); Windows' own programs and crash reporters don't hold it;
  - wineboot that ends well, and only then, marks the prefix as set up;
  - only a Windows error (0xC...) or a signal counts as a crash, and only the
    session's own program's; its first process's code is the one kept.
Needs swiftc.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
session = (root / 'engine/host/WineSession.swift').read_text(encoding='utf-8')
launch = (root / 'engine/host/Launch.swift').read_text(encoding='utf-8')


def function(text, signature):
    i = text.index(signature)
    return text[i:text.index('\n    }\n', i) + 7]


swift = r'''
import Foundation
var logged: [String] = []
func engineLog(_ s: String) { logged.append(s) }
var setUp: [String] = []
func madeira_prefix_was_set_up(_ prefix: String) { setUp.append(prefix) }
final class Launch {
    let program: String, waitsForChildren: Bool
    init(_ p: String, waits: Bool = true) { program = p; waitsForChildren = waits }
''' + next(l for l in launch.splitlines() if 'func isMain(' in l) + '\n' + function(launch, 'static func isHelper(_ path: String) -> Bool {') + r'''
}
final class WineSession {
    let lock = NSLock()
    var launch: Launch?, prefix = "the prefix", exitCode: Int32 = 0, crashStatus: UInt32?, stops = 0
    struct Program { let pid: Int, path: String, started: Date }
    var programs: [Int: Program] = [:], mainPid: Int?, mainEnded = false
    func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    func stop() { locked { stops += 1 } }
    init(_ l: Launch) { launch = l }
''' + function(session, 'private func program(_ e: [String: Any]) {').replace('private func', 'func', 1) + r'''
    func start(_ pid: Int, _ path: String) { program(["what": "start", "pid": pid, "path": "\\??\\" + path]) }
    func end(_ pid: Int, _ path: String, _ status: Int = 0, signal: Int = 0) { program(["what": "end", "pid": pid, "path": "\\??\\" + path, "status": status, "signal": signal]) }
}
var failures = 0
func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failures += 1 } }
func moment(_ s: Double = 2.6) { Thread.sleep(forTimeInterval: s) }
let game = "C:\\Games\\Game.exe", explorer = "C:\\windows\\system32\\explorer.exe", other = "C:\\Games\\bin\\Real.exe"

// all of these at once: each waits a moment
let plain = WineSession(Launch(game)), left = WineSession(Launch(game)), alone = WineSession(Launch(game, waits: false)), helper = WineSession(Launch(game)), late = WineSession(Launch(game))
for s in [plain, left, alone, helper, late] { s.start(10, explorer); s.start(20, "c:\\games\\GAME.exe") }
plain.end(20, game, 3)
left.start(30, other); left.end(20, game, 0)
alone.start(30, other); alone.end(20, game, 0)
helper.start(30, "C:\\Games\\CrashReporter64.exe"); helper.start(40, "C:\\windows\\system32\\services.exe"); helper.end(20, game, 0)
late.end(20, game, 0); late.start(30, other)
expect(plain.stops == 0, "the session isn't cut off at once")
moment()
expect(plain.stops == 1 && plain.exitCode == 3 && plain.crashStatus == nil, "the program ends, and the session; its exit code is no crash")
expect(left.stops == 0, "a launcher that left its game running doesn't end the session")
expect(alone.stops == 1, "unless the launch doesn't wait for children")
expect(helper.stops == 1, "Windows' own programs and crash reporters don't hold it")
expect(late.stops == 0, "a game that starts just after its launcher ended keeps it")
left.end(30, other, 0xC0000005); late.end(30, other, 0)
moment()
expect(left.stops == 1 && left.exitCode == 0 && left.crashStatus == nil, "it ends with the game; the program that was started counts, not the game it left")
expect(late.stops == 1, "that one too")

let boot = WineSession(Launch(game)), wineboot = "C:\\windows\\system32\\wineboot.exe"
boot.start(5, wineboot); boot.end(5, wineboot, 1); boot.start(6, wineboot); boot.end(6, wineboot, 0, signal: 9)
expect(setUp.isEmpty, "a prefix whose wineboot failed isn't taken as set up")
boot.start(7, wineboot); boot.end(7, wineboot)
expect(setUp == ["the prefix"], "one whose wineboot ended well is")

for (status, signal, crash) in [(0xC0000005, 0, UInt32(0xC0000005)), (0, 11, 0xC0000005), (0x40010004, 0, nil), (0x80000003, 0, nil), (1, 0, nil)] as [(Int, Int, UInt32?)] {
    let s = WineSession(Launch(game))
    s.start(20, game); s.end(20, game, status, signal: signal)
    expect(s.crashStatus == crash, "0x\(String(status, radix: 16))\(signal != 0 ? ", signal \(signal)" : ""): \(crash == nil ? "no crash" : "a crash")")
}
let twice = WineSession(Launch(game))
twice.start(20, game); twice.start(21, game); twice.end(21, game, 0xC0000005); 
expect(twice.crashStatus == nil && !twice.mainEnded, "a second process of the program isn't the session's")
twice.end(20, game, 7); twice.end(20, game, 9)
expect(twice.exitCode == 7, "the first end counts")
twice.program(["what": "start"])
expect(twice.programs.isEmpty, "an event without a process is ignored")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix='madeira-session-') as tmp:
    tmp = Path(tmp)
    (tmp / 'main.swift').write_text(swift, encoding='utf-8')
    subprocess.run(['swiftc', '-swift-version', '5', str(tmp / 'main.swift'), '-o', str(tmp / 'session')], check=True)
    subprocess.run([str(tmp / 'session')], check=True)
