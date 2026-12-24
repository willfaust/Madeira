#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(ipad-hook-launch) The iPad test hooks' `launch <appid>` (command file) and madeira://launch?steam=<appid> set
ShortcutRouter.pendingSteam; ContentView starts the game from .onReceive($pendingSteam). @Published sends in willSet,
so the handler must not read the property synchronously (it is still nil then: "launch ...: done", no game, 183-188).
Source checks only."""
import re, sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
cv = (root / 'app/Madeira/ContentView.swift').read_text()
hooks = (root / 'app/Madeira/SavesAndShortcuts.swift').read_text()
bad = 0
def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what); bad += not ok
for name in ('pendingSteam', 'pendingExe'):
    m = re.search(r'\.onReceive\(ShortcutRouter\.shared\.\$' + name + r'\)\s*\{(.{0,400}?)launchPendingShortcut\(\)', cv, re.S)
    check(m is not None and 'DispatchQueue.main.async' in m.group(1),
          f'${name}: the launch runs one main-loop turn later, after @Published stored the value')
check('ShortcutRouter.shared.pendingSteam = app' in hooks, 'madeira://launch?steam= sets pendingSteam')
check('if words[0].lowercased() == "launch", LibraryModel.shared.current == nil { host = "launch?steam=\\(words[1])" }' in hooks,
      'command file: launch with no game running uses the launch link')
check('[ipad-hooks] launch: starting Steam app' in cv and 'launch check 6 s after Play' in cv, 'the start and the 6 s check are logged')
sys.exit(1 if bad else 0)
