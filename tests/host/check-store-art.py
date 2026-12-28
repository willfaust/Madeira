#!/usr/bin/env python3
"""[store-art] The stores' own pictures (app/Madeira/StoreArt.swift): which programs get a store's cover (the installed
app, never its installer or a stray copy), a chosen picture wins and outlives its card, the way back to the store's
picture, and every picture is in the app. The rules run as the app's own Swift (needs swiftc)."""
from pathlib import Path
import json, re, shutil, struct, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
art, library, cache, look = read('StoreArt.swift'), read('Library.swift'), read('LibraryCoverCache.swift'), read('NewLook.swift')
project = (root / 'app/Madeira.xcodeproj/project.pbxproj').read_text()
bad = 0


def check(ok, label):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + label)
    bad += not ok


check('MadeiraConfig.flag("MADEIRA_STORE_ART")' in art, 'env.MADEIRA_STORE_ART = 0 turns it off')
source = cache[cache.index('@MainActor static func entry(_ entry: LibraryEntry)'):]
source = source[:source.index('\n    }\n')]
check(source.index('entry.coverFile') < source.index('if let steamID') < source.index('StoreArt.cover(entry)'),
      'a card asks for the chosen picture, then a Steam match, then the store\'s')
check('entry.coverFile = StoreArt.keptCover(entry)' in library and
      re.search(r'func remove\(_ id: UUID\) \{\n.*StoreArt\.keepCover\(of: gone\)', library) is not None, 'a chosen picture is kept when its card goes')
check(library.count('entry.coverFile = nil; entry.steamID = nil') == 2, 'Use Store Picture, by touch and by controller')
check('icons.image(store) ?? icons.stockImage(store)' in look, 'the Stores list: your picture, else the logo')

check('await StoreArt.appStoreIcon(store)' in look and 'stock[store] = .some(logo)' in look, 'the Stores list asks Apple\'s App Store for the logos that are not in the app')

# The pictures are in the app.
for line, times in (('/* StoreArt.swift in Sources */', 2), ('/* StoreArt.swift */', 3), ('/* store-art in Resources */', 2), ('/* store-art */', 3)):
    check(project.count(line) == times, f'the project has {line}')
stores = set(re.findall(r'(?:\? |return )"([a-z-]+)"', art[art.index('switch program'):art.index('default: return nil')]))
check(len(stores) == 8 and stores == {p.name[:-len('-cover.jpg')] for p in (app / 'store-art').glob('*-cover.jpg')}, 'every store\'s app has its cover: ' + ', '.join(sorted(stores)))
icons = {p.name[:-len('-icon.png')]: p.read_bytes() for p in (app / 'store-art').glob('*-icon.png')}
check(set(icons) == {'steam', 'epic', 'gog', 'itch', 'ea'} and all(struct.unpack('>II', b[16:24]) == (256, 256) for b in icons.values()), 'five store logos, 256 x 256')
check(set(icons) <= set(re.search(r'enum NewLookStore: .*?case ([^\n]+)', look, re.S).group(1).split(', ')), 'the logos go by the Stores list\'s names')
words = json.loads(read('Localizable.xcstrings'))['strings']
check(set(words['Use Store Picture']['localizations']) == {'de', 'es', 'ko', 'pt-BR', 'ru', 'zh-Hans'}, 'the new text is in all six languages')

swiftc = shutil.which('swiftc')
if not swiftc:
    print('SKIP: swiftc not found, the rules were not run')
    sys.exit(1 if bad else 0)

