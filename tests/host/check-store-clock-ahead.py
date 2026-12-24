#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(store-clock-ahead) A date noted while the device's clock was ahead counts as old, so store lists and Steam Cloud are asked
again. The conditions are cut out of the stores' sources and evaluated by Swift."""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
found = []
for name in ('EpicLibrary', 'GOGLibrary', 'ItchLibrary', 'SteamOwnedLibrary'):
    for line in (app / (name + '.swift')).read_text(encoding='utf-8').splitlines():
        if re.search(r'timeIntervalSince\((libraryUpdated|state\.checked) \?\? \.distantPast\)', line):
            rule = re.sub(r'/\*.*?\*/', '', line.strip())
            rule = re.sub(r'^(if|guard) (signedIn, )?', '', rule)
            rule = re.sub(r'\s*(\{.*|,)$', '', rule).replace('Self.cloudFresh', '600').replace('state.checked', 'libraryUpdated')
            found.append((name, 21600 if '3600' in rule else 600, rule))
main = 'import Foundation\nfunc say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s) }\nlet now = Date()\n'
for i, (name, limit, rule) in enumerate(found):
    main += f"""func f{i}(_ libraryUpdated: Date?) -> Bool {{ {rule} }}
say(f{i}(Date(timeIntervalSinceNow: 86400)), "{name} {i}: a date a day ahead counts as old")
say(f{i}(nil) && f{i}(Date(timeIntervalSinceNow: -{limit} - 5)) && !f{i}(Date(timeIntervalSinceNow: -{limit} + 60)) && !f{i}(Date()), "{name} {i}: old, new and missing dates count as before")
"""
with tempfile.TemporaryDirectory(prefix='store-clock-') as folder:
    file, program = Path(folder) / 'main.swift', Path(folder) / 'run'
    file.write_text(main, encoding='utf-8')
    subprocess.run([shutil.which('swiftc') or 'swiftc', '-suppress-warnings', str(file), '-o', str(program)], check=True)
    out = subprocess.run([str(program)], check=True, capture_output=True, text=True).stdout
print(out, end='')
print(('PASS: ' if len(found) == 6 else 'FAIL: ') + f'six conditions found ({len(found)})')
sys.exit('FAIL' in out or len(found) != 6)
