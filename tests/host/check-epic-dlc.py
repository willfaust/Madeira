#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Owned Epic DLC downloads into its game's folder; never contacts Epic.

Epic lists DLC that has files of its own as another asset of the account, with
its own manifest (docs/EPIC.md, "DLC"). This builds the production
EpicLibrary.swift with a stand-in for Epic's API and for the downloader and
drives the library: list, install, update, repair, a DLC Epic refuses, a
connection problem, a switched-off DLC, the off switch and uninstall.
Needs swiftc (macOS or Linux) and python3.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')

library = (app / 'EpicLibrary.swift').read_text()
for module in ('CryptoKit', 'UIKit'):
    library = library.replace(f'import {module}\n', '')
api = (app / 'SwiftEpic/EpicAPI.swift').read_text()
types = 'import Foundation\n' + api[api.index('enum EpicAPIError'):api.index('/// The Keychain item')]
formats = (app / 'SwiftEpic/EpicFormats.swift').read_text()
types += formats[formats.index('enum EpicFormatError'):formats.index('/// ', formats.index('enum EpicFormatError'))]

stubs = r'''
import Foundation
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
enum SHA256 { static func hash(data: Data) -> [UInt8] { [UInt8](data) } }
enum MadeiraConfig {
    nonisolated(unsafe) static var off: Set<String> = []
    static func flag(_ n: String, fallback: Bool = true) -> Bool { off.contains(n) ? false : fallback }
}
enum StoreDownloadSafe { static var on: Bool { true } }
final class EpicPathResolver {
    let root: URL
    init(root: URL) { self.root = root }
    func existing(_ parts: [String]) -> URL? {
        var url = root
        for part in parts {
            guard let name = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).first(where: { $0.lowercased() == part.lowercased() }) else { return nil }
            url.appendPathComponent(name)
        }
        return url
    }
}
enum SteamSignIn {
    nonisolated(unsafe) static var off = Set<String>()
    static func flag(_ name: String, default fallback: Bool) -> Bool { off.contains(name) ? false : fallback }
}
enum EpicLog { nonisolated(unsafe) static var lines: [String] = []; static func event(_ m: String) { lines.append(m) } }
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
@MainActor final class SteamDownloadBackground {
    enum Outcome { case paused, completed, failed(String) }
    init(source: String, suffix: String) {}
    func attach(active: @escaping () -> Bool, pause: @escaping () -> Void, resume: @escaping () -> Void) {}
    func downloadStarted(appID: Int, name: String) {}
    func downloadEnded(appID: Int, name: String, outcome: Outcome, queueEmpty: Bool) {}
    func progress(doneBytes: UInt64, totalBytes: UInt64) {}
}
@MainActor final class EpicCloud { static let shared = EpicCloud(); var isBusy = false; func startupCheck() {}; func forget(_ app: String) {} }
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    nonisolated(unsafe) static var drive = URL(fileURLWithPath: CommandLine.arguments[1])
    var current: Int?
    var entries: [String: Int64] = [:]
    func upsertEpic(_ game: EpicInstalledGame, cover: URL?) async { entries[game.appName] = game.installBytes }
    func removeEpic(appName: String) { entries[appName] = nil }
}

// The account: one game, two DLC of it, a DLC of a game it does not have, and nothing else.
struct EpicFileEntry { var name: String; var text: String }
struct EpicManifest {
    var appName: String, buildVersion: String, launchExe: String, launchCommand = "", featureLevel: UInt32 = 18
    var files: [EpicFileEntry]; var chunks: [Int: Int] = [:]
    static func components(_ name: String) -> [String]? { name.contains("..") ? nil : name.split(separator: "/").map(String.init) }
    static func parse(_ data: Data, secrets: [String: String]) throws -> EpicManifest {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        return EpicManifest(appName: lines[0], buildVersion: lines[1], launchExe: lines[2], files: lines.dropFirst(3).filter { !$0.isEmpty }.map {
            let p = $0.components(separatedBy: "="); return EpicFileEntry(name: p[0], text: p[1]) })
    }
}
struct EpicSession { var accountID = "acct", displayName = "Player" }
actor EpicAPI {
    static let shared = EpicAPI()
    var builds: [String: String] = [:]       // app name -> manifest text
    var errors: [String: Error] = [:]        // app name -> what asking for its manifest throws
    var lost = Set<String>()                 // catalog ids whose first request fails
    var catalogCalls: [String] = []
    var manifestCalls: [String] = []
    func set(_ app: String, build: String, files: [String: String], exe: String = "") {
        builds[app] = ([app, build, exe] + files.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }).joined(separator: "\n")
    }
    func fail(_ app: String, _ error: Error?) { errors[app] = error }
    func lose(_ id: String) { lost.insert(id) }
    func calls() -> (catalog: [String], manifest: [String]) { defer { catalogCalls = []; manifestCalls = [] }; return (catalogCalls, manifestCalls) }
    func account() -> (id: String, name: String)? { ("acct", "Player") }
    func signIn(authorizationCode: String) async throws -> EpicSession { EpicSession() }
    func signOut() {}
    func exchangeCode() async throws -> String { "" }
    func ownershipToken(namespace: String, catalogItemID: String) async throws -> Data { Data() }
    func assets() async throws -> [EpicAsset] {
        builds.keys.sorted().map { app in
            EpicAsset(appName: app, labelName: "Live", buildVersion: builds[app]!.components(separatedBy: "\n")[1], catalogItemId: "item-" + app, namespace: "ns")
        }
    }
    func catalogItem(namespace: String, id: String) async throws -> EpicCatalogItem? {
        catalogCalls.append(id)
        if lost.remove(id) != nil { throw EpicAPIError.http(429) }
        let owner = ["item-dlcA": "item-game", "item-dlcB": "item-game", "item-other": "item-else"][id]
        return EpicCatalogItem(title: "Title " + id, images: [:], attributes: ["FolderName": "Game"], isDLC: owner != nil, mainGameID: owner,
                               categories: owner == nil ? ["games"] : ["addons", "addons/durable"])
    }
    func manifestLocation(_ asset: EpicAsset) async throws -> EpicManifestLocation {
        manifestCalls.append(asset.appName)
        if let error = errors[asset.appName] { throw error }
        return EpicManifestLocation(manifestURLs: [URL(string: "https://x.invalid/" + asset.appName)!], baseURLs: [], sha1: "", buildVersion: asset.buildVersion, secrets: [:])
    }
    func manifest(_ location: EpicManifestLocation) async throws -> Data { Data(builds[location.manifestURLs[0].lastPathComponent]!.utf8) }
}
struct EpicDownloadProgress: Equatable, Sendable { var totalBytes: UInt64 = 0; var doneBytes: UInt64 = 0 }
enum EpicJournal { static func interruptedRepair(at url: URL) -> Bool? { nil }; static func holdsTwoBuilds(at url: URL, installed: String) -> Bool { false } }
/// Writes a manifest's files with the real one's rules for what is kept and removed.
final class EpicDownloader {
    var safe = true
    static func discardParts(journal: URL, folder: URL) {}
    struct Result { var filesWritten = 0, filesKept = 0; var bytesFetched: UInt64 = 0; var installBytes: Int64 = 0 }
    func install(manifest: EpicManifest, baseURLs: [URL], secrets: [String: String], folder: URL, previous: EpicManifest?, verifyAll: Bool,
                 keep: Set<String> = [], journal: URL, progress: @escaping @Sendable (EpicDownloadProgress) -> Void) async throws -> Result {
        let fm = FileManager.default
        var result = Result()
        for file in manifest.files {
            let url = folder.appendingPathComponent(file.name)
            result.installBytes += Int64(file.text.count)
            let old = try? String(contentsOf: url, encoding: .utf8)
            if old?.count == file.text.count, verifyAll ? old == file.text : (previous?.files.contains { $0.name == file.name && $0.text == file.text } ?? (old == file.text)) {
                result.filesKept += 1; continue
            }
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
            result.filesWritten += 1
        }
        let kept = Set(manifest.files.map { $0.name.lowercased() })
        for file in previous?.files ?? [] where !kept.contains(file.name.lowercased()) && !keep.contains(file.name.lowercased()) {
            try? fm.removeItem(at: folder.appendingPathComponent(file.name))
        }
        return result
    }
}
'''

