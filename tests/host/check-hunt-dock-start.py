#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hunt-dock-start: one-time installs whose session never came up are offered again at the next start.

Compiles the production DockInstallers.swift with stand-ins. Off switch: env.MADEIRA_HUNT_DOCK_START = 0.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not SWIFTC:
    print('SKIP: no Swift compiler'); sys.exit(0)


def read(name):
    return (app / name).read_text(encoding='utf-8')


def cut(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


dock = read('MadeiraDock.swift')
game_src = cut(dock, "/// A game Steam's client has installed", '/// Madeira Dock: a small headless host')

STUBS = r'''
import Foundation
enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { getenv(name).map { String(cString: $0) != "0" } ?? fallback } }
enum GameProfile { static func parse(_ text: String) -> [String: String] { [:] } }
nonisolated(unsafe) var wineRuns: Int32 = 0
func wine_process_is_running() -> Int32 { wineRuns }
func wineserver_is_running() -> Int32 { 0 }
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    static func gameValue(_ key: String) -> String? { nil }
    static var gameURL: URL? { nil }
    static func flag(_ name: String, fallback: Bool = true) -> Bool { SteamSignIn.flag(name, default: fallback) }
    static func parse(_ text: String) -> [String: String] { [:] }
    static func readText(_ url: URL) -> String? { nil }
}
struct LogEntry { enum Level { case info, success, error, debug } }
@MainActor final class LogStore { static let shared = LogStore(); func log(_ m: String, level: LogEntry.Level = .info) { if getenv("VERBOSE") != nil { print("   ", m) } } }
@MainActor final class LibraryModel { static let shared = LibraryModel(); var restartNotice: String?; var installsRestartReady = false; var error: String? }
enum DockOffline { @MainActor static func observe(_ f: [String: String]) {} }
enum StikJITHelper { nonisolated(unsafe) static var exeWindowAutoMB = 0 }
@MainActor final class SteamOwnedLibrary { static let shared = SteamOwnedLibrary(); var ended = 0; func dockEnded() { ended += 1 } }
enum MadeiraDock {
    static let executable = "C:\\windows\\system32\\dockhost.exe"
    nonisolated(unsafe) static var drive = URL(fileURLWithPath: "/")
    static func steamLibraries(drive: URL) -> [String] { [] }
    struct Report { var fields: [String: String] = [:]; var result: Int?; var failure: String? }
    @MainActor static var transfer: String?                       // the sign-in handed over for one start
    @MainActor static func pollReport() -> Report { Report() }
    @MainActor static func cleanup() { transfer = nil }
}
enum ExternalDrives {
    static var steamLibraries: [String] { [] }
    static func externalRoot(for relative: String, cached: Bool = false) throws -> (root: URL, identity: String?)? { nil }
}
@MainActor final class MadeiraDockModel {
    static let shared = MadeiraDockModel()
    var status: String?
}
'''
CHECKS = r'''
@main struct Checks {
    @MainActor static var failures = 0
    @MainActor static func check(_ ok: Bool, _ name: String) { print((ok ? "PASS: " : "FAIL: ") + name); if !ok { failures += 1 } }
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let prefix = fm.temporaryDirectory.appendingPathComponent("hunt-dock-start-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: prefix) }
        let drive = prefix.appendingPathComponent("drive_c"), folder = drive.appendingPathComponent("Program Files (x86)/Steam/steamapps/common/Game")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        MadeiraDock.drive = drive

        // F9: the start that should run the installs never got to them.
        try "WINE REGISTRY Version 2\n\n".write(to: prefix.appendingPathComponent("system.reg"), atomically: true, encoding: .utf8)
        try "\"InstallScript\" { \"Run Process\" { \"Runtime\" { \"process 1\" \"%INSTALLDIR%\\\\setup.exe\" } } }"
            .write(to: folder.appendingPathComponent("installscript.vdf"), atomically: true, encoding: .utf8)
        try "x".write(to: folder.appendingPathComponent("setup.exe"), atomically: true, encoding: .utf8)
        let game = GAME
        func start() { DockInstallers.prepare(game, drive: drive, prefix: prefix, has32Bit: true, hasMsiexec: true, fusionSource: nil) }
        start()
        check(DockInstallers.script != nil, "setting: the first start runs the one-time install")
        start()
        check(DockInstallers.script != nil, "f9-installs-after-failed-start: the next start runs it, since the first never did")
        try "begin 1\r\nstart 1 runtime\r\nexit 1 5\r\nend\r\n".write(to: drive.appendingPathComponent(DockInstallers.resultName), atomically: true, encoding: .utf8)
        start()
        check(DockInstallers.script == nil, "a run that did take place still turns the choice to Skip")

        print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}
'''
GAME = 'DockGame(id: 7000, name: "Game", installDir: "Game", library: "Program Files (x86)/Steam/steamapps", installed: true, customExecutables: false)'
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'checks.swift').write_text(STUBS + game_src + CHECKS.replace('GAME', GAME), encoding='utf-8')
    ini = read('GameIniFiles.swift')
    (tmp / 'ini.swift').write_text(ini[:ini.index('// MARK: Views')].replace('import SwiftUI\n', '').replace('import UniformTypeIdentifiers\n', ''), encoding='utf-8')
    built = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-suppress-warnings', '-o', str(tmp / 'check'), str(tmp / 'checks.swift'),
                            str(tmp / 'ini.swift'), str(app / 'DockInstallers.swift'), str(app / 'DockReset.swift'), str(app / 'DockGameSession.swift'), str(app / 'RegistryText.swift')],
                           capture_output=True, text=True)
    if built.returncode:
        print(built.stdout + built.stderr); print('FAIL: the production code compiles with the stand-ins'); sys.exit(1)
    sys.exit(subprocess.run([str(tmp / 'check')], timeout=60).returncode)
