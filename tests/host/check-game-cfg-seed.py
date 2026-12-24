#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""GameCfgSeed (DockInstallers.swift): values in a game's own .cfg file, set before each start.

Compiles the production enum with the production ini reader in a synthetic folder. Without a Swift
compiler only the static rules run; --require-swift turns that into a failure.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


installers = (app / 'DockInstallers.swift').read_text(encoding='utf-8')
seed = installers[installers.index('enum GameCfgSeed {'):]
seed = seed[:seed.index('\n}\n') + 3]
require('GameCfgSeed.write(folder: MadeiraDock.drive' in (app / 'ContentView.swift').read_text(encoding='utf-8'), 'the Dock start calls it')
lists = (app / 'GameRecommendations.swift').read_text(encoding='utf-8')
space = lists[lists.index('id: "spaceengine", title'):]
line = re.search(r'env\.MADEIRA_GAME_CFG_SEED = (.+)', space[:space.index('""")')])
require(line is not None, "SpaceEngine's list has the line")

stubs = r"""
import Foundation
enum GameProfile { static func parse(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for line in text.split(separator: "\n") {
        guard let eq = line.firstIndex(of: "=") else { continue }
        out[line[..<eq].trimmingCharacters(in: .whitespaces)] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
    }
    return out
} }
// Shaped as in the app (LogStore.swift): the level type is LogStore.LogEntry.Level.
final class LogStore { static let shared = LogStore(); struct LogEntry { enum Level { case info, error } }; var lines: [String] = []
    func log(_ s: String, level: LogEntry.Level = .info) { lines.append(s) } }
var running: Int32 = 0
func wine_process_is_running() -> Int32 { running }
func wineserver_is_running() -> Int32 { 0 }
"""
checks = r"""
@main struct Checks {
    static var failed = false
    static func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failed = true } }
    @MainActor static func main() {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]), line = CommandLine.arguments[2]
        let config = folder.appendingPathComponent("config")
        let user = config.appendingPathComponent("main-user.cfg"), def = config.appendingPathComponent("main-def.cfg")
        func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        func go(_ value: String?) { GameCfgSeed.write(folder: folder, gameConfig: value.map { "swap-mb = 8192\nenv.MADEIRA_GAME_CFG_SEED = " + $0 } ?? "swap-mb = 8192", label: "t") }
        var last: String { LogStore.shared.lines.last ?? "" }
        go(nil)
        check(LogStore.shared.lines.isEmpty, "no line: nothing happens")
        go(line)
        check(last.contains("exists") && !fm.fileExists(atPath: config.path), "no file: logged, nothing made")

        try! fm.createDirectory(at: config, withIntermediateDirectories: true)
        let original = "// SpaceEngine main config\r\nVideoMemoryStrategy    1    // strategy of video memory usage: 0 - VideoMemorySize\r\n"
            + "\tVideoMemorySize\t10000\t// maximum size of video memory (Mb)\r\nVideoMemoryReserved 2000\r\nRAMSizeMax 16000 // Mb\r\n\r\nWindow\r\n{\r\n\tWidth 1280\r\n}\r\n"
        let changed = original.replacingOccurrences(of: "Strategy    1 ", with: "Strategy    0 ").replacingOccurrences(of: "10000", with: "1024").replacingOccurrences(of: "16000", with: "2048")
        try! original.write(to: def, atomically: true, encoding: .utf8)
        running = 1; go(line); running = 0
        check(text(def) == original, "nothing is written while a session runs")
        go(line)
        check(text(def) == changed, "main-def.cfg: only the three values change")
        check(last.contains("was: VideoMemoryStrategy=1 VideoMemorySize=10000 RAMSizeMax=16000"), "the old values are logged")
        go(line)
        check(text(def) == changed && last.contains("already set"), "a second start changes nothing")
        go("0")
        check(text(def) == original && !fm.fileExists(atPath: def.path + ".madeira-seed"), "0 puts the game's own values back")

        try! original.write(to: user, atomically: true, encoding: .utf8)
        go(line)
        check(text(user) == changed && text(def) == original, "main-user.cfg is used when it exists")
        go("config/main-user.cfg: VideoMemorySize=512,NoSuchKey=3")
        check(text(user)?.contains("\t512\t") == true && text(user)?.contains("NoSuchKey") == false && last.contains("not in the file: NoSuchKey"), "a name the file lacks is logged, not added")
        go("0")
        check(text(user) == original, "0 after two different lines still brings back the first values")

        // spaceengine-user-cfg: ~/ is the Windows user folder.
        let home = folder.deletingLastPathComponent().appendingPathComponent("home")
        let docs = home.appendingPathComponent("Documents/Cosmographic/SpaceEngine/config")
        try! fm.createDirectory(at: docs, withIntermediateDirectories: true)
        func goUser(_ value: String) { GameCfgSeed.write(folder: folder, user: home, gameConfig: "env.MADEIRA_GAME_CFG_SEED = " + value, label: "t") }
        goUser(line)
        check(text(user) == changed, "no file in Documents yet: the one in the game's folder is used")
        goUser("0")
        let mine = docs.appendingPathComponent("main-user.cfg")
        try! original.write(to: mine, atomically: true, encoding: .utf8)
        goUser(line)
        check(text(mine) == changed && text(user) == original, "the file in Documents comes first")
        check(try! fm.contentsOfDirectory(atPath: docs.path) == ["main-user.cfg"], "nothing else is written in Documents")
        go("0")
        check(text(mine) == changed, "no user folder: its file is left alone")
        goUser("0")
        check(text(mine) == original && !(try! fm.contentsOfDirectory(atPath: folder.path)).contains { $0.hasSuffix(".madeira-seed") }, "0 puts the file in Documents back")
        check(GameCfgSeed.parse("~/../x.cfg: a=1") == nil && GameCfgSeed.parse("~: a=1") == nil, "no way out of the user folder")

        for bad in ["../x.cfg: a=1", "/x.cfg: a=1", "a/../x.cfg: a=1", "x.exe: a=1", "x.cfg", "x.cfg: a", "x.cfg: a=1 2", "x.cfg: a={", "x\\\\y.cfg: a=1", ": a=1", "0"] {
            check(GameCfgSeed.parse(bad) == nil, "refused: \(bad)")
        }
        exit(failed ? 1 : 0)
    }
}
"""
if not Path(SWIFTC).exists() and not shutil.which(SWIFTC):
    if '--require-swift' in sys.argv:
        require(False, 'Swift compiler available (--require-swift)')
    else:
        print('SKIP: Swift compiler unavailable; the compiled checks did not run')
