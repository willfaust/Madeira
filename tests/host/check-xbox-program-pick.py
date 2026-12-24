#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_XBOX_PROGRAM_PICK: an Xbox game that was installed with the wrong program gets its own.

Runs XboxProgramPick, cut out of app/Madeira/XboxLibrary.swift, on small game folders.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
swift = shutil.which('swiftc')
if not swift:
    print('SKIP: swiftc not found'); sys.exit(0)
src = (root / 'app/Madeira/XboxLibrary.swift').read_text().replace('\r\n', '\n')
pick = src[src.index('// BEGIN xbox-program-pick'):src.index('// END xbox-program-pick')]
main = '''import Foundation
enum SteamSignIn { static func flag(_ k: String, default d: Bool) -> Bool { ProcessInfo.processInfo.environment[k].map { $0 != "0" } ?? d } }
''' + pick + '''
let a = CommandLine.arguments
var i = 1
while i + 1 < a.count { print(XboxProgramPick.program(in: URL(fileURLWithPath: a[i]), picked: a[i + 1])); i += 2 }
'''
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
with tempfile.TemporaryDirectory() as t:
    t = Path(t)
    def game(name, files, *listed, enc='utf-8'):
        d = t / name; d.mkdir()
        for f in files:
            (d / f).parent.mkdir(parents=True, exist_ok=True); (d / f).write_text('x')
        if listed:
            rows = ''.join(f'<Executable Name="{n}" Id="Game" TargetDeviceFamily="PC" />' for n in listed)
            (d / 'MicrosoftGame.Config').write_bytes(f'<Game><ExecutableList>{rows}</ExecutableList></Game>'.encode(enc))
        return str(d)
    cases = [
        (game('h2', ['F10.exe', 'Hades2.exe'], 'Hades2.exe'), 'F10.exe', 'Hades2.exe', "a pick the config does not name goes to the game's own program"),
        (game('h16', ['F10.exe', 'Hades2.exe'], 'Hades2.exe', enc='utf-16'), 'F10.exe', 'Hades2.exe', 'the same with a UTF-16 config'),
        (game('lock', ['F10.exe', 'Ship/Hades2.exe.xodusenc'], 'Ship\\Hades2.exe'), 'F10.exe', 'Ship/Hades2.exe', 'a locked program in a folder counts'),
        (game('two', ['A.exe', 'B.exe'], 'A.exe', 'B.exe'), 'B.exe', 'B.exe', 'a pick the config names stays, also when it is not the first'),
        (game('case', ['GAME.exe'], 'game.exe'), 'GAME.exe', 'GAME.exe', 'upper and lower case do not matter'),
        (game('gone', ['F10.exe'], 'Hades2.exe'), 'F10.exe', 'F10.exe', 'the named program is not there: the pick stays'),
        (game('none', ['F10.exe', 'Other.exe']), 'F10.exe', 'F10.exe', 'no config: a pick that is no helper stays'),
        (game('silk', ['UnityCrashHandler64.exe', 'Silk.exe', 'Silk_Data/x']), 'UnityCrashHandler64.exe', 'Silk.exe', 'a helper is still swapped without a config'),
    ]
    (t / 'main.swift').write_text(main)
    subprocess.run([swift, '-o', str(t / 'pick'), str(t / 'main.swift')], check=True)
    args = [x for c in cases for x in c[:2]]
    run = lambda **e: subprocess.run([str(t / 'pick'), *args], env={**os.environ, **e}, capture_output=True, text=True).stdout.split('\n')[:-1]
    for got, (_, _, want, what) in zip(run(), cases): ok(got == want, what + ('' if got == want else f' (got {got})'))
    ok(run(MADEIRA_XBOX_PROGRAM_PICK='0') == [c[1] for c in cases], 'MADEIRA_XBOX_PROGRAM_PICK = 0: every pick stays')
sys.exit(bool(bad))
