#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt2-page-save: a game page's settings are kept (env.MADEIRA_HUNT2_PAGE_SAVE).

Runs the real save(), useMadeiraDock() and page functions of Library.swift, the bodies of its onAppear/onDisappear, the
in-game mouse settings' store() (ContentView.swift) and Get Help's engine button (GetHelpView.swift), with small
stand-ins for the views, the entry and the recommended lists.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
read = lambda n: (root / 'app/Madeira' / n).read_text(encoding='utf-8')
lib, content, helpv = read('Library.swift'), read('ContentView.swift'), read('GetHelpView.swift')


def block(src, start, frm=0, need=True):
    """From `start` to the brace that closes its first one."""
    i = src.find(start, frm)
    if i < 0:
        if need: sys.exit('FAIL: not found: ' + start)
        return ''
    j = src.index('{', i); depth = 0; k = j
    while True:
        depth += {'{': 1, '}': -1}.get(src[k], 0)
        if depth == 0: return src[i:k + 1]
        k += 1


def body(text):
    """Inside the outer braces, without the closure's `_ in`."""
    inner = text[text.index('{') + 1:-1] if text else ''
    return re.sub(r'^\s*_ in', '', inner)


detail = lib.index('struct LibraryDetail: View')
opened = lib.index('madeira-bcd: the game\'s own switches and config file, and its recommended settings.', detail)
sub = lib[lib.index('@ViewBuilder private func page(_ page: Page)'):lib.index('@ViewBuilder private func resetButton')]
follow = block(lib, 'struct GamePageFollow')
call = lib[lib.index('.modifier(GamePageFollow('):]; call = call[:call.index('.confirmationDialog(')]
functions = '\n'.join(block(lib, 'private func ' + f, detail, need=False) for f in ('savePage()', 'keepChanges()')) \
    + '\n' + block(lib, '@discardableResult private func followStored()', detail, need=False)
subs = lambda name: body(block(sub, name, need=False))
closing = lib[lib.index('.onDisappear { if !leaving', opened):]
closing = body(block(closing, '.onDisappear'))
back = block(lib, 'fileprivate func lookBack()')
back = [l for l in body(back).splitlines() if 'save' in l and '//' not in l][0]
asks_left = 'keepChanges()' if 'left: { keepChanges() }' in call and 'willResignActiveNotification)) { _ in left() }' in follow else ''
engine = block(helpv, 'greyButton(L("Set Engine to Automatic"), "arrow.uturn.backward")')
engine = body(engine)
mouse = block(content, 'func store(_ change: (inout LibraryEntry) -> Void)')
start = block(lib, 'private func start()', detail, need=False) or block(lib, 'func start()', detail)
start_first = 'followStored()' if re.search(r'guard !leaving else \{ return \}\n\s*followStored\(\)', start) else ''

