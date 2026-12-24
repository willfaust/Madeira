#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""(drg-tight-memory) RecommendedMerge.retiring: a list version that stops giving a device its small-memory lines takes
back exactly the ones an earlier version wrote. Runs the real Swift functions; SKIP without a Swift compiler."""
import re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
merge = (ROOT / 'app/Madeira/RecommendedMerge.swift').read_text(encoding='utf-8')
apply = (ROOT / 'app/Madeira/GameRecommendationsApply.swift').read_text(encoding='utf-8')
def func(src, head):
    i = src.index(head)
    return src[i:src.index('\n    }\n', i) + 7]
if not shutil.which('swiftc'):
    print('SKIP: no Swift compiler'); sys.exit(0)
swift = 'import Foundation\nenum GetHelpCore { static let autoTuneHeaderPrefix = "# Auto-tune" }\n' \
    'enum GameFixToggles { static let header = "# New fix turned on from the game page: " }\nenum MadeiraConfig { static func flag(_ n: String) -> Bool { true } }\n' \
    'enum GameRecommendations {\n' + func(apply, '    static func splitAdded(') + func(apply, '    private static func isAddedHeader(') + '}\n' \
    'enum RecommendedMerge {\n' + re.search(r'    static let marker = .*\n', merge).group(0) + func(merge, '    static func retiring(') + '}\n' + r"""
let six = ["pool = 640", "swap-mb = 8192", "swap-mode = 2"], id = "deep-rock-galactic"
func run(_ t: String, base: Bool) -> (text: String, removed: Int) { RecommendedMerge.retiring(six, id: id, versions: 2...2, fromBase: base, in: t) }
var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
let list = "# Madeira's\na = 1\npool = 640\nswap-mb = 8192\nswap-mode = 2\nmine = 3\n"
check(run(list, base: true) == ("# Madeira's\na = 1\nmine = 3\n", 3), "an edited copy of the list loses the lines, the player's stay")
check(run(list, base: false) == (list, 0), "a config the list did not write is not touched")
check(run("pool = 896\nswap-mb = 8192\n", base: true) == ("pool = 896\n", 1), "a changed value stays")
let block = "mine = 3\n# Added by Madeira: recommended settings (deep-rock-galactic#2)\nb = 1\npool = 640\nswap-mode = 2\n"
check(run(block, base: false) == ("mine = 3\n# Added by Madeira: recommended settings (deep-rock-galactic#2)\nb = 1\n", 2), "the added block loses the lines")
check(run("pool = 640\n# Added by Madeira: recommended settings (deep-rock-galactic#2)\nswap-mode = 2\n", base: false) == ("pool = 640\n", 1), "an emptied block goes, the player's own line stays")
let help = "mine = 3\n# Get Help added these on Dec 22.\npool = 640\nswap-mb = 8192\n"
check(run(help, base: true) == (help, 0), "Get Help's lines stay")
check(run(block + "# Get Help added these on Dec 22.\nswap-mb = 8192\n", base: false).removed == 2, "Get Help's lines after the block stay")
let other = "# Added by Madeira: recommended settings (grounded#2)\npool = 640\n"
check(run(other, base: false) == (other, 0), "another list's block stays")
check(run("", base: true) == ("", 0), "an empty config")
exit(bad == 0 ? 0 : 1)
"""
with tempfile.TemporaryDirectory() as d:
    f = Path(d) / 'main.swift'; f.write_text(swift, encoding='utf-8')
    b = subprocess.run(['swiftc', str(f), '-o', d + '/t'], capture_output=True, text=True)
    if b.returncode: print(b.stderr[:3000]); sys.exit(1)
    r = subprocess.run([d + '/t'], capture_output=True, text=True); print(r.stdout, end='')
    print('PASS' if r.returncode == 0 else 'FAILED'); sys.exit(r.returncode)
