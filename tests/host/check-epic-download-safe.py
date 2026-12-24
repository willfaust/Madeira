#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(epic-download-safe) What a stopped Epic download keeps, resumes and cleans up. Never contacts Epic.

Builds the production EpicLibrary.swift, EpicDownloader.swift and EpicFormats.swift
with stand-ins for Apple's frameworks and for Epic's API, and a CDN in a folder:
a big file goes on where a pause stopped it; a download Madeira paused goes on by
itself and one the player stopped does not; an update Madeira was closed in the middle
of comes back as paused (a second run of the program); Repair removes what the build no
longer has; a new install waits for an uninstall's deletion; no update that is none.
MADEIRA_APP_SRC names another app/Madeira to test. Needs swiftc, zlib's headers and python3.
"""
from pathlib import Path
import hashlib, json, os, random, shutil, struct, subprocess, sys, tempfile, zlib

root = Path(__file__).resolve().parents[2]
app = Path(os.environ.get('MADEIRA_APP_SRC') or root / 'app/Madeira')
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')

STUBS = r'''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CZ
#if !canImport(ObjectiveC)
func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif
let COMPRESSION_ZLIB = 0
func compression_decode_buffer(_ dst: UnsafeMutablePointer<UInt8>, _ cap: Int, _ src: UnsafePointer<UInt8>, _ n: Int, _ s: Int?, _ a: Int) -> Int {
    var z = z_stream()
    guard inflateInit2_(&z, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return 0 }
    defer { inflateEnd(&z) }
    z.next_in = UnsafeMutablePointer(mutating: src); z.avail_in = UInt32(n); z.next_out = dst; z.avail_out = UInt32(cap)
    _ = CZ.inflate(&z, Z_FINISH)
    return cap - Int(z.avail_out)
}
enum SHA256 { static func hash(data: Data) -> [UInt8] { [UInt8](data) } }
struct SymmetricKey { init(data: Data) {} }
enum AES { enum GCM {
    struct Nonce { init(data: Data) throws {} }
    struct SealedBox { init(nonce: Nonce, ciphertext: Data, tag: Data) throws {} }
    static func open(_ b: SealedBox, using k: SymmetricKey) throws -> Data { throw CocoaError(.fileReadUnknown) }
} }
enum Insecure { struct SHA1 {
    var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0], rest = [UInt8](), count: UInt64 = 0
    static func hash(data: Data) -> [UInt8] { var s = SHA1(); s.update(data: data); return s.finalize() }
    mutating func update(data: Data) {
        count += UInt64(data.count); rest += data
        var at = 0
        rest.withUnsafeBufferPointer { b in while b.count - at >= 64 { Self.block(b, at, &h); at += 64 } }
        rest.removeFirst(at)
    }
    func finalize() -> [UInt8] {
        var s = self
        let bits = count * 8
        s.rest.append(0x80); while s.rest.count % 64 != 56 { s.rest.append(0) }
        s.rest += (0..<8).map { UInt8(truncatingIfNeeded: bits >> UInt64(56 - 8 * $0)) }
        s.rest.withUnsafeBufferPointer { b in for at in stride(from: 0, to: b.count, by: 64) { Self.block(b, at, &s.h) } }
        return s.h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(24 - 8 * $0)) } }
    }
    static func block(_ p: UnsafeBufferPointer<UInt8>, _ at: Int, _ h: inout [UInt32]) {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 80) { w in
            for i in 0..<16 { let j = at + i * 4; w[i] = UInt32(p[j]) << 24 | UInt32(p[j+1]) << 16 | UInt32(p[j+2]) << 8 | UInt32(p[j+3]) }
            for i in 16..<80 { let x = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]; w[i] = x << 1 | x >> 31 }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f, k: UInt32
                if i < 20 { f = b & c | ~b & d; k = 0x5A827999 } else if i < 40 { f = b ^ c ^ d; k = 0x6ED9EBA1 }
                else if i < 60 { f = b & c | b & d | c & d; k = 0x8F1BBCDC } else { f = b ^ c ^ d; k = 0xCA62C1D6 }
                let t = (a << 5 | a >> 27) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = b << 30 | b >> 2; b = a; a = t
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
    }
} }
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T; init(wrappedValue: T) { self.wrappedValue = wrappedValue } }
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { fallback } }
enum SteamSignIn { static func flag(_ n: String, default f: Bool) -> Bool { ProcessInfo.processInfo.environment[n] == "0" ? false : f } }
enum StoreDownloadSafe { static var on: Bool { true } }
enum EpicLog { static func event(_ m: String) { if ProcessInfo.processInfo.environment["VERBOSE"] != nil { print("   ", m) } } }
/// Foundation's, as Epic's CDN: a request after the first `hold` waits until it is cancelled or `hold` changes.
/// (Off Apple's systems Foundation's own can lock up when a request is cancelled.)
actor CDN {
    static let shared = CDN()
    var count = 0, limit = Int.max
    func hold(_ n: Int) { count = 0; limit = n }
    func enter() -> Int { count += 1; return count }
}
final class URLSession: Sendable {
    init(configuration: URLSessionConfiguration) {}
    func data(from url: URL) async throws -> (Data, URLResponse) {
        let n = await CDN.shared.enter()
        while await n > CDN.shared.limit { try await Task.sleep(nanoseconds: 2_000_000) }
        try Task.checkCancellation()
        let data = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1] + "/cdn/" + url.lastPathComponent))
        return (data ?? Data(), HTTPURLResponse(url: url, statusCode: data == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!)
    }
}
/// Foundation's, fired by the checks.
@MainActor final class Timer {
    static var all: [(Timer, (Timer) -> Void)] = []
    static func scheduledTimer(withTimeInterval: Double, repeats: Bool, block: @escaping (Timer) -> Void) -> Timer { let t = Timer(); all.append((t, block)); return t }
    func invalidate() { Self.all.removeAll { $0.0 === self } }
    static func fire() { for (t, block) in all { block(t) } }
}
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
@MainActor final class SteamDownloadBackground {
    enum Outcome { case paused, completed, failed(String) }
    static var pause: () -> Void = {}, resume: () -> Void = {}
    init(source: String, suffix: String) {}
    func attach(active: @escaping () -> Bool, pause: @escaping () -> Void, resume: @escaping () -> Void) { Self.pause = pause; Self.resume = resume }
    func downloadStarted(appID: Int, name: String) {}
    func downloadEnded(appID: Int, name: String, outcome: Outcome, queueEmpty: Bool) {}
    func progress(doneBytes: UInt64, totalBytes: UInt64) {}
}
@MainActor final class EpicCloud { static let shared = EpicCloud(); var isBusy = false; func startupCheck() {}; func forget(_ app: String) {} }
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    nonisolated(unsafe) static var drive = URL(fileURLWithPath: CommandLine.arguments[1] + "/drive")
    var current: Int?
    func upsertEpic(_ game: EpicInstalledGame, cover: URL?) async {}
    func removeEpic(appName: String) {}
}
struct EpicSession { var accountID = "acct", displayName = "Player" }
/// One game, "game"; `listed` is the build Epic's list names and `served` the one it hands out.
actor EpicAPI {
    static let shared = EpicAPI()
    static let base = URL(string: "https://cdn.invalid")!
    var listed = "1", served = "1"
    func set(_ l: String, _ s: String? = nil) { listed = l; served = s ?? l }
    func account() -> (id: String, name: String)? { ("acct", "Player") }
    func signIn(authorizationCode: String) async throws -> EpicSession { EpicSession() }
    func signOut() {}
    func exchangeCode() async throws -> String { "" }
    func ownershipToken(namespace: String, catalogItemID: String) async throws -> Data { Data() }
    func assets() async throws -> [EpicAsset] { [EpicAsset(appName: "game", labelName: "Live", buildVersion: listed, catalogItemId: "item", namespace: "ns")] }
    func catalogItem(namespace: String, id: String) async throws -> EpicCatalogItem? {
        EpicCatalogItem(title: "Game", images: [:], attributes: ["FolderName": "Game"], isDLC: false, mainGameID: nil, categories: ["games"])
    }
    func manifestLocation(_ asset: EpicAsset) async throws -> EpicManifestLocation {
        EpicManifestLocation(manifestURLs: [], baseURLs: [Self.base], sha1: "", buildVersion: served, secrets: [:])
    }
    func manifest(_ location: EpicManifestLocation) async throws -> Data { try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1] + "/builds/" + location.buildVersion)) }
}
'''

CHECKS = r'''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
nonisolated(unsafe) var failures = 0
func require(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failures += 1 } }
@main struct Checks {
    @MainActor static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let api = EpicAPI.shared, lib = EpicLibrary.shared, fm = FileManager.default
        let folder = LibraryModel.drive.appendingPathComponent("Program Files/Epic Games/Game")
        func files() -> [String: Int] {
            var out: [String: Int] = [:]
            for case let name as String in fm.enumerator(atPath: folder.path) ?? .init() {
                let a = try! fm.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
                if a[.type] as? FileAttributeType == .typeRegular { out[name] = (a[.size] as! NSNumber).intValue }
            }
            return out
        }
        func same(_ build: String) -> Bool {
            let want = try! JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1] + "/builds/\(build).sums")))
            return Set(files().keys) == Set(want.keys) && want.allSatisfy { Data(Insecure.SHA1.hash(data: (try? Data(contentsOf: folder.appendingPathComponent($0.key))) ?? Data())).map { String(format: "%02x", $0) }.joined() == $0.value }
        }
        func settle(_ seconds: Double = 20) async { for _ in 0..<Int(seconds * 100) { if !lib.hasActiveDownload { return }; try? await Task.sleep(nanoseconds: 10_000_000) } }
        func reach(_ n: Int) async { for _ in 0..<3000 { if await CDN.shared.count >= n { try? await Task.sleep(nanoseconds: 300_000_000); return }; try? await Task.sleep(nanoseconds: 10_000_000) } }
        func state() -> String { lib.downloads["game"].map { "\($0.kind.rawValue) \($0.state)" } ?? "none" }

        if CommandLine.arguments[2] == "again" {
            // Madeira was closed in the middle of the update from build 2 to build 3.
            require(state() == "update paused", "an update Madeira was closed in the middle of comes back as paused (\(state()))")
            lib.start(); try await lib.signIn(code: "x"); await api.set("3"); await CDN.shared.hold(.max)
            lib.install("game"); await settle()
            require(state() == "none" && same("3") && lib.installed["game"]?.buildVersion == "3", "and Resume finishes it")
            exit(failures == 0 ? 0 : 1)
        }
        lib.start()
        try await lib.signIn(code: "x")

        // A pause in the middle of a big file.
        await CDN.shared.hold(28); lib.install("game"); await reach(28)
        lib.pause("game"); await settle()
        require(state() == "install paused" && lib.installed.isEmpty, "a first install pauses")
        await CDN.shared.hold(.max)
        lib.install("game"); await settle()
        let again = await CDN.shared.count
        require(state() == "none" && same("1"), "it finishes: every file is right and no temporary file is left (\(state()))")
        require(again <= 24, "a big file goes on where the pause stopped it (\(again) of 41 chunks asked for after it)")

        // A damaged start of a big file does not get in.
        try fm.removeItem(at: folder.appendingPathComponent("Paks/big.pak"))
        await CDN.shared.hold(20); lib.repair("game"); await reach(20); lib.pause("game"); await settle()
        let part = folder.appendingPathComponent("Paks/.big.pak.madeira-part")
        if let h = try? FileHandle(forUpdating: part) { try h.seek(toOffset: 5); try h.write(contentsOf: Data([1, 2, 3])); try h.close() }
        await CDN.shared.hold(.max); lib.install("game"); await settle()
        if state() != "none" { lib.install("game"); await settle() }
        require(state() == "none" && same("1"), "a damaged start is noticed and fetched again (\(state()))")

        // Stopped by the player, then a game starts and ends.
        await CDN.shared.hold(0); try fm.removeItem(at: folder.appendingPathComponent("Paks/big.pak"))
        lib.repair("game"); await reach(1)
        lib.pause("game"); lib.sessionChanged(active: true); await settle(3)
        lib.sessionChanged(active: false); await settle(1)
        require(state() == "repair paused", "a download the player paused stays paused after a game (\(state()))")
        lib.install("game"); await reach(1)
        lib.cancel("game"); lib.sessionChanged(active: true); try? await Task.sleep(nanoseconds: 500_000_000)
        lib.sessionChanged(active: false); await settle(1)
        require(state() == "none", "a download the player cancelled does not come back after a game (\(state()))")
        lib.cancel("game"); await settle(3); try? await Task.sleep(nanoseconds: 300_000_000)
        require(!files().keys.contains { $0.hasSuffix(".madeira-part") }, "a cancelled repair leaves no part of a file behind")

        // Stopped by Madeira, and wanted again before it came to its end.
        await CDN.shared.hold(0); lib.repair("game"); await reach(1)
        SteamDownloadBackground.pause(); SteamDownloadBackground.resume()
        await CDN.shared.hold(.max); await settle()
        require(state() == "none" && same("1"), "a download iOS stopped goes on although it had not come to its end (\(state()))")
        if state() != "none" { lib.install("game"); await settle() }

        // Resumed while saves are syncing.
        await CDN.shared.hold(0); try fm.removeItem(at: folder.appendingPathComponent("Paks/big.pak"))
        lib.repair("game"); await reach(1)
        lib.sessionChanged(active: true); for _ in 0..<300 where state() != "repair paused" { try? await Task.sleep(nanoseconds: 10_000_000) }
        await CDN.shared.hold(.max); lib.error = nil
        EpicCloud.shared.isBusy = true; lib.sessionChanged(active: false); EpicCloud.shared.isBusy = false
        Timer.fire(); await settle()
        require(state() == "none" && lib.error == nil && same("1"), "a download goes on after a game although saves were syncing (\(state()))")
        if state() != "none" { lib.error = nil; lib.install("game"); await settle() }

        // Repair with a newer build out. Build 2 has no old.txt.
        await api.set("2"); await lib.refreshLibrary(); lib.repair("game"); await settle()
        require(state() == "none" && same("2"), "Repair to a newer build removes what that build no longer has (\(files().keys.sorted()))")

        // Epic handed out a newer build than the list read earlier names.
        lib.uninstall("game"); try? await Task.sleep(nanoseconds: 500_000_000)
        await api.set("1"); await lib.refreshLibrary(); await api.set("1", "2")
        lib.install("game"); await settle()
        require(lib.installed["game"]?.buildVersion == "2" && !lib.updateAvailable("game"), "a game just installed offers no update to the build it has")

        // Installed again right after its uninstall, whose files are still being deleted.
        await api.set("small"); await lib.refreshLibrary()
        for d in 0..<40 {
            let sub = folder.appendingPathComponent("junk\(d)"); try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for i in 0..<1000 { fm.createFile(atPath: sub.path + "/\(i)", contents: nil) }
        }
        lib.uninstall("game"); lib.install("game"); await settle(); try? await Task.sleep(nanoseconds: 2_000_000_000)
        require(state() == "none" && same("small"), "a new install outlives the deletion of the old one (\(files().count) files)")

        // Cancelled in the middle of an update, after its first file.
        await api.set("3"); await lib.refreshLibrary(); await CDN.shared.hold(3); lib.install("game"); await reach(3)
        for _ in 0..<300 where !fm.fileExists(atPath: folder.path + "/a.dat") { try? await Task.sleep(nanoseconds: 10_000_000) }
        lib.cancel("game"); await settle(3); try? await Task.sleep(nanoseconds: 300_000_000)
#if FIXED
        require(lib.updateUnfinished("game") && lib.updateAvailable("game"), "a half-finished update that was cancelled is not started, and its page offers to finish it")
#endif
        await CDN.shared.hold(.max); lib.install("game"); await settle()
        require(state() == "none" && same("3"), "finishing it makes it whole")
        await CDN.shared.hold(0); try fm.removeItem(at: folder.appendingPathComponent("Paks/big.pak")); lib.repair("game"); await reach(1)
        lib.cancel("game"); await settle(3); try? await Task.sleep(nanoseconds: 300_000_000)
#if FIXED
        require(!lib.updateUnfinished("game"), "a cancelled repair of the same build does not lock the game")
#endif
        await CDN.shared.hold(.max); lib.repair("game"); await settle()

        // Madeira is closed in the middle of an update: the program ends here, the next run looks.
        await api.set("2"); await lib.refreshLibrary(); await CDN.shared.hold(.max); lib.install("game"); await settle()
        await api.set("3"); await lib.refreshLibrary()
        // Stopped before it replaced anything: the old build is still whole, so nothing holds Play back.
        await CDN.shared.hold(0); lib.install("game"); await reach(1); lib.pause("game"); await settle()
        let journal = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Madeira/epic-downloads/game.journal")
        require(state() == "update paused" && same("2") && !((try? String(contentsOf: journal, encoding: .utf8)) ?? "").contains("replacing"), "an update stopped before it replaced a file is not noted as half done")
        await CDN.shared.hold(3); lib.install("game"); await reach(3)
        for _ in 0..<1000 where !((try? String(contentsOf: journal, encoding: .utf8)) ?? "").contains("replacing") { try? await Task.sleep(nanoseconds: 10_000_000) }
        exit(failures == 0 ? 0 : 1)
    }
}
'''

served = {}


rng = random.Random(9)
blob3 = lambda b: ''.join(f'{x:03d}' for x in b)
num = lambda n, w: blob3(n.to_bytes(w, 'little'))
def build(name, files, folder):
    """A JSON manifest (as Legendary reads them); every file's bytes in 1 MiB chunks of their own."""
    chunks, listed = {}, []
    for path, data in files.items():
        parts = []
        for at in range(0, len(data), 1 << 20):
            piece = data[at:at + (1 << 20)]; window = piece.ljust(1 << 20, b'\0')
            guid = tuple(rng.getrandbits(32) for _ in range(4)); raw = struct.pack('<IIII', *guid); value = rng.getrandbits(64)
            packed = zlib.compress(window, 1)
            text = ''.join(f'{w:08X}' for w in guid); group = zlib.crc32(raw) % 100
            served[f'{value:016X}_{text}.chunk'] = struct.pack('<IIII', 0xB1FE3AA2, 2, 62, len(packed)) + raw + struct.pack('<QB', value, 1) + hashlib.sha1(window).digest() + b'\3' + packed
            chunks[text] = (value, hashlib.sha1(window).hexdigest(), group, 62 + len(packed))
            parts.append({'Guid': text, 'Offset': num(0, 4), 'Size': num(len(piece), 4)})
        listed.append({'Filename': path, 'FileHash': blob3(hashlib.sha1(data).digest()), 'FileChunkParts': parts})
    (folder / name).write_text(json.dumps({'ManifestFileVersion': num(13, 4), 'bIsFileData': False, 'AppNameString': 'game', 'BuildVersionString': name, 'LaunchExeString': 'game.exe',
        'FileManifestList': listed, 'ChunkHashList': {k: num(c[0], 8) for k, c in chunks.items()}, 'ChunkShaList': {k: c[1] for k, c in chunks.items()},
        'DataGroupList': {k: num(c[2], 1) for k, c in chunks.items()}, 'ChunkFilesizeList': {k: num(c[3], 8) for k, c in chunks.items()}}))
    (folder / f'{name}.sums').write_text(json.dumps({p: hashlib.sha1(d).hexdigest() for p, d in files.items()}))


