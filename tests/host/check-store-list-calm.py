#!/usr/bin/env python3
"""The Store list (env.MADEIRA_STORE_LIST_CALM) does not redraw with each step of a Steam download: its page does not
observe Steam's model, which changes four times a second during one. Reads the Swift source only."""
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[2]
source = (root / 'app/Madeira/NewLook.swift').read_text()
page = source[source.index('struct StockStoreListPage: View'):]
page = page[:page.index('\n}\n')]
listing = source[source.index('final class StockStoreList'):]
listing = listing[:listing.index('\n}\n')]
failures = 0


def check(ok, what):
    global failures
    print(('ok   ' if ok else 'FAIL ') + what)
    failures += not ok


check(not re.search(r'@ObservedObject[^\n]*SteamOwnedLibrary', page), "the Store list page does not observe Steam's model")
check('private let steam = SteamOwnedLibrary.shared' in page, 'the page still reaches the model for its buttons')
check('$signedIn' in listing and '$libraryUnreachable' in listing, 'signing in, and a list Steam does not give, rebuild the list the page observes')
check('guard !MadeiraConfig.flag("MADEIRA_STORE_LIST_CALM") else { return }' in source
      and 'SteamOwnedLibrary.shared.objectWillChange.sink' in source and 'StoreListCalm.shared' in page,
      'switched off: every change of the model redraws the page, as before')
print('check-store-list-calm: ' + (f'{failures} FAILED' if failures else 'PASS'))
sys.exit(bool(failures))
