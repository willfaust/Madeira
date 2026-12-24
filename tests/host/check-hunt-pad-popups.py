#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(hunt-pad-popups) A controller while a sheet or one of Apple's questions is up.

PadHighlight.handle sends A, B, X and the D-pad to the top layer. A sheet or question without a layer of its
own leaves the page behind it on top: B takes that page away and A presses its highlighted row.
STRUCTURE ONLY: SwiftUI's presentations do not run on the host. Each case cuts the presenting code out of the
app's source and looks for its layer.
"""
from pathlib import Path
import sys

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
library = (app / 'Library.swift').read_text()
look = (app / 'NewLook.swift').read_text()
setup = (app / 'Onboarding.swift').read_text()
pad = (app / 'PadHighlight.swift').read_text()
failures = 0


def cut(text, start, end):
    if text.count(start) != 1:
        return ''
    i = text.index(start)
    j = text.find(end, i + len(start))
    return text[i:j] if j > 0 else ''


def case(name, ok):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + name)
    failures += 0 if ok else 1


def layer(text, state):
    return any(state in line for line in text.splitlines() if 'NewLookPopupLayer(shown: HuntPadPopups.on && ' in line)


detail = library[library.index('struct LibraryDetail: View'):]
sheets = ['GameSetupShareSheet(entry: entry)', 'ControlLayoutsView(entry: $entry)', 'GameSetupApplySheet(setup: pending.setup', 'SteamSearchView(query: entry.title)']
ends = ['\n', '\n', '.alert("Shared setup"', '.fileImporter(isPresented: $importCover']
case("game page's sheets are layers", all('.huntPadSheet()' in cut(detail, s, e) for s, e in zip(sheets, ends)))

page = cut(library, "// (hunt-pad-popups) The questions and pickers of this page's rows", '.navigationTitle(LocalizedStringKey(page.title))')
asks = cut(library, 'fileprivate var pageAsks: Bool {', '}')
closes = cut(library, 'fileprivate func closePageAsks() {', '}')
states = ['askSetupSource', 'importSetup', 'importCover', 'confirmReset', 'confirmResetFixes', 'setupError']
case("the game's own pages: their questions and pickers are layers",
     layer(page, 'pageAsks') and all(s in asks and s + ' = ' in closes for s in states)
     and page.find('NewLookPopupLayer') < page.find('.padLayer("game-'))
case('Remove from library, Reset to Recommended and Play anyway are layers',
     all(layer(detail, s) for s in ['remove)', 'confirmResetQuick)', 'playAnyway != nil)']))
case("the Library's Delete sheet and its result are layers",
     'StorageConfirmSheet().huntPadSheet()' in look and layer(look, 'resultText != nil'))
case('the Store list: Workshop and the free game answer are layers',
     'SteamWorkshopHub().huntPadSheet()' in look and layer(look, 'freeResult != nil'))
case('store icons: the question, the pickers and the error are layers',
     layer(look, 'iconStore != nil') and layer(look, 'icons.photos || icons.files || icons.error != nil'))
case("Downloads' alert is a layer", layer(look, 'downloads.problem != nil'))
case('Sign out of Steam is a layer', layer(setup, 'confirmSignOut)'))
helper = cut(pad, 'func huntPadSheet() -> some View {', '\n')
case('one switch: off leaves every sheet as it was',
     'MadeiraConfig.flag("MADEIRA_HUNT_PAD_POPUPS")' in pad and 'if HuntPadPopups.on { padSheet() } else { self }' in helper)
print('check-hunt-pad-popups: ' + ('FAIL' if failures else 'PASS'))
sys.exit(1 if failures else 0)
