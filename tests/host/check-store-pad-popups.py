#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(store-pad-popups) With a controller, the stores' questions, errors and sheets are layers of their own.

STRUCTURE ONLY: SwiftUI's presentations do not run on the host. Every state that shows a question in a store's page must
have its layer."""
from pathlib import Path
import re, sys

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
failures = 0


def case(name, missing):
    global failures
    print(('PASS: ' if not missing else 'FAIL: ') + name + (f' (missing: {missing})' if missing else ''))
    failures += bool(missing)


for name in ('ItchGames', 'EpicGames', 'GOGGames', 'EAGames', 'AmazonGames', 'XboxGames', 'EpicCloud', 'GOGCloud', 'ObeliskLinux'):
    text = (app / (name + '.swift')).read_text(encoding='utf-8')
    states = re.findall(r'\.confirmationDialog\([^$]*?isPresented: \$(\w+)', text) + re.findall(r'\.alert\([^$\n]*?isPresented: \$(\w+)', text)
    states += [s for s in re.findall(r'\.alert\([^\n]*?get: \{ ([\w.]+) != nil', text)]
    case(f'{name}: {len(states)} questions and errors are layers', sorted({s for s in states if f'.storeAsk({s})' not in text and f'.storeAsk({s} != nil)' not in text}) or ([] if states else ['none found']))
for store in ('Itch', 'Epic', 'GOG', 'EA', 'Amazon', 'Xbox'):
    text = (app / (store + 'Games.swift')).read_text(encoding='utf-8')
    case(f'{store}: the sign-in sheet is a layer', re.findall(r'\{ ' + store + r'SignInView\(\) \}', text))
xbox = (app / 'XboxGames.swift').read_text(encoding='utf-8')
case("Xbox: the game's sheet is a layer and its rows are reached", [w for w in ('XboxPadSheet {', '"xbox-uninstall"', '"xbox-sign-out"', '"xbox-sign-in"') if w not in xbox])
sys.exit(bool(failures))
