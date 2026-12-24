#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Host check for (steam-private-beta): a password-protected beta takes its files from Steam.

Steam answers ClientPICSPrivateBeta with the branch's depots as TEXT KeyValues (SteamKit
reads PrivateBetaCallback.DepotSection with TryReadTextBuffer). Builds the production
SteamLibraryFetcher.swift and SteamAppInfo.swift with a scripted session and lets
applyBranch pick the beta, with the text form and the binary form. Never contacts Steam.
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


stubs = r'''
import Foundation
enum SteamLog { static func trace(_ m: @autoclosure () -> String) {}; static func event(_ m: String) {} }
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    @discardableResult static func set(_ key: String, _ value: String?) -> Bool { true }
    static func flag(_ n: String, fallback: Bool = true) -> Bool { ProcessInfo.processInfo.environment[n].map { $0 != "0" } ?? fallback } }
enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { fallback } }
enum SteamOwnedLibrary { static let dlcOwnDepots = true; static let dlcEnabled = true }
'''

checks = r'''
import Foundation
var failures = 0
@MainActor func require(_ condition: Bool, _ label: String) {
    if condition { print("PASS: " + label) } else { print("FAIL: " + label); failures += 1 }
}
@MainActor final class Steam: SteamCMSession {
    var cellID: UInt32 = 0, steamID: UInt64 = 1
    var section = Data()
    func ensureConnected() async throws {}
    func awaitLicenseList(timeout: TimeInterval) async throws -> [UInt32] { [] }
    func sendAndWait(eMsg: EMsg, body: Data, responseEMsg: EMsg, timeout: TimeInterval) async throws -> SteamMessageCodec.IncomingMessage {
        var out = ProtobufEncoder()
        if eMsg == .clientCheckAppBetaPassword {
            out.writeUInt32(fieldNumber: 1, value: 1)
            var entry = ProtobufEncoder(); entry.writeString(fieldNumber: 1, value: "secret"); entry.writeString(fieldNumber: 2, value: "00ff10")
            out.writeSubmessage(fieldNumber: 4, value: entry.data)
        } else if eMsg == .clientPICSPrivateBetaRequest {
            out.writeUInt32(fieldNumber: 1, value: 1); out.writeBytes(fieldNumber: 2, value: section)
        }
        return SteamMessageCodec.IncomingMessage(eMsg: .multi, rawEMsg: 0, isProtobuf: true, header: CMsgProtoBufHeader(), body: out.data)
    }
    func sendAndWaitPICS(eMsg: EMsg, body: Data, timeout: TimeInterval) async throws -> [SteamMessageCodec.IncomingMessage] { [] }
    func callServiceMethod(method: SteamServiceMethod, body: Data, timeout: TimeInterval) async throws -> Data { Data() }
}

let product = """
"appinfo"
{
	"appid"		"9000"
	"common"	{ "name"		"Fixture"	"type"		"Game" }
	"depots"
	{
		"9001"	{ "manifests"	{ "public"	{ "gid"		"111"	"size"		"5" } } }
		"9002"	{ "manifests"	{ "public"	{ "gid"		"222"	"size"		"5" } } }
		"branches"
		{
			"public"	{ "buildid"		"1" }
			"secret"	{ "buildid"		"2"	"pwdrequired"		"1" }
		}
	}
}
"""
let depots = """
	"9001"	{ "manifests"	{ "secret"	{ "gid"		"18446744073709551000"	"size"		"7"	"download"		"6" } } }
	"9005"	{ "manifests"	{ "secret"	{ "gid"		"333" } } }
"""

@main struct Checks {
    @MainActor static func branch(_ section: Data) async -> (String, [UInt32: UInt64]) {
        let steam = Steam(); steam.section = section
        var info = SteamAppInfo.parse(appID: 9000, from: Data(product.utf8))!
        do { try await SteamLibraryFetcher(session: steam).applyBranch(&info, branch: "secret", code: "the right code") }
        catch { return ("\(error)", [:]) }
        return (info.branch, Dictionary(uniqueKeysWithValues: info.depots.map { ($0.depotID, $0.manifestID(info.branch) ?? 0) }))
    }
    @MainActor static func main() async throws {
        let wanted: [UInt32: UInt64] = [9001: 18446744073709551000, 9002: 222, 9005: 333]
        for (name, text) in [("in a named section", "\"depots\"\n{\n\(depots)}\n"), ("in a named section, zero-ended", "\"depots\"\n{\n\(depots)}\n\0"),
                             ("after an empty line", "\n\"depots\"\n{\n\(depots)}\n"), ("without a section around them", depots)] {
            let (got, manifests) = await branch(Data(text.utf8))
            require(got == "secret" && manifests == wanted, "Steam's text list, depots \(name): the beta's manifests are taken (\(got), \(manifests.count) depots)")
        }
        // The binary form: section "9001" > "manifests" > "secret" > gid as text.
        func open(_ n: String) -> Data { Data([0]) + Data(n.utf8) + Data([0]) }
        let binary = open("9001") + open("manifests") + open("secret") + Data([1]) + Data("gid\0444\0".utf8) + Data([8, 8, 8, 8])
        let (got, manifests) = await branch(binary)
        require(got == "secret" && manifests[9001] == 444, "a binary list is still read (\(got))")
        let (none, _) = await branch(Data())
        require(none.hasPrefix("betaCodeNeeded"), "no list from Steam still stops the download (\(none))")
        if failures > 0 { exit(1) }
    }
}
'''

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'stubs.swift').write_text(stubs)
    (tmp / 'checks.swift').write_text(checks)
    sources = [tmp / 'stubs.swift', tmp / 'checks.swift',
               steam / 'Proto/SteamProtoMessages.swift', steam / 'Core/SteamError.swift', steam / 'Core/SteamProtocol.swift',
               steam / 'Core/SteamMessageCodec.swift', steam / 'Core/SteamCMSession.swift',
               steam / 'Library/SteamAppInfo.swift', steam / 'Library/SteamLibraryFetcher.swift', app / 'SteamKeyValues.swift']
    exe = tmp / 'swift-checks'
    build = subprocess.run([SWIFTC, '-parse-as-library', '-swift-version', '5', '-o', str(exe)] + [str(s) for s in sources],
                           capture_output=True, text=True)
    require(build.returncode == 0, 'the production library code compiles on the host')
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
print('PASS: all Steam private beta host checks')