swift = r'''
import Foundation
struct L { static func n(_ s: String) -> String { s } }
struct LibraryEntry: Codable {
    var id = UUID(); var title = "Game"; var relativePath = "Games/a.exe"
    var steamAppID: Int?, gogProductID: String?, itchGameID: Int?, epicAppName: String?, eaOfferID: String?, amazonProductID: String?, xboxProductID: String?
    var coverFile: String?, resolution: String?, fpsMode: String?, engine: String?, screenEffects: String?, videoFrames: Int?, mouseSpeed: Double?
    var steamStart: String?, arguments = "", launchMode: String?, startServices: Bool?, workingDirectory: String?
    var lastPlayed: Date?, loadedDirectX: String?, metadataChecked: Date?, metadataRevision: Int?, steamMetadataInstall: String?
    var folderBytes: Int64?, bits = 64, graphicsAPI: String?
    var windowsPath: String { "C:\\" + relativePath }
    var startsSteamGameDirectly: Bool { steamStart == "direct" }
    mutating func pickEngine(_ e: String) { engine = e == "auto" ? nil : e }
    SAME
}
enum GamePageCurrent { static var on = true }
enum MadeiraConfig { static func flag(_ n: String) -> Bool { !CommandLine.arguments.contains("off") } }
final class LogStore { static let shared = LogStore(); enum Level { case info, error }; func log(_ s: String, level: Level = .info) {} }
enum GameRecommendations {   // a list with an FPS limit of its own, for a game new to the library
    @discardableResult static func prepare(_ e: inout LibraryEntry, new: Bool = false) -> Bool { if new { e.fpsMode = "30" }; return new }
}
GAMEPAGESAVE
final class LibraryModel {
    static let shared = LibraryModel()
    var entries: [LibraryEntry] = []; var error: String?; var readOnly = false; var current: UUID?; var activeEntry: LibraryEntry?
    var movedPaths: [UUID: (from: String, to: String)] = [:]
    @discardableResult func persist(_ next: [LibraryEntry], wait: Bool = false, metadata: Set<UUID>? = nil) -> Bool { entries = next; return true }
    SAVE
    OUTSIDE
    USEDOCK
}
final class Page {
    let model: LibraryModel; var entry: LibraryEntry; var leaving = false; var pageBase: Data?; var seen = 0
    init(_ m: LibraryModel, _ id: UUID) { model = m; entry = m.entries.first { $0.id == id }!; seen = m.outsideChanges[id] ?? 0 }
    init(_ m: LibraryModel, new: LibraryEntry) { model = m; entry = new }
    func reloadBCD() {}
    func migrateEntryOptions() {}
    func prepareRecommendation() { let isNew = !model.entries.contains { $0.id == entry.id }; if GameRecommendations.prepare(&entry, new: isNew) { model.save(entry) } }
    FUNCTIONS
    func appear() { APPEAR }
    func disappear() { DISAPPEAR }
    func subAppear() { SUBAPPEAR }
    func subDisappear() { SUBDISAPPEAR }
    func leftFront() { LEFT }
    func back() { BACK }
    func play() -> LibraryEntry { STARTFIRST
        model.save(entry); return entry }
    func update() { if model.outsideChanges[entry.id, default: 0] != seen, GamePageCurrent.on { seen = model.outsideChanges[entry.id]!; REPLACED } }
}
final class HelpSheet {   // Get Help over the page, with the page's entry
    let model: LibraryModel, entry: LibraryEntry?; var engineBack = false
    init(_ m: LibraryModel, _ e: LibraryEntry) { model = m; entry = e }
    func automatic() { ENGINE }
}
struct Keys { let library: LibraryModel
    func speed(_ v: Double) {
        MOUSE
        store { $0.mouseSpeed = v }
    }
}
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
func world() -> (LibraryModel, UUID) { let m = LibraryModel(); let e = LibraryEntry(); m.entries = [e]; return (m, e.id) }
do {
    let (m, id) = world(); let p = Page(m, id); p.appear()
    p.entry.resolution = "1280x720"; p.leftFront()
    check(m.entries[0].resolution == "1280x720", "J1 changed on the game page, then Madeira is closed from the app switcher")
}
do {
    let (m, id) = world(); let p = Page(m, id); p.appear(); p.disappear(); p.subAppear()   // Display is pushed over it
    p.entry.resolution = "1280x720"; p.leftFront()
    check(m.entries[0].resolution == "1280x720", "J1 changed on Display, then Madeira is closed from the app switcher")
    p.entry.resolution = "1920x1080"; p.subDisappear()
    check(m.entries[0].resolution == "1920x1080", "J1 changed on Display, then the tab is tapped again (the page under it does not come back)")
}
do {
    let (m, id) = world(); m.current = id; m.activeEntry = m.entries[0]
    m.entries[0].screenEffects = "crt"; m.entries[0].videoFrames = 2   // LibraryModel.setScreenEffects / setVideoFrames
    Keys(library: m).speed(1.5)
    check(m.entries[0].mouseSpeed == 1.5 && m.activeEntry?.mouseSpeed == 1.5, "J2 the mouse speed set in the game is stored")
    check(m.entries[0].screenEffects == "crt" && m.entries[0].videoFrames == 2, "J2 Screen effects and Smooth motion chosen before it stay")
}
do {
    let (m, id) = world(); let a = Page(m, id); a.appear(); a.disappear()          // left open on one tab
    let b = Page(m, id); b.appear(); b.entry.resolution = "1280x720"; b.disappear() // changed on another
    a.appear()
    check(a.entry.resolution == "1280x720", "J3 the page left open on another tab shows the change")
    a.back(); a.disappear()
    check(m.entries[0].resolution == "1280x720", "J3 closing that page keeps the change")
    let c = Page(m, id); c.appear(); b.entry.fpsMode = "60"; b.disappear()
    check(c.play().fpsMode == "60", "J3 Play on that page starts with the change")
}
do {
    let (m, id) = world(); m.entries[0].engine = "linux"; let p = Page(m, id); p.appear()
    HelpSheet(m, p.entry).automatic(); p.update(); p.disappear()
    check(m.entries[0].engine == nil, "J4 Get Help's Set Engine to Automatic stays after the page closes")
}
do {
    let (m, id) = world(); m.entries[0].steamStart = "direct"; let p = Page(m, id); p.appear(); p.entry.arguments = "-x"; p.disappear(); p.appear()
    m.useMadeiraDock(id); p.update(); p.disappear()
    check(m.entries[0].steamStart == nil, "J4 Use Madeira Dock stays after the page closes")
}
do {
    let m = LibraryModel(); var own = LibraryEntry(); own.gogProductID = "7"
    let p = Page(m, new: own); p.entry.fpsMode = "60"                    // opened while its download was being finished
    var made = LibraryEntry(); made.gogProductID = "7"; made.coverFile = "c.jpg"; m.entries = [made]
    m.save(p.entry)
    check(m.entries.count == 1 && m.entries[0].fpsMode == "60" && m.entries[0].coverFile == "c.jpg", "J5 a page opened while the download ended keeps its settings and the cover")
}
do {   // as before
    let (m, id) = world(); let p = Page(m, id); p.appear(); p.entry.arguments = "-w"; p.disappear()
    check(m.entries[0].arguments == "-w", "kept: closing the page saves")
    let q = Page(m, id); q.appear(); q.entry.arguments = "-q"; q.leaving = true; q.leftFront(); q.subDisappear()
    check(m.entries[0].arguments == "-w", "kept: a page that is leaving saves nothing")
    let r = Page(m, id); r.appear(); r.entry.arguments = "-r"; m.current = id; r.leftFront()
    check(m.entries[0].arguments == "-w", "kept: nothing over the entry of the running game")
    m.current = nil
    var steam = LibraryEntry(); steam.steamAppID = 5
    let s = Page(m, new: steam); s.appear(); s.disappear()
    check(m.entries.count == 2 && m.entries[1].fpsMode == "30", "kept: a game's first page adds its entry, with the recommended settings")
    let t = Page(m, id); t.entry.relativePath = "New/a.exe"; t.appear(); t.disappear()
    check(m.entries[0].relativePath == "New/a.exe", "kept: the store's new folder is stored")
}
'''
save = block(lib, 'func save(_ entry: LibraryEntry, metadata: Bool = false)')
outside = lib[lib.index('private(set) var outsideChanges'):]
outside = '\n'.join(outside.splitlines()[:2])
fill = {'GAMEPAGESAVE': block(lib, 'enum GamePageSave', need=False), 'USEDOCK': block(lib, 'func useMadeiraDock(_ id: UUID)'), 'OUTSIDE': outside,
        'SAME': block(lib, 'func isSameStoreGame', need=False), 'FUNCTIONS': functions, 'DISAPPEAR': closing, 'SUBDISAPPEAR': subs('.onDisappear {'),
        'SUBAPPEAR': subs('.onAppear {'), 'APPEAR': body(block(lib, '.onAppear', opened)), 'LEFT': asks_left, 'BACK': back,
        'STARTFIRST': start_first, 'REPLACED': body(block(call, 'replaced: {')), 'ENGINE': engine, 'MOUSE': mouse, 'SAVE': save}
