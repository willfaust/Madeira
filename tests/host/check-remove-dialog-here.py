#!/usr/bin/env python3
# remove-dialog-here (Nov 25 2026): Remove from library's question is attached on the Library details
# page (the button), not on the game page under it. Source checks only.
from pathlib import Path
import sys
lib = (Path(__file__).resolve().parents[2] / 'app' / 'Madeira' / 'Library.swift').read_text(encoding='utf-8')
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what); failed |= not ok
check('static let removeHere = MadeiraConfig.flag("MADEIRA_REMOVE_DIALOG_HERE")' in lib, 'off switch')
page = lib[lib.index('@ViewBuilder private var libraryPage: some View {'):lib.index('/// The game\'s folder under drive_c')]
check('isPresented: Self.removeHere ? $remove : .constant(false)' in page, 'the question is on the Library details page')
check('isPresented: Self.removeHere ? .constant(false) : $remove' in lib, 'the game page keeps it only with the switch off')
check(lib.count('isPresented: $remove,') == 0, 'never two presenters for one question')
check('leaving = true; model.remove(entry.id); closePage()' in lib, 'Remove still removes and closes the pages')
print('check-remove-dialog-here: ' + ('FAIL' if failed else 'OK')); sys.exit(1 if failed else 0)
