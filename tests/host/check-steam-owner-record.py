#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""steam-owner-record: uninstalling a Steam game keeps the record of the app whose depots it shares while another game
needs that record. SteamInstall.swift and AppManifestWriter.swift run as they are on temporary files. No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc')
libraries = 'libraries: [URL] = []' in (app / 'SteamInstall.swift').read_text(encoding='utf-8')
MAIN = r'''
import Foundation
var failures = 0, off = false
enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { name == "MADEIRA_STEAM_OWNER_RECORD" && off ? false : fallback } }
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
let fm = FileManager.default
var apps = URL(fileURLWithPath: "/"), drive = URL(fileURLWithPath: "/")
func fresh() {
    let base = fm.temporaryDirectory.appendingPathComponent("madeira-owner-" + UUID().uuidString)
    apps = base.appendingPathComponent("in/steamapps"); drive = base.appendingPathComponent("ssd/steamapps")
    for library in [apps, drive] { try! fm.createDirectory(at: library, withIntermediateDirectories: true) }
}
typealias Depot = AppManifestWriter.InstalledDepot
/// What a finished download writes: the game's folder and record, then its depots under their owner.
func game(_ id: UInt32, _ dir: String, own: [Int], shares: [Int] = [], of owner: UInt32 = 0, ownerDir: String = "", in library: URL? = nil) {
    let library = library ?? apps, folder = library.appendingPathComponent("common/" + dir)
    try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try! Data("x".utf8).write(to: folder.appendingPathComponent("\(id).exe"))
    try! AppManifestWriter.writeManifest(appID: id, name: dir, installDir: dir, buildID: 1, steamID: 1, sizeOnDisk: 1, steamAppsPath: library.path,
        installedDepots: own.map { Depot(depotID: $0, manifestGID: 5, size: 5) }, sharedDepots: shares.map { ($0, Int(owner)) },
        customExecutables: [], language: "english", betaKey: "public")
    if !shares.isEmpty {
        try! AppManifestWriter.mergeOwnerManifest(ownerAppID: owner, ownerName: "Owner", ownerBuildID: 1, installDir: ownerDir, steamID: 1,
            steamAppsPath: library.path, depots: shares.map { Depot(depotID: $0, manifestGID: 5, size: 5) })
    }
}
func there(_ path: String) -> Bool { fm.fileExists(atPath: apps.appendingPathComponent(path).path) }
func uninstall(_ id: Int, _ dir: String) { try! SteamInstallFiles.delete(appID: id, folderName: dir, steamApps: apps LIBRARIES) }
func held(_ id: Int) -> Set<Int> { SteamInstallFiles.depots(appID: id, steamApps: apps) }

fresh()
game(10, "A", own: [11], shares: [228988, 228990], of: 228980, ownerDir: "Steamworks Shared")
game(20, "B", own: [21], shares: [228990], of: 228980, ownerDir: "Steamworks Shared")
check(held(228980) == [228988, 228990], "two games share Steamworks Common Redistributables")
uninstall(10, "A")
check(held(228980).contains(228990), "the other game's shared depot is still recorded, so Steam starts it")
check(!there("common/A") && !there("appmanifest_10.acf") && there("common/B/20.exe"), "the uninstalled game is gone, the other one is whole")
check(!held(228980).contains(228988), "what only the uninstalled game shared is not recorded any more")
uninstall(20, "B")
check(!there("appmanifest_228980.acf"), "the last game takes the shared record along")

fresh()
game(70, "Half-Life", own: [71, 72])
game(50, "Half-Life", own: [51], shares: [71], of: 70, ownerDir: "Half-Life")
uninstall(50, "Half-Life")
check(held(70) == [71, 72] && there("common/Half-Life/70.exe"), "uninstalling an expansion keeps the installed base game")
uninstall(70, "Half-Life")
check(!there("common/Half-Life"), "and the base game takes the folder along")

fresh()
game(50, "Half-Life", own: [51], shares: [71], of: 70, ownerDir: "Half-Life")
uninstall(50, "Half-Life")
check(!there("appmanifest_70.acf") && !there("common/Half-Life"), "an expansion installed alone goes with its owner's record and folder")

fresh()
game(70, "Base", own: [71, 72])
game(50, "Extra", own: [51], shares: [71], of: 70, ownerDir: "Base")
game(60, "More", own: [61], shares: [72], of: 70, ownerDir: "Base")
uninstall(50, "Extra")
check(held(70) == [71, 72], "a base game in its own folder keeps its whole record")
#if LIBS
fresh()
game(10, "A", own: [11], shares: [228990], of: 228980, ownerDir: "Steamworks Shared")
game(20, "B", own: [21], shares: [228990], of: 228980, ownerDir: "Steamworks Shared", in: drive)
uninstall(10, "A")
check(held(228980) == [228990], "a game on another drive that shares it counts too")
off = true
fresh()
game(10, "A", own: [11], shares: [228990], of: 228980, ownerDir: "Steamworks Shared")
game(20, "B", own: [21], shares: [228990], of: 228980, ownerDir: "Steamworks Shared")
uninstall(10, "A")
check(!there("appmanifest_228980.acf"), "switched off: as before")
#endif
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as tmp:
    main = Path(tmp) / 'main.swift'
    main.write_text(MAIN.replace(' LIBRARIES', ', libraries: [apps, drive]' if libraries else ''), encoding='utf-8')
    files = [app / name for name in ('ExternalStorage.swift', 'SteamInstall.swift', 'SteamKeyValues.swift', 'SwiftSteam/Install/AppManifestWriter.swift')]
    built = subprocess.run([swiftc, '-swift-version', '5', *(['-D', 'LIBS'] if libraries else []), str(main), *map(str, files), '-o', tmp + '/check'],
                           capture_output=True, text=True)
    if built.returncode:
        print('FAIL: the uninstall code compiles\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error' in l)); sys.exit(1)
    code = subprocess.run([tmp + '/check'], env=dict(os.environ, TMPDIR=tmp)).returncode
print('check-steam-owner-record: ' + ('PASS' if code == 0 else 'FAILED'))
sys.exit(1 if code else 0)