swift = re.sub(r'\b(' + '|'.join(fill) + r')\b', lambda m: fill[m.group(1)], swift)

swiftc = shutil.which('swiftc') or os.path.expanduser('~/sw/swift-6.2-RELEASE-ubuntu24.04/usr/bin/swiftc')
if not os.path.exists(swiftc): print('SKIP: no swiftc'); sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    d = Path(d); (d / 'main.swift').write_text(swift, encoding='utf-8')
    r = subprocess.run([swiftc, '-swift-version', '5', '-suppress-warnings', str(d / 'main.swift'), '-o', str(d / 't')], capture_output=True, text=True)
    if r.returncode: print(r.stderr[:4000]); sys.exit('FAIL: does not compile')
    out = subprocess.run([str(d / 't')], capture_output=True, text=True)
    print(out.stdout, end='')
    bad = out.returncode != 0 or 'FAIL' in out.stdout or 'PASS' not in out.stdout
    if 'enum GamePageSave' in lib:   # the off switch: as before
        off = subprocess.run([str(d / 't'), 'off'], capture_output=True, text=True).stdout
        ok = 'FAIL: J1' in off and 'FAIL: J2' in off and 'FAIL: J3' in off and 'FAIL: J4' in off and 'FAIL: J5' in off and 'FAIL: kept' not in off
        print(('PASS' if ok else 'FAIL') + ': switched off, all of it is as before'); bad |= not ok
sys.exit(1 if bad else 0)
