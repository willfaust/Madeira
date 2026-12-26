#!/usr/bin/env python3
"""asphalt-mfplay: Asphalt Legends gets mfplay.dll by itself, and only the games already listed get it besides.

Compiles the real `matches` with the real MADEIRA_OPTIN_DLLS row of TestDefaults.moreGames. SKIP without swiftc.
"""
import pathlib, re, shutil, subprocess, sys, tempfile

SOURCE = (pathlib.Path(__file__).resolve().parents[2] / 'app/Madeira/TestDefaults.swift').read_text(encoding='utf-8')
row = re.search(r'\("MADEIRA_OPTIN_DLLS", "mfplay", ([^\n]*)\),\n', SOURCE)
assert row, 'no mfplay row in moreGames'
movies = re.search(r'    static let unrealMovies = .*?\n\n', SOURCE, re.S)[0]
start = SOURCE.index('    static func matches(')
matches = SOURCE[start:SOURCE.index('\n    }\n', start) + 7]
if not shutil.which('swiftc'):
    print('SKIP: no swiftc here')
    sys.exit(0)
MAIN = f'''import Foundation
enum TestDefaults {{
{movies}    static let row = {row[1]}
{matches}}}
func check(_ ok: Bool, _ what: String) {{ print((ok ? "PASS: " : "FAIL: ") + what); if !ok {{ exit(1) }} }}
let on = {{ (exe: String, id: Int?) in TestDefaults.matches(TestDefaults.row, exe: exe, steamAppID: id) }}
check(on("common/Asphalt 9 Legends/Asphalt9_Steam_x64_rtl.exe", nil), "Asphalt Legends by its program")
check(on("start.exe", 1815780), "Asphalt Legends by its Steam number")
check(on("StateOfDecay2-Win64-Shipping.exe", nil), "a game that was already listed")
check(!on("AnotherGame.exe", 181578), "another game does not get it")
'''
with tempfile.TemporaryDirectory() as folder:
    source, program = pathlib.Path(folder, 'main.swift'), pathlib.Path(folder, 'main')
    source.write_text(MAIN, encoding='utf-8')
    subprocess.run(['swiftc', str(source), '-o', str(program)], check=True)
    sys.exit(subprocess.run([str(program)]).returncode)
