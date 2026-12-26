#!/usr/bin/env python3
"""The new Library look (app/Madeira/LibraryHome.swift): its switch gives back the page before it,
its wide art shares the covers' memory limit and leaves memory as a game starts, every row's
controller ids are its own, pins use the Library's ids, and Steam's store answer is read right
(the last part needs swiftc)."""
from pathlib import Path
import json, re, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
read = lambda name: (app / name).read_text(encoding='utf-8')
home, library, flux, new = read('LibraryHome.swift'), read('Library.swift'), read('FluxLook.swift'), read('NewLook.swift')
bad = 0


def check(ok, label):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + label)
    bad += not ok


# The switch.
check('MadeiraConfig.flag("MADEIRA_LIBRARY_HOME")' in home, 'env.MADEIRA_LIBRARY_HOME = 0 turns it off')
check(re.search(r'if LibraryHome\.allowed, homeLook \{\s*LibraryHomePage\(.*?\} else if GridLibrary\.enabled \{\s*FluxGridPage\(', flux, re.S) is not None,
      'off: the grid page as before')
check(re.search(r'if homeLook \{\s*homePage\(geo\)\s*\} else if flux,', library) is not None, 'off: the game page as before')
check('Toggle(L("New Library look"), isOn: $libraryHome)' in read('SettingsPages.swift'), 'the setting is in Appearance')

# Memory.
code = re.sub(r'//.*', '', home)
check('AsyncImage' not in code and 'keepAtLeast(' not in code, 'wide art comes from the cover cache and never raises its limit')
begin = library[library.index('func begin(_ entry: LibraryEntry, remember'):]
check('LibraryHome.on { NotificationCenter.default.post(name: LibraryGridArm.releaseMemory' in begin[:begin.index('LogStore.shared.setDisplayActive')],
      'art leaves memory as a game starts')

# The controller.
ids = re.findall(r'(?:id: |padItem\()"(hm-top-[a-z]+)"', home)
check(len(ids) == len(set(ids)) >= 7, 'the bar\'s and the top game\'s controller ids are unique')
check('"h-" + row + "|" + game.id' in home, 'a game in two rows has two controller ids')
check('button("tab-' in home and '"fx-side-" + id' in home, 'the sidebar\'s ids let left and right cross to it')

# Pins: the same prefixes the Library's list uses.
used = set(re.findall(r'id: "([a-z]+):', new[new.index('@MainActor static func all(search'):new.index('/// Every ready game (LibraryReadyGame.all)')]))
pins = home[home.index('static func id(_ entry: LibraryEntry) -> String'):home.index('// MARK: - Wide art and logos')]
check(used == set(re.findall(r'return "([a-z]+):', pins)), f'pins know every store\'s id ({", ".join(sorted(used))})')

# Every pinned scroll target exists.
check('.id("hm-box-" + row.id)' in home and 'reader.scrollTo("hm-box-" + row' in home, 'a row scrolls into view for the controller')

# library-home-2: a list row's own settings come last; anything after them brought the grey card back (0.3.11).
row = library[library.index('homeHero(pad: pad, wide: false, bar: rest)'):]
row = re.sub(r'//.*', '', row[:row.index('homeSettings')])
marks = re.findall(r'^ {32}\.(\w+)', row, re.M)
check(marks[-4:] == ['listRowInsets', 'listRowBackground', 'listRowSeparator', 'id'] and 'onGeometryChange' in marks,
      'the game page\'s top row keeps its clear background: ' + ' '.join(marks))
check(library.count('.modifier(LibraryHomeSubpage(on: homeLook, entry: entry))') == 2 and 'overArt: homeLook' in library,
      'pages opened from the game page have its art behind them')

# library-home-3: what two pictures of 0.3.11 on a sideways iPhone and a game page showed.
backdrop = home[home.index('struct LibraryHomeBackdrop'):home.index('private struct LibraryHomeMovingArt')]
check(re.search(r'Color\.black\s*\.overlay\(alignment: \.top\)', backdrop) is not None, 'the art does not set the size of the page behind it (no black strip)')
check('.ignoresSafeArea(edges: [.top, .horizontal])' in home, 'the shade under the bar reaches both edges')
check('LibraryHomeArt(source: source) { LibraryHomeBlur(entry: game.entry) }' in home, 'a card without wide art shows its cover\'s colors')
check(library.count('.with(own: entry.lastPlayed).summary') == 2, 'the game page\'s last played counts Madeira\'s own record')