checks = r'''
import Foundation
nonisolated(unsafe) var failures = 0
func require(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
@main struct Checks {
    @MainActor static func main() async throws {
        let api = EpicAPI.shared, lib = EpicLibrary.shared
        let folder = LibraryModel.drive.appendingPathComponent("Program Files/Epic Games/Game")
        func file(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
        func wait() async { for _ in 0..<500 { if !lib.hasActiveDownload { return }; try? await Task.sleep(nanoseconds: 5_000_000) } }
        func install() async { lib.install("game"); await wait() }

        await api.set("game", build: "1", files: ["game.exe": "base1", "data/shared.pak": "from-game", "old.txt": "x"], exe: "game.exe")
        await api.set("dlcA", build: "a1", files: ["data/dlcA.pak": "dlcA-1", "data/shared.pak": "from-dlcA!"])
        await api.set("dlcB", build: "b1", files: ["data/dlcB.pak": "dlcB-1"])
        await api.set("other", build: "o1", files: ["evil.pak": "not this game's"])
        await api.lose("item-dlcB")
        try await lib.signIn(code: "x")
        require(lib.owned.map(\.appName) == ["game"], "the games list holds the game, not its DLC")
        require(lib.ownedDLC("game").map(\.appName) == ["dlcA", "dlcB"], "the game knows its DLC, also one whose details had to be asked for twice")
        require(lib.dlc.count == 3, "DLC of a game that is not there is kept apart")

        await install()
        require(lib.installed["game"]?.dlc?.keys.sorted() == ["dlcA", "dlcB"] && file("data/dlcA.pak") == "dlcA-1" && file("data/dlcB.pak") == "dlcB-1",
                "installing the game installs its owned DLC into the same folder")
        require(file("evil.pak") == nil, "another game's DLC stays out")
        require(lib.installed["game"]?.installBytes == 5 + 9 + 1 + 6 + 10 + 6 && LibraryModel.shared.entries["game"] == 37, "the installed size counts the DLC")
        require(!lib.updateAvailable("game"), "nothing to update afterwards")

        // The game's update drops a file a DLC has, and brings its own shared file again.
        _ = await api.calls()
        await api.set("game", build: "2", files: ["game.exe": "base22", "data/shared.pak": "from-game", "new.txt": "n"], exe: "game.exe")
        await lib.refreshLibrary()
        let asked = await api.calls().catalog
        require(asked == ["item-game"], "a refresh asks only for what changed (\(asked))")
        require(lib.updateAvailable("game"), "a new build of the game is an update")
        await install()
        require(file("game.exe") == "base22" && file("old.txt") == nil && file("new.txt") == "n", "the update installs")
        require(file("data/shared.pak") == "from-dlcA!", "a file the DLC replaces is the DLC's again after the game's update")
        await api.set("game", build: "3", files: ["game.exe": "base22"], exe: "game.exe")
        await lib.refreshLibrary(); await install()
        require(file("data/shared.pak") == "from-dlcA!" && file("new.txt") == nil, "a file only the DLC still has stays when the game drops it")

        // A DLC's own update, which drops a file the game has.
        await api.set("game", build: "4", files: ["game.exe": "base22", "data/shared.pak": "from-game"], exe: "game.exe")
        await lib.refreshLibrary(); await install()
        await api.set("dlcA", build: "a2", files: ["data/dlcA.pak": "dlcA-22"])
        await lib.refreshLibrary()
        require(lib.dlcPending("game").map(\.appName) == ["dlcA"] && lib.updateAvailable("game"), "a new build of a DLC is an update of its game")
        await install()
        require(file("data/dlcA.pak") == "dlcA-22" && file("data/shared.pak") != nil && !lib.updateAvailable("game"), "the DLC updates and leaves the game's files")

        // Refused: the game goes on, and Madeira does not ask again until Repair or a new build.
        await api.set("dlcB", build: "b2", files: ["data/dlcB.pak": "dlcB-22"])
        await api.fail("dlcB", EpicAPIError.http(403))
        await lib.refreshLibrary(); await install()
        require(lib.downloads["game"] == nil && file("data/dlcB.pak") == "dlcB-1" && !lib.updateAvailable("game"), "a DLC Epic refuses does not fail the game or keep asking")
        await api.fail("dlcB", nil)
        lib.repair("game"); await wait()
        require(file("data/dlcB.pak") == "dlcB-22", "Repair asks for it again")

        // A connection problem keeps the game and says so.
        await api.set("dlcB", build: "b3", files: ["data/dlcB.pak": "dlcB-333"])
        await api.fail("dlcB", URLError(.notConnectedToInternet))
        await lib.refreshLibrary(); await install()
        if case .failed? = lib.downloads["game"]?.state { require(true, "no connection: the download says so") } else { require(false, "no connection: the download says so") }
        require(lib.installed["game"] != nil && lib.dlcPending("game").count == 1, "the game stays installed and the DLC is still wanted")
        await api.fail("dlcB", nil); await install()
        require(file("data/dlcB.pak") == "dlcB-333" && lib.downloads["game"] == nil, "trying again finishes it")
        require(EpicLibrary.leavesOutDLC(EpicAPIError.epic(code: "errors.com.epicgames.launcher.not_entitled", message: ""))
                && !EpicLibrary.leavesOutDLC(EpicAPIError.epic(code: "errors.com.epicgames.common.throttled", message: ""))
                && !EpicLibrary.leavesOutDLC(EpicAPIError.http(503)) && !EpicLibrary.leavesOutDLC(EpicAPIError.signedOut)
                && !EpicLibrary.leavesOutDLC(EpicFormatError.checksum("chunk")), "a refusal leaves a DLC out; a busy server, a bad download or a lost sign-in does not")

        // Switches.
        lib.setDLC("dlcA", on: false)
        await api.set("dlcA", build: "a3", files: ["data/dlcA.pak": "dlcA-333"])
        await lib.refreshLibrary()
        require(!lib.updateAvailable("game"), "a DLC turned off is not an update")
        lib.setDLC("dlcA", on: true)
        MadeiraConfig.off = ["MADEIRA_EPIC_DLC"]
        _ = await api.calls()
        require(lib.ownedDLC("game").isEmpty && !lib.updateAvailable("game"), "MADEIRA_EPIC_DLC = 0: no DLC")
        lib.repair("game"); await wait()
        let only = await api.calls().manifest
        require(only == ["game"] && file("data/dlcA.pak") == "dlcA-22", "off: only the game is asked for, installed DLC stays (\(only))")
        MadeiraConfig.off = []

        lib.uninstall("game"); try await Task.sleep(nanoseconds: 200_000_000)
        require(!FileManager.default.fileExists(atPath: folder.path) && lib.installed["game"] == nil, "uninstall removes it all")
        require(!EpicLog.lines.contains { $0.contains("acct") || $0.contains("Player") }, "no account detail in the log lines")
        print(failures == 0 ? "PASS: all Epic DLC checks" : "FAILURES: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for name, text in (('library', library), ('types', types), ('stubs', stubs), ('checks', checks)):
        (tmp / f'{name}.swift').write_text(text)
    exe = tmp / 'checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe)] + [str(p) for p in sorted(tmp.glob('*.swift'))],
                           capture_output=True, text=True)
    if build.returncode:
        print('FAIL: production EpicLibrary.swift compiles on the host with stand-ins')
        print(build.stderr[-5000:])
        sys.exit(1)
    print('PASS: production EpicLibrary.swift compiles on the host with stand-ins')
    (tmp / 'drive').mkdir(); (tmp / 'home').mkdir()
    run = subprocess.run([str(exe), str(tmp / 'drive')], env=dict(os.environ, HOME=str(tmp / 'home'), XDG_DATA_HOME=str(tmp / 'home'), SWIFT_BACKTRACE='enable=no'),
                         capture_output=True, text=True, timeout=100)
    sys.stdout.write(run.stdout)
    if run.returncode:
        sys.stdout.write(run.stderr[-3000:])
    sys.exit(run.returncode)
