#!/usr/bin/env python3
"""(worked-settings) The built-in table of settings that worked must have the shape the app reads.
0.3.13 to 0.3.26 carried the new table with the old reader: "[worked-settings] left out: the worked-settings table is not valid JSON".
Run from the Madeira folder: python3 tests/host/check-worked-table.py"""
import json, pathlib, re, sys

app = pathlib.Path(__file__).resolve().parents[2] / 'app/Madeira'
src = (app / 'AutoTuneCore.swift').read_text(encoding='utf8')
bad = []
def fields(name):
    m = re.search(r'struct %s: Codable, Equatable \{(.*?)\}' % name, src, re.S)
    return set(re.findall(r'\bvar (\w+):', m[1])) if m else set()
table = json.loads(re.search(r'// BEGIN worked-settings\n[^\n]*\n(.*?)\n"""#', src, re.S)[1])
if not isinstance(table, dict) or set(table) != fields('WorkedFile'): bad.append('the table is not a WorkedFile')
for e in table.get('entries', []) if isinstance(table, dict) else []:
    if set(e) != fields('Worked'): bad.append(f"{e.get('game')}: has {sorted(e)}, the app reads {sorted(fields('Worked'))}")
if 'RemoteWorked.refresh()' not in (app / 'MadeiraApp.swift').read_text(encoding='utf8'): bad.append('the app never asks for the newest table')
print('\n'.join('FAIL: ' + b for b in bad) or f"PASS: {len(table['entries'])} entries, readable by the app"); sys.exit(bool(bad))
