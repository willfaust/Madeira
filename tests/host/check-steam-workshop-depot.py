#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for (steam-workshop-depot): Workshop items come from the depot the game names.

A game's product info can name the depot of its Workshop items (`depots.workshopdepot`;
the DepotDownloader client asks for that depot when it is not zero). Cuts the real
downloadWorkshopItem (SteamOwnedLibrary) and installWorkshopItem (DepotDownloader) out of
their files, builds them with the production library code and stand-ins that record which
depot is asked for, and stops where the chunks would start. Never contacts Steam.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
steam = app / 'SwiftSteam'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def cut(text, start, end):
    first = text.index(start)
    return text[first:text.index(end, first)]


owner = cut((app / 'SteamOwnedLibrary.swift').read_text(), '    func downloadWorkshopItem(', '    // MARK: Steam Cloud (docs/STEAM_CLOUD.md)')
item = cut((steam / 'Content/DepotDownloader.swift').read_text() + '\n//END', '    func installWorkshopItem(', '\n//END')

stubs = r'''
import Foundation
nonisolated(unsafe) var asked: [String] = []
nonisolated(unsafe) var off: Set<String> = []
enum SteamLog { static func trace(_ m: @autoclosure () -> String) {}; static func event(_ m: String) {} }
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { true }
    static func flag(_ n: String, fallback: Bool = true) -> Bool { fallback } }
enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { off.contains(name) ? false : fallback } }

struct SteamDownloadProgress { enum Phase { case preparing, downloading, finishing }
    var phase = Phase.preparing; var totalBytes: UInt64 = 0, doneBytes: UInt64 = 0, bytesPerSecond = 0.0 }
struct Stop: Error {}
final class ContentHostHealth { init(rotates: Bool) {} }
struct Chunk { var compressedSize: UInt32 = 0 }
struct File { var chunks: [Chunk] = [] }
struct Manifest { var totalUncompressedSize: UInt64 = 0; var files: [File] = [] }
struct DepotPlan { let depotID: UInt32; let manifestGID: UInt64; let key: Data; let manifest: Manifest; let hosts: [String]
    let auth: [String: String]; let declaredSize: UInt64; let health: ContentHostHealth; let installURL: URL }
struct Item { let file: Int; let chunk: Int; let key: UInt64 }
struct Prepared { var totalBytes: UInt64 = 0, doneBytes: UInt64 = 0, totalUncompressed: UInt64 = 0, remainingUncompressed: UInt64 = 0
    var fileCount = 0; var pending: [[Item]] = [], journals: [URL] = [], paths: [[String]] = [] }
final class JournalWriter { init(url: URL) throws {}; func append(_ key: UInt64) {}; func close() {} }
extension URL { var freeSpace: Int64? { nil } }

@MainActor final class DepotDownloader {
    var contentHosts: ((UInt32) async throws -> [String])? = { _ in ["https://a"] }
    let hostPoolSize = 6, attemptsPerChunk = 5, maxConcurrentChunks = 8
    var rotatesContentServers = true
    func contentServers(appID: UInt32) async throws -> [String] { [] }
    func depotKey(depotID: UInt32, appID: UInt32) async throws -> Data { asked.append("key \(depotID) for \(appID)"); return Data() }
    func fetchManifest(depotID: UInt32, appID: UInt32, manifestGID: UInt64, key: Data, hosts: [String]) async throws -> Manifest {
        asked.append("manifest \(depotID) for \(appID)"); return Manifest() }
    func cdnAuthFragments(depotID: UInt32, appID: UInt32, hosts: [String]) async -> [String: String] { asked.append("auth \(depotID) for \(appID)"); return [:] }
    nonisolated static func prepare(plans: [DepotPlan], journalDir: URL) throws -> Prepared { asked.append("chunks \(plans[0].depotID)"); throw Stop() }
    nonisolated static func resizeFiles(_ p: Prepared) async throws {}
    func checkExisting(plans: [DepotPlan], prepared: Prepared, work: inout [[Item]], state: inout SteamDownloadProgress, report: (SteamDownloadProgress) -> Void) async throws {}
    let offlineWaits = 0
    nonisolated static func fetchChunk(_ c: Chunk, plan: DepotPlan, path: String, attempts: Int, seed: Int, offlineWaits: Int = 0) async throws {}
}

/// Steam's product info, by app.
@MainActor final class Steam: SteamCMSession {
    var cellID: UInt32 = 0, steamID: UInt64 = 1
    var info: [UInt32: String] = [:]
    var requests = 0
    func ensureConnected() async throws {}
    func awaitLicenseList(timeout: TimeInterval) async throws -> [UInt32] { [] }
    private func answer(_ body: Data) -> SteamMessageCodec.IncomingMessage {
        SteamMessageCodec.IncomingMessage(eMsg: .multi, rawEMsg: 0, isProtobuf: true, header: CMsgProtoBufHeader(), body: body) }
    func sendAndWait(eMsg: EMsg, body: Data, responseEMsg: EMsg, timeout: TimeInterval) async throws -> SteamMessageCodec.IncomingMessage { answer(Data()) }
    func sendAndWaitPICS(eMsg: EMsg, body: Data, timeout: TimeInterval) async throws -> [SteamMessageCodec.IncomingMessage] {
        requests += 1
        var d = ProtobufDecoder(body), out = ProtobufEncoder()
        while let tag = try d.readTag() {
            guard tag.fieldNumber == 2 else { try d.skip(wireType: tag.wireType); continue }
            var a = ProtobufDecoder(try d.readBytes()), id: UInt32 = 0
            while let t = try a.readTag() { if t.fieldNumber == 1 { id = UInt32(try a.readVarint()) } else { try a.skip(wireType: t.wireType) } }
            guard let text = info[id] else { throw SteamError.connectionTimeout }
            var one = ProtobufEncoder(); one.writeUInt32(fieldNumber: 1, value: id); one.writeBytes(fieldNumber: 5, value: Data(text.utf8))
            out.writeSubmessage(fieldNumber: 1, value: one.data)
        }
        return [answer(out.data)]
    }
    func callServiceMethod(method: SteamServiceMethod, body: Data, timeout: TimeInterval) async throws -> Data { Data() }
}
'''
library = ('import Foundation\n@MainActor final class SteamOwnedLibrary {\n    static let dlcOwnDepots = true, dlcEnabled = true\n    let workshopReady = true\n    let session: Steam\n'
           '    lazy var fetcher = SteamLibraryFetcher(session: session)\n    let downloader = DepotDownloader()\n'
           '    init(_ session: Steam) { self.session = session }\n' + owner + '}\n'
           'extension DepotDownloader {\n' + item + '\n')

