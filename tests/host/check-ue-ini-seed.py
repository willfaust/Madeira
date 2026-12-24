#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""UnrealIniSeed (DockInstallers.swift): an Unreal game's Engine.ini lines, written before each start.

Compiles the production enum with the production ini reader in a synthetic prefix. Without a Swift
compiler only the static rules run; --require-swift turns that into a failure.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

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
content = (app / 'ContentView.swift').read_text(encoding='utf-8')
seed = installers[installers.index('enum UnrealIniSeed {'):]
seed = seed[:seed.index('\n}\n') + 3]
require('game: "steam:\\(game.id)")' in content, 'the Dock start names the game by its Steam id')
require('game: entry.windowsPath.split(separator: "\\\\").last' in content, 'a library start names the game by its exe')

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
enum MadeiraConfig { static var auto = true; static func flag(_ name: String) -> Bool { auto } }
final class LogStore { static let shared = LogStore(); enum Level { case info, error }; var lines: [String] = []
    func log(_ s: String, level: Level = .info) { lines.append(s) } }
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
        let prefix = URL(fileURLWithPath: CommandLine.arguments[1])
        let local = prefix.appendingPathComponent("drive_c/users/mobile/AppData/Local")
        try! fm.createDirectory(at: local, withIntermediateDirectories: true)
        try! fm.createDirectory(at: prefix.appendingPathComponent("drive_c/users/Public/AppData"), withIntermediateDirectories: true)
        let config = local.appendingPathComponent("Grip/Saved/Config/WindowsNoEditor")
        let engine = config.appendingPathComponent("Engine.ini")
        func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        func go(_ gameConfig: String, _ game: String) { UnrealIniSeed.write(prefix: prefix, gameConfig: gameConfig, label: "t", game: game) }

        go("", "steam:1"); go("", "")
        check(!fm.fileExists(atPath: local.appendingPathComponent("Grip").path) && LogStore.shared.lines.isEmpty, "another game: nothing written, nothing logged")
        go("env.MADEIRA_UE_INI_SEED = 0", "steam:396900")
        check(text(engine) == nil, "MADEIRA_UE_INI_SEED = 0 turns GRIP's seed off")
        MadeiraConfig.auto = false; go("", "steam:396900"); MadeiraConfig.auto = true
        check(text(engine) == nil, "MADEIRA_GAME_FIXES_AUTO = 0 turns GRIP's seed off")
        running = 1; go("", "steam:396900"); running = 0
        check(text(engine) == nil, "nothing is written while a session runs")

        LogStore.shared.lines = []
        go("", "steam:396900")
        check(text(engine)?.contains("[SystemSettings]\nr.MaterialQualityLevel=1") == true, "GRIP from Steam: the line is in WindowsNoEditor/Engine.ini")
        check(LogStore.shared.lines.contains { $0.contains("GameUserSettings.ini missing, sg.EffectsQuality=-") }, "first start is logged as such")
        check(!fm.fileExists(atPath: prefix.appendingPathComponent("drive_c/users/Public/AppData/Local").path), "Public is left alone")

        try! "[Core.System]\r\nPaths=../../../Engine/Content\r\n\r\n[SystemSettings]\r\nr.MaterialQualityLevel=0\r\nr.Bloom=0\r\n".write(to: engine, atomically: true, encoding: .utf8)
        try! "[ScalabilityGroups]\r\nsg.EffectsQuality=0\r\n".write(to: config.appendingPathComponent("GameUserSettings.ini"), atomically: true, encoding: .utf8)
        go("", "Grip-Win64-Shipping.exe")
        check(text(engine) == "[Core.System]\r\nPaths=../../../Engine/Content\r\n\r\n[SystemSettings]\r\nr.MaterialQualityLevel=1\r\nr.Bloom=0\r\n", "the player's other lines and line ends stay")
        check(LogStore.shared.lines.contains { $0.contains("sg.EffectsQuality=0") }, "the saved quality is logged")

        go("env.MADEIRA_UE_INI_SEED = Grip/WindowsNoEditor: r.MaterialQualityLevel=2", "steam:396900")
        check(text(engine)?.contains("r.MaterialQualityLevel=2") == true, "the game's own line wins over the built-in one")
        go("env.MADEIRA_UE_INI_SEED = Subnautica2: a.b=1,c.d=2", "steam:1962700")
        check(text(local.appendingPathComponent("Subnautica2/Saved/Config/Windows/Engine.ini"))?.contains("a.b=1\nc.d=2") == true, "a plain project name still means the Windows folder")
        for bad in ["../x: a=1", "Grip/..: a=1", "Grip/WindowsNoEditor/x: a=1", "/Windows: a=1", ": a=1", "Grip"] {
            check(UnrealIniSeed.parse(bad) == nil, "refused: \(bad)")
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
else:
    with tempfile.TemporaryDirectory(prefix='madeira-ue-ini-') as tmp:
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
            (tmp / 'prefix').mkdir()
            require(subprocess.run([str(tmp / 'check'), str(tmp / 'prefix')]).returncode == 0, 'compiled checks pass')

print(f'{failures} FAILED' if failures else 'all checks passed')
sys.exit(1 if failures else 0)
