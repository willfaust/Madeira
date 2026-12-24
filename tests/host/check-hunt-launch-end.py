#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-launch-end: what a start leaves behind when it ends before its session. Compiles the real code (cut from
ContentView.swift, MadeiraDockView.swift, Library.swift and BackgroundRun.swift) with stand-ins, and runs it. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
content, dock, library, background = [(app / f).read_text() for f in
                                      ('ContentView.swift', 'MadeiraDockView.swift', 'Library.swift', 'BackgroundRun.swift')]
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


# The code before the fix has neither: nothing to cut then.
switch = member(library, 'enum HuntLaunchEnd {') if 'enum HuntLaunchEnd {' in library else ''
start_failed = member(dock, 'func startFailed()') if 'func startFailed()' in dock else ''
watch = member(dock, 'func watchReport()').replace('nanoseconds: 2_000_000_000', 'nanoseconds: 100_000_000')
assert '100_000_000' in watch
enable = member(content, 'private func enableJIT()').replace('private func', 'func')
ended = member(content, 'private func launchAfterJITEnded(').replace('private func', 'func')
i = content.index('LibraryModel.shared.launchFailed(reason, offerJIT: offerJIT)')
i = content.rindex('DispatchQueue.main.async {', 0, i)
pool = member(content[i:], 'DispatchQueue.main.async {')
start = content[content.index('    private func startDock(_ game'):]
fail = member(start, 'func fail(_ error: Error)')

program = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
func set(_ n: String) -> String? { getenv(n).map { String(cString: $0) } }
func L(_ s: String) -> String { s }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig { nonisolated static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
enum Level { case info, success, error }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String, level: Level = .info) {} }
let logStore = LogStore.shared
nonisolated(unsafe) var wineRuns: Int32 = 0
func wine_process_is_running() -> Int32 { wineRuns }
func wineserver_is_running() -> Int32 { wineRuns }
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    var enabled = true, current: Int?, preparing: String?, startingJIT: String?, jitFailure: String?, error: String?
    var restartNotice: String?, installsRestartReady = false
    func launchFailed(_ reason: String?, offerJIT: Bool) { current = nil }
}
@MainActor let library = LibraryModel.shared
@MainActor final class JITNetworkShortcut { static let shared = JITNetworkShortcut(); func restoreIfNeeded(_ f: () -> Void) {} }
enum StikJITHelper { nonisolated(unsafe) static var ready = false; nonisolated(unsafe) static var exeWindowAutoMB = 0 }
struct SigningStatus { static let current = SigningStatus(); let debuggable = true; let flags = 0; static let notDebuggableMessage = "" }
// ---- Madeira Dock
nonisolated(unsafe) var transfer = false      // the sign-in transfer's file
nonisolated(unsafe) var held = false          // the app's own Steam connection is closed for Dock
struct Report { var fields: [String: String] = [:]; var result: Int?; var failure: String? }
@MainActor enum MadeiraDock {
    static let drive = 0
    static func cleanup() { transfer = false; unsetenv("MADEIRA_DOCK_AUTH_FILE") }
    static func pollReport() -> Report { Report() }
}
@MainActor enum DockOffline { static func observe(_ f: [String: String]) {} }
@MainActor final class SteamOwnedLibrary { static let shared = SteamOwnedLibrary(); func dockEnded() { held = false } }
@MainActor enum DockInstallers {
    static var installsOnly = false, note: String?, script: String?, finishedAt: Date?, installsIdle = false
    static let restartWords = "", sharedLauncherSessionNames = ["LAUNCHER_LINE"]
    static func poll(drive: Int) -> String? { nil }
    static func restartNotice(_ s: String?) -> String? { s }
}
''' + switch + r'''
@MainActor final class MadeiraDockModel {
    static let shared = MadeiraDockModel()
    var status: String?
    private var watch: Task<Void, Never>?
''' + watch + start_failed + r'''
}
/// startDock's part around the session: the transfer, the session's lines, the watch.
@MainActor func dockStart() {
    transfer = true; held = true; setenv("MADEIRA_DOCK_AUTH_FILE", "x", 1)
    for n in names { setenv(n, "1", 1) }
    library.current = 1
    MadeiraDockModel.shared.watchReport()
}
let names = ["MADEIRA_DOCK_INSTALLS_SESSION", "MADEIRA_DOCK_GAME_SCM", "MADEIRA_MADSYNC_SESSION", "MADEIRA_FASTSYNC", "MADEIRA_WOW_HOLD_WINDOWS",
             "MADEIRA_WOW_HOLD_FOR", "MADEIRA_SWAP_X64_TITLE", "MADEIRA_GDI_SHARED_SECTION", "MADEIRA_JIT_IMAGE_RETIRE", "MADEIRA_IMAGE_MAP_GUARD", "LAUNCHER_LINE"]
