#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""steam-cloud-problem: a save that did not come down still makes Play ask when another save of the same sync went up.
syncCloud, cloudHold, download and the start and end of upload are cut out of SteamOwnedLibrary.swift, the state out
of SteamCloud.swift; Steam's answers are stand-ins. No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
library = (root / 'app/Madeira/SteamOwnedLibrary.swift').read_text(encoding='utf-8')
clouds = (root / 'app/Madeira/SteamCloud.swift').read_text(encoding='utf-8')


def block(source, header):
    start = source.index(header)
    opening = source.index('{\n', start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end] + '\n'


def line(header):
    return ''.join(l + '\n' for l in library.splitlines() if header in l)


upload = block(library, '    private func upload(_ appID: Int, _ wanted: [SteamCloudEntry]) async -> Bool {')
# The batch itself is the stand-in `send`; how upload starts, fails and ends is the app's own.
upload = (upload[:upload.index('        var done = 0\n')]
          + '        var done = 0\n        do { try await send(); done = wanted.count } catch {\n'
          + upload[upload.index('            if cloudCutOff { state.checked = nil }'):])
model = ''.join((line('static var cloudProblemKept: Bool'), line('static let cloudNoFolders ='), line('static let cloudFresh: TimeInterval'),
                 block(library, '    enum CloudHold: Equatable {'), block(library, '    func cloudHold(_ appID: Int) -> CloudHold? {'),
                 block(library, '    func syncCloud(_ appID: Int) async {'),
                 block(library, '    private func download(_ appID: Int, _ wanted: [SteamCloudEntry]) async -> Bool {'), upload))
state = ''.join(block(clouds, h) for h in ('struct SteamCloudState: Equatable, Sendable {', 'struct SteamCloudEntry: Identifiable, Equatable, Sendable {'))

MAIN = r'''
import Foundation
var failures = 0, off = false
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
enum MadeiraConfig { static func flag(_ name: String) -> Bool { !(off && name == "MADEIRA_STEAM_CLOUD_PROBLEM") } }
enum SteamLog { static func event(_ text: String) {} }
struct Refused: Error {}
enum SteamSignIn { static func message(_ error: Error) -> String { "Steam did not answer." } }
struct SteamCloudAudit: Equatable, Sendable {}
struct SteamCloudPlan {
    var download: [SteamCloudEntry] = [], upload: [SteamCloudEntry] = []
    static let recordFixes = true
    static func hex(_ data: Data) -> String { "" }
}
enum SteamFileError: Error { case invalid(String) }
enum SteamCloudPaths { static func split(_ path: String) -> (root: String?, rest: String) { (nil, path) } }
enum SteamCloudTransfer { static func place(_ data: Data, at: URL, backupTo: URL, relative: [String], time: UInt64) throws {} }
struct Paths {
    func location(cloudPath: String) -> (base: URL, parts: [String])? { (URL(fileURLWithPath: "/none"), [cloudPath]) }
    func resolve(base: URL, parts: [String]) throws -> URL { base }
}
STATE
@MainActor final class Library {
    static let cloudEnabled = true, cloudPlayCheck = true, cloudAutomatic = true
    var signedIn = true, inSession = false, cloudBlocked = false, cloudCutOff = false
    var cloud: [Int: SteamCloudState] = [:], cloudBusy = Set<Int>()
    var plan = SteamCloudPlan(), broken = Set<String>(), uploadFails = false
    func noteCloudOff() {}
    static func reason(_ error: Error) -> String { "" }
    static func cloudBackup(_ id: Int) -> URL { URL(fileURLWithPath: "/none") }
    func recordBaseline(_ id: Int, settled: [String: String]) {}
    func cloudContext(_ id: Int) async throws -> (paths: Paths, info: Int)? { (Paths(), 0) }
    func cloudFile(_ id: Int, _ entry: SteamCloudEntry) async throws -> Data { if broken.contains(entry.path) { throw Refused() }; return Data() }
    func send() async throws { if uploadFails { throw Refused() } }
    /// As the app's: a check keeps what the last transfer said.
    @discardableResult func checkCloud(_ id: Int, again: Bool = false) async -> SteamCloudPlan? {
        var state = cloud[id] ?? SteamCloudState()
        state.phase = .ready; state.checked = Date(); cloud[id] = state
        return plan
    }
MODEL
}
func save(_ path: String) -> SteamCloudEntry { SteamCloudEntry(path: path, kind: .differ) }
@main struct Main {
    @MainActor static func sync(_ library: Library, down: [String], up: [String], broken: Set<String> = [], uploadFails: Bool = false) async -> Library.CloudHold? {
        library.plan = SteamCloudPlan(download: down.map(save), upload: up.map(save))
        library.broken = broken; library.uploadFails = uploadFails
        await library.syncCloud(1)
        return library.cloudHold(1)
    }
    @MainActor static func stopped(_ hold: Library.CloudHold?, _ which: String) -> Bool { if case .unchecked(let why?) = hold { return why.contains(which + " stopped") }; return false }
    @MainActor static func main() async {
        var library = Library()
        check(await sync(library, down: ["a"], up: ["b"]) == nil, "both directions worked: Play starts")
        check(stopped(await sync(library, down: ["a"], up: [], broken: ["a"]), "download"), "a save did not come down: Play asks")
        library = Library()
        check(stopped(await sync(library, down: ["a"], up: ["b"], broken: ["a"]), "download"), "a save did not come down and another went up: Play asks too")
        check(await sync(library, down: ["a"], up: []) == nil, "it came down the next time: Play starts")
        check(stopped(await sync(library, down: ["a"], up: ["b"], uploadFails: true), "upload"), "an upload that stopped says so")
        check(await sync(library, down: [], up: []) == nil, "nothing left to copy: the old message is gone")
        off = true
        library = Library()
        check(await sync(library, down: ["a"], up: ["b"], broken: ["a"]) == nil, "switched off: as before")
        exit(failures == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / 'cloud.swift'
    source.write_text(MAIN.replace('STATE\n', state).replace('MODEL\n', model), encoding='utf-8')
    built = subprocess.run([os.environ.get('SWIFTC') or shutil.which('swiftc'), '-swift-version', '5', '-parse-as-library', str(source), '-o', tmp + '/check'],
                           capture_output=True, text=True)
    if built.returncode:
        print('FAIL: the cloud code compiles\n' + '\n'.join(l for l in built.stderr.splitlines() if 'error' in l)); sys.exit(1)
    code = subprocess.run([tmp + '/check']).returncode
print('check-steam-cloud-problem: ' + ('PASS' if code == 0 else 'FAILED'))
sys.exit(1 if code else 0)
