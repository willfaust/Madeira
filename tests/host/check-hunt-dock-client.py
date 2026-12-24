#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hunt-dock-client: changing Steam's client and resetting one-time installs.

Compiles the production DockReset.swift, SteamRuntimeInstaller.prepare and
SteamRuntimeFiles.bringBackStats (SteamRuntime.swift) with stand-ins; the download itself is a
stand-in. One case per bug. Off switch: env.MADEIRA_HUNT_DOCK_CLIENT = 0.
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


runtime, installers = read('SteamRuntime.swift'), read('DockInstallers.swift')
prepare_src = cut(runtime, '    func prepare(prefix: URL', '    private func prepareFiles(')
stats_src = cut(runtime, '    /// (hunt-dock-client) A change of client', '    /// The SHA-256 of a file read') if 'func bringBackStats' in runtime else ''
switch_src = cut(installers, 'enum HuntDockClient {', '\n}\n') + '\n}\n' if 'enum HuntDockClient {' in installers else ''

MAIN = r'''
import Foundation
enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { getenv(name).map { String(cString: $0) != "0" } ?? fallback } }
enum SteamLog { static func event(_ s: String) {} }
enum SteamRuntimeFiles {
    enum Failure: Error { case activeSession }
    static let relativeRoot = "Program Files (x86)/Steam"
''' + stats_src + r'''}
actor SteamRuntimeInstaller {
    var reseeding = false
''' + prepare_src + r'''
    func prepareFiles(prefix: URL, progress: @Sendable (String) async -> Void) async throws {
        try "new".write(to: prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/steam.exe"), atomically: true, encoding: .utf8)
    }
}
''' + switch_src + r'''
@main struct Checks {
    static func main() async throws {
        var failures = 0
        func check(_ ok: Bool, _ name: String) { print((ok ? "PASS: " : "FAIL: ") + name); if !ok { failures += 1 } }
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent("hunt-dock-client-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let prefix = base.appendingPathComponent("wine"), steam = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam")
        func write(_ path: String, _ text: String) throws {
            let url = steam.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        func text(_ path: String) -> String? { try? String(contentsOf: steam.appendingPathComponent(path), encoding: .utf8) }
        // F10: the client was set aside, Madeira was closed during the download, then the client is downloaded again.
        try write(".madeira-client-bak-100/appcache/stats/UserGameStats_1.bin", "older")
        try write(".madeira-client-bak-200/appcache/stats/UserGameStats_1.bin", "earned")
        try write(".madeira-client-bak-200/steam.exe", "old")
        try write("steamapps/x.acf", "x")
        let installer = SteamRuntimeInstaller()
        try await installer.prepare(prefix: prefix) { _ in }
        check(text("appcache/stats/UserGameStats_1.bin") == "earned", "f10-interrupted-switch: the saved achievements are back (\(text("appcache/stats/UserGameStats_1.bin") ?? "missing"))")
        try write("appcache/stats/UserGameStats_1.bin", "newer")
        try await installer.prepare(prefix: prefix) { _ in }
        check(text("appcache/stats/UserGameStats_1.bin") == "newer", "statistics already in the Steam folder are never replaced")

        // F11: a prefix as Wine writes it, with CurrentControlSet a link and the services under ControlSet001.
        let reg = """
        WINE REGISTRY Version 2

        [System\\\\ControlSet001\\\\Services\\\\Rockstar Service] 1
        "ImagePath"="C:\\\\Program Files\\\\Rockstar Games\\\\Launcher\\\\RockstarService.exe"
        "Start"=dword:00000003

        [System\\\\ControlSet001\\\\Services\\\\Rockstar Service\\\\Security] 1
        "x"=dword:00000001

        [System\\\\ControlSet001\\\\Services\\\\Spooler] 1
        "ImagePath"="C:\\\\windows\\\\system32\\\\spoolsv.exe"

        [System\\\\CurrentControlSet] 1
        #link

        """
        if SteamSignIn.flag("MADEIRA_HUNT_DOCK_CLIENT", default: true) == false { LINKOFF }
        try reg.write(to: prefix.appendingPathComponent("system.reg"), atomically: true, encoding: .utf8)
        _ = DockReset.clean(drive: prefix.appendingPathComponent("drive_c"), prefix: prefix, documents: base, appID: 1, signOut: false, baseline: nil)
        let after = try String(contentsOf: prefix.appendingPathComponent("system.reg"), encoding: .utf8)
        check(!after.contains("Rockstar Service"), "f11-reset-service: Reset takes the Rockstar Service out of the registry")
        check(after.contains("Spooler") && after.contains("CurrentControlSet"), "Wine's own services and the link stay")
        print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}
'''.replace('LINKOFF', 'DockReset.linkedServicesToo = false' if 'linkedServicesToo' in read('DockReset.swift') else '')
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'checks.swift').write_text(MAIN, encoding='utf-8')
    built = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-suppress-warnings', '-o', str(tmp / 'check'),
                            str(tmp / 'checks.swift'), str(app / 'DockReset.swift')], capture_output=True, text=True)
    if built.returncode:
        print(built.stdout + built.stderr); print('FAIL: the production code compiles with the stand-ins'); sys.exit(1)
    sys.exit(subprocess.run([str(tmp / 'check')], timeout=60).returncode)
