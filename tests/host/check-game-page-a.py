#!/usr/bin/env python3
"""game-page-a (the maintainer's pick A, Dec 11 2026) + auto-fix-self: text checks on Library.swift, AutoTune.swift,
the catalog generator and the translations. Off: env.MADEIRA_GAME_PAGE_A = 0, env.MADEIRA_AUTO_FIX_SELF = 0."""
import json, sys
from pathlib import Path
root = Path(__file__).resolve().parents[2]
lib = (root / 'app/Madeira/Library.swift').read_text()
at = (root / 'app/Madeira/AutoTune.swift').read_text()
xc = json.loads((root / 'app/Madeira/Localizable.xcstrings').read_text())['strings']
catp = root / 'build/tools/gen-config-catalog.py'
bad = 0
def check(ok, t):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + t); bad += not ok

check('static let pageA = MadeiraConfig.flag("MADEIRA_GAME_PAGE_A")' in lib, 'env.MADEIRA_GAME_PAGE_A, default on')
g = lib[lib.index('private var pageGroups: [[Page]]'):]; g = g[:g.index('private static func showsWorkshop')]
check(g.index('if Self.pageA {') < g.index('let tuning: [Page] = launch'), 'page A groups first, the old groups unchanged after them')
check('[[.display, .controls, .compatibility], steam, more]' in g and '[.mods, .advanced]' in g, 'main list: Display, Controls, Fixes; store; Mods, Advanced')
check('case .compatibility: if Self.pageA { fixesPage } else { compatibilityPage }' in lib, 'Fixes page only with page A; Compatibility page kept')
check('if Self.pageA { advancedPageATop }' in lib, 'Launch, Library details, Settings files reachable from Advanced')
top = lib[lib.index('private var advancedPageATop'):]; top = top[:top.index('/// Fixes (was Compatibility)')]
check('[.launch]' in top and '[.library, .iniFiles]' in top, 'Advanced holds the pages that left the main list')
fx = lib[lib.index('@ViewBuilder private var fixesPage'):]; fx = fx[:fx.index('private func compatLabel')]
cp = lib[lib.index('@ViewBuilder private var compatibilityPage'):]; cp = cp[:cp.index('// MARK: (game-page-a)')]
for setter in ['LibraryPrefs.setAVX', 'LibraryPrefs.setNvidia', 'LibraryPrefs.setOlderNvidia', 'LibraryPrefs.setWineVCRT',
               'LibraryPrefs.setGameLocale', 'LibraryPrefs.setRealSuspend', 'LibraryPrefs.setGPUCard', 'entry.largeReservations',
               'entry.x87Precision', 'entry.cpuCount', 'entry.anisotropyLimit', 'entry.fastSync', 'entry.semaphoreFastPath']:
    check(setter in fx, 'Fixes keeps every Compatibility setting: ' + setter)
check(fx.count('.padItem("gx-') >= cp.count('.padItem("gx-'), 'every Fixes control has a pad highlight')
check('AutoFixSection(' in fx and '!Self.pageA {\n                AutoFixSection' in lib, 'Fix this game + Undo moved from Advanced to Fixes')
check('resetToRecommended()' in fx, 'Reset to Madeira\'s setup on Fixes')
check('if Self.pageA { gamePageACard } else { gamePageFixRow }' in lib and
      'if Self.pageA { gamePageACard.frame(maxWidth: 360) } else { gamePageFixRow.frame(maxWidth: 360) }' in lib,
      'under Play on both layouts: the card with page A, the old row without')
card = lib[lib.index('@ViewBuilder var gamePageACard'):]; card = card[:card.index('/// Advanced\'s first rows')]
check('AutoTune.selfNote(entry.windowsPath)' in card and 'AutoTune.undoAutoFix' in card and 'reloadBCD()' in card,
      'card shows what auto-fix changed by itself, Undo takes it out and reloads the config')
check('GameRecommendations.standard.id' in card, '"Set up by Madeira" only for a game with a list of its own')
check('static let selfOn = MadeiraConfig.flag("MADEIRA_AUTO_FIX_SELF", fallback: true)' in at, 'env.MADEIRA_AUTO_FIX_SELF, on by default')
j = at[at.index('private static func judge('):]; j = j[:j.index('static let configChanged')]
o = j[j.index('s.offer = rule.id; s.offerAt = Date()'):]
check(o.index('if selfApplies(windowsPath), s.tried.count < selfTries, byItself {') < 2200 and 'tryNextStart(windowsPath: windowsPath, title: title)' in o[:2300],
      'a ready offer is applied by itself through tryNextStart (same writer, record and Undo)')
check(o.index('save(s, windowsPath)') < o.index('tryNextStart('), 'the offer is saved before tryNextStart reads it')
check('let toHelp' in j and 'let byItself = AutoTuneCore.mayTryItself(rule, tryOn: tryOn)' in o[:2000], '(auto-fix-try) which rules may be applied by itself is decided in one place (host test auto-fix-try-test.swift)')
check('static let logRulesOn = MadeiraConfig.flag("MADEIRA_AUTO_FIX_LOG_RULES", fallback: true)' in at, 'env.MADEIRA_AUTO_FIX_LOG_RULES, default on')
check('needTwice, !(tryOn && tookOut), s.seen != rule.id' in j, 'still only after the second failed run like it (MADEIRA_AUTO_FIX_TWICE), except right after a fix that did not help')
check('clearSelfNote(windowsPath)   // (auto-fix-self)' in at, 'Undo clears the card')
gh = (root / 'app/Madeira/GetHelpView.swift').read_text()
check('static let selfTries = 3' in at, 'at most 3 fixes that did not stay are applied by itself per game')
check('tookOut = true; clearSelfNote(windowsPath)' in j, 'a fix that failed its trial clears the card')
check('let toHelp = tookOut && s.trial == nil && selfApplies(windowsPath)' in j and 'GetHelpCenter.shared.autoFixDidNotHelp(windowsPath)' in j
      and 'func autoFixDidNotHelp(_ windowsPath: String)' in gh, 'a fix that did not help hands over to Get Help')
st = at[at.index('static func startTrial('):]; st = st[:st.index('static func notNow')]
check('selfNoteKey(windowsPath)' in st, 'jit-pool-auto\'s own change shows on the card too')
if catp.exists():
    cat = catp.read_text()
    for k in ['env.MADEIRA_GAME_PAGE_A', 'env.MADEIRA_AUTO_FIX_SELF', 'env.MADEIRA_AUTO_FIX_LOG_RULES']:
        check(f'"{k}": {{' in cat, f'catalog entry {k}')
else:
    print('SKIP: build/tools/gen-config-catalog.py not in this tree')
keys = ['Madeira fixed something', 'Fix this game automatically', 'Turn on only if you see this', 'Closes with error c000001d',
        'Reset to Madeira\'s setup', 'Set up by Madeira for this game', '%d on']
for k in keys:
    check(len(xc.get(k, {}).get('localizations', {})) == 6, 'translated in 6 languages: ' + k[:50])
print('FAILED' if bad else 'OK'); sys.exit(1 if bad else 0)
