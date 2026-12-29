#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-lists-drives: four cases (env.MADEIRA_HUNT_LISTS_DRIVES; the App ID is a plain repair).

Runs the real recommendation lookup with the real RemoteRecs.swift, the real TestDefaults rows and matcher, and the
real Find games scan and naming (ExternalDrives.swift) on real folders.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
drives, apply, defaults, remote = map(read, ('ExternalDrives.swift', 'GameRecommendationsApply.swift', 'TestDefaults.swift', 'RemoteRecs.swift'))
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


def cut(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a + len(start))]


look = cut(apply, '    static func recommendation(windowsPath: String, steamAppID: Int?)', '\n    }\n') + '\n    }\n'
look = look.replace('RemoteRecs.replacement(base: base, steamAppID: steamAppID)', 'remote(base, steamAppID)').replace(
    'RemoteRecs.replacement(base: standard, steamAppID: steamAppID)', 'remote(standard, steamAppID)')
assert 'RemoteRecs.replacement' not in look
scan = cut(drives, 'enum ExternalGameScan {', '\n}\n') + '\n}\n' + cut(drives, 'private extension URL {\n    var isSymlink', '\n}\n') + '\n}\n'
folder = cut(drives, 'static func gameFolder(', '\n    }\n') + '\n    }\n'
name = cut(drives, '                let parent = url.deletingLastPathComponent()\n', '                library.save(entry)')
matches = cut(defaults, '    static func matches(_ games: String, exe: String, steamAppID: Int?)', '\n    }\n') + '\n    }\n'
rows = ''.join(line + '\n' for line in defaults.splitlines() if line.startswith(('        ("MADEIRA_DXMT_BC_ASTC"', '        ("MADEIRA_DXMT_RING_TRIM"')))

