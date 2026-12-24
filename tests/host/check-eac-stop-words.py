#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(eac-stop-words) The "<game> Stopped" box after Easy Anti-Cheat's starter gave up (exit code 60105 = 0xEAC9).

Compiles GetHelpCenter.verdict from GetHelpView.swift alone. The code texts are the ones LogTrail wrote for
Back 4 Blood and Helldivers 2 on 0.2.231 and for other programs.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
view = (root / 'app/Madeira/GetHelpView.swift').read_text(encoding='utf-8')
verdict = view[view.index('    struct StopVerdict {'):view.index('    /// (stopped-smart) A new game session started')]
source = r'''
import Foundation
func L(_ key: String) -> String { key }
enum GetHelp { static let stoppedSmart = true }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String) {} }
enum Center {
''' + verdict + r'''
}
func words(_ code: String, reason: String? = nil, seconds: Double = 31) -> Center.StopVerdict {
    Center.verdict(reason: reason, code: code, why: "it closed by itself", windowShown: true, seconds: seconds, wineCrash: false, title: "Back 4 Blood")
}
func expect(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { exit(1) } }
let eac = words("exit code 60105 (start_protected_game.exe, a program the game started)")
expect(eac.crashed && eac.words!.contains("Easy Anti-Cheat") && !eac.words!.contains("Get Help"), "60105 from a child program names Easy Anti-Cheat")
expect(words("exit code 60105").words!.contains("Easy Anti-Cheat"), "60105 from the program itself does too")
expect(!words("exit code 601051").words!.contains("Easy Anti-Cheat"), "another code that starts with the same digits does not")
expect(words("exit code 1 (game.exe, a program the game started)").words!.contains("Get Help"), "exit code 1 keeps the old words")
expect(!words("exit code 60105 (start_protected_game.exe, a program the game started)", reason: "Quit game").crashed, "no box after the player's own Quit game")
'''
if not Path(SWIFTC).exists():
    if '--require-swift' in sys.argv: sys.exit('FAIL: Swift compiler unavailable')
    print('SKIP: Swift compiler unavailable locally'); sys.exit(0)
with tempfile.TemporaryDirectory() as tmp:
    main = Path(tmp) / 'main.swift'
    main.write_text(source, encoding='utf-8')
    subprocess.run([SWIFTC, '-o', f'{tmp}/check', str(main)], check=True)
    sys.exit(subprocess.run([f'{tmp}/check']).returncode)