checks = r'''
import Foundation
var failures = 0
@MainActor func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}
@main struct Checks {
    @MainActor static func main() async throws {
        let steam = Steam(), library = SteamOwnedLibrary(steam)
        steam.info = [500: "\"appinfo\"\n{\n\"common\"\n{\n\"name\"\t\"Fixture\"\n}\n\"depots\"\n{\n\"501\"\n{\n\"manifests\"\n{\n\"public\"\n{\n\"gid\"\t\"1\"\n}\n}\n}\n\"workshopdepot\"\t\t\"507\"\n}\n}\n",
                      600: "\"appinfo\"\n{\n\"common\"\n{\n\"name\"\t\"Fixture\"\n}\n\"depots\"\n{\n\"workshopdepot\"\t\t\"600\"\n}\n}\n",
                      700: "\"appinfo\"\n{\n\"common\"\n{\n\"name\"\t\"Fixture\"\n}\n\"depots\"\n{\n\"workshopdepot\"\t\t\"0\"\n}\n}\n"]
        func item(_ app: UInt32) async -> [String] {
            asked = []
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workshop-depot-\(getpid())")
            defer { try? FileManager.default.removeItem(at: folder) }
            _ = try? await library.downloadWorkshopItem(appID: app, itemID: 9, manifestGID: 44, into: folder, journalDir: folder.appendingPathComponent("j")) { _ in }
            return asked
        }
        func all(_ depot: Int, _ app: Int) -> [String] { ["key \(depot) for \(app)", "manifest \(depot) for \(app)", "auth \(depot) for \(app)", "chunks \(depot)"] }
        var got = await item(500)
        require(got == all(507, 500), "the item is asked for in the Workshop depot the game names (\(got))")
        let before = steam.requests
        got = await item(500)
        require(got == all(507, 500) && steam.requests == before, "the next item asks Steam no second time for it")
        got = await item(600)
        require(got == all(600, 600), "a game that names its own number (\(got))")
        got = await item(700)
        require(got == all(700, 700), "a game with 0 uses its own number (\(got))")
        got = await item(800)
        require(got == all(800, 800), "no product info: the game's own number (\(got))")
        off = ["MADEIRA_STEAM_WORKSHOP_DEPOT"]
        got = await item(500)
        require(got == all(500, 500), "switched off: the game's own number (\(got))")
        if failures > 0 { exit(1) }
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for name, text in [('stubs', stubs), ('library', library), ('checks', checks)]:
        (tmp / f'{name}.swift').write_text(text)
    sources = [tmp / 'stubs.swift', tmp / 'library.swift', tmp / 'checks.swift',
               steam / 'Proto/SteamProtoMessages.swift', steam / 'Core/SteamError.swift', steam / 'Core/SteamProtocol.swift',
               steam / 'Core/SteamMessageCodec.swift', steam / 'Core/SteamCMSession.swift',
               steam / 'Library/SteamAppInfo.swift', steam / 'Library/SteamLibraryFetcher.swift', app / 'SteamKeyValues.swift']
    exe = tmp / 'swift-checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe)] + [str(s) for s in sources],
                           capture_output=True, text=True)
    require(build.returncode == 0, 'the production Workshop download code compiles on the host')
    if build.returncode:
        sys.stdout.write(build.stderr[-6000:])
    else:
        run = subprocess.run([str(exe)], env=dict(os.environ, SWIFT_BACKTRACE='enable=no'), capture_output=True, text=True, timeout=60)
        sys.stdout.write(run.stdout)
        if run.returncode:
            sys.stdout.write(run.stderr[-3000:])
        require(run.returncode == 0, 'Swift checks exit cleanly')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: all Steam Workshop depot host checks')