STAND_INS = '''
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
final class UIImage: @unchecked Sendable { init?(contentsOfFile: String) { return nil }; init?(data: Data) { return nil } }
enum MadeiraConfig { static func flag(_ name: String) -> Bool { getenv(name) == nil } }
struct LibraryEntry { var relativePath: String; var coverFile: String?; var steamID: Int?; var steamAppID: Int?; var desktop: Bool?; var bigPicture: Bool? }
enum LibraryModel { static let documents = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true) }
enum LibraryCoverCache {
    static let folder = LibraryModel.documents.appendingPathComponent("caches/covers")
    enum Source { @MainActor static func coverFileChanged(named: String) {} }
}
enum NewLookStore: String { case steam, amazon, xbox }
'''
MAIN = '''
import Foundation
let same: [(String, String?)] = [
    ("Program Files (x86)/Battle.net/Battle.net Launcher.exe", "battle-net"), ("Program Files (x86)/Battle.net/Battle.net.exe", "battle-net"),
    ("Program Files (x86)/Battle.net/Battle.net.15000/Battle.net.exe", "battle-net"),
    ("Battle.net.exe", nil), ("Games/Battle.net.exe", nil),
    ("users/Public/Downloads/Battle.net-Setup.exe", nil), ("Downloads/EAappInstaller.exe", nil), ("Downloads/UbisoftConnectInstaller.exe", nil),
    ("Downloads/SteamSetup.exe", nil), ("Downloads/GOG_Galaxy_2.0.exe", nil), ("Downloads/itch-setup.exe", nil), ("Downloads/Rockstar-Games-Launcher.exe", nil),
    ("Program Files/Electronic Arts/EA Desktop/EA Desktop/EADesktop.exe", "ea"), ("Program Files/Rockstar Games/Launcher/Launcher.exe", "rockstar"),
    ("Games/Foo/Launcher.exe", nil), ("Program Files (x86)/Ubisoft/Ubisoft Game Launcher/UbisoftConnect.exe", "ubisoft"),
    ("Program Files (x86)/Overwatch/Overwatch Launcher.exe", nil), ("Games/foo.exe", nil),
]
for (path, store) in same { print(StoreArt.launcher(LibraryEntry(relativePath: path)) == store ? "PASS" : "FAIL", path, store ?? "stays empty") }
func check(_ ok: Bool, _ label: String) { print(ok ? "PASS" : "FAIL", label) }
let fm = FileManager.default, folder = LibraryModel.documents.appendingPathComponent("madeira-art")
try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
var card = LibraryEntry(relativePath: "Program Files (x86)/Battle.net/Battle.net.exe")
check(StoreArt.keptCover(card) == nil, "nothing chosen: nothing kept")
try! Data("mine".utf8).write(to: folder.appendingPathComponent("A.jpg")); card.coverFile = "A.jpg"
StoreArt.keepCover(of: card)
var again = LibraryEntry(relativePath: "Program Files (x86)/Battle.net/Battle.net Launcher.exe")
again.coverFile = StoreArt.keptCover(again)
check(again.coverFile == "launcher-battle-net.jpg" && (try? String(contentsOf: folder.appendingPathComponent(again.coverFile!), encoding: .utf8)) == "mine", "added again: the chosen picture is back")
StoreArt.keepCover(of: again)
check(StoreArt.keptCover(card) != nil, "removed a second time: still kept")
check(StoreArt.keptCover(LibraryEntry(relativePath: "users/Public/Downloads/Battle.net-Setup.exe")) == nil, "the installer does not take it")
again.coverFile = nil; StoreArt.keepCover(of: again)
check(StoreArt.keptCover(card) == nil, "back on the store's picture, then removed: forgotten")
let apple = Data(#"{"resultCount":1,"results":[{"trackId":1528364633,"bundleId":"com.amazon.peripherals.controller","artworkUrl512":"https://is1-ssl.mzstatic.com/a/512x512bb.jpg"}]}"#.utf8)
check(StoreArt.appStoreApp(.amazon)?.id == 1528364633 && StoreArt.appStoreApp(.xbox)?.id == 736179781 && StoreArt.appStoreApp(.steam) == nil, "Amazon and Xbox ask the App Store, Steam does not")
check(StoreArt.appStorePicture(apple, bundleID: StoreArt.appStoreApp(.amazon)!.bundleID)?.host == "is1-ssl.mzstatic.com", "Amazon's picture is found in Apple's answer")
check(StoreArt.appStorePicture(apple, bundleID: "com.microsoft.smartglass") == nil, "an answer about another app is refused")
check(StoreArt.appStorePicture(Data(#"{"resultCount":0,"results":[]}"#.utf8), bundleID: "x") == nil, "the app is gone from the App Store: the letter stays")
check(StoreArt.launcher(LibraryEntry(relativePath: "a/Battle.net/Battle.net.exe", steamAppID: 5)) == nil, "a Steam game is never a store's app")
'''
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'Art.swift').write_text(art.replace('import UIKit', 'import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif'))
    (tmp / 'Stand.swift').write_text(STAND_INS)
    (tmp / 'main.swift').write_text(MAIN)
    subprocess.run([swiftc, '-swift-version', '5', '-o', str(tmp / 'run'), *map(str, (tmp / 'Art.swift', tmp / 'Stand.swift', tmp / 'main.swift'))], check=True)
    done = subprocess.run([str(tmp / 'run'), str(tmp / 'docs')], capture_output=True, text=True, check=True).stdout
print(done, end='')
bad += done.count('FAIL')
sys.exit(1 if bad else 0)
