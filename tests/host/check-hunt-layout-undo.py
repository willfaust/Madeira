#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-layout-undo: Controller Layouts' Undo and the saved layout the game used. Compiles the real apply and undo of
LayoutShare.swift with a small library entry. Needs swiftc."""
from pathlib import Path
import os, subprocess, sys, tempfile

src = (Path(__file__).resolve().parents[2] / 'app/Madeira/LayoutShare.swift').read_text()


def member(text, start):
    """One brace-matched member."""
    i = text.index(start)
    j = text.index('{', i)
    depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if depth == 0:
            return text[i:k + 1] + '\n'
    raise AssertionError(start)


def optional(text, start):      # absent before the fix
    return member(text, start) if start in text else ''


code = r'''
import Foundation
#if canImport(Glibc)
import Glibc
#endif
setvbuf(stdout, nil, _IONBF, 0)
nonisolated(unsafe) var failures = 0, switches: [String: Bool] = [:]
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
struct MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { switches[k] ?? fallback } }
class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ s: String) {} }
struct LibraryEntry: Codable {
    var title = "Game", windowsPath = "C:\\game.exe", steamAppID: Int?, config = "mine"
    var touchControls: Bool? = true, controls: [Int]?, zones: [Int]?, controllerMode: String?, controlLayout: String?
    func validate() throws {}
}
enum CommunityLayouts {
    nonisolated(unsafe) static var kept: [String: Data] = [:]
    static func undoData(_ p: String) -> Data? { kept[p] }
    static func setUndoData(_ d: Data?, _ p: String) { kept[p] = d }
    static func setPendingVote(_ v: (id: String, title: String)?, _ p: String) {}
}
''' + optional(src, 'enum HuntLayoutUndo {') + member(src, 'struct ControlLayout {') + 'extension ControlLayout {\n' \
    + member(src, 'func apply(to entry: inout LibraryEntry) throws {') + member(src, 'static func undo(_ entry: inout LibraryEntry) throws {') + '}\n' + r'''
func shared(_ n: Int) -> ControlLayout { ControlLayout(title: "Game", steamAppID: nil, device: "phone", appVersion: nil, fields: ["controls": [n], "zones": [n]]) }
func game(_ link: String?) -> LibraryEntry { var e = LibraryEntry(); e.controls = [1, 2]; e.zones = [3]; e.controlLayout = link; return e }

var e = game("custom-1")
try shared(9).apply(to: &e)
check(e.controls == [9] && e.controlLayout == nil && e.config == "mine", "apply: the shared controls, on no saved layout")
try ControlLayout.undo(&e)
check(e.controls == [1, 2] && e.zones == [3] && e.config == "mine", "undo: the controls are back")
check(e.controlLayout == "custom-1", "D7 undo: the game is on its saved layout again")
check(CommunityLayouts.undoData(e.windowsPath) == nil, "undo: used up")

e = game(nil); try shared(9).apply(to: &e); try ControlLayout.undo(&e)
check(e.controls == [1, 2] && e.controlLayout == nil, "undo: a game's own controls stay its own")
e = game(nil); try shared(9).apply(to: &e); e.controls = [7]; e.controlLayout = "custom-2"; try ControlLayout.undo(&e)
check(e.controls == [1, 2] && e.controlLayout == nil, "D7 undo: a layout picked in between does not keep the game")
e = game("custom-1"); try shared(8).apply(to: &e); try shared(9).apply(to: &e); try ControlLayout.undo(&e)
check(e.controls == [8] && e.controlLayout == nil, "undo: one step back after two shared layouts")

// Undo data an earlier Madeira kept has no layout in it.
e = game("custom-1"); CommunityLayouts.setUndoData(try JSONSerialization.data(withJSONObject: ["controls": [5]]), e.windowsPath); try ControlLayout.undo(&e)
check(e.controls == [5] && e.controlLayout == "custom-1", "undo: data kept by an earlier Madeira works as before")
switches["MADEIRA_HUNT_LAYOUT_UNDO"] = false
e = game("custom-1"); try shared(9).apply(to: &e); try ControlLayout.undo(&e)
check(e.controls == [1, 2] && e.controlLayout == nil, "switched off: as before")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix='madeira-hunt-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text(code)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '5', '-suppress-warnings', str(main), '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
