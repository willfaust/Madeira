#!/usr/bin/env python3
"""A Get Help report carries the Wine Linux game log only for a Wine Linux run (or when the log names no engine).

Dec 24 2026: nine Rocket League reports of Wine iOS runs carried an older Wine Linux log, and Get Help told the
player they were on Wine Linux. Compiles the app's own withLinuxLog with small stand-ins. Needs swiftc.
"""
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/GetHelpView.swift').read_text(encoding='utf-8')
found = re.search(r'    private static func withLinuxLog\(.*?\n    \}\n', source, re.S)
if not found:
    sys.exit('FAIL: withLinuxLog not found')
swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: no swiftc')
    sys.exit(0)
code = """
enum GetHelpCore { static let maxReport = 60000 }
enum RunLedger { static func linuxGameLog(cap: Int) -> String { "\\n## Wine Linux game log (x)\\n" } }
final class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ s: String) {} }
enum GetHelp {
FUNCTION
    static func test(_ s: String) -> Bool { withLinuxLog(s).contains("## Wine Linux game log") }
}
var bad = 0
func ok(_ c: Bool, _ n: String) { print((c ? "PASS: " : "FAIL: ") + n); if !c { bad += 1 } }
let head = "Game in this report: Rocket League\\n"
ok(GetHelp.test(head + "Engine in this run: Wine Linux, chosen by Automatic."), "Wine Linux run: its log is added")
ok(GetHelp.test(head), "a log that names no engine: added, as before")
ok(!GetHelp.test(head + "Engine in this run: Wine iOS, picked by the player. Automatic uses Wine Linux for this game."), "Wine iOS run: an older Wine Linux log is left out")
ok(!GetHelp.test(head + "Engine in this run: Jitless, picked by the player."), "any other engine: left out")
print(bad == 0 ? "OK" : "FAILED")
if bad > 0 { fatalError("failed") }
""".replace('FUNCTION', found[0])
with tempfile.TemporaryDirectory() as tmp:
    main = pathlib.Path(tmp) / 'main.swift'
    main.write_text(code, encoding='utf-8')
    built = subprocess.run([swiftc, '-o', f'{tmp}/t', str(main)], capture_output=True, text=True)
    if built.returncode:
        sys.exit('FAIL: does not compile\n' + built.stderr)
    ran = subprocess.run([f'{tmp}/t'], capture_output=True, text=True)
    print(ran.stdout, end='')
    sys.exit(1 if ran.returncode else 0)
