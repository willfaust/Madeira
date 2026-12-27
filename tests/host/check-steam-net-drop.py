#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for (steam-net-drop): a chunk waits for a lost network to come back.

Cuts DepotDownloader's fetchChunk, write and ContentHostHealth out of the source and runs
them with a stand-in download that fails the way URLSession does while the device has no
network (at once, with -1009). No request leaves the machine; the file writes are real.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
source = (root / 'app/Madeira/SwiftSteam/Content/DepotDownloader.swift').read_text()
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


def block(signature):
    start = source.index(signature)
    brace = source.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


require(source.count('Self.fetchChunk(chunk, plan: plan') == 2 and source.count('offlineWaits: waits)') == 2,
        'game downloads and Workshop downloads both pass the switch on')
helpers = '\n'.join(block(s) for s in ('private nonisolated static func fetchChunk(', 'private nonisolated static func failureReason(',
                                       'private nonisolated static func write('))
# What the switch turns off, as a parameter; the base has no such parameter.
off = ', offlineWaits: 0' if 'offlineWaits: Int' in helpers else ''
fixture = r'''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
enum SteamError: Error { case chunkDownloadFailed(String), chunkDecodeFailed(String), checksumMismatch, contentHTTP(Int) }
enum SteamLog { static func trace(_ text: @autoclosure () -> String) {}; static func event(_ text: String) {} }
struct SteamPeerChunkSource { let host = ""; var failures = 0; let allowsMissing = true; var missing = 0
    func serves(_ d: UInt32) -> Bool { false }; func recordFailure() -> Bool { false }; func recordMissing() -> Bool { false } }
struct DepotManifest: Sendable { struct ChunkEntry: Sendable { var shaHex = "fixture"; var crc: UInt32 = 0; var uncompressedSize: UInt32 = 16; var offset: UInt64 = 0 } }
enum ContentDecryptor { static func processChunk(encryptedData: Data, depotKey: Data, expectedCRC: UInt32, expectedSize: Int) throws -> Data { encryptedData } }
''' + block('final class ContentHostHealth:') + '\nenum Harness {\n' + block('struct DepotPlan:') + '\n' + helpers + r'''
    private static func fetchChunkFromPeer(_ c: DepotManifest.ChunkEntry, plan: DepotPlan, peer: SteamPeerChunkSource, path: String) async throws {}
    private static func peerFailure(_ error: Error) -> String { "" }
    private struct PeerLacksChunk: Error { let result: UInt32 }
    nonisolated(unsafe) static var backAt = Date.distantPast
    nonisolated(unsafe) static var failure: [String: URLError.Code] = [:]
    nonisolated(unsafe) static var asked: [String] = []
    private static func download(_ url: String) async throws -> Data {
        asked.append(url)
        for (host, code) in failure where url.hasPrefix(host) { throw URLError(code) }
        if Date() < backAt { throw URLError(.notConnectedToInternet) }
        return Data(repeating: 0x73, count: 16)
    }
    /// Seconds until it ended, and how.
    static func fetch(_ path: String, _ health: ContentHostHealth = ContentHostHealth(), waits: Bool = true) async -> (String, Double) {
        asked = []
        let plan = DepotPlan(depotID: 1, manifestGID: 1, key: Data(), manifest: DepotManifest(), hosts: ["https://a", "https://b"], auth: [:],
                             declaredSize: 16, health: health, installURL: URL(fileURLWithPath: "/tmp"))
        let start = Date()
        do {
            if waits { try await fetchChunk(DepotManifest.ChunkEntry(), plan: plan, path: path, attempts: 5, seed: 0) }
            else { try await fetchChunk(DepotManifest.ChunkEntry(), plan: plan, path: path, attempts: 5, seed: 0OFF) }
            return ("ok", Date().timeIntervalSince(start))
        } catch { return (error is CancellationError ? "cancelled" : "failed", Date().timeIntervalSince(start)) }
    }
}
@main struct Main {
    static func main() async throws {
        var failures = 0
        func require(_ ok: Bool, _ text: String) { print((ok ? "PASS: " : "FAIL: ") + text); if !ok { failures += 1 } }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("net-drop-\(getpid())")
        defer { try? FileManager.default.removeItem(at: file) }
        func empty() throws { try Data(repeating: 0, count: 16).write(to: file) }

        try empty()
        Harness.backAt = Date().addingTimeInterval(7)
        let health = ContentHostHealth()
        var (got, seconds) = await Harness.fetch(file.path, health)
        let bytes = try Data(contentsOf: file)
        require(got == "ok" && bytes == Data(repeating: 0x73, count: 16), "Wi-Fi gone for 7 seconds: the chunk still arrives (\(got) after \(Int(seconds)) s)")
        require(health.order(["https://a", "https://b"], seed: 0) == ["https://a", "https://b"], "and no content server is blamed for it")

        Harness.backAt = Date().addingTimeInterval(30)
        let task = Task { await Harness.fetch(file.path) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        task.cancel()
        let cancelled = await task.value
        require(cancelled.0 == "cancelled" && cancelled.1 < 2, "Cancel ends the wait at once (\(cancelled.0) after \(Int(cancelled.1)) s)")

        Harness.backAt = Date().addingTimeInterval(7)
        (got, seconds) = await Harness.fetch(file.path, waits: false)
        require(got == "failed" && seconds < 6, "switched off: it fails after about four seconds (\(got) after \(Int(seconds)) s)")

        Harness.backAt = .distantPast
        Harness.failure = ["https://a": .cannotFindHost]
        (got, seconds) = await Harness.fetch(file.path)
        require(got == "ok" && Harness.asked.count == 2 && Harness.asked[1].hasPrefix("https://b"), "one server that cannot be found: the next one is asked")
        Harness.failure = ["https://a": .timedOut, "https://b": .badServerResponse]
        (got, seconds) = await Harness.fetch(file.path)
        require(got == "failed" && Harness.asked.count == 5, "servers that fail with a network still end it after five attempts (\(Harness.asked.count))")
        if failures > 0 { exit(1) }
    }
}
'''
fixture = fixture.replace('seed: 0OFF)', f'seed: 0{off})')
with tempfile.TemporaryDirectory() as tmp:
    src, exe = Path(tmp) / 'checks.swift', Path(tmp) / 'swift-checks'
    src.write_text(fixture)
    build = subprocess.run([SWIFTC, '-swift-version', '5', '-parse-as-library', str(src), '-o', str(exe)], capture_output=True, text=True)
    require(build.returncode == 0, 'the production chunk download compiles on the host')
    if build.returncode:
        sys.stdout.write(build.stderr[-6000:])
    else:
        run = subprocess.run([str(exe)], env=dict(os.environ, SWIFT_BACKTRACE='enable=no'), capture_output=True, text=True, timeout=120)
        sys.stdout.write(run.stdout)
        if run.returncode:
            sys.stdout.write(run.stderr[-3000:])
        require(run.returncode == 0, 'Swift checks exit cleanly')

if failures:
    print(f'FAILURES: {failures}')
    sys.exit(1)
print('PASS: all Steam network-drop host checks')
