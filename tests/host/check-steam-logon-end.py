#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for (steam-logon-end): a logon that was ended stays ended; never contacts Steam.

Builds the production SteamSession.swift with a stand-in connection that records every
logon it is asked to send. The logon's 20 second limit is shortened to 1.5 seconds.
  - sign out while the logon waits, sign in to another account: the first account must
    not log on again;
  - the socket closes while the logon waits: another server is tried at once, by one attempt;
  - a logon that was answered must not take down the next logon's handlers when its limit passes.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
steam = root / 'app/Madeira/SwiftSteam'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


# The gzip helper at the end of the file needs Apple's Compression; no logon uses it.
session = (steam / 'Core/SteamSession.swift').read_text()
session = 'import Observation\n' + session[:session.index('// MARK: - Data Extensions')]
session = session.replace('private func handleMessage(', 'func handleMessage(')
require(session.count('nanoseconds: 20_000_000_000)') == 1, 'the logon has one 20 second limit')
session = session.replace('nanoseconds: 20_000_000_000)', 'nanoseconds: 1_500_000_000)')

stubs = r'''
import Foundation
enum SteamLog { static func trace(_ m: @autoclosure () -> String) {}; static func event(_ m: String) {} }
enum SteamDevice { static let name = "host" }
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool {
    ProcessInfo.processInfo.environment[n].map { $0 != "0" } ?? fallback } }
enum SteamSignIn {
    nonisolated(unsafe) static var stored: (accountName: String, refreshToken: String)?
    static func credentialsForDock() -> (accountName: String, refreshToken: String)? { stored }
    static func flag(_ name: String, default fallback: Bool) -> Bool { fallback } }
actor CMServerList {}
extension Data { func gunzip(expectedSize: Int = 0) -> Data? { nil } }

/// Stand-in for the WebSocket: counts sockets and records the account of every logon.
actor SteamConnection {
    nonisolated(unsafe) static var last: SteamConnection?
    nonisolated(unsafe) static var logons: [String] = []
    nonisolated(unsafe) static var opened = 0
    private var up = false
    private var lost: ((Error?) -> Void)?
    init() { Self.last = self }
    var isConnected: Bool { up }
    func setMessageHandler(_ handler: @escaping (Data) -> Void) {}
    func setDisconnectHandler(_ handler: @escaping (Error?) -> Void) { lost = handler }
    func connect() async throws { up = true; Self.opened += 1 }
    func reconnect() async throws { up = true; Self.opened += 1 }
    func disconnect() { up = false }
    func send(_ data: Data) async throws {
        guard up else { throw SteamError.disconnected }
        for name in ["account-a", "account-b"] where data.range(of: Data(name.utf8)) != nil { Self.logons.append(name) }
    }
    /// The server closes the socket.
    func drop() { up = false; lost?(nil) }
}
'''

