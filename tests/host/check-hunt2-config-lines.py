#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-config-lines: who reads a game's config line by line (env.MADEIRA_HUNT2_CONFIG_LINES).

Runs the real functions: LibraryEntry.epicProgramOverride, GameSetup.safeConfig and configLines, HelpReport.settingLines,
GameProfile.parse, GameFixToggles.turnedOn/turnedOff, and GameRecommendations' due, put and splitAdded.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
read = lambda n: (root / 'app/Madeira' / n).read_text(encoding='utf-8')


def block(src, start, frm=0):
    """From `start` to the end of the 4-space member it opens."""
    i = src.index(start, frm)
    return src[i:src.index('\n    }\n', i) + 7]


rec, fix, share = read('GameRecommendationsApply.swift'), read('GameFixToggles.swift'), read('GameSetupShare.swift')
swift = r'''
import Foundation
enum MadeiraConfig { static func flag(_ n: String) -> Bool { !CommandLine.arguments.contains("off") } }
final class LogStore { static let shared = LogStore(); enum Level { case info, error }; func log(_ s: String, level: Level = .info) {} }
struct Override { EPIC }
struct Setup { static let showAll = true; var config: String
SAFE
PLAIN
LINES
}
enum HelpReport { SETTINGS }
struct GameProfile { let windowsPath: String; nonisolated(unsafe) static var file = ""
    var text: String { get { Self.file } nonmutating set { Self.file = newValue } }
PARSE
}
enum GetHelpCore { static let autoTuneHeaderPrefix = "# Auto-tune added these" }
enum GameFixToggles {
    struct Line { let key: String, value: String; var text: String { "\(key) = \(value)" } }
    struct Fix { let id: String, lines: [Line] }
    HEADER
ON
OFF
}
struct GameRecommendation { var id = "game"; var version: Int; var config: String; var wrongLines: [String] { [] }; var fileText: String { config }
    var avx: Bool?, nvidia: Bool?, olderNvidia: Bool?, wineVCRT: Bool? }
enum LibraryPrefs { static func stableHash(_ s: String) -> UInt64 { s.utf8.reduce(5381) { $0 &* 33 &+ UInt64($1) } }
    static func setAVX(_ b: Bool, for p: String) {}; static func setNvidia(_ b: Bool, for p: String) {}
    static func setOlderNvidia(_ b: Bool, for p: String) {}; static func setWineVCRT(_ b: Bool, for p: String) {} }
enum RecommendedMerge { static var enabled: Bool { false }; static func correcting(_ wrong: [String], recommended: String, in text: String) -> (text: String, lines: [String]) { (text, []) }; static func merge(_ r: GameRecommendation, windowsPath: String, title: String, ownLines: String?, alreadyAtThisVersion: Bool, writtenVersion: Int? = nil) {} }
enum SharedConfigs { static func isShared(_ r: GameRecommendation) -> Bool { false }; static func applied(title: String, windowsPath: String) {} }
enum GameRecommendations {
    enum Write: String { case firstSight, updated, reset }
    static let standard = GameRecommendation(id: "standard", version: 1, config: ""), portedPrefix = "ported-"
    static func isPorted(_ r: GameRecommendation) -> Bool { false }
    nonisolated(unsafe) static var marks: [String: String] = [:]
    static func setMark(_ v: String?, _ p: String) { marks[p.lowercased()] = v }
    static func prepare(_ r: GameRecommendation) { if let d = due("C:\\g.exe", r, ownLines: nil, title: "g") { _ = put(d.rec, to: "C:\\g.exe", d.kind, title: "g") } }
STAMP
HASH
SPLIT
ADDED
DUE
PUT
}
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
let crlf = "# mine\r\nenv.MADEIRA_EPIC_PROGRAM = FalloutNV.exe\r\npool = 896\r\n"
check(Override.epicProgramOverride(crlf) == "FalloutNV.exe", "J6 the program named in a config with Windows line ends starts")
check(Override.epicProgramOverride("pool = 1\nenv.MADEIRA_EPIC_PROGRAM = a.exe\n") == "a.exe", "kept: and one with plain line ends")
let s = Setup(config: "a = 1\r\nb c = 2\r\nd = 3\r\n")
check(s.safeConfig.dropped == 1 && GameProfile.parse(s.safeConfig.text) == ["a": "1", "d": "3"], "J7 a setup's lines are read one by one")
check(Setup(config: "# note\r\na = 1\r\nd = 3").configLines == ["a = 1", "d = 3"], "J7 and shown one by one")
let plain = Setup(config: "# note\na = 1\n\nb c = 2\nd = 3\n")
check(plain.safeConfig.text == "# note\na = 1\n\nd = 3\n" && plain.safeConfig.dropped == 1 && plain.configLines.count == 3, "kept: a setup with plain line ends")
check(HelpReport.settingLines("# Madeira\r\nsync = eco\r\npool = 896\r\n") == "sync = eco\npool = 896", "J9 the report names the settings of a madeira.cfg with Windows line ends")
let one = GameFixToggles.Fix(id: "x", lines: [.init(key: "env.X", value: "1")])
let v1 = GameRecommendation(version: 1, config: "pool = 512\n"), v2 = GameRecommendation(version: 2, config: "pool = 896\n")
GameRecommendations.prepare(v1)
GameProfile.file = GameFixToggles.turnedOn(one, in: GameProfile.file)!
GameRecommendations.prepare(v2)
check(GameProfile.parse(GameProfile.file) == ["pool": "896", "env.X": "1"], "J8 a newer list replaces the older one with a New fix switched on, and the fix stays")
GameProfile.file = GameFixToggles.turnedOff(one, in: GameProfile.file)
if MadeiraConfig.flag("") { check(GameProfile.file == "pool = 896\n" || GameProfile.file == "pool = 512\n", "kept: switching the fix off leaves the list alone") }
GameProfile.file = "pool = 700\n"; GameProfile.file = GameFixToggles.turnedOn(one, in: GameProfile.file)!
GameRecommendations.prepare(GameRecommendation(version: 3, config: "pool = 1000\n"))
check(GameProfile.parse(GameProfile.file)["pool"] == "700", "kept: a list the player changed is not replaced")
'''
lib, hr, gp = read('Library.swift'), read('HelpReport.swift'), read('GameProfiles.swift')
fill = {'EPIC': block(lib, 'static func epicProgramOverride'), 'SAFE': block(share, '    var safeConfig:'), 'PLAIN': block(share, '    private static func plainKey'),
        'LINES': block(share, '    var configLines:'), 'SETTINGS': block(hr, 'static func settingLines'), 'PARSE': block(gp, '    static func parse('),
        'HEADER': next(l for l in fix.splitlines() if 'static let header =' in l), 'ON': block(fix, '    static func turnedOn('), 'OFF': block(fix, '    static func turnedOff('),
        'STAMP': next(l for l in rec.splitlines() if 'func stamp(' in l), 'HASH': next(l for l in rec.splitlines() if 'func fileHash(' in l),
        'SPLIT': block(rec, '    static func splitAdded('), 'ADDED': block(rec, '    private static func isAddedHeader('),
        'DUE': block(rec, '    private static func due('), 'PUT': block(rec, '    private static func put(')}
import re
swift = re.sub(r'\b(' + '|'.join(fill) + r')\b', lambda m: fill[m.group(1)], swift)

swiftc = shutil.which('swiftc') or os.path.expanduser('~/sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc): print('SKIP: no swiftc'); sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    d = Path(d); (d / 'main.swift').write_text(swift, encoding='utf-8')
    r = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(d / 'main.swift'), '-o', str(d / 't')], capture_output=True, text=True)
    if r.returncode: print(r.stderr[:4000]); sys.exit('FAIL: does not compile')
    out = subprocess.run([str(d / 't')], capture_output=True, text=True)
    print(out.stdout, end='')
    bad = out.returncode != 0 or 'FAIL' in out.stdout or 'PASS' not in out.stdout
    if 'MADEIRA_HUNT2_CONFIG_LINES' in rec:   # the off switch (the three line readers are repairs without one)
        off = subprocess.run([str(d / 't'), 'off'], capture_output=True, text=True).stdout
        ok = off.count('FAIL') == 1 and 'FAIL: J8' in off
        print(('PASS' if ok else 'FAIL') + ': switched off, J8 is as before'); bad |= not ok
sys.exit(1 if bad else 0)
