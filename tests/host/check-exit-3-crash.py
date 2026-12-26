#!/usr/bin/env python3
"""(exit-3-crash) A game that ended with 3 counts as a crash, also after 2 minutes and when Quit game was tapped later.

Compiles LogTrail.gameChildEnd, childEndedFirst and GetHelpCenter.verdict from the source. The first case is SILENT HILL 2
from a player's log on 0.3.6: ended with 3 after 177 s, Quit game 21 s later.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
trail = (root / 'app/Madeira/LogTrail.swift').read_text(encoding='utf-8')
view = (root / 'app/Madeira/GetHelpView.swift').read_text(encoding='utf-8')
def func(text, start):
    i = text.index(start); return text[i:text.index('\n    }\n', i) + 7]
verdict = view[view.index('    struct StopVerdict {'):view.index('    /// (stopped-smart) A new game session started')]
source = r'''
import Foundation
func L(_ key: String) -> String { key }
enum GetHelp { static let stoppedSmart = true }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String) {} }
enum Center {
''' + verdict + '}\nenum Trail {\n' + func(trail, '    static func gameChildEnd(report:') + func(trail, '    static func childEndedFirst(report:') + r'''}
var bad = false
func expect(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { bad = true } }
let exe = #"C:\Games\SH2\SHProto.exe"#
let report = "E\t0\t3\t25.0\t177.4\t" + exe + "\nE\t0\t3\t25.0\t177.2\t" + #"C:\Games\SH2\SHProto\Binaries\Win64\SHProto-Win64-Shipping.exe"#
    + "\nE\t1\t0\t3.0\t22.0\t" + #"C:\Games\SH2\Engine\Binaries\Win64\CrashReportClient.exe"# + "\n"
let code = Trail.gameChildEnd(report: report, windowsPath: exe, within: 215) ?? ""
let first = Trail.childEndedFirst(report: report, windowsPath: exe, within: 215, tapAgo: 4)
expect(code.hasPrefix("exit code 3 (") && first?.ago == 25, "SILENT HILL 2: ended with 3 before Quit game")
func judge(_ code: String, _ seconds: Double, _ reason: String? = nil) -> Bool {
    Center.verdict(reason: reason, code: code, why: "Quit game", windowShown: true, seconds: seconds, wineCrash: false, title: "Game").crashed
}
expect(judge(code, 215 - (first?.ago ?? 0)), "and that is a crash after 190 s")
expect(judge("exit code 3", 336), "3 from the program itself is one too")
expect(!judge("exit code 1 (game.exe, a program the game started)", 190) && !judge("exit code 32", 190), "other codes after 2 minutes stay the game's own exit")
expect(judge("exit code 1", 30), "and stay a crash before that")
expect(!judge(code, 190, "Quit game"), "a run the player really ended stays the player's")
exit(bad ? 1 : 0)
'''
if not Path(SWIFTC).exists():
    if '--require-swift' in sys.argv: sys.exit('FAIL: Swift compiler unavailable')
    print('SKIP: Swift compiler unavailable locally'); sys.exit(0)
with tempfile.TemporaryDirectory() as tmp:
    main = Path(tmp) / 'main.swift'
    main.write_text(source, encoding='utf-8')
    subprocess.run([SWIFTC, '-o', f'{tmp}/check', str(main)], check=True)
    sys.exit(subprocess.run([f'{tmp}/check']).returncode)