checks = r'''
import Foundation
var failures = 0
@MainActor func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}
func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
func wait(_ limit: Double = 5, for done: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(limit)
    while !done() { if Date() > end { return false }; await pause(0.01) }
    return true
}
/// Steam's ClientLogonResponse: OK.
@MainActor func logonOK() -> Data {
    func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    var header = CMsgProtoBufHeader(); header.steamid = 76561197960265729; header.clientSessionid = 5
    let h = header.serialize()
    return le(EMsg.clientLogonResponse.rawValue | EMsg.protoMask) + le(UInt32(h.count)) + h + Data([8, 1])
}
@MainActor func start() -> SteamSession {
    SteamConnection.logons = []; SteamConnection.opened = 0
    return SteamSession()
}
@MainActor func connecting(_ session: SteamSession) -> Task<String, Never> {
    Task { @MainActor in do { try await session.connectAndLogin(); return "ok" } catch { return "\(error)" } }
}

@main struct Checks {
    @MainActor static func main() async throws {
        // Sign out while the logon waits for its answer, then sign in to another account.
        var session = start()
        SteamSignIn.stored = ("account-a", "a-stand-in")
        var first = connecting(session)
        _ = await wait { SteamConnection.logons.count == 1 }
        session.logoff()
        SteamSignIn.stored = nil
        await pause(0.2)
        SteamSignIn.stored = ("account-b", "b-stand-in")
        var second = connecting(session)
        _ = await wait { SteamConnection.logons.contains("account-b") }
        session.handleMessage(logonOK())
        await pause(2)
        require(SteamConnection.logons == ["account-a", "account-b"],
                "after a sign-out the first account does not log on again (logons: \(SteamConnection.logons))")
        require(session.connectionState == .authenticated && session.accountName == "account-b",
                "the session stays the second account's (\(session.accountName), \(session.connectionState))")
        require(SteamConnection.opened == 2, "the second account's socket is not replaced (sockets opened: \(SteamConnection.opened))")
        session.disconnect()
        _ = await (first.value, second.value)

        // Sign out during the logon, and nothing else.
        session = start()
        SteamSignIn.stored = ("account-a", "a-stand-in")
        first = connecting(session)
        _ = await wait { SteamConnection.logons.count == 1 }
        session.logoff()
        SteamSignIn.stored = nil
        await pause(2)
        require(SteamConnection.logons.count == 1 && session.connectionState == .disconnected,
                "signed out during the logon: no logon follows (logons: \(SteamConnection.logons.count), \(session.connectionState))")
        session.disconnect()
        _ = await first.value

        // The server closes the socket before it answers the logon.
        session = start()
        SteamSignIn.stored = ("account-a", "a-stand-in")
        first = connecting(session)
        _ = await wait { SteamConnection.logons.count == 1 }
        await SteamConnection.last!.drop()
        await pause(0.3)
        require(SteamConnection.logons.count == 2, "a socket closed during the logon: the next server is tried at once (logons: \(SteamConnection.logons.count))")
        second = connecting(session)            // another part of the app asks meanwhile
        await pause(0.2)
        require(SteamConnection.logons.count <= 2, "and only by the attempt under way (logons: \(SteamConnection.logons.count))")
        session.handleMessage(logonOK())
        let outcome = await first.value
        require(outcome == "ok" && session.connectionState == .authenticated, "the logon then succeeds (\(outcome), \(session.connectionState))")
        session.disconnect()
        _ = await second.value

        // Both servers close the socket: the attempt ends, and the next one can start.
        session = start()
        first = connecting(session)
        _ = await wait { SteamConnection.logons.count == 1 }
        await SteamConnection.last!.drop()
        _ = await wait(3) { SteamConnection.logons.count == 2 }
        await SteamConnection.last!.drop()
        let failed = await first.value
        require(failed != "ok" && session.connectionState == .disconnected, "two closed sockets end the attempt (\(failed))")

        // A logon was answered; its time limit passes while a later logon waits.
        session = start()
        first = connecting(session)
        _ = await wait { SteamConnection.logons.count == 1 }
        session.handleMessage(logonOK())
        _ = await first.value
        await pause(0.9)
        session.disconnect()
        await pause(0.1)
        second = connecting(session)
        _ = await wait { SteamConnection.logons.count == 2 }
        await pause(0.9)                        // the first logon's limit is over, the second's is not
        session.handleMessage(logonOK())
        await pause(0.2)
        require(session.connectionState == .authenticated && SteamConnection.logons.count == 2,
                "an old time limit leaves the later logon's answer alone (\(session.connectionState), logons: \(SteamConnection.logons.count))")
        session.disconnect()
        _ = await second.value
        if failures > 0 { exit(1) }
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for name, text in [('session', session), ('stubs', stubs), ('checks', checks),
                       ('lan-stub', 'enum ContentDecryptor { static let maximumChunkBytes = 64 * 1024 * 1024 }\n')]:
        (tmp / f'{name}.swift').write_text(text)
    sources = [tmp / 'session.swift', tmp / 'stubs.swift', tmp / 'checks.swift', tmp / 'lan-stub.swift',
               steam / 'Proto/SteamProtoMessages.swift', steam / 'Core/SteamError.swift', steam / 'Core/SteamProtocol.swift',
               steam / 'Core/SteamMessageCodec.swift', steam / 'Core/SteamCMSession.swift', steam / 'Core/LicenseListBox.swift',
               steam / 'Content/SteamLANPeer.swift']
    exe = tmp / 'swift-checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe)] + [str(s) for s in sources],
                           capture_output=True, text=True)
    require(build.returncode == 0, 'production SteamSession.swift compiles on the host with a stand-in connection')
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
print('PASS: all Steam logon-end host checks')
