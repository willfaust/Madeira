#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-save-restore: Settings > Saves. Compiles the real SaveZipWriter and SaveBackup (SavesAndShortcuts.swift) and the
real ProfileUnification (SteamCloud.swift) with stand-ins, and backs up, restores and opens Madeira again. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
saves, cloud = (app / 'SavesAndShortcuts.swift').read_text(), (app / 'SteamCloud.swift').read_text()
swiftc = shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc):
    print('SKIP: no swiftc'); sys.exit(0)


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    depth = 0
    for k in range(text.index('{', i), len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


unify = member(cloud, 'enum ProfileUnification {').replace('private static var ran = false', 'nonisolated(unsafe) static var ran = false')
unify = unify.replace('getpwuid(getuid())', 'Optional<UnsafeMutablePointer<passwd>>.none')
program = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
enum Level { case info, success, error }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String, level: Level = .info) { if level == .error { print("  log:", s) } } }
enum LibraryError: Error { case message(String) }
let fm = FileManager.default
nonisolated(unsafe) var root = URL(fileURLWithPath: CommandLine.arguments[1])
enum MadeiraDock { static var prefix: URL { root.appendingPathComponent("wine") } }
enum LibraryModel { static var drive: URL { MadeiraDock.prefix.appendingPathComponent("drive_c", isDirectory: true) } }
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
/// The template's registry names C:\users\mythic (app/Madeira/prefix-template.tar.gz, system.reg line 77614).
func madeira_seed_prefix_if_needed(_ p: String) {
    if fm.fileExists(atPath: p + "/system.reg") { return }
    try! fm.createDirectory(atPath: p + "/drive_c/users/mythic/Documents", withIntermediateDirectories: true)
    try! #"""
    [Software\\Microsoft\\Windows NT\\CurrentVersion\\ProfileList\\S-1-5-21-0-0-0-1000]
    "ProfileImagePath"="C:\\users\\mythic"

    """#.write(toFile: p + "/system.reg", atomically: true, encoding: .utf8)
}
func crc32(_ a: Int, _ b: UnsafePointer<UInt8>?, _ n: UInt32) -> UInt32 { 0 }
typealias Bytef = UInt8
typealias uInt = UInt32
extension URL { func startAccessingSecurityScopedResource() -> Bool { false }; func stopAccessingSecurityScopedResource() {} }
/// Reads back what the real writer wrote (stored entries).
struct SaveZipReader {
    struct Entry { let name: String; let data: Data }
    var entries: [Entry] = []
    init(url: URL) throws {
        let b = [UInt8](try Data(contentsOf: url)); var p = 0
        func n(_ o: Int, _ c: Int) -> Int { (0..<c).reduce(0) { $0 | Int(b[o + $1]) << (8 * $1) } }
        while p + 30 <= b.count, n(p, 4) == 0x0403_4b50 {
            let size = n(p + 18, 4), nl = n(p + 26, 2), s = p + 30 + nl
            entries.append(Entry(name: String(decoding: b[(p + 30)..<s], as: UTF8.self), data: Data(b[s..<(s + size)]))); p = s + size
        }
    }
    func extract(_ e: Entry) throws -> Data { e.data }
}
struct SteamCloudPaths {
''' + member(cloud, 'static func profileName(prefix: URL)') + '}\n' + unify \
    + member(saves, 'final class SaveZipWriter {') + member(saves, 'enum SaveBackup {') + r'''
setenv("USER", "mobile", 1)
func file(_ user: String, _ name: String) -> URL { LibraryModel.drive.appendingPathComponent("users/\(user)/Documents/\(name)") }
func write(_ user: String, _ name: String, _ text: String) {
    try! fm.createDirectory(at: file(user, name).deletingLastPathComponent(), withIntermediateDirectories: true)
    try! text.write(to: file(user, name), atomically: true, encoding: .utf8)
}
func read(_ user: String, _ name: String) -> String { (try? String(contentsOf: file(user, name), encoding: .utf8)) ?? "-" }
/// What a game started now reads: the registry's profile.
func game(_ name: String) -> String { read(SteamCloudPaths.profileName(prefix: MadeiraDock.prefix) ?? "?", name) }
func openMadeira() { ProfileUnification.ran = false; ProfileUnification.run() }
func install(_ name: String) { root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name) }
func firstGame() { madeira_seed_prefix_if_needed(MadeiraDock.prefix.path) }
func backup(_ name: String) -> URL {
    let to = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name)
    try! fm.moveItem(at: try! SaveBackup.backup().url, to: to); return to
}

// A phone in use: a first run (profile mythic), then Madeira opened again (profile mobile, mythic kept) and played on.
install("old"); firstGame(); write("mythic", "slot.sav", "hour 1"); write("Public", "p.sav", "p")
let first = backup("first.zip")
openMadeira(); check(game("slot.sav") == "hour 1", "the profile moved to the unix user's")
write("mobile", "slot.sav", "hour 90")
let later = backup("later.zip")

// The same phone gets the first run's backup back.
write("mobile", "slot.sav", "broken")
check(try! SaveBackup.restore(from: first) == 2 && game("slot.sav") == "hour 1", "C6 a backup from the first run reaches the games' profile: \(game("slot.sav"))")
check(read("Public", "p.sav") == "p" && read("mobile", "p.sav") == "-", "Public stays Public")

// Madeira installed anew: restore, play, open Madeira again.
install("new")
_ = try! SaveBackup.restore(from: later); firstGame()
check(game("slot.sav") == "hour 90", "C7 a new install: the first game finds the restored saves: \(game("slot.sav"))")
write("mythic", "slot.sav", game("slot.sav") == "hour 90" ? "hour 91" : "hour 0")
openMadeira()
check(game("slot.sav") == "hour 91", "C7 and Madeira opened again keeps them: \(game("slot.sav"))")

// An older copy in the zip's old folder never beats the current one.
install("new2"); firstGame(); openMadeira()
_ = try! SaveBackup.restore(from: later)
check(game("slot.sav") == "hour 90" && read("mythic", "slot.sav") == "hour 1", "the older copy stays in its own folder")

// Off: every file in the folder the zip names, as before.
switches["MADEIRA_HUNT_SAVE_RESTORE"] = false
install("off"); firstGame(); openMadeira(); _ = try! SaveBackup.restore(from: first)
check(read("mobile", "slot.sav") == "-" && read("mythic", "slot.sav") == "hour 1", "0: as before")
switches = [:]

// No space left while the zip is written: a file size limit stops the write as a full disk does.
install("full"); firstGame()
write("mythic", "a.sav", String(repeating: "a", count: 40_000)); write("mythic", "b.sav", String(repeating: "b", count: 200_000))
func zips() -> [String] { ((try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("Madeira-saves-") } }
check(zips().isEmpty, "no zip there before")
signal(SIGXFSZ, SIG_IGN)
var limit = rlimit(rlim_cur: 100_000, rlim_max: rlim_t.max)
#if canImport(Glibc)
setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit)
#else
setrlimit(RLIMIT_FSIZE, &limit)
#endif
var threw = false
do { _ = try SaveBackup.backup() } catch { threw = true }
check(threw && zips().isEmpty, "C8 a backup that ran out of space leaves no half zip: \(threw ? "" : "it did not fail ")\(zips().count) left")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    (p / 'main.swift').write_text(program)
    (p / 'tmp').mkdir()
    b = subprocess.run([swiftc, '-swift-version', '5', '-o', str(p / 't'), str(p / 'main.swift')], capture_output=True, text=True)
    if b.returncode:
        print('FAIL does not build\n' + '\n'.join(l for l in b.stderr.split('\n') if 'error' in l)[:3000]); sys.exit(1)
    r = subprocess.run([str(p / 't'), str(p)], capture_output=True, text=True, timeout=60, env={**os.environ, 'TMPDIR': str(p / 'tmp'), 'HOME': str(p)})
    print(r.stdout, end='')
    if r.returncode < 0 or 'Fatal' in r.stderr: print('FAIL crashed', r.stderr[-800:])
    sys.exit(1 if r.returncode else 0)