/// runWineFullSequence's branch for a failed JIT pool, on its worker thread.
func poolFailed(dock: Bool) {
    let dockLaunch = (dock: dock, compact: false), reason: String? = "no debugger", offerJIT = true
''' + pool + r'''
}
@MainActor func dockFails() {
    let inLibrary = true
    struct E: Error {}
''' + fail + r'''
    fail(E())
}
// ---- Enable JIT
final class JITCoordinator {
    enum CoordinatorError: Error { case setupRequired(String) }
    enum Method { case builtIn; var title: String { "x" } }
    let resolvedMethod = Method.builtIn
    struct Problem { let message: String }
    var connectionProblem: Problem?, showSetup = false
    /// As enableResolved without a pairing file.
    func enable(completion: (Result<Void, Error>) -> Void) { showSetup = true; completion(.failure(CoordinatorError.setupRequired("Pair this device"))) }
}
enum JITStatus { case unknown, testing, available, unavailable }
@MainActor final class Content {
    let jitCoordinator = JITCoordinator(); var jitStatus = JITStatus.unknown; var launchAfterJIT: (() -> Void)?
    func reportJITFailure(_ m: String, fix: String?, problem: JITCoordinator.Problem?) { library.jitFailure = m; library.preparing = nil }
''' + enable + ended + r'''
}
enum Background {
''' + member(background, 'private static func minutes(').replace('private static', 'static') + r'''
}
@MainActor func run() async {
    func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    let c = Content()
    library.preparing = "Game"; library.startingJIT = "Game"; c.launchAfterJIT = {}
    c.enableJIT()
    check(c.jitCoordinator.showSetup && library.preparing == nil, "C1 the JIT setup sheet is not under the starting screen")

    dockStart(); await wait(0.25)
    poolFailed(dock: true); await wait(0.25)
    check(!held && !transfer, "C2 a Dock start without JIT memory gives the Steam connection back at once")
    let left = names.filter { set($0) != nil }
    check(left.isEmpty, "C3 its session's lines do not reach the next game" + (left.isEmpty ? "" : " (left: \(left.count))"))
    dockStart(); await wait(0.5)
    check(transfer && set("MADEIRA_DOCK_AUTH_FILE") != nil && held, "C2 the second Dock start keeps its own sign-in transfer")
    // That session runs and ends: its own watch still tidies up.
    wineRuns = 1; await wait(0.3); wineRuns = 0; await wait(1)
    check(!transfer && !held, "the watch of a session that ran tidies up at its end")

    transfer = true; held = true; setenv("MADEIRA_GDI_SHARED_SECTION", "1", 1)
    poolFailed(dock: false); await wait(0.1)
    check(transfer && held, "a library game's failed start leaves Dock's things alone")

    StikJITHelper.exeWindowAutoMB = 336
    dockFails()
    check(StikJITHelper.exeWindowAutoMB == 0, "C4 a failed Dock start's executable window does not reach the next game")

    let values = ["inf", "1e300", "nan", "-5", "20", "x"].map { Background.minutes($0, default: 10) }
    check(values.allSatisfy { Int(exactly: $0.rounded()) != nil }, "C5 background-run = inf, 1e300 or nan is a number of minutes Int() holds \(values)")
    check(values[3] == 0 && values[4] == 20 && values[5] == 10 && Background.minutes(nil, default: 60) == 60, "other values as before")
    exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
'''
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    (p / 'main.swift').write_text(program)
    b = subprocess.run([swiftc, '-swift-version', '5', '-o', str(p / 't'), str(p / 'main.swift')], capture_output=True, text=True)
    if b.returncode:
        print('FAIL does not build\n' + '\n'.join(l for l in b.stderr.split('\n') if 'error' in l)[:3000]); sys.exit(1)
    r = subprocess.run([str(p / 't')], capture_output=True, text=True, timeout=60)
    print(r.stdout, end='')
    if r.returncode < 0: print('FAIL crashed', r.stderr[-500:])
    sys.exit(1 if r.returncode else 0)
