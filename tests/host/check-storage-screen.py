#!/usr/bin/env python3
# storage-screen (Nov 26 2026): source checks only (no Swift compiler on the host).
from pathlib import Path
import re, sys
from targets import main_project
root = Path(__file__).resolve().parents[2] / 'app'
src = (root / 'Madeira' / 'StorageManager.swift').read_text(encoding='utf-8')
lib = (root / 'Madeira' / 'Library.swift').read_text(encoding='utf-8')
sp = (root / 'Madeira' / 'SettingsPages.swift').read_text(encoding='utf-8')
cv = (root / 'Madeira' / 'ContentView.swift').read_text(encoding='utf-8')
pbx = main_project((root / 'Madeira.xcodeproj' / 'project.pbxproj').read_text(encoding='utf-8'))
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what); failed |= not ok
check("MADEIRA_STORAGE_ORPHAN_DELETE\", fallback: false" in src, "orphan delete default off")
check("MADEIRA_STORAGE_SCREEN" in src and 'MADEIRA_STORAGE_DELETE' in src and 'MADEIRA_REMOVE_FILES_TOGGLE' in src, 'three off switches')
check('case .storage: return StorageUsage.enabled' in sp, 'page hidden by its switch')
check(sp.count('case .storage') >= 7, 'every Page switch has .storage')
check('case storageDelete' in lib and 'case .storageDelete: StorageConfirmSheet()' in sp and 'case .storageDelete: EmptyView()' in cv, 'SettingsSheet case handled in both switches')
check('alsoSaves = false\n        pending = rows' in src, 'saves switch is off every time a sheet opens')
check('@Published var alsoSaves = false' in src, 'saves switch starts off')
check(src.count('SaveFinder.folders(') >= 3 and 'wanted.contains(child.lowercased())' in src, 'saves matched by exact name only')
check('static func allowed' in src and src.count('allowed(') >= 4, 'every delete goes through the allowed() container/drive check')
check('FileManager.default.removeItem' not in re.sub(r'static func (removeChildren|removeFolder).*?\n    }\n', '', src, flags=re.S).replace('fm.removeItem', ''), 'removeItem only inside the guarded helpers')
check('wine_process_is_running() != 0' in src, 'nothing is deleted while a game runs')
check('steam.beginUninstall(game, report: false)' in src, 'Steam games go through the guarded single uninstall')
check('Task.detached' in src and 'LibraryModel.drive' in src, 'disk work is detached')
check('A2000FF1' in pbx and 'A1000FF1' in pbx and len([l for l in pbx.splitlines() if 'StorageManager.swift' in l]) == 4, 'pbxproj has all four entries')
check('leaving = true; model.remove(entry.id); closePage()' in lib and 'Self.removeHere' in lib, 'remove-dialog-here is intact')
check('removeProgramFiles(gone, files: files, saves: saves)' in lib, 'Remove row switches call the shared helper')
print('check-storage-screen: ' + ('FAIL' if failed else 'OK')); sys.exit(1 if failed else 0)
