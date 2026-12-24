#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""(test-defaults, job L) Build-notes list of fixes, so nothing is missed in a build report.

    build/tools/build-notes-fixes.py [--steps build-0.2.NNN/steps.tsv] [--from N] [--markdown]

Prints three lists:
  1. NEW in this build: every step in steps.tsv (from step N on, default all) with its off line (column 4).
  2. TEST BUILD defaults: every catalog switch with a testDefault (ON in internal test builds, MadeiraTestBuild = 1),
     with its off line and, for ON-risky ones, why.
  3. STILL DEFAULT-OFF: every fix or diagnostic in docs/test-defaults-inventory.tsv that is off by default and NOT
     turned on in test builds (bypasses, pairings, per-game choices), with the reason.
Data: build/tools/gen-config-catalog.py OVERLAY (testDefault, testRisk) and docs/test-defaults-inventory.tsv.
"""
import argparse, csv, importlib.util, os, sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
ap = argparse.ArgumentParser()
ap.add_argument('--steps'); ap.add_argument('--from', dest='first', type=int, default=0)
ap.add_argument('--inventory', default=os.path.join(ROOT, 'docs/test-defaults-inventory.tsv'))
a = ap.parse_args()

spec = importlib.util.spec_from_file_location('gencat', os.path.join(ROOT, 'build/tools/gen-config-catalog.py'))
gen = importlib.util.module_from_spec(spec); spec.loader.exec_module(gen)

def off_line(key, on):
    """The line that undoes a test default: = 0 for a switch, = 1 for one whose test value is 0, else a value of your own."""
    if on == '0':
        return f'{key} = 1'
    if (on.isdigit() and len(on) == 1) or not on.isdigit():
        return f'{key} = 0'
    return f'{key} = <your own value> (or the normal default by removing MadeiraTestBuild)'

out = []
if a.steps:
    out.append('## New in this build (steps, with their off line)')
    with open(a.steps, encoding='utf-8') as f:
        for row in csv.reader(f, delimiter='\t'):
            if len(row) < 4 or not row[0].strip().isdigit() or int(row[0]) < a.first:
                continue
            name = row[2].split(' (')[0].split(':')[0].strip()
            out.append(f'- {row[0]} {name}: off = {row[3].strip()}')
    out.append('')

tds = sorted((k, v) for k, v in gen.OVERLAY.items() if v.get('testDefault'))
out.append(f'## Test build: {len(tds)} switches have a test default (Info.plist MadeiraTestBuild = 1; public builds: normal defaults)')
for k, v in tds:
    risk = v.get('testRisk', '')
    games = f' PER-GAME ON ({v["testGames"]})' if v.get('testGames') else ' GLOBAL ON'
    out.append(f'- {k} = {v["testDefault"]}{games}; off: {off_line(k, v["testDefault"])}' + (f'  [ON-RISKY: {risk[6:].strip(" :")}]' if risk.startswith('risky') else ''))
out.append('')

on = {k for k, _ in tds}
rest = []
if os.path.exists(a.inventory):
    with open(a.inventory, encoding='utf-8') as f:
        for r in csv.DictReader(f, delimiter='\t'):
            if r.get('default') == 'OFF' and r['key'] not in on and not r.get('test_build', '').startswith('via '):
                rest.append(r)
out.append(f'## OFF everywhere in test builds ({len(rest)}), with the reason')
for r in sorted(rest, key=lambda r: (r.get('class', ''), r['key'])):
    out.append(f'- {r["key"]} [{r.get("class", "")}]: {r.get("test_build") or r.get("reason", "")}')
pc = []
if os.path.exists(a.inventory):
    with open(a.inventory, encoding='utf-8') as f:
        pc = [r for r in csv.DictReader(f, delimiter='\t') if r.get('class') == 'pc']
if pc:
    out.append('')
    out.append('## Named fixes whose switch is not in this tree yet (add them to TEST_DEFAULTS)')
    for r in pc:
        out.append(f'- {r["key"]}: {r.get("test_build", "")}')
print('\n'.join(out))
