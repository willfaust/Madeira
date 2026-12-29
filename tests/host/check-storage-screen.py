#!/usr/bin/env python3
# storage-screen (Nov 26 2026): source checks, and with a Swift compiler the delete sheet's own code is run.
from pathlib import Path
import re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2] / 'app'
src = (root / 'Madeira' / 'StorageManager.swift').read_text(encoding='utf-8')
lib = (root / 'Madeira' / 'Library.swift').read_text(encoding='utf-8')
sp = (root / 'Madeira' / 'SettingsPages.swift').read_text(encoding='utf-8')
cv = (root / 'Madeira' / 'ContentView.swift').read_text(encoding='utf-8')
pbx = (root / 'Madeira.xcodeproj' / 'project.pbxproj').read_text(encoding='utf-8')
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what); failed |= not ok
check("MADEIRA_STORAGE_ORPHAN_DELETE\", fallback: false" in src, "orphan delete default off")
check("MADEIRA_STORAGE_SCREEN" in src and 'MADEIRA_STORAGE_DELETE' in src and 'MADEIRA_REMOVE_FILES_TOGGLE' in src, 'three off switches')
check('case .storage: return StorageUsage.enabled' in sp, 'page hidden by its switch')
check(sp.count('case .storage') >= 7, 'every Page switch has .storage')
check('case storageDelete' in lib and 'case .storageDelete: StorageConfirmSheet()' in sp and 'case .storageDelete: EmptyView()' in cv, 'SettingsSheet case handled in both switches')
check('alsoSaves = false\n        shownFolders = nil\n        pending = rows' in src, 'saves switch is off every time a sheet opens')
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
# (delete-sheet-buttons)
sheet = src[src.index('struct StorageConfirmSheet'):]
check('Text("Cancel").frame(maxWidth: tidy ? .infinity : nil)' in sheet and '.alignmentGuide(.listRowSeparatorLeading)' in sheet, 'Delete and Cancel are both centered, with a full line between them')
check('files: files && (shown == nil || shown?[row.id] != nil)' in src and '.disabled(!ready)' in sheet, 'a program folder the sheet did not show is never deleted')
check('model.alsoFiles = !StorageModel.sheetFix' in (root / 'Madeira' / 'NewLook.swift').read_text(encoding='utf-8'), 'a Library delete starts with the folder switch off')
swiftc = shutil.which('swiftc')
if swiftc:
    frees = ''.join(re.search(r'    static func %s\(.*?\n    }\n' % n, sheet, re.S).group(0) for n in ('frees', 'windowsPath'))
    scan = 'enum StorageScan {\n' + ''.join(re.search(r'    static func %s\(.*?\n    }\n' % n, src, re.S).group(0) for n in ('size', 'isLink', 'inside')) + '}\nenum GameOwnLogs { static let sharedFolders: Set<String> = ["", "program files (x86)"] }\n'
    folder = src[src.index('enum ProgramFolder {'):]
    scan += folder[:folder.index('\n}\n') + 3]
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, 'main.swift').write_text('import Foundation\nfunc L(_ s: String) -> String { s }\nenum Sheet {\n' + frees + '}\n' + scan + """
assert(Sheet.frees([nil]) == "", "no size known: no size line")
assert(Sheet.frees([nil, 5_000_000]).hasPrefix("Frees at least 5"), "some known")
assert(Sheet.frees([5_000_000]).hasPrefix("Frees about 5"), "all known")
assert(Sheet.frees([0]) == "", "only cards go: no size line")
let drive = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath(), fm = FileManager.default
func file(_ path: String) { let u = drive.appendingPathComponent(path); try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try! Data(count: 200_000).write(to: u) }
let bnet = "Program Files (x86)/Battle.net/Battle.net.exe", start = "Program Files (x86)/Battle.net/Battle.net Launcher.exe"
file(bnet); file(start); file("Battle.net.exe")
func ask(_ o: String, _ p: String) -> ProgramFolder.Ask { .init(owner: o, relativePath: p) }
let all = [("a", bnet), ("b", start), ("c", "Battle.net.exe")].map { ProgramFolder.Owner(owner: $0.0, path: $0.1.lowercased()) }
assert(ProgramFolder.plan([ask("c", "Battle.net.exe")], others: all, drive: drive).isEmpty, "a loose program: only the card")
assert(ProgramFolder.plan([ask("a", bnet)], others: all, drive: drive).isEmpty, "a shared folder stays")
let both = ProgramFolder.plan([ask("a", bnet), ask("b", start)], others: all, drive: drive)
assert(both.keys.sorted() == ["b"], "both cards of a folder: the last one takes it, and the sheet says so")
assert(Sheet.windowsPath(both["b"]!, drive: drive) == "C:\\\\Program Files (x86)\\\\Battle.net", "its path")
assert(StorageScan.size(of: both["b"]!) >= 400_000, "its real size")
""", encoding='utf-8')
        built = subprocess.run([swiftc, '-swift-version', '5', tmp + '/main.swift', '-o', tmp + '/check'], capture_output=True, text=True)
        ran = built.returncode == 0 and subprocess.run([tmp + '/check', tmp + '/drive'], capture_output=True, text=True).returncode == 0
        check(ran, 'the size line, the folder that goes, its path and its size' + built.stderr[:1500])
else: print('SKIP: no swiftc, size line not run')
print('check-storage-screen: ' + ('FAIL' if failed else 'OK')); sys.exit(1 if failed else 0)
