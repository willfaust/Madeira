#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""steam-queue-return: the Steam download queue after the background, a hand pause or cancel, and a game in which
Upload saves could not finish. The queue's own functions and SteamConnectionGate are cut out of
SteamOwnedLibrary.swift and run against small stand-ins (Steam itself, the files, iOS). No network."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/SteamOwnedLibrary.swift').read_text(encoding='utf-8')


def block(header):
    start = source.index(header)
    opening = source.index('{\n', start)
    depth, end = 1, opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end] + '\n'


run = block('    private func run(_ appID: Int) async {')
# What a download does between its start and its end is the stand-in `work`; the rest of run() is the app's own.
body = run.index('        do {\n')
done = run.index('            outcome = .completed\n')
run = run[:body] + '        do {\n            try await work(appID)\n            downloads[appID] = nil\n' + run[done:]
queue = ''.join(block(h) for h in (
    '    func sessionChanged(active running: Bool) {', '    func prepareDock() async {', '    func dockEnded() {',
    '    func reconcileSession() {', '    func pauseForBackground() {', '    func resumeAfterBackground() {',
    '    func install(_ appID: Int, library: String? = nil) {', '    func pause(_ appID: Int) {',
    '    func cancelInstall(_ appID: Int, installed: Bool) {', '    private func pump() {',
    '    enum CloudQuit: Equatable {', '    func uploadForQuit(_ appID: Int, replaceCloud: Bool = false) async {'))
state = ''.join(line + '\n' for line in source.split('\n')
                if line.startswith(('    private var restartWhenEnded', '    static var queueReturn')))
gate = block('@MainActor final class SteamConnectionGate {')

STUBS = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
nonisolated(unsafe) var switchedOff = Set<String>()
enum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { !switchedOff.contains(n) } }
enum SteamSignIn { static func flag(_ n: String, default d: Bool) -> Bool { d }
    static func message(_ e: Error) -> String { "\(e)" } }
enum SteamLog { static func event(_ s: String) {} }
func L(_ s: String) -> String { s }
enum SteamError: Error { case logonDenied(Int), contentHTTP(Int), contentRefused(Int), disconnected }
struct SteamDriveMissing: Error { let name: String }
struct SteamDownloadProgress: Equatable {}
@MainActor final class LogStore { static let shared = LogStore(); func log(_ s: String) {} }
@MainActor final class LibraryModel { static let shared = LibraryModel(); static var sessionsThisRun = 0
    var restartEntry: Int?, restartNotice: String?, current: Int? }
@MainActor final class SteamWorkshopModel { static let shared = SteamWorkshopModel(); func stopForSession() {} }
@MainActor final class GameMover { static let shared = GameMover(); var moving: UUID? }
struct DockGame { var id: Int, library = "" }
@MainActor final class SteamGamesModel { static let shared = SteamGamesModel(); var games: [DockGame] = []; func refresh() {} }
enum SteamInstallPaths { static func isManaged(library: String) -> Bool { true } }
enum SteamInstallFiles { static func delete(appID: Int, folderName: String, steamApps: URL, keepShared: Bool = true, libraries: [URL] = []) throws {} }
enum ExternalInstallTarget { static func select(existing: String?, installed: String?, requested: String?, fallback: String) -> String { fallback } }
enum ExternalDrives { static let lateDrives = true, thisDevice = "iPad"
    static func nativeURL(_ s: String, write: Bool = false) throws -> URL { URL(fileURLWithPath: "/tmp") } }
