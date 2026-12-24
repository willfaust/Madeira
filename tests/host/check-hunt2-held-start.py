#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-held-start: a Play that waits for JIT or Steam Cloud starts the game as it is set by then, and a Home Screen
shortcut does not start a game whose update never finished. Compiles the real waiting code (cut from ContentView.swift:
the two questions, their retries, the shortcut) with stand-ins and runs it; the game page's part is structure only.
Needs swiftc."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
content, library = [(app / f).read_text() for f in ('ContentView.swift', 'Library.swift')]
swiftc = shutil.which('swiftc') or str(Path.home() / 'sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc):
    print('SKIP: no swiftc'); sys.exit(0)


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    depth = 0
    for k in range(text.index('{', i), len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


def later(text, start):
    """The same, empty for the code before the fix."""
    return member(text, start) if start in text else ''


def guard(text, start, end='else { return }'):
    """One guard statement, whole."""
    i = text.index(start)
    return text[i:text.index(end, i) + len(end)] + '\n'


launch = member(content, 'private func launchLibraryEntry(')
dock = member(content, 'private func startDock(')
real = ''.join(member(content, f'private func {f}(') for f in
               ('launchAfterJITEnded', 'jitReadyForLaunch', 'cloudClear', 'cloudNotice', 'cloudWait', 'launchShortcut'))
real += later(content, 'private func asStored(') + later(content, 'private func asStoredForDock(')

program = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
func L(_ s: String) -> String { s }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
enum Level { case info, success, error }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String, level: Level = .info) {} }
let logStore = LogStore.shared
enum StartStopClean { static let on = true }
enum StoreDownloadSafe { static let on = true }
enum StikJITHelper { nonisolated(unsafe) static var ready = true; static let flaggedWithoutDebugger = false, noDebuggerMessage = "" }
func wine_process_is_running() -> Int32 { 0 }
/// The game's own options, applied at each start.
nonisolated(unsafe) var optionsOf = ""
enum ModInstaller { static func restoreConfigLines(_ e: LibraryEntry) {} }
enum BCDLaunch { static func applyLibrary(_ e: LibraryEntry) { optionsOf = e.resolution } }
struct LibraryEntry: Codable {
    var id = UUID(), title = "Game", resolution = "1280x720", windowsPath = "C:\\g\\g.exe"
    var desktop: Bool?, steamAppID: Int?, epicAppName: String?, gogProductID: String?, eaOfferID: String?, amazonProductID: String?, itchGameID: Int?
    var viaDock = false
}
@MainActor final class Store { func updateUnfinished(_ id: String) -> Bool { false }; var downloads: [String: Int] = [:] }
@MainActor enum EpicLibrary { static let shared = Store() }
@MainActor enum GOGLibrary { static let shared = Store() }
@MainActor enum EALibrary { static let shared = Store() }
@MainActor enum AmazonLibrary { static let shared = Store() }
@MainActor final class IntStore { var downloads: [Int: Int] = [:] }
@MainActor enum ItchLibrary { static let shared = IntStore() }
struct DockGame { let id: Int; let name: String }
@MainActor enum MadeiraDock { static let drive = 0; static func games(drive: Int) -> [DockGame] { [DockGame(id: 7, name: "Game")] } }
/// Steam Cloud: the saves are settled when the test says so.
@MainActor final class SteamOwnedLibrary {
    static let shared = SteamOwnedLibrary()
    enum CloudHold: Equatable { case syncing, stale, unchecked(String?), conflict(Int) }
    var downloads: [Int: Int] = [:], partial: Set<Int> = [], hold: CloudHold?, cloudWaitingFor: Int?
    func hasPartialDownload(_ id: Int) -> Bool { partial.contains(id) }
    func cloudHold(_ id: Int) -> CloudHold? { hold }
    func cloudCheckOnly(_ id: Int) -> Bool { false }
    func settleCloud(_ id: Int, patience: Int) async -> CloudHold? {
        cloudWaitingFor = id; defer { cloudWaitingFor = nil }
        while hold != nil { try? await Task.sleep(nanoseconds: 20_000_000) }
        return nil
    }
}
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    struct CloudNotice { enum Kind { case syncing, unchecked, conflict }; var appID: Int; var kind: Kind; var title: String; var message: String }
    var enabled = true, current: UUID?, entries: [LibraryEntry] = [], error: String?, jitNotice: String?, startingJIT: UUID?
    var cloudNotice: CloudNotice?, cloudRetry: (() -> Void)?, cloudBypass: Int?
}
@MainActor let library = LibraryModel.shared
''' + later(library, 'enum Hunt2HeldStart {') + r'''
/// ContentView is a struct with @State.
@MainActor struct Content {
    enum JITStatus { case unknown, testing }
    final class State { var launchAfterJIT: (() -> Void)?, started: LibraryEntry? }
    let state = State(), jitStatus = JITStatus.testing
    var launchAfterJIT: (() -> Void)? { get { state.launchAfterJIT } nonmutating set { state.launchAfterJIT = newValue } }
    var started: LibraryEntry? { get { state.started } nonmutating set { state.started = newValue } }
    func enableJIT() {}
    // launchLibraryEntry, startLibraryEntry and startDock: their questions are the real ones.
    func launchLibraryEntry(_ entry: LibraryEntry, again: Bool = false) {
        if let appID = entry.steamAppID, entry.viaDock { BCDLaunch.applyLibrary(entry); startDock(DockGame(id: appID, name: "Game"), compactPool: false, profile: entry); return }
        if let appID = entry.steamAppID {
''' + guard(launch, 'guard cloudClear(appID, name: entry.title') + r'''
        }
''' + guard(launch, 'guard jitReadyForLaunch(inLibrary: true, entry: entry.id, then: { startLibraryEntry') + r'''
        startLibraryEntry(entry)
    }
    func startLibraryEntry(_ entry: LibraryEntry) { started = entry }
    func startDock(_ game: DockGame, compactPool: Bool, profile: LibraryEntry? = nil) {
        let inLibrary = library.enabled
''' + guard(dock, 'guard jitReadyForLaunch(') + guard(dock, 'guard cloudClear(') + r'''
        started = profile ?? LibraryEntry(title: "no profile")
    }
''' + real.replace('private func', 'func') + r'''
}
@MainActor func run() async {
    func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    let steam = SteamOwnedLibrary.shared
    /// Play, the resolution changed on the game's page while it waits, then the wait ends.
    func play(_ entry: LibraryEntry, cloud: Bool, removed: Bool = false) async -> String? {
        let c = Content()
        library.entries = [entry]; library.cloudRetry = nil; c.started = nil
        if cloud { steam.hold = .stale; StikJITHelper.ready = true } else { steam.hold = nil; StikJITHelper.ready = false }
        c.launchLibraryEntry(entry)
        guard c.started == nil else { return "did not wait" }
        library.entries[0].resolution = "1920x1080"
        if cloud { steam.hold = nil; await wait(0.2) } else { StikJITHelper.ready = true; c.launchAfterJITEnded(started: true) }
        return c.started?.resolution
    }
    var entry = LibraryEntry()
    var got = await play(entry, cloud: false)
    check(got == "1920x1080", "jit-wait: the game starts with what was set while JIT came on (\(got ?? "not started"))")
    entry.steamAppID = 7
    got = await play(entry, cloud: true)
    check(got == "1920x1080", "cloud-wait: the same for a Steam Cloud sync (\(got ?? "not started"))")
    entry.viaDock = true
    got = await play(entry, cloud: true)
    check(got == "1920x1080" && optionsOf == "1920x1080", "dock-cloud-wait: and for a Madeira Dock start (\(got ?? "not started"))")
    got = await play(entry, cloud: false)
    check(got == "1920x1080", "dock-jit-wait (\(got ?? "not started"))")

    // Steam Cloud's question is answered once, not again when JIT is on.
    entry.viaDock = false; library.entries = [entry]; library.cloudBypass = 7; steam.hold = .conflict(1); StikJITHelper.ready = false
    let asked = Content(); asked.launchLibraryEntry(entry); StikJITHelper.ready = true; asked.launchAfterJITEnded(started: true)
    check(asked.started != nil && library.cloudNotice == nil, "Launch anyway still counts after JIT came on")
    entry.viaDock = true

    let c = Content(); StikJITHelper.ready = true; steam.hold = nil
    c.startDock(DockGame(id: 7, name: "Game"), compactPool: false)
    check(c.started?.title == "no profile", "a start from the Madeira Dock page goes on as before")

    c.started = nil; library.entries = [entry]; steam.partial = [7]
    c.launchShortcut("c:\\G\\g.exe")
    check(c.started == nil && library.error != nil, "shortcut-update: an update cut off when Madeira closed holds the shortcut, as Play on the page")
    c.started = nil; library.error = nil; steam.partial = []
    c.launchShortcut("c:\\G\\g.exe")
    check(c.started != nil && library.error == nil, "a finished game starts from its shortcut")
    exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
'''

# The game's page (SwiftUI): structure only.
page = library[library.index('var newLookPage: some View {'):library.index('var gamePageFixRow: some View')]
kept = bool(re.search(r'onChange\(of: heldStart \? Hunt2HeldStart\.stamp\(entry\) : nil\).*?model\.current == nil \{ (?:model\.save\(entry\)|savePage\(\)) \}', page, re.S)) \
    and 'if Hunt2HeldStart.on { heldStart = true }' in page
print(('PASS ' if kept else 'FAIL ') + 'page-saves (structure only): the open page saves what is changed while Play waits')

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text(program)
    exe = Path(tmp) / 'run'
    built = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', '-o', str(exe), str(src)], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-6000:]); print('FAIL build'); sys.exit(1)
    sys.exit(subprocess.run([str(exe)], timeout=120).returncode or (0 if kept else 1))