MAIN = r'''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { !(n == "MADEIRA_HUNT_LISTS_DRIVES" && CommandLine.arguments.contains("off")) } }
final class LogStore { static let shared = LogStore(); enum Level { case info, error }; func log(_ m: String, level: Level = .info) {} }
enum GetHelp { static let enabled = true; static var key: String? { nil } }
enum GetHelpCore { static let server = URL(string: "https://example.invalid")! }
enum AutoTuneCore {   // (worked-settings-3) RemoteRecs.swift reads the worked table's type; only its shape is needed here
    struct WorkedFile { var made = ""; var entries: [Int] = [] }
    static func workedFile(from d: Data) -> WorkedFile? { nil }
}
enum AutoTune { static let enabled = false; static let workedOn = false }
enum SharedConfigs {
    struct Line: Codable, Equatable { let key: String; let value: String }
    static func usable(_ lines: [Line]) -> [Line] { lines }
    static func addBuildHeaders(_ request: inout URLRequest) {}
    static let publicKey = ""
    static func verify(_ d: Data, signature: String) -> Bool { false }
    static func safe(_ l: Line) -> Bool { true }
}
struct GameRecommendation: Equatable { let id: String; let title: String; let version: Int; let config: String
    var avx: Bool? = nil; var nvidia: Bool? = nil; var olderNvidia: Bool? = nil; var wineVCRT: Bool? = nil; var fastSync: Bool? = nil
    var semaphoreFastPath: Bool? = nil; var fpsMode: Int? = nil; var smallRAMConfig: String? = nil; var smallRAMWasForAllIn: ClosedRange<Int>? = nil
    var resolution: String? = nil; var display: String? = nil; var launchMode: String? = nil; var startServices: Bool? = nil; var steamDirectProgram: String? = nil
    var phoneConfig: String? = nil; var phoneProgramArguments: String? = nil }   // (phone-list-lines)
let remoteFile = Data(#"{"format":1,"kind":"recs","made":"2026-12-20T00:00:00Z","recs":[{"id":"remote-x","title":"X","version":1,"app_ids":[123],"lines":[{"key":"pool","value":"256"}],"reason":"r"}]}"#.utf8)
func remote(_ base: GameRecommendation?, _ id: Int?) -> GameRecommendation? {
    RemoteRecs.replacement(base: base, steamAppID: id, in: RemoteRecs.parse(remoteFile)?.recs, standardID: "standard")
}
enum GameRecommendations {
    static let standard = GameRecommendation(id: "standard", title: "s", version: 1, config: "a = 1")
    static func driveFileExists(_ p: String) -> Bool { false }
    static func match(windowsPath: String, steamAppID: Int?, fileExists: (String) -> Bool) -> GameRecommendation? {
        windowsPath.contains("Known") ? GameRecommendation(id: "known", title: "k", version: 1, config: "k = 1") : nil }
    static func enginePreset(windowsPath: String, fileExists: (String) -> Bool) -> GameRecommendation? {
        windowsPath.contains("Unity") ? GameRecommendation(id: "engine-unity", title: "u", version: 1, config: "u = 1") : nil }
    static func isPorted(_ r: GameRecommendation?) -> Bool { false }
LOOK
}
let R = GameRecommendations.self
check(R.recommendation(windowsPath: "C:\\Unity\\a.exe", steamAppID: 123)?.config == "a = 1\npool = 256", "engine-list: a game with only its engine's preset takes the server's list for it")
check(R.recommendation(windowsPath: "C:\\Unity\\a.exe", steamAppID: 9)?.id == "engine-unity", "engine-list: another game keeps the preset")
check(R.recommendation(windowsPath: "C:\\Known\\a.exe", steamAppID: 123)?.id == "known", "engine-list: a list of the game's own still wins")

enum TestDefaults {
    static let rows: [(name: String, value: String, games: String)] = [
ROWS    ]
MATCHES
}
let silksong = TestDefaults.rows.filter { TestDefaults.matches($0.games, exe: "C:\\Games\\Hollow Knight Silksong.exe", steamAppID: 1030300) }.map(\.name)
check(TestDefaults.rows.count == 2 && silksong == ["MADEIRA_DXMT_BC_ASTC"], "app-id: Silksong has only its own switch of the two (bc-astc-list-2) (\(silksong))")
check(TestDefaults.rows.allSatisfy { TestDefaults.matches($0.games, exe: "", steamAppID: 1017180) }, "app-id: and are for The Long Drive by its App ID")

enum GameMover {
FOLDER
}
SCAN
struct Entry { var title: String }
func named(_ url: URL, _ root: URL) -> String {
    var entry = Entry(title: url.deletingPathExtension().lastPathComponent)
NAME
    return entry.title
}
let base = FileManager.default.temporaryDirectory.appendingPathComponent("hunt-drives-\(getpid())").resolvingSymlinksInPath()
for f in ["Hover/Engine/x.txt", "Hover/HoverGame/Binaries/Win64/Hover-Win64-Shipping.exe", "Old Racer/bin/x64/racer.exe", "Plain/plain.exe", "top.exe", "bin/tool.exe",
          "Crash/Crash Bandicoot - N Sane Trilogy.exe", "Uni/Uni.exe", "Uni/UnityCrashHandler64.exe", "Uni/CrashReportClient.exe", "Uni/crash_pad.exe"] {
    let url = base.appendingPathComponent(f)
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
}
let found = ExternalGameScan.scan(base)
let names = Dictionary(found.map { ($0.lastPathComponent, named($0, base)) }, uniquingKeysWith: { a, _ in a })
check(names["Hover-Win64-Shipping.exe"] == "Hover" && names["racer.exe"] == "Old Racer", "find-games-name: named after the game's folder, not Win64 or x64 (\(names["Hover-Win64-Shipping.exe"] ?? "-"), \(names["racer.exe"] ?? "-"))")
check(names["plain.exe"] == "Plain" && names["top.exe"] == "top", "find-games-name: a plain folder and a program at the top are as before")
check(names["Crash Bandicoot - N Sane Trilogy.exe"] != nil, "find-games-crash: a game whose name starts with Crash is found")
check(names["Uni.exe"] != nil && names["UnityCrashHandler64.exe"] == nil && names["CrashReportClient.exe"] == nil && names["crash_pad.exe"] == nil, "find-games-crash: crash tools are not games")
try? FileManager.default.removeItem(at: base)
'''
for key, text in (('LOOK', look), ('ROWS', rows), ('MATCHES', matches), ('FOLDER', '    ' + folder), ('SCAN', scan), ('NAME', name)):
    MAIN = MAIN.replace('\n' + key, '\n' + text, 1)
compiler = shutil.which('swiftc')
if not compiler:
    print('FAIL: no swiftc on PATH'); sys.exit(1)
with tempfile.TemporaryDirectory(prefix='hunt-lists-') as directory:
    d = Path(directory)
    (d / 'main.swift').write_text(MAIN, encoding='utf-8')
    built = subprocess.run([compiler, '-swift-version', '5', str(app / 'RemoteRecs.swift'), str(d / 'main.swift'), '-o', str(d / 'run')], capture_output=True, text=True)
    check(built.returncode == 0, 'the real code compiles' + ('' if built.returncode == 0 else '\n' + built.stderr[-3000:]))
    if built.returncode == 0:
        run = subprocess.run([str(d / 'run')], capture_output=True, text=True, timeout=60)
        for line in run.stdout.splitlines():
            check(line.startswith('PASS: '), line[6:])
        check(run.returncode == 0, 'it ran to the end ' + run.stderr[-500:])
        off = subprocess.run([str(d / 'run'), 'off'], capture_output=True, text=True, timeout=60).stdout
        names = {line[6:].split(':')[0] for line in off.splitlines() if line.startswith('FAIL: ')} - {'app-id'}
        check(names == {'engine-list', 'find-games-name', 'find-games-crash'}, f'switch at 0: the old behaviour {sorted(names)}')
print('FAILED' if failures else 'ALL PASS', failures)
sys.exit(1 if failures else 0)
