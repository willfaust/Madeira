#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-session-close: Stop on the starting screen and Quit game leave nothing running or heard behind the library.
Compiles the real stopStartToLibrary, quitToLibrary and what they call (cut from Library.swift) with stand-ins for Wine,
the sound output and the clock limits, and runs it. Needs swiftc."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

library = (Path(__file__).resolve().parents[2] / 'app/Madeira/Library.swift').read_text()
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
switch = member(library, 'enum Hunt2SessionClose {') if 'enum Hunt2SessionClose {' in library else ''
behind = member(library, 'private func closeBehind(') if 'private func closeBehind(' in library else ''

program = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
nonisolated(unsafe) var switches: [String: Bool] = [:]
struct MadeiraConfig {
    static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback }
    static func gameValue(_ k: String) -> String? { nil }
    static func get(_ k: String) -> String? { nil }
}
enum Level { case info, success, error }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String, level: Level = .info) {} }
enum LogTrail { static func ending(_ s: String) {} }
struct Report { var result: Int? }
@MainActor enum MadeiraDock { static func pollReport() -> Report { Report() } }
final class DockStartScreen: @unchecked Sendable { static let shared = DockStartScreen(); var active = false }
enum EndedSessionSurface { static func hide(reason: String, whileClosing: Bool = false) {} }
// ---- Wine, the sound output and the app
nonisolated(unsafe) var wine = false, muted = false, closes = 0, exits = 0
func wine_process_is_running() -> Int32 { wine ? 1 : 0 }
func wineserver_is_running() -> Int32 { wine ? 1 : 0 }
func winios_close_desktop() { closes += 1 }
func wine_session_quit_asked() {}
nonisolated(unsafe) var endAsked = 0
func wine_session_end_asked() { endAsked += 1 }   // launcher-wait-auto
func madeira_audio_background(_ keep: Int32, _ mute: Int32, _ halt: Int32) -> Int32 { muted = mute != 0; return 0 }
func appExits() { exits += 1; wine = false }
''' + switch + r'''
final class LibraryModel: @unchecked Sendable {
    static let shared = LibraryModel()
    static let forceCloseAfter: TimeInterval = 1, quitForceExitAfter: TimeInterval = 2.5   // 10 and 30 s in the app
    var current: Int?
    /// The close request: only a program with a window gets it.
    func requestQuit() {}
    func finish() { current = nil }
''' + member(library, 'func stopStartToLibrary()') + (member(library, 'func quitToLibrary()') + behind).replace('exit(0)', 'appExits()') + r'''
}
let model = LibraryModel.shared
func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func begin(dock: Bool = false) { model.current = 1; wine = true; muted = false; exits = 0; closes = 0; DockStartScreen.shared.active = dock }

// Stop while the game loads and has no window yet: it never gets Alt+F4 and goes on.
begin(); model.stopStartToLibrary(); wait(0.2)
check(muted, "stop-silent: Stop turns the game's sound off")
check(endAsked == 1, "launcher-wait-auto: Stop ends the wait for a launcher's programs")
wait(3)
check(exits == 1, "stop-ends: a game that goes on after Stop does not run behind the library for good")
wine = false; wait(0.8)

// Stop, and the game closes: the next one has sound, and Madeira stays.
begin(); model.stopStartToLibrary(); wait(0.3); wine = false; wait(3)
check(!muted && exits == 0, "Stop of a game that closes: sound back on, Madeira stays open")
begin(dock: true); model.stopStartToLibrary(); wait(3)
check(exits == 0 && closes >= 1, "Stop of a Madeira Dock start: its desktop is closed, Madeira is not")
wine = false; wait(0.8)

// Quit: the game takes longer than forceCloseAfter to close.
endAsked = 0
begin(); model.quitToLibrary(); wait(1.8)
check(endAsked == 1, "launcher-wait-auto: and so does Quit game")
check(muted && wine, "quit-silent: a game slow to close is not heard again behind the library")
wine = false; wait(0.8)
check(!muted && exits == 0, "Quit of a slow game: sound back on once it is gone")
begin(); model.quitToLibrary(); wait(3)
check(exits == 1, "Quit of a game that never closes: Madeira closes, as before")

// MADEIRA_ONE_SESSION_PER_RUN = 0: another game started meanwhile.
begin(); model.quitToLibrary(); wait(0.2); wine = false; wait(0.8); begin(); wait(2.2)
check(exits == 0, "next-game: the game started after Quit is not closed by the old one's limit")
wine = false; model.current = nil; wait(0.8)
begin(); model.quitToLibrary(); wait(1.8); model.current = 2; wait(0.8)
check(!muted, "next-sound: the sound comes back for the next game, whatever the old one does")
wine = false; model.current = nil; wait(0.5)

switches["MADEIRA_HUNT2_SESSION_CLOSE"] = false
begin(); model.stopStartToLibrary(); wait(3)
check(!muted && exits == 0, "switch at 0: Stop as before")
exit(failures == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text(program)
    exe = Path(tmp) / 'run'
    built = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', '-o', str(exe), str(src)], capture_output=True, text=True)
    if built.returncode:
        print(built.stderr[-4000:]); print('FAIL build'); sys.exit(1)
    sys.exit(subprocess.run([str(exe)], timeout=120).returncode)
