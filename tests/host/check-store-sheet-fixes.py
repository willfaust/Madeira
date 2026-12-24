#!/usr/bin/env python3
# Store sheet fixes (Nov 25 2026, the maintainer's 0.2.100 iPad report): list-direct-install,
# sheet-update, why-sheet-top, bg-expiry-fallback. Source checks only.
from pathlib import Path
import sys
app = Path(__file__).resolve().parents[2] / 'app' / 'Madeira'
look = (app / 'NewLook.swift').read_text(encoding='utf-8')
library = (app / 'Library.swift').read_text(encoding='utf-8')
steam = (app / 'SteamGames.swift').read_text(encoding='utf-8')
bg = (app / 'SteamDownloadBackground.swift').read_text(encoding='utf-8')
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what)
    failed |= not ok

check('static let enabled = MadeiraConfig.flag("MADEIRA_LIST_DIRECT_INSTALL")' in look, 'list-direct-install: off switch')
check(library.count('if StoreListDirect.enabled {') == 2, 'list-direct-install: Store list and Search skip the old store page')
check('NewLookStoreSheetHost(game: $lookListSheet' in library and 'NewLookStoreSheetHost(game: $lookSearchSheet' in library,
      'list-direct-install: each page shows its own sheet (two bindings, never one sheet in two tabs)')
host = look[look.index('struct NewLookStoreSheetHost'):look.index('struct StockStoreListPage')]
for sheet in ['SteamGameSheet(appID:', 'EpicGameSheet(appName:', 'GOGGameSheet(productID:', 'ItchGameSheet(gameID:', 'EAGameSheet(offerID:']:
    check(sheet in host, f'list-direct-install: {sheet.split("(")[0]} over the page')
press = look[look.index('private func press(_ row: StockStoreList.Row)'):]
press = press[:press.index('\n    }\n')]
check('row.partial' in press and 'steam.install(id)' in press and 'install(row.storeGame)' in press,
      'list-direct-install: Update on a Steam row starts the download, the sheet when it could not')
check('static let sheetUpdate = MadeiraConfig.flag("MADEIRA_SHEET_UPDATE")' in steam
      and 'return !installed.installed' in steam and 'steamActionLabel("Update"' in steam,
      'sheet-update: Update for a not fully installed game or a newer build')
check(steam.count('if let installed = item.installed, updateOffered(installed)') == 2
      and steam.count('if let installed = item.installed, !updating') == 2,
      'sheet-update: button and A agree; Pause/Resume while the update downloads')
check('static let whyTop = MadeiraConfig.flag("MADEIRA_WHY_SHEET_TOP")' in steam
      and '.sheet(isPresented: Self.whyTop ? .constant(false) : $runWhy)' in steam
      and '.sheet(isPresented: Self.whyTop ? $runWhy : .constant(false))' in steam,
      'why-sheet-top: one presenter at a time')
check('static let expiryFallback = MadeiraConfig.flag("MADEIRA_BG_EXPIRY_FALLBACK")' in bg
      and 'self.finishContinued(success: false)\n                    self.beginGrace()' in bg,
      'bg-expiry-fallback: expiry hands the download to the keep-running hold')
print('check-store-sheet-fixes: ' + ('FAIL' if failed else 'OK'))
sys.exit(1 if failed else 0)