gates = 0
for name, said in (('Library.swift', 'EpicLibrary.shared.updateUnfinished(app)'), ('ContentView.swift', 'EpicLibrary.shared.updateUnfinished($0)')):
    ok = said in (app / name).read_text(); gates += not ok
    print(('PASS: ' if ok else 'FAIL: ') + name + ': a start asks whether an update is unfinished (text)')
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp); (tmp / 'builds').mkdir(); (tmp / 'drive').mkdir(); (tmp / 'home').mkdir(); (tmp / 'cz').mkdir()
    big = b''.join(bytes([i]) * (1 << 19) + rng.randbytes(1 << 10) + bytes((1 << 19) - (1 << 10)) for i in range(40))
    build('1', {'game.exe': b'one' * 99, 'Paks/big.pak': big, 'old.txt': b'old'}, tmp / 'builds')
    build('2', {'game.exe': b'two' * 99, 'Paks/big.pak': big, 'new.txt': b'new'}, tmp / 'builds')
    build('3', {'game.exe': b'333' * 99, 'a.dat': b'a', 'b.dat': b'b', 'Paks/big.pak': big[::-1], 'new.txt': b'new'}, tmp / 'builds')
    build('small', {'game.exe': b'small', 'data/x.dat': b'x' * 999}, tmp / 'builds')
    (tmp / 'cz/module.modulemap').write_text('module CZ { header "z.h" link "z" export * }\n'); (tmp / 'cz/z.h').write_text('#include <zlib.h>\n')
    api = (app / 'SwiftEpic/EpicAPI.swift').read_text()
    sources = {'types': 'import Foundation\n' + api[api.index('enum EpicAPIError'):api.index('/// The Keychain item')], 'stubs': STUBS, 'checks': CHECKS}
    for name in ('EpicLibrary.swift', 'SwiftEpic/EpicDownloader.swift', 'SwiftEpic/EpicFormats.swift'):
        text = (app / name).read_text()
        for module in ('CryptoKit', 'UIKit', 'Compression'): text = text.replace(f'import {module}\n', '')
        # No free-space answer off Apple's systems: the check there is left out, as for a volume that does not say.
        if name.endswith('EpicDownloader.swift'):
            at = text.index('        guard let values = try? url.resourceValues')
            text = text[:at] + '        return nil\n' + text[text.index('    }\n', text.index('return max(important', at)):]
        sources[Path(name).stem] = text.replace('import Foundation\n', 'import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n', 1)
    for name, text in sources.items(): (tmp / f'{name}.swift').write_text(text)
    (tmp / 'cdn').mkdir()
    for name, data in served.items(): (tmp / 'cdn' / name).write_bytes(data)
    exe = tmp / 'checks'
    made = subprocess.run([SWIFTC, '-O', '-parse-as-library'] + (['-D', 'FIXED'] if 'func updateUnfinished' in (app / 'EpicLibrary.swift').read_text() else []) + ['-swift-version', '5', '-I', str(tmp / 'cz'), '-o', str(exe)] + [str(tmp / f'{n}.swift') for n in sources], capture_output=True, text=True)
    if made.returncode:
        print('FAIL: the production Epic store compiles on the host with stand-ins'); print(made.stderr[-5000:]); sys.exit(1)
    env = dict(os.environ, HOME=str(tmp / 'home'), XDG_DATA_HOME=str(tmp / 'home'), SWIFT_BACKTRACE='enable=no')
    failed = gates
    for phase in ('first', 'again'):
        run = subprocess.run([str(exe), str(tmp), phase], env=env, stdout=None if os.environ.get("VERBOSE") else subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=400)
        sys.stdout.write(run.stdout or "")
        if run.returncode not in (0, 1): print(f'FAIL: the {phase} run ended with {run.returncode}')
        failed += run.returncode != 0
    print('PASS: all Epic download checks' if not failed else 'FAILED')
    sys.exit(bool(failed))
