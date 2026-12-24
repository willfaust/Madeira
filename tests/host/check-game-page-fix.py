#!/usr/bin/env python3
"""game-page-fix: Fix this game + Reset to Recommended under Play (env.MADEIRA_GAME_PAGE_FIX) and Fix this game in the
Stopped box (env.MADEIRA_STOPPED_FIX). Text checks on Library.swift, GetHelpView.swift, AutoTune.swift and the catalog."""
import json, sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
lib = (root / 'app/Madeira/Library.swift').read_text()
gh = (root / 'app/Madeira/GetHelpView.swift').read_text()
at = (root / 'app/Madeira/AutoTune.swift').read_text()
cat = (root / 'build/tools/gen-config-catalog.py').read_text()
xc = json.loads((root / 'app/Madeira/Localizable.xcstrings').read_text())['strings']
row = lib[lib.index('@ViewBuilder var gamePageFixRow'):]
row = row[:row.index('/// Starts the game when the page was opened')]
bad = 0
def check(ok, t):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + t); bad += not ok

check('MadeiraConfig.flag("MADEIRA_GAME_PAGE_FIX")' in row, 'game page row: env.MADEIRA_GAME_PAGE_FIX (default on, 0 hides it)')
check('if GetHelp.enabled, AutoTune.enabled, MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON"), entry.desktop != true' in row,
      'Fix this game on the page needs the same switches as Advanced (and not for desktop entries)')
check(row.index('Button { confirmResetQuick = true }') > row.index('entry.desktop != true {') and
      row.count('if ') == 3, 'Reset to Recommended shows for every entry, as in Advanced')
check('AutoTune.fixThisGame(windowsPath: entry.windowsPath, title: entry.title)' in row and 'reloadBCD()' in row,
      'Fix uses AutoTune.fixThisGame and reloads the config text')
check('quickFixNote = ""; resetToRecommended()' in row, 'Reset uses resetToRecommended and clears the note')
check(lib.count('gamePageFixRow') == 3, 'the row is on both layouts (phone and wide)')
check('!confirmReset, !confirmResetQuick,' in lib, 'B on the pad does not leave the page while its Reset question is up')
check(lib.count('publisher(for: AutoTune.configChanged)') == 2, 'an open game page reloads its config after a fix from the Stopped box')
check('static var stoppedFixOn' in gh and 'MadeiraConfig.flag("MADEIRA_STOPPED_FIX") && GetHelp.enabled && AutoTune.enabled && MadeiraConfig.flag("MADEIRA_AUTO_FIX_BUTTON")' in gh,
      'Stopped box: env.MADEIRA_STOPPED_FIX plus the Advanced switches')
check('NotificationCenter.default.post(name: AutoTune.configChanged, object: o.windowsPath)' in gh, 'the Stopped box posts configChanged')
j = at[at.index('private static func judge('):]
j = j[:j.index('static let configChanged')]
check(j.index('save(s, windowsPath)') < j.index('GetHelpCenter.shared.autoTuneJudged(windowsPath)'),
      'auto-tune tells the Stopped box after its scan is saved (the box was set up before the scan finished)')
check('if let o = shared.offer { shared.stoppedShown(o) }' in gh and 'guard stoppedFixShown[o.id] != ready else { return }' in gh,
      'the box shows again only when the scan changed whether a fix is waiting')
for k in ['env.MADEIRA_GAME_PAGE_FIX', 'env.MADEIRA_STOPPED_FIX']:
    check(f'"{k}": {{' in cat, f'catalog entry {k}')
for k in ['It closed the same way twice. Madeira knows one fix to try.',
          'Madeira has no known fix to try for this game yet. Get Help (below) can look at it.',
          'Added to this game: %@. Start it again to try it.',
          'A fix is already being tried. Play the game once and Madeira will check it.']:
    check(len(xc.get(k, {}).get('localizations', {})) == 6, 'translated in 6 languages: ' + k[:50])
sys.exit(1 if bad else 0)
