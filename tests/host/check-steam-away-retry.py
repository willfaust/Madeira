#!/usr/bin/env python3
"""Steam's list, asked for while Madeira went to the background (steam-away-retry).

The real SteamOwnedLibrary.refreshLibrary and askAgain, run with stand-ins. Needs swiftc.
"""
import re, subprocess, sys, tempfile
from pathlib import Path

src = (Path(__file__).resolve().parents[2] / 'app/Madeira/SteamOwnedLibrary.swift').read_text(encoding='utf-8')
if 'MADEIRA_STEAM_AWAY_RETRY' not in src:
    print('FAIL: the fix is not in this source'); sys.exit(1)


def block(head):
    i = src.index(head); j = src.index('{', src.index(')', i)); d = 0
    for k in range(j, len(src)):
        d += {'{': 1, '}': -1}.get(src[k], 0)
        if d == 0:
            return src[i:k + 1] + '\n'


observer = 'UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in\n            MainActor.assumeIsolated { self?.timesAway += 1 }'
if observer not in src:
    print('FAIL: going to the background is not counted'); sys.exit(1)
swift = r'''
import Foundation
enum MadeiraConfig { static func flag(_ k: String) -> Bool { !CommandLine.arguments.contains(k) } }
enum SteamError: Error { case connectionTimeout, logonDenied(Int); static let signInExpiredCodes = [5] }
enum SteamLog { static func event(_ s: String) { print("   ", s) } }
enum SteamSignIn { static let accountName = "x" }
struct Kind { var isPlayable = true }
struct SteamAppInfo { var appID: UInt32 = 1; var type = Kind(); var installableOnWindows = true }
struct SteamOwnedGame { var name = "g"; init(_ a: SteamAppInfo, ownedDLC: [UInt32: SteamAppInfo], licensedDepots: Set<UInt32>) {} }
@MainActor final class LosslessSetupModel { static let shared = LosslessSetupModel(); func renewIfDue() {} }
@MainActor final class Fetcher {
    var asks = 0; var ownedDLC: [SteamAppInfo] = []; var licensedDepots: Set<UInt32> = []; var next: (Int) throws -> Void = { _ in }
    func fetchOwnedApps() async throws -> [SteamAppInfo] { asks += 1; try next(asks); return [SteamAppInfo()] }
    func fetchAppInfos(appIDs: [UInt32]) async throws -> [SteamAppInfo] { [] }
}
@MainActor final class Library {
    static let enabled = true, dlcEnabled = false, licensedSize = true
    var signedIn = true, refreshing = false, inSession = false
    var libraryUpdated: Date?, lastLibraryRefreshAttempt: Date?, libraryUnreachable: Date?, cachedAccount: String?
    var owned: [SteamOwnedGame] = [], timesAway = 0, alerts = 0
    let fetcher = Fetcher()
    func freeApps() -> [UInt32] { [] }
    static func accountKey(_ s: String) -> String? { s }
    static func reason(_ e: Error) -> String { "timeout" }
    func writeCache() {}
    func reloadOtherAccounts() {}
    func refreshPlaytime() async {}
    func handleSessionError(_ e: Error, context: String, report: Bool) { if report { alerts += 1 } }
''' + block('    nonisolated static func askAgain(') + block('    func refreshLibrary(interactive') + r'''}
@main struct T {
    @MainActor static func main() async {
        var bad = 0
        func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
        var l = Library()
        l.fetcher.next = { [unowned l] n in if n == 1 { l.timesAway += 1; throw SteamError.connectionTimeout } }
        await l.refreshLibrary()
        expect(l.fetcher.asks == 2 && l.libraryUnreachable == nil && l.alerts == 0 && l.owned.count == 1 && !l.refreshing, "cut off in the background: asked once more, no notice")
        l = Library(); l.fetcher.next = { [unowned l] _ in l.timesAway += 1; throw SteamError.connectionTimeout }
        await l.refreshLibrary()
        expect(l.fetcher.asks == 2 && l.libraryUnreachable != nil && l.alerts == 1 && !l.refreshing, "still no answer: says so, never asks a third time")
        l = Library(); l.fetcher.next = { _ in throw SteamError.connectionTimeout }
        await l.refreshLibrary()
        expect(l.fetcher.asks == 1 && l.libraryUnreachable != nil, "a timeout with Madeira in front: as before")
        l = Library(); l.fetcher.next = { [unowned l] _ in l.timesAway += 1; throw SteamError.logonDenied(5) }
        await l.refreshLibrary()
        expect(l.fetcher.asks == 1 && l.libraryUnreachable == nil, "a sign-in that ran out: as before")
        exit(bad == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    f = Path(tmp) / 't.swift'; f.write_text(swift)
    subprocess.run(['swiftc', '-parse-as-library', str(f), '-o', f'{tmp}/t'], check=True)
    ok = subprocess.run([f'{tmp}/t']).returncode == 0
    off = subprocess.run([f'{tmp}/t', 'MADEIRA_STEAM_AWAY_RETRY'], capture_output=True, text=True)
    print('PASS: switched off, the notice comes as in 0.3.29' if off.returncode else 'FAIL: the switch does nothing')
print('check-steam-away-retry:', 'PASS' if ok and off.returncode else 'FAIL')
sys.exit(0 if ok and off.returncode else 1)