# library-home-4: in German the bar's Select ("Auswählen") was squeezed to one letter a line (0.3.11 to 0.3.14),
# and the look's own words had no translations.
select = new[new.index('struct LibrarySelectButton'):new.index("/// The Library's banner:")]
check(re.search(r'ViewThatFits\(in: \.horizontal\) \{\s*Text\(title\)\.lineLimit\(1\)\.fixedSize\(\).*?\n\s*Image\(systemName:', select) is not None
      and '.accessibilityLabel(title)' in select, 'Select in the bar is one line, or a check mark when there is no room')
check('LibrarySelectButton(inBar: true)' in home and home.count('.layoutPriority(-1)') == 2, 'the bar uses it, and empty space gives way first')
catalog = json.loads(read('Localizable.xcstrings'))['strings']
said = set(re.findall(r'\bL\("((?:[^"\\]|\\.)*)"\)', home)) | {'Why this rating', 'Share Setup', 'New Library look', 'Runs with fixes', 'Not tested yet'}
left = sorted(t for t in said if len(catalog.get(t, {}).get('localizations', {})) != 6)
check(not left, 'every word of the look is in all six languages' + (f' (missing: {left})' if left else ''))

if shutil.which('swiftc'):
    part = home[home.index('struct LibraryStoreInfo'):home.index('/// Small facts under')]
    part = (part[:part.index('    static func load')] + part[part.index('    nonisolated static func parse'):]).replace('nonisolated ', '')
    ink = home[home.index('    nonisolated static func mostlyDark'):home.index("/// The game's name: its logo, else")].replace('nonisolated ', '')
    owned = read('SteamOwnedLibrary.swift')
    own = owned[owned.index('    func with(own: Date?)'):owned.index('    /// "12.5 hrs played')]
    main = 'import Foundation\nenum Ink {\n' + ink + 'struct SteamPlaytime { var minutes: Int; var lastPlayed: Int\n' + own + '}\n' + part + r'''
let navy: [UInt8] = [30, 31, 45, 255], white: [UInt8] = [255, 255, 255, 255], none: [UInt8] = [0, 0, 0, 0]
precondition(Ink.mostlyDark(navy + navy + white + none))
precondition(!Ink.mostlyDark(white + white + none + none) && !Ink.mostlyDark(none))
let steam = SteamPlaytime(minutes: 198, lastPlayed: 1000)
precondition(steam.with(own: Date(timeIntervalSince1970: 5000)).lastPlayed == 5000)
precondition(steam.with(own: Date(timeIntervalSince1970: 10)).lastPlayed == 1000 && steam.with(own: nil).lastPlayed == 1000)

let good = #"{"620":{"success":true,"data":{"short_description":"Tom &amp; Jerry&#39;s <b>big</b>  day","release_date":{"coming_soon":false,"date":"Apr 18, 2011"},"controller_support":"full"}}}"#
let i = LibraryStoreInfo.parse(Data(good.utf8), id: 620)
precondition(i?.text == "Tom & Jerry's big day" && i?.released == "Apr 18, 2011" && i?.controller == true)
let soon = #"{"5":{"success":true,"data":{"short_description":"x","release_date":{"coming_soon":true,"date":"2027"}}}}"#
let j = LibraryStoreInfo.parse(Data(soon.utf8), id: 5)
precondition(j != nil && j?.released == nil && j?.controller == false)
precondition(LibraryStoreInfo.parse(Data(#"{"5":{"success":false}}"#.utf8), id: 5) == nil)
precondition(LibraryStoreInfo.parse(Data("[]".utf8), id: 5) == nil)
print("ok")
'''
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / 'main.swift').write_text(main, encoding='utf-8')
        built = subprocess.run(['swiftc', '-o', d + '/t', d + '/main.swift'], capture_output=True, text=True)
        ran = subprocess.run([d + '/t'], capture_output=True, text=True) if built.returncode == 0 else built
        check(ran.stdout.strip() == 'ok', 'Steam\'s store answer, dark logos, the later last played' + ('' if ran.stdout.strip() == 'ok' else ran.stderr[-600:]))
else:
    print('SKIP: no swiftc, Steam\'s store answer not checked')
sys.exit(1 if bad else 0)
