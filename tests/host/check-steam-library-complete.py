#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for (steam-library-complete): the library shows all owned games and only those.

Builds the production SteamSession.swift and SteamLibraryFetcher.swift with a stand-in
connection, and cuts DepotDownloader's depot key cache out of its source. Never contacts Steam.
  - an answer of which only some parts came is an error, not the whole library; a part that
    comes late gives the others their time again;
  - the idle timer leaves a connection alone that still waits for an answer;
  - expired licenses (flag 0x08, SteamKit's ELicenseFlags.Expired) are not the account's;
  - the depots an account owns, and the depot keys, are asked for again on another account.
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


session = (steam / 'Core/SteamSession.swift').read_text()
session = 'import Observation\n' + session[:session.index('// MARK: - Data Extensions')]
session = session.replace('private func handleMessage(', 'func handleMessage(')
# The idle limit in seconds: short enough to wait for here.
require(session.count('let idleTimeout: TimeInterval = 60') == 1, 'the idle limit is 60 seconds')
session = session.replace('private let idleTimeout: TimeInterval = 60', 'var idleTimeout: TimeInterval = 60')

downloader = (steam / 'Content/DepotDownloader.swift').read_text()
keys = ('import Foundation\n@MainActor final class DepotKeys {\n    let session: SteamCMSession\n'
        '    init(session: SteamCMSession) { self.session = session }\n'
        + cut(downloader, '    private var depotKeys: [UInt32: Data] = [:]', '    /// "depot|host"')
        + cut(downloader, '    private func depotKey(', '    // MARK: - Manifest Request Code').replace('private func', 'func') + '}\n')

stubs = r'''
import Foundation
enum SteamLog { static func trace(_ m: @autoclosure () -> String) {}; static func event(_ m: String) {} }
enum SteamDevice { static let name = "host" }
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { true }
    static func flag(_ n: String, fallback: Bool = true) -> Bool { ProcessInfo.processInfo.environment[n].map { $0 != "0" } ?? fallback } }
enum SteamSignIn {
    static func credentialsForDock() -> (accountName: String, refreshToken: String)? { ("account", "stand-in") }
    static func flag(_ name: String, default fallback: Bool) -> Bool { fallback } }
enum SteamOwnedLibrary { static let dlcOwnDepots = true; static let dlcEnabled = true }
enum ContentDecryptor { static let maximumChunkBytes = 64 * 1024 * 1024 }
actor CMServerList {}
extension Data { func gunzip(expectedSize: Int = 0) -> Data? { nil } }
actor SteamConnection {
    nonisolated(unsafe) static var sent = 0
    nonisolated(unsafe) static var closed = 0
    var isConnected: Bool { true }
    func setMessageHandler(_ handler: @escaping (Data) -> Void) {}
    func setDisconnectHandler(_ handler: @escaping (Error?) -> Void) {}
    func connect() async throws {}
    func reconnect() async throws {}
    func disconnect() { Self.closed += 1 }
    func send(_ data: Data) async throws { Self.sent += 1 }
}
'''

checks = r'''
import Foundation
var failures = 0
@MainActor func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}
func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
@MainActor func message(_ eMsg: UInt32, job: UInt64 = .max, body: Data) -> Data {
    func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    var header = CMsgProtoBufHeader(); header.jobidTarget = job; header.steamid = 76561197960265729; header.clientSessionid = 5
    let h = header.serialize()
    return le(eMsg | EMsg.protoMask) + le(UInt32(h.count)) + h + body
}
/// One part of a product info answer: app `app`, `more` parts to come.
@MainActor func part(_ app: UInt32, more: UInt32, job: UInt64) -> Data {
    var info = ProtobufEncoder(); info.writeUInt32(fieldNumber: 1, value: app)
    var out = ProtobufEncoder(); out.writeSubmessage(fieldNumber: 1, value: info.data); out.writeUInt32(fieldNumber: 6, value: more)
    return message(EMsg.clientPICSProductInfoResponse.rawValue, job: job, body: out.data)
}
@MainActor func license(_ package: UInt32, flags: UInt32) -> Data {
    var l = ProtobufEncoder(); l.writeUInt32(fieldNumber: 1, value: package); l.writeUInt32(fieldNumber: 7, value: flags)
    var out = ProtobufEncoder(); out.writeSubmessage(fieldNumber: 2, value: l.data); return out.data
}

/// Steam for the fetcher and the key cache: an account with its packages, depots and keys.
@MainActor final class Account: SteamCMSession {
    var cellID: UInt32 = 0
    var steamID: UInt64 = 1
    var licenses: [UInt32] = []
    var depots: [UInt32: UInt32] = [:]      // package -> depot
    var keyed: Set<UInt32> = []             // depots Steam gives this account a key for
    var productRequests = 0, keyRequests = 0
    func ensureConnected() async throws {}
    func awaitLicenseList(timeout: TimeInterval) async throws -> [UInt32] { licenses }
    private func answer(_ body: Data) -> SteamMessageCodec.IncomingMessage {
        SteamMessageCodec.IncomingMessage(eMsg: .multi, rawEMsg: 0, isProtobuf: true, header: CMsgProtoBufHeader(), body: body)
    }
    func sendAndWait(eMsg: EMsg, body: Data, responseEMsg: EMsg, timeout: TimeInterval) async throws -> SteamMessageCodec.IncomingMessage {
        guard eMsg == .clientGetDepotDecryptionKey else { return answer(Data()) }
        keyRequests += 1
        var d = ProtobufDecoder(body); var depot: UInt32 = 0
        while let tag = try d.readTag() { if tag.fieldNumber == 1 { depot = UInt32(try d.readVarint()) } else { try d.skip(wireType: tag.wireType) } }
        var out = ProtobufEncoder()
        out.writeUInt32(fieldNumber: 1, value: keyed.contains(depot) ? 1 : 15)
        out.writeUInt32(fieldNumber: 2, value: depot)
        if keyed.contains(depot) { out.writeBytes(fieldNumber: 3, value: Data(repeating: 7, count: 32)) }
        return answer(out.data)
    }
    func sendAndWaitPICS(eMsg: EMsg, body: Data, timeout: TimeInterval) async throws -> [SteamMessageCodec.IncomingMessage] {
        productRequests += 1
        var out = ProtobufEncoder()
        for p in licenses {
            var pkg = ProtobufEncoder(); pkg.writeUInt32(fieldNumber: 1, value: p)
            var vdf = Data([0]) + Data("depotids".utf8) + Data([0, 2]) + Data("0".utf8) + Data([0])
            vdf += withUnsafeBytes(of: (depots[p] ?? 0).littleEndian) { Data($0) } + Data([8, 8])
            pkg.writeBytes(fieldNumber: 5, value: vdf)
            out.writeSubmessage(fieldNumber: 3, value: pkg.data)
        }
        return [answer(out.data)]
    }
    func callServiceMethod(method: SteamServiceMethod, body: Data, timeout: TimeInterval) async throws -> Data { Data() }
}

@main struct Checks {
    @MainActor static func ask(_ session: SteamSession, timeout: TimeInterval) -> Task<String, Never> {
        Task { @MainActor in
            do {
                let parts = try await session.sendAndWaitPICS(eMsg: .clientPICSProductInfoRequest, body: Data(), timeout: timeout)
                return "\(parts.count) parts"
            } catch { return "\(error)" }
        }
    }
    @MainActor static func main() async throws {
        // Two of three parts come, then the connection is gone.
        var session = SteamSession()
        var call = ask(session, timeout: 0.4)
        await pause(0.1)
        session.handleMessage(part(10, more: 2, job: 1)); session.handleMessage(part(20, more: 1, job: 1))
        var got = await call.value
        require(got == "connectionTimeout", "an answer with a part missing is an error, not a smaller library (\(got))")

        // All parts come, the last after the first time limit.
        session = SteamSession()
        call = ask(session, timeout: 0.5)
        await pause(0.3); session.handleMessage(part(10, more: 1, job: 1))
        await pause(0.4); session.handleMessage(part(20, more: 0, job: 1))
        got = await call.value
        require(got == "2 parts", "a slow answer is waited for while its parts come in (\(got))")

        // Nothing comes: still an error in its time.
        session = SteamSession()
        got = await ask(session, timeout: 0.3).value
        require(got == "connectionTimeout", "no answer at all still ends (\(got))")

        // Logon, then the license list: one live license, one expired, one with other flags.
        session = SteamSession(); session.idleTimeout = 0.5
        SteamConnection.sent = 0; SteamConnection.closed = 0
        let logon = Task { @MainActor in try await session.ensureConnected() }
        while SteamConnection.sent < 2 { await pause(0.01) }
        session.handleMessage(message(EMsg.clientLogonResponse.rawValue, body: Data([8, 1])))
        try await logon.value
        session.handleMessage(message(EMsg.clientLicenseList.rawValue,
                                      body: Data([8, 1]) + license(100, flags: 0) + license(200, flags: 0x08) + license(300, flags: 0x200) + license(400, flags: 0x20a)))
        let packages = try await session.awaitLicenseList(timeout: 1)
        require(packages == [100, 300], "expired licenses are left out, the others stay (\(packages))")

        // Steam works on a request for longer than the idle limit.
        let slow = Task { @MainActor () -> String in
            do { return "\(try await session.callServiceMethod(method: .getOwnedGames, body: Data(), timeout: 3).count) bytes" } catch { return "\(error)" }
        }
        await pause(1.3)
        require(SteamConnection.closed == 0, "the idle limit does not close a connection that waits for an answer")
        session.handleMessage(message(EMsg.serviceMethodResponse.rawValue, job: 1, body: Data([1, 2])))
        got = await slow.value
        require(got == "2 bytes", "and its answer arrives (\(got))")
        await pause(1.3)
        require(SteamConnection.closed == 1 && session.connectionState == .disconnected, "an idle connection still closes (\(SteamConnection.closed))")

        // Account 1 owns depot 11, account 2 owns depot 22.
        let steam = Account()
        steam.licenses = [1]; steam.depots = [1: 11, 2: 22]
        let fetcher = SteamLibraryFetcher(session: steam)
        var owned = try await fetcher.ownedDepotIDs()
        require(owned == [11], "account 1 owns its depot (\(owned.sorted()))")
        _ = try await fetcher.ownedDepotIDs()
        require(steam.productRequests == 1, "and Steam is asked once for the same licenses (\(steam.productRequests))")
        steam.steamID = 2; steam.licenses = [2]
        owned = try await fetcher.ownedDepotIDs()
        require(owned == [22], "after switching accounts the depots are account 2's (\(owned.sorted()))")
        steam.licenses = [2, 1]
        owned = try await fetcher.ownedDepotIDs()
        require(owned == [11, 22], "a new license's depots count at once (\(owned.sorted()))")

        // The key of a depot only account 1 owns.
        let keys = DepotKeys(session: steam)
        steam.steamID = 1; steam.keyed = [11]
        _ = try await keys.depotKey(depotID: 11, appID: 5); _ = try await keys.depotKey(depotID: 11, appID: 5)
        require(steam.keyRequests == 1, "a key is asked for once per account (\(steam.keyRequests))")
        steam.steamID = 0
        _ = try await keys.depotKey(depotID: 11, appID: 5)
        require(steam.keyRequests == 1, "a closed connection does not drop the keys (\(steam.keyRequests))")
        steam.steamID = 2; steam.keyed = [22]
        do { _ = try await keys.depotKey(depotID: 11, appID: 5); got = "a key" } catch { got = "\(error)" }
        require(got == "depotKeyNotFound(11)", "account 2 hears from Steam that depot 11 is not its own (\(got))")
        if failures > 0 { exit(1) }
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for name, text in [('session', session), ('keys', keys), ('stubs', stubs), ('checks', checks)]:
        (tmp / f'{name}.swift').write_text(text)
    sources = [tmp / 'session.swift', tmp / 'keys.swift', tmp / 'stubs.swift', tmp / 'checks.swift',
               steam / 'Proto/SteamProtoMessages.swift', steam / 'Core/SteamError.swift', steam / 'Core/SteamProtocol.swift',
               steam / 'Core/SteamMessageCodec.swift', steam / 'Core/SteamCMSession.swift', steam / 'Core/LicenseListBox.swift',
               steam / 'Content/SteamLANPeer.swift', steam / 'Library/SteamAppInfo.swift', steam / 'Library/SteamLibraryFetcher.swift',
               app / 'SteamKeyValues.swift']
    exe = tmp / 'swift-checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe)] + [str(s) for s in sources],
                           capture_output=True, text=True)
    require(build.returncode == 0, 'the production session and library code compile on the host')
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
print('PASS: all Steam library-complete host checks')
