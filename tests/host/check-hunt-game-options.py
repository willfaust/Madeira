#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-game-options: Game details > Settings files, two cases (env.MADEIRA_HUNT_GAME_OPTIONS).

Runs the real model parts of GameIniFiles.swift and UnityPlayerPrefs.swift. The registry key names come from Wine's
own dump_strW (wine/server/unicode.c), cut out and compiled here.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
model = lambda name: (app / name).read_text(encoding='utf-8').split('// MARK: Views')[0].replace('import SwiftUI\n', '').replace('import UniformTypeIdentifiers\n', '')
ini, unity = model('GameIniFiles.swift'), model('UnityPlayerPrefs.swift')
failures = 0


def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


MAIN = r'''
import Foundation
if CommandLine.arguments.contains("off") { GameOptionsFix.on = false }
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
// The text field sends every step of the typing.
func type(_ text: String, _ steps: [String]) -> (line: String, doc: IniDocument) {
    var doc = IniDocument(text: text + "\n", cfgLines: true)
    for step in steps { doc.set(line: 0, to: step) }
    return (doc.lines[0], doc)
}
let a = type("fps_max 300", ["30", "3", "", "6", "60"])
check(a.line == "fps_max 60" && a.doc.settings[0].value == "60", "retype: a value deleted and typed again is written (got: \(a.line))")
let b = type("fps_max 300 // limit", ["", "1", "14", "144"])
check(b.line == "fps_max 144 // limit", "retype: and with a comment behind it (got: \(b.line))")
let c = type("seta r_mode \"4\"", ["", "5"])
check(c.line == "seta r_mode \"5\"", "retype: a quoted value keeps its quotes")
let d = type("name Bob", ["Bob ", "Bob S"])
check(d.line == "name \"Bob S\"", "retype: a value with a space gets quotes")
let e = type("fps_max 300", [""])
let again = IniDocument(text: e.line + "\n", cfgLines: true)
check(again.settings.first?.key == "fps_max", "retype: a file saved with the value deleted still shows the setting")
check(type("volume = 5", ["", "7"]).line == "volume =7", "retype: name = value lines are as before")

for (i, name) in [("Société", "Café Bébé™"), ("ゲーム会社", "物語2"), ("A [B]", "C\\D"), ("Plain Co", "Game 1")].enumerated() {
    let key = CommandLine.arguments[1 + i]             // as Wine's dump_strW wrote it
    let reg = "WINE REGISTRY Version 2\n\n[\(key)] 1730000000\n#time=1\n\"Screenmanager Resolution Width_h182942802\"=dword:00000500\n"
    let found = UnityPlayerPrefs.values(in: reg, key: UnityPlayerPrefs.keyName(company: name.0, product: name.1))
    check(found?.first?.shown == "1280", "registry-name: the options of \(name.0) / \(name.1) are found")
}
'''
C_MAIN = r'''
#include <stdio.h>
#include <string.h>
#include <ctype.h>
typedef unsigned short WCHAR; typedef unsigned int data_size_t;
DUMP
int main(int c, char **v) {      /* UTF-16LE words as hex, one key part per argument */
    for (int i = 1; i < c; i++) {
        WCHAR w[256]; int n = 0; unsigned x;
        for (char *p = v[i]; sscanf(p, "%4x", &x) == 1; p += 4) w[n++] = x;
        if (i > 1) printf("\\\\");
        dump_strW(w, n * 2, stdout, "[]");
    }
    return 0;
}
'''
swiftc, cc = shutil.which('swiftc'), shutil.which('cc') or shutil.which('gcc') or shutil.which('clang')
if not swiftc or not cc:
    print('FAIL: needs swiftc and a C compiler'); sys.exit(1)
with tempfile.TemporaryDirectory(prefix='hunt-options-') as directory:
    d = Path(directory)
    wine = root / 'wine/server/unicode.c'          # not on disk in a sparse checkout: from git then
    source = wine.read_text(encoding='utf-8') if wine.exists() else subprocess.run(
        ['git', '-C', str(root), 'show', 'HEAD:wine/server/unicode.c'], capture_output=True, text=True, check=True).stdout
    dump = source[source.index('int dump_strW('):]
    (d / 'dump.c').write_text(C_MAIN.replace('DUMP', dump[:dump.index('\n}\n') + 3]))
    subprocess.run([cc, str(d / 'dump.c'), '-o', str(d / 'dump')], check=True)
    keys = []
    for company, product in (('Société', 'Café Bébé™'), ('ゲーム会社', '物語2'), ('A [B]', 'C\\D'), ('Plain Co', 'Game 1')):
        words = [''.join(f'{int.from_bytes(raw[i:i + 2], "little"):04x}' for i in range(0, len(raw), 2))
                 for raw in (p.encode('utf-16-le') for p in ('Software', company, product))]
        keys.append(subprocess.run([str(d / 'dump'), *words], capture_output=True, text=True, check=True).stdout)
    if 'enum GameOptionsFix' not in ini:
        ini += 'enum GameOptionsFix { static var on = true }\n'
    for name, text in (('Ini.swift', ini), ('Unity.swift', unity), ('main.swift', MAIN)):
        (d / name).write_text(text, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', *(str(d / n) for n in ('Ini.swift', 'Unity.swift', 'main.swift')), '-o', str(d / 'run')], capture_output=True, text=True)
    check(built.returncode == 0, 'the real model parts compile' + ('' if built.returncode == 0 else '\n' + built.stderr[-3000:]))
    if built.returncode == 0:
        run = subprocess.run([str(d / 'run'), *keys], capture_output=True, text=True, timeout=60)
        for line in run.stdout.splitlines():
            check(line.startswith('PASS: '), line[6:])
        check(run.returncode == 0, 'it ran to the end ' + run.stderr[-500:])
        off = subprocess.run([str(d / 'run'), *keys, 'off'], capture_output=True, text=True, timeout=60).stdout
        names = {line[6:].split(':')[0] for line in off.splitlines() if line.startswith('FAIL: ')}
        check(names == {'retype', 'registry-name'}, f'switch at 0: the old behaviour {sorted(names)}')
for name in ('GameIniFiles.swift', 'UnityPlayerPrefs.swift'):
    check('GameOptionsFix.on = MadeiraConfig.flag("MADEIRA_HUNT_GAME_OPTIONS")' in (app / name).read_text(encoding='utf-8'), f'structure only: {name} reads the switch when its page opens')
print('FAILED' if failures else 'ALL PASS', failures)
sys.exit(1 if failures else 0)
