#!/usr/bin/env python3
# present-once (Dec 25 2026): a sheet or file picker on a Section is attached to every row, the header and the
# footer, and the first one shown closes by itself (Apple forums thread 750695), so Choose a File and Install were
# needed twice on the Mods page. They go on the row that opens them. Source checks only.
from pathlib import Path
import re, sys
app = Path(__file__).resolve().parents[2] / 'app' / 'Madeira'
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what); failed |= not ok
def indent(line): return len(line) - len(line.lstrip())
PRESENTS = re.compile(r'\.(sheet|fileImporter|fileExporter|fullScreenCover|photosPicker)\(')
def on_sections(text):
    lines, found = text.split('\n'), []
    for i, line in enumerate(lines):
        if not PRESENTS.match(line.strip()): continue
        j = i - 1   # up to what the chain of modifiers hangs on
        while j >= 0 and (not lines[j].strip() or indent(lines[j]) > indent(line) or lines[j].strip()[0] in '.})#/'): j -= 1
        if re.match(r'Section\b', lines[j].strip()): found.append(i + 1)
    return found
example = 'List {\n    Section {\n        Text("a")\n    } header: { Text("b") }\n    .sheet(isPresented: $a) {\n    }\n}\n'
check(on_sections(example) == [5], 'the scan sees a sheet on a Section')
bad = [f'{f.name}:{n}' for f in sorted(app.glob('*.swift')) for n in on_sections(f.read_text(encoding='utf-8'))]
check(not bad, 'no sheet or file picker sits on a Section' + (': ' + ', '.join(bad) if bad else ''))
src = {f.name: f.read_text(encoding='utf-8') for f in app.glob('*.swift')}
check('static let on = MadeiraConfig.flag("MADEIRA_PRESENT_ONCE")' in src['PadHighlight.swift'], 'off switch')
for name, rows in {'ModsView.swift': 2, 'WCPSection.swift': 1, 'BulkGameActions.swift': 1, 'ItchGames.swift': 1, 'ObeliskLinux.swift': 1,
                   'Library.swift': 2, 'SavesAndShortcuts.swift': 2, 'ExternalDrives.swift': 2, 'TouchControlPresets.swift': 1}.items():
    s = src[name]
    check(s.count('.presents(PresentOnce.on) {') == rows and '.presents(!PresentOnce.on) {' in s, f'{name}: on the row, on the Section only with the switch off')
mods = src['ModsView.swift']
check('addSheets($0, for: .file)' in mods and 'addSheets($0, for: .folder)' in mods, 'each Add a Mod row carries its own sheets')
check('.presents(PresentOnce.on && page == .drives) { $0.batchMoveDialogs() }' in src['SettingsPages.swift']
      and 'drivesSection.presents(!PresentOnce.on) { $0.batchMoveDialogs() }' in src['ExternalDrives.swift'], 'the Move Games dialogs are on the page once')
print('check-present-once: ' + ('FAIL' if failed else 'OK')); sys.exit(1 if failed else 0)