@MainActor final class SteamDownloadBackground {
    enum Outcome { case completed, failed(String), paused }
    static let shared = SteamDownloadBackground()
    /// The download iOS's own progress shows: it must be the running one.
    var shown: Int?
    func downloadStarted(appID: Int, name: String) { shown = appID }
    func downloadEnded(appID: Int, name: String, outcome: Outcome, queueEmpty: Bool) { if queueEmpty { shown = nil } }
}
struct Entry { let key: String, localSHA: Data; enum Kind { case differ, cloudOnly }; var kind = Kind.differ }
struct SteamCloudPlan { var upload: [Entry] = [], conflicts: [Entry] = [] }
struct CloudState { enum Phase: Equatable { case ready, checking, failed(String) }; var phase = Phase.ready, problem: String?, lastUpload: Int? }
struct Owned { var name = "Game", folderName = "Game" }
'''
MODEL = r'''
@MainActor final class Library {
    struct Download: Equatable { enum State: Hashable { case queued, active, paused, failed(String) }
        var state: State; var progress = SteamDownloadProgress() }
    static let enabled = true, installLibrary = "steamapps", cloudQuitEnabled = true
    var downloads: [Int: Download] = [:], error: String?, signedIn = true
    private var queue: [Int] = [], active: (id: Int, task: Task<Void, Never>)?
    var inSession = false
    var ownDownload = false   // lossless-scaling: a download for the app itself
    private var resumeAfterSession = Set<Int>(), resumeAfterBackgroundIDs = Set<Int>()
    var deleting = Set<Int>(), retargeting = Set<Int>(), cloudBusy = Set<Int>()
    var cloud: [Int: CloudState] = [:], cloudQuit: CloudQuit?
    private var cloudTakeover = false
    var targets: [Int: String] = [:]
    static var restartHintShown = true
    var connection = true
    private lazy var gate = SteamConnectionGate(close: { [unowned self] in self.connection = false }, reopen: { [unowned self] in self.connection = true })
    var sessionRunning = false
    var starts: [Int] = [], ends = 0, look: SteamCloudPlan?
    /// Every request in flight takes `slow` seconds more to end after a cancel, as an answer Steam still owes does.
    var slow = 0.0, finish = Set<Int>()
    func work(_ appID: Int) async throws {
        starts.append(appID)
        defer { ends += 1 }
        while !Task.isCancelled { if finish.contains(appID) { return }; try? await Task.sleep(nanoseconds: 5_000_000) }
        let wait = slow
        await Task.detached { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }.value
        throw CancellationError()
    }
    func game(_ id: Int) -> Owned? { Owned() }
    func library(for id: Int) -> String { "steamapps" }
    func setTarget(_ id: Int, _ s: String?) {}
    func hadFiles(_ id: Int) -> Bool { false }
    static func recordLibraries() -> [URL] { [] }
    func useOwner(of id: Int) -> String? { nil }
    func refusedForRecord(_ id: Int) -> Bool { false }
    func startTimer() {}
    func refreshPlaytime() async {}
    func handleSessionError(_ e: Error, context: String, report: Bool = true) {}
    static func reason(_ e: Error) -> String { "" }
    struct Fake { func forgetAuthorization() {} }
    let downloader = Fake()
    func checkCloud(_ id: Int) async -> SteamCloudPlan? { look }
    func upload(_ id: Int, _ e: [Entry]) async -> Bool { false }
'''
MAIN = r'''
@main struct Main {
    static func main() async { setvbuf(stdout, nil, _IONBF, 0); await go() }
    @MainActor static func go() async {
        var failed = 0
        func say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s); if !ok { failed += 1 } }
        func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        let shown = SteamDownloadBackground.shared
        func fresh() async -> Library { let l = Library(); l.slow = 0.15; l.install(1); await nap(0.03); return l }

        // Back in Madeira while the stopped download still waits for an answer.
        var l = await fresh()
        l.install(2)
        l.pauseForBackground(); l.resumeAfterBackground()
        await nap(0.4)
        let one = l.downloads[1]?.state, two = l.downloads[2]?.state
        say(Set([one, two]) == Set([.active, .queued]), "opened again at once: both downloads go on (\(String(describing: one)), \(String(describing: two)))")
        l = await fresh()
        l.pauseForBackground(); l.resumeAfterBackground(); await nap(0.4)
        say(l.downloads[1]?.state == .active && shown.shown == 1, "one download: it goes on, and iOS shows it")
        l.pauseForBackground(); await nap(0.4)
        say(l.downloads[1]?.state == .paused, "paused in the background")
        l.resumeAfterBackground(); await nap(0.05)
        say(l.downloads[1]?.state == .active, "and it goes on after a long time away")
        l.pauseForBackground(); l.resumeAfterBackground(); l.pause(1); await nap(0.4)
        say(l.downloads[1]?.state == .paused && l.starts.count == 3, "Pause just after coming back: it stays paused")

