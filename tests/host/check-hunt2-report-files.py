#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-report-files: the texts and lists that go with a report (env.MADEIRA_HUNT2_REPORT_FILES for the lists; the
rest is plain repair).

Runs the real HelpReport.read, PrivacyScrub, CrashReportsCore.Scanner, LogFiles.tail, RunLedger.linuxGameLog,
GetHelpFiles and GetHelpUpload.fileList on made-up logs and folders. Structure only: GetHelp.places asks the same
question before it names the game's folder, and CrashReports.swift sets the scanner's `clean`.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
view, logs, trail, dock, crash = map(read, ('GetHelpView.swift', 'LogsView.swift', 'LogTrail.swift', 'MadeiraDock.swift', 'CrashReports.swift'))
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def cut(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a + len(start))]


def member(text, start):
    return cut(text, start, '\n    }\n') + '\n    }\n'


dock = cut(dock, '    struct Report {', '    @MainActor private static var lastReport =')
fixed = 'static func gameOnly(' in view
PARTS = 'import Foundation\nenum MadeiraDock {\n' + dock + '}\n'
PARTS += 'enum GameOwnLogs {\n    ' + cut(logs, 'static let sharedFolders', '"external"]') + '"external"]\n}\n'
PARTS += 'enum LogFiles {\n' + member(logs, '    static func tail(of url: URL') + '}\n'
PARTS += 'enum RunLedger { static let linuxLogOn = true\n' + member(trail, '    static func linuxGameLog(') + '}\n'
PARTS += 'struct LibraryEntry { static var hostDrive: URL { base.appendingPathComponent("drive_c") }\n' + member(read('Library.swift'), '    static func hostURL(ofWindowsPath') + '}\n'
PARTS += 'enum GetHelpUpload { ' + cut(view, 'static let maxFiles', '\n') + '\n' + (member(view, '    nonisolated static func holdsMore(') if fixed else '') + ''.join(member(view, f'    static func {n}(') for n in (['gameOnly'] if fixed else []) + ['fileList', 'listFolder']) + '}\n'
PARTS += r'''
var off = false
let base = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { !(n == "MADEIRA_HUNT2_REPORT_FILES" && off) } }
enum ClaudeHelp { static var documents: URL? { base.appendingPathComponent("Documents") } }
extension CrashReportsCore.Scanner { static var ready: Self { var s = Self(); READY; return s } }
'''.replace('READY', 's.clean = PrivacyScrub.line' if 'var clean' in read('CrashReportsCore.swift') else 's.see("")')
MAIN = r'''
import Foundation
let fm = FileManager.default
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
func write(_ text: String, _ path: String) -> URL {
    let url = base.appendingPathComponent(path)
    try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
    return url
}
/// A line of `tag` with an address across column `width`.
func long(_ tag: String, _ width: Int) -> String { tag + " " + String(repeating: "x ", count: (width - tag.count - 10) / 2) + "some.body@example.com and more text after it, well past the end" }
let part = HelpReport.read(write([long("[guest-log]", HelpReport.keptWidth), long("[steam-start]", HelpReport.ruleWidth), "end"].joined(separator: "\n"), "a.txt"))
check(part.kept.count == 1 && part.kept[0].hasSuffix(" ...") && !part.kept[0].contains("some.body"), "long-line: kept lines")
check(part.rules.count == 1 && !part.rules[0].contains("some.body"), "long-line: rule lines")
check(!LogFiles.tail(of: write(long("y", 400), "b.txt")).joined().contains("some.body"), "long-line: the log page")
check(LogFiles.tail(of: write("short line", "b.txt")) == ["short line"], "a short line is as it was")
var scanner = CrashReportsCore.Scanner.ready
scanner.see(long("[12:00:00.000] [ERR] first", 421)); scanner.see(long("[12:00:00.000] [ERR] second", 600))
check(scanner.errors.count == 2 && !scanner.errors[0].text.contains("some.body"), "long-line: an error")
check(scanner.tail.count == 2 && !scanner.tail[1].contains("some.body"), "long-line: the end of the trail")

let ends = PrivacyScrub.text("PlayerName=First Last\r\nvolume=1\r\n[WineProc] argv[1] = -nickname=First Last\r\nz")
check(!ends.contains("Last") && ends.contains("volume=1"), "line-ends: a text with Windows line ends")
check(PrivacyScrub.text("a\r\nb\n\nc") == "a\nb\n\nc" && PrivacyScrub.text("a\nb\n") == "a\nb\n", "line-ends: no line is lost")
let xml = PrivacyScrub.line("  <UserName>First Last</UserName> <Volume>7</Volume>")
check(!xml.contains("First") && !xml.contains("Last") && xml.contains("<Volume>7</Volume>") && PrivacyScrub.line(xml) == xml, "xml-field: a field in a game's .xml")

let filler = String(repeating: "0123456789abcde\n", count: 200)
_ = write("PlayerName=First Last\n" + filler, "Documents/logs/obelisk-linux-game-1.log")
let half = RunLedger.linuxGameLog(cap: filler.utf8.count + 6)       // " Last\n" is what is left of its first line
check(half.contains("0123456789abcde") && !half.contains("Last"), "cut-start: the half first line goes")
check(RunLedger.linuxGameLog(cap: 100_000).contains("PlayerName=<hidden>\n0123"), "cut-start: a whole log keeps its first line")
let steam = write("AccountName=First Last\r\n" + String(repeating: "0123456789abcd\r\n", count: 200), "s.txt")
check(GetHelpFiles.tail(steam, max: 200 * 16 + 7).map { !$0.contains("Last") && $0.hasPrefix("0123") } == true, "cut-start: with Windows line ends too")

for p in ["users/mobile/Downloads/x.exe", "users/mobile/Downloads/Letter to a friend.docx", "Program Files/x.exe", "Program Files/Other/o.dll", "x.exe", "Games/x.exe", "Games/Other/o.dll",
          "External/USB/x.exe", "External/USB/Private/p.txt", "External/USB/Games/x.exe", "External/USB/Games/Other/o.dll", "Games/Foo/x.exe", "Games/Foo/data/a.pak",
          "Program Files (x86)/Steam/steamapps/common/Bar/bar.exe", "External/USB/Foo/x.exe", "External/USB/Foo/b.pak"] { _ = write("123", "drive_c/" + p) }
let shared = ["users\\mobile\\Downloads\\x.exe", "Program Files\\x.exe", "x.exe", "Games\\x.exe", "External\\USB\\x.exe", "External\\USB\\Games\\x.exe"]
func extra(_ p: String) -> Bool { let t = GetHelpUpload.fileList("C:\\" + p); return ["Letter", "o.dll", "p.txt"].contains(where: t.contains) }
check(shared.filter(extra).isEmpty && shared.allSatisfy { GetHelpUpload.fileList("C:\\" + $0).contains("3  x.exe\n") }, "list-scope: only the program from a folder many share \(shared.filter(extra))")
check(GetHelpUpload.fileList("C:\\Games\\Foo\\x.exe").contains("3  data/a.pak") && GetHelpUpload.fileList("C:\\External\\USB\\Foo\\x.exe").contains("3  b.pak")
      && GetHelpUpload.fileList("C:\\Program Files (x86)\\Steam\\steamapps\\common\\Bar").contains("3  bar.exe"), "a game's own folder is listed as before")
check(!GetHelpUpload.fileList("D:\\users\\First Last\\Desktop\\x.exe").contains("Last"), "list-scope: a path outside the drive")
off = true
check(shared.allSatisfy(extra), "switch at 0: the lists are as before")
'''
swiftc = shutil.which('swiftc')
if not swiftc:
    print('FAIL: no swiftc on PATH'); sys.exit(1)