elif line:
    with tempfile.TemporaryDirectory(prefix='madeira-game-cfg-') as tmp:
        tmp = Path(tmp)
        ini = (app / 'GameIniFiles.swift').read_text(encoding='utf-8')
        ini = ini[:ini.index('// MARK: Views')].replace('import SwiftUI\n', '').replace('import UniformTypeIdentifiers\n', '')
        (tmp / 'ini.swift').write_text(ini, encoding='utf-8')
        (tmp / 'seed.swift').write_text('import Foundation\n' + seed, encoding='utf-8')
        (tmp / 'stubs.swift').write_text(stubs, encoding='utf-8')
        (tmp / 'checks.swift').write_text('import Foundation\n' + checks, encoding='utf-8')
        build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(tmp / 'check')] +
                               [str(tmp / f) for f in ('stubs.swift', 'ini.swift', 'seed.swift', 'checks.swift')])
        require(build.returncode == 0, 'the production code compiles on the host')
        if build.returncode == 0:
            (tmp / 'game').mkdir()
            require(subprocess.run([str(tmp / 'check'), str(tmp / 'game'), line.group(1).strip()]).returncode == 0, 'compiled checks pass')

print(f'{failures} FAILED' if failures else 'all checks passed')
sys.exit(1 if failures else 0)
