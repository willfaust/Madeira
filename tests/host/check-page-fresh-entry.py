#!/usr/bin/env python3
"""page-fresh-entry: a game page built a second time starts from the stored entry, so closing it cannot save an
older copy over newer settings (Launch arguments lost on 0.2.201, Dec 11 2026). Off: env.MADEIRA_PAGE_FRESH_ENTRY = 0."""
import sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
lib = (root / 'app/Madeira/Library.swift').read_text()
bad = 0
def check(ok, t):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + t); bad += not ok
check('static let on = MadeiraConfig.flag("MADEIRA_PAGE_FRESH_ENTRY")' in lib, 'env.MADEIRA_PAGE_FRESH_ENTRY, default on')
check('if let entry = lookGameEntry(id) {' in lib and 'if let entry = lookGames[id] ?? model.entries' not in lib,
      'the pushed game page takes its entry from lookGameEntry')
f = lib[lib.index('private func lookGameEntry('):]; f = f[:f.index('/// The store game picked in Search')]
check('guard PageFreshEntry.on, var stored = model.entries.first(where: { $0.id == id }) else' in f, 'stored entry first when the switch is on')
check('return listed ?? model.entries.first(where: { $0.id == id })' in f, 'off, or not stored yet: the list copy first, as before')
check('stored.relativePath = listed.relativePath' in f, 'the folder stays the list\'s (a store game follows where the store has it)')
catp = root / 'build/tools/gen-config-catalog.py'
if catp.exists(): check('"env.MADEIRA_PAGE_FRESH_ENTRY": {' in catp.read_text(), 'catalog entry')
else: print('SKIP: build/tools/gen-config-catalog.py not in this tree')
print('FAILED' if bad else 'OK'); sys.exit(1 if bad else 0)