with tempfile.TemporaryDirectory(prefix='hunt2-report-') as tmp:
    tmp = Path(tmp)
    # One file: globals of main.swift start in order.
    text = '\n'.join(re.sub(r'(?m)^import Foundation\n', '', t, count=1) for t in
                     [PARTS] + [read(n + '.swift') for n in ('PrivacyScrub', 'LogSummary', 'HelpReport', 'CrashReportsCore', 'GetHelp', 'GetHelpFiles')] + [MAIN])
    (tmp / 'main.swift').write_text('import Foundation\n' + text, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', str(tmp / 'main.swift'), '-o', str(tmp / 'run')], capture_output=True, text=True)
    check(built.returncode == 0, 'the real code compiles' + ('' if built.returncode == 0 else '\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error:' in l)[:3000]))
    if built.returncode == 0:
        (tmp / 'work').mkdir()
        run = subprocess.run([str(tmp / 'run'), str(tmp / 'work')], capture_output=True, text=True, timeout=60)
        for line in run.stdout.splitlines():
            check(line.startswith('PASS: '), line[6:])
        check(run.returncode == 0 and run.stdout.count('\n') == 16, 'it ran to the end ' + run.stderr[-500:])
places = member(view, '    static func places(for entry')
check('.flatMap { GetHelpUpload.gameOnly($0, drive: drive) ? $0 : nil }' in places, 'list-scope (structure only): the second look asks the same')
check(crash.count('CrashReportsCore.Scanner(); scanner.clean = PrivacyScrub.line') == crash.count('CrashReportsCore.Scanner()') == 2, 'long-line (structure only): both scans set it')
print('FAILED' if failures else 'ALL PASS', failures)
sys.exit(1 if failures else 0)