        // Stopped by iOS with Madeira on the screen, then cancelled by the player.
        l = await fresh()
        l.pauseForBackground(); await nap(0.4)
        l.cancelInstall(1, installed: false); await nap(0.05)
        l.resumeAfterBackground(); await nap(0.05)
        say(l.downloads[1] == nil && l.starts == [1], "a cancelled download does not start again by itself")
        l = await fresh()
        l.pause(1); l.pauseForBackground(); await nap(0.4); l.resumeAfterBackground(); await nap(0.05)
        say(l.downloads[1]?.state == .paused && l.starts == [1], "paused by hand, then away: it stays paused")
        l = await fresh()
        l.cancelInstall(1, installed: false); l.sessionChanged(active: true); await nap(0.4); l.sessionChanged(active: false); await nap(0.05)
        say(l.downloads[1] == nil && l.starts == [1], "cancelled just before Play: it does not start after the game")

        // A game session, as before.
        l = await fresh()
        l.install(2); l.sessionRunning = true; await l.prepareDock()
        say(!l.connection && l.inSession && l.downloads[1]?.state == .paused, "a Dock start pauses downloads and closes the connection")
        l.sessionRunning = false; l.reconcileSession()
        say(l.inSession && !l.connection, "Dock still holds the account: nothing comes back yet")
        l.dockEnded(); await nap(0.05)
        say(!l.inSession && l.connection && l.downloads[1]?.state == .active, "after the game the downloads go on")

        // Upload saves could not finish; the player goes on playing and ends the game normally.
        l = await fresh()
        l.sessionRunning = true; await l.prepareDock()
        await l.uploadForQuit(1)
        guard case .failed? = l.cloudQuit else { say(false, "the upload fails in this test"); return }
        l.reconcileSession()
        say(l.inSession, "the game still runs")
        l.sessionRunning = false; l.reconcileSession()
        say(l.inSession, "Dock still holds the account after Upload saves too")
        l.dockEnded(); await nap(0.05)
        say(!l.inSession && l.connection, "Upload saves failed, then the game ended: the library is back")
        say(l.downloads[1]?.state == .active, "and the download goes on")
        l.sessionRunning = true; await l.prepareDock()
        say(!l.connection && l.inSession, "the next Dock start closes the connection again")
        await l.uploadForQuit(1)
        say(l.connection, "and Upload saves can take it back again")

        switchedOff = ["MADEIRA_STEAM_QUEUE_RETURN"]
        l = await fresh()
        l.pauseForBackground(); l.resumeAfterBackground(); await nap(0.4)
        say(l.downloads[1]?.state == .paused, "switched off: as before")
        exit(failed == 0 ? 0 : 1)
    }
}
'''
swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swiftc:
    print('SKIP: needs swiftc'); sys.exit(0)
with tempfile.TemporaryDirectory(prefix='madeira-queue-return-') as tmp:
    tmp = Path(tmp)
    (tmp / 'q.swift').write_text(STUBS + gate + MODEL + state + queue + run + '}\n' + MAIN, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', '-j', '1', '-parse-as-library', str(tmp / 'q.swift'), '-o', str(tmp / 'q')],
                           capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-5000:]); print('FAIL: the queue code compiles'); sys.exit(1)
    ran = subprocess.run([str(tmp / 'q')], capture_output=True, text=True, timeout=120)
    print(ran.stdout, end='')
    if ran.returncode and 'FAIL' not in ran.stdout: print('FAIL: run ended with', ran.returncode, ran.stderr[-1500:])
    print('check-steam-queue-return: ' + ('PASS' if ran.returncode == 0 else 'FAILED'))
    sys.exit(1 if ran.returncode else 0)
