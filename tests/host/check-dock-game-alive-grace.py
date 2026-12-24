#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[dock-game-alive-grace] (Library.swift poll): a Dock session whose host reported result 0 is kept while the game
window still presents frames (last 10 s), so a launcher game (Cyberpunk 2077) whose real exe registers late is not
closed. Off: env.MADEIRA_DOCK_GAME_ALIVE_GRACE = 0. Source checks only."""
import sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
lib = (root / 'app/Madeira/Library.swift').read_text()
cat = (root / 'build/tools/gen-config-catalog.py').read_text()
bad = 0
def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what); bad += not ok
i = lib.index('let gameStillDrawing = ')
close = lib.index('dockGameEndedAt = Date()', i)
check('madeira_shown_frame_count()' in lib[i - 1200:i], 'grace follows the shown (game-window) frame count')
check('MadeiraConfig.flag("MADEIRA_DOCK_GAME_ALIVE_GRACE") && Date().timeIntervalSince(dockShownMovedAt) < graceSeconds' in lib
      and 'let graceSeconds: TimeInterval = dockEndedWhileStarting ? 120 : 10' in lib,
      'grace only with the switch on: 10 s since the last frame, 120 s when the host ended while the game was still starting (v2)')
check('if launching, !dockEndedWhileStarting' in lib and lib.count('dockEndedWhileStarting = false;') == 2,
      'v2: "ended while starting" is noted during launch and reset at every session start')
w = lib.index('dockShownMovedAt = Date()   // [dock-game-alive-grace] v2')
check(lib.index('launching = false }', w) - w < 200, 'v2: the game window showing restarts the grace timer')
check('if !gameStillDrawing, current != nil, dockGameEndedAt == nil' in lib[i:close], 'the old close path runs once the game stops drawing')
check(lib.count('dockGraceLogged = false; dockEndedWhileStarting = false; dockShownFrames = madeira_shown_frame_count(); dockShownMovedAt = .distantPast') == 2,
      'grace state is reset at every session start (no carry-over from the last game)')
check('[dock-game-alive-grace]' in lib[i:close], 'logged once per session')
check('"env.MADEIRA_DOCK_GAME_ALIVE_GRACE"' in cat, 'catalog lists env.MADEIRA_DOCK_GAME_ALIVE_GRACE')
sys.exit(1 if bad else 0)
