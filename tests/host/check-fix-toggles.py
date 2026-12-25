#!/usr/bin/env python3
"""fix-toggles (the maintainer, Dec 19 2026): "New fixes for this game" switches on the game page's Fixes list.
Text checks on GameFixToggles.swift, Library.swift and the catalog. Off: env.MADEIRA_FIX_TOGGLES = 0.
Optional: --manifest builds/<N>/manifest.tsv also checks every row's switch is in that build's list (in_ipa = yes)."""
import re, sys
from pathlib import Path
from targets import main_project
root = Path(__file__).resolve().parents[2]
ft = (root / 'app/Madeira/GameFixToggles.swift').read_text()
lib = (root / 'app/Madeira/Library.swift').read_text()
cat = (root / 'app/Madeira/ConfigCatalog.generated.swift').read_text()
pbx = main_project((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text())
bad = 0
def check(ok, t):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + t); bad += not ok

check('MadeiraConfig.flag("MADEIRA_FIX_TOGGLES", fallback: true)' in ft,
      'env.MADEIRA_FIX_TOGGLES: on in every build, 0 turns it off')
check(sum('GameFixToggles.swift' in l for l in pbx.splitlines()) == 4, 'GameFixToggles.swift is in the Xcode project (4 entries)')

rows = re.findall(r'Fix\(id: "([^"]+)",\s*lines: (.*?),\s*title: "([^"]+)",\s*note: "([^"]+)",\s*build: (\d+), proven: (true|false)', ft, re.S)
check(len(rows) == ft.count('Fix(id: "'), f'every table row parses ({len(rows)} rows)')
ids = [r[0] for r in rows]
check(len(ids) == len(set(ids)), 'fix ids are unique')
catkeys = set(re.findall(r'ConfigOption\(key: "([^"]+)"', cat))
man = None
if '--manifest' in sys.argv:
    mp = Path(sys.argv[sys.argv.index('--manifest') + 1])
    man = {}
    for line in mp.read_text().splitlines()[1:]:
        f = line.split('\t')
        if len(f) >= 7 and f[4] != '-': man[f[4]] = (f[3], f[6])
for fid, lines, title, note, build, proven in rows:
    pairs = re.findall(r'Line\(key: "([^"]+)", value: "([^"]+)"\)', lines) or \
            [(k, v or '1') for k, v in re.findall(r'one\("([^"]+)"(?:, "([^"]+)")?\)', lines)]
    check(bool(pairs), f'{fid}: has lines')
    for k, v in pairs:
        check(re.fullmatch(r'[A-Za-z0-9_.\-]+', k) is not None and re.fullmatch(r'[A-Za-z0-9_.\-]+', v) is not None,
              f'{fid}: safe line {k} = {v}')
    if pairs:
        check(pairs[0][0] in catkeys, f'{fid}: {pairs[0][0]} is in this build\'s catalog (else the app hides it)')
        if man is not None:
            got = man.get(pairs[0][0])
            check(got is not None and got[0] == 'yes', f'{fid}: {pairs[0][0]} is in the build list with in_ipa = yes')
            check(got is None or not got[1].startswith('on'), f'{fid}: off by default in public builds ({got[1] if got else "-"}); test-build defaults are hidden at run time')
    check(not title.endswith('.') and len(title) <= 60, f'{fid}: title is a short problem, no full stop')
    check(note.endswith('.') and len(note) <= 110, f'{fid}: note is one short sentence')
    check('env.' not in title + note and 'MADEIRA' not in title + note, f'{fid}: no switch names in the player text')

check('static func onByMadeira' in ft and '!onByMadeira(' in ft, 'a fix Madeira already turns on for this game is not shown')
check('&& inBuild($0)' in ft, 'only fixes this build has are shown')
check('GameProfile(windowsPath: windowsPath)' in ft and 'madeira.cfg' not in ft.split('// MARK: On and off')[1].replace('never madeira.cfg', ''),
      'switches write only the game\'s own config')
check('newFixesSection' in lib[lib.index('@ViewBuilder private var fixesPage'):][:400], 'section first on the Fixes page')
check('newFixesCard' in lib[lib.index('@ViewBuilder var gamePageACard'):][:300], 'card first under Play')
check('(newFixesSummary ?? fixesOnSummary)' in lib, 'Fixes row shows "N new"')
sec = lib[lib.index('@ViewBuilder private var newFixesSection'):]; sec = sec[:sec.index('private func undoSelfFix')]
check('.padItem("gx-newfix-' in sec and 'markSeen' in sec, 'each switch has a pad highlight; opening Fixes marks them seen')
check('.padItem("gp-newfix-see"' in lib, 'card button has a pad highlight')
print('FAILED: %d' % bad if bad else 'ALL PASS'); sys.exit(1 if bad else 0)
