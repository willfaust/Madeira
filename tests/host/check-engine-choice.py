#!/usr/bin/env python3
"""(engine-choice) The Engine choice on every game's page.

Compiles the real code with small stand-ins: LibraryEntry's engine fields (Library.swift), the
engine-choice extension (ObeliskLinux.swift) and HelpReport.swift. Checks which engine each choice
starts, why a game has no choice, the words in the log and that they reach the Get Help report.
SKIP without swiftc; --require-swift makes that a failure.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda n: (app / n).read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


library, linux, content = read('Library.swift'), read('ObeliskLinux.swift'), read('ContentView.swift')
check('MADEIRA_ENGINE_CHOICE' in library and '"env.MADEIRA_ENGINE_CHOICE"' in (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8'),
      'the switch is read and in the catalog')
for name, src in [('Library', library), ('EpicGames', read('EpicGames.swift')), ('EAGames', read('EAGames.swift'))]:
    check(src.count('EngineChoiceRows(entry: $entry') == 1, f'{name}.swift shows the Engine rows once')
check(re.search(r'entry\.engine = "ios"\n\s+entry\.engineBy = "madeira"', content) is not None, "Madeira's own switch is not logged as the player's pick")
check(content.index('let why = entry.wineLinuxBlocked') < content.index('linuxRuntimeNeeded = entry; return'), 'a blocked game says why before the runtime download is offered')
check('entry.engineWords(scan: true)' in read('LogTrail.swift'), 'each run logs its engine')

swiftc = shutil.which('swiftc') or next((p for p in ['/root/.local/share/swiftly/bin/swiftc'] if Path(p).exists()), None)
if not swiftc:
    check('--require-swift' not in sys.argv, 'swiftc is installed')
    print('SKIP: no swiftc, the real code was not run')
    sys.exit(1 if failures else 0)

fields = library[library.index('    var engine: String?\n'):library.index('    /// (eac-linux-toggle)')]
custom = library[library.index('    /// The Linux prefix key of a game added by hand'):library.index("    /// Fastsync's per-game switches")]
steam = re.search(r'struct ObeliskLinuxSteam \{.*?\n\}\n', linux, re.S)[0]   # (linux-steam-start)
extension = linux[linux.index('extension LibraryEntry {\n    /// Steam games Wine Linux can start'):linux.index('/// Game page › Advanced › Launch › Engine')]
stubs = '''
import Foundation
func L(_ s: String) -> String { s }
enum GameEngines { static func name(_ id: String) -> String? { nil } }   // (engine-switch) no engine registered here
struct Record { var requiresOwnershipToken = false }
@MainActor final class EpicLibrary { static let shared = EpicLibrary(); var installed: [String: Record] = ["Sugar": Record(), "Token": Record(requiresOwnershipToken: true), "Fine": Record()] }
@MainActor final class EALibrary { static let shared = EALibrary(); var installed: [String: Record] = ["ea1": Record()]; nonisolated static func safeName(_ s: String) -> String { s } }
enum AmazonInstall { static func tag(_ id: String) -> String { id } }
nonisolated(unsafe) var smallMap = false, noEac = false
enum ObeliskLinuxSession {
    static let bundledInThisBuild = true
    static func smallMapReason(for e: LibraryEntry) -> (player: String, log: String)? { smallMap ? ("small", "small") : nil }
    static func windowsEngineReason(for e: LibraryEntry) -> (player: String, log: String)? { smallMap || noEac ? ("why", "why") : nil }
}
struct LibraryEntry {
    var id = UUID(), title = "Game", relativePath = "Games/X/x.exe", bits = 64
    var steamAppID: Int?, epicAppName: String?, gogProductID: String?, itchGameID: Int?, eaOfferID: String?, amazonProductID: String?, xboxProductID: String?
    var hasEasyAntiCheatFiles = false
FIELDS
CUSTOM
}
STEAM
EXTENSION
'''.replace('STEAM', steam).replace('FIELDS', fields).replace('CUSTOM', custom).replace('EXTENSION', extension)
main = r'''
import Foundation
var bad = 0
func ok(_ c: Bool, _ s: String) { print((c ? "PASS: " : "FAIL: ") + s); if !c { bad += 1 } }
MainActor.assumeIsolated {
    var g = LibraryEntry()
    ok(!g.runsOnWineLinux && g.automaticEngine == "ios" && g.wineLinuxBlocked == nil, "a game added by hand: Automatic is Wine iOS, both engines offered")
    ok(g.engineWords(scan: true) == "Wine iOS, chosen by Automatic. Automatic uses Wine iOS for this game.", "words: Automatic")
    g.pickEngine("linux")
    ok(g.runsOnWineLinux && g.pickedEngine == "linux", "picked Wine Linux runs on Wine Linux")
    ok(g.engineWords(scan: true) == "Wine Linux, picked by the player. Automatic uses Wine iOS for this game. Easy Anti-Cheat files: no.", "words: picked, no anti-cheat")
    print("WORDS " + g.engineWords(scan: true))
    g.hasEasyAntiCheatFiles = true
    ok(g.engineWords(scan: true).hasSuffix("Easy Anti-Cheat files: yes."), "words: picked, anti-cheat")
    g.pickEngine("auto")
    ok(g.engine == nil && g.engineBy == nil && !g.runsOnWineLinux, "back to Automatic clears the pick")
    var rl = LibraryEntry(); rl.epicAppName = "Sugar"
    ok(rl.runsOnWineLinux && rl.automaticEngine == "linux" && rl.pickedEngine == nil, "Rocket League: Automatic is Wine Linux")
    rl.pickEngine("ios")
    ok(!rl.runsOnWineLinux && rl.engineWords(scan: false).hasPrefix("Wine iOS, picked by the player. Automatic uses Wine Linux"), "Rocket League: Wine iOS picked")
    rl.engineBy = nil
    ok(rl.engineWords(scan: false).hasPrefix("Wine iOS, kept from an older Madeira."), "a stored Wine iOS of an older build is not called a pick")
    rl.engineBy = "madeira"; noEac = true
    ok(rl.pickedEngine == nil && rl.automaticEngine == "ios" && rl.engineWords(scan: true) == "Wine iOS, chosen by Madeira for this device or config. Automatic uses Wine iOS for this game.", "Madeira's own switch")
    noEac = false; smallMap = true
    ok(rl.wineLinuxBlocked != nil && LibraryEntry().wineLinuxBlocked != nil, "small address map: no Wine Linux, and why")
    smallMap = false
    var old = LibraryEntry(); old.engine = "linux"
    ok(old.engineWords(scan: false).contains("picked by the player"), "Wine Linux stored by an older build was the player's pick")
    var s = LibraryEntry(); s.steamAppID = 311210
    ok(s.wineLinuxBlocked?.contains("Madeira Dock") == true, "Steam: says why")
    s.steamAppID = 924970; ok(s.wineLinuxBlocked == nil && s.wineLinuxPrefixKey == "steam-924970", "Back 4 Blood from Steam: offered (linux-steam-start)")
    var b = LibraryEntry(); b.bits = 32
    ok(b.wineLinuxBlocked?.contains("32-bit") == true, "32-bit: says why")
    var e = LibraryEntry(); e.epicAppName = "Token"
    ok(e.wineLinuxBlocked != nil, "Epic ownership check: says why")
    e.epicAppName = "Fine"; ok(e.wineLinuxBlocked == nil && e.wineLinuxPrefixKey == "Fine", "other Epic games: offered")
    e.epicAppName = "Gone"; ok(e.wineLinuxBlocked != nil, "Epic game not installed: says so")
    var a = LibraryEntry(); a.eaOfferID = "ea1"; ok(a.wineLinuxBlocked == nil && a.wineLinuxPrefixKey == "ea-ea1", "EA: offered")
    var r = LibraryEntry(); r.relativePath = "x.exe"; ok(r.wineLinuxBlocked != nil, "a program directly on C: says why")
    var o = LibraryEntry(); o.gogProductID = "77"; o.relativePath = "GOG Games/Foo/bin/foo.exe"
    ok(o.wineLinuxBlocked == nil && o.wineLinuxPrefixKey == "gog-77" && o.wineLinuxCustomFolderAndProgram! == ("GOG Games/Foo", "bin/foo.exe"), "GOG: offered, its own folder")
    var i = LibraryEntry(); i.itchGameID = 5; i.relativePath = "itch/Bar/bar.exe"
    ok(i.wineLinuxPrefixKey == "itch-5" && i.wineLinuxCustomFolderAndProgram! == ("itch/Bar", "bar.exe"), "itch.io: offered, its own folder")
    var z = LibraryEntry(); z.amazonProductID = "abc"; z.relativePath = "Amazon/Foo_1/Bin/foo.exe"
    ok(z.wineLinuxBlocked == nil && z.wineLinuxPrefixKey == "amazon-abc" && z.wineLinuxCustomFolderAndProgram! == ("Amazon/Foo_1", "Bin/foo.exe"), "Amazon: offered, its own folder")
}
exit(bad == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'stubs.swift').write_text('enum MadeiraConfig { static func flag(_ k: String, fallback: Bool = true) -> Bool { fallback } }\n' + stubs, encoding='utf-8')
    (tmp / 'main.swift').write_text(main, encoding='utf-8')
    built = subprocess.run([swiftc, '-o', str(tmp / 't'), str(tmp / 'stubs.swift'), str(tmp / 'main.swift')], capture_output=True, text=True)
    check(built.returncode == 0, 'the engine code compiles')
    if built.returncode:
        print(built.stderr[-3000:])
        sys.exit(1)   # nothing below can run
    run = subprocess.run([str(tmp / 't')], capture_output=True, text=True)
    print(run.stdout, end='')
    failures += run.stdout.count('FAIL: ')
    check(run.returncode == 0, 'all engine cases ran')
# The report's Engine line, from the run's own log line, with the real HelpReport.swift.
dock, summary, scrub, report = read('MadeiraDock.swift'), read('LogSummary.swift'), read('PrivacyScrub.swift'), read('HelpReport.swift')
dock = dock[dock.index('    struct Report {'):dock.index('    @MainActor private static var lastReport =')]
words = 'Wine Linux, picked by the player. Automatic uses Wine iOS for this game. Easy Anti-Cheat files: no.'
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    log = '[14:10:00.000] [INFO] [run-start] #1 Game\n{}[14:10:02.000] [INFO] [step] Game +1.00s session\n'
    (tmp / 'new.txt').write_text(log.format('[14:10:01.000] [INFO] [engine-choice] engine in this run: ' + words + '\n'), encoding='utf-8')
    (tmp / 'old.txt').write_text(log.format(''), encoding='utf-8')
    strip = lambda s: s.replace('import Foundation\n', '', 1)
    (tmp / 'main.swift').write_text('import Foundation\nenum MadeiraConfig { static func flag(_ n: String, fallback: Bool = true) -> Bool { fallback } }\nenum MadeiraDock {\n'
        + dock + '\n}\n' + strip(summary) + '\n' + strip(scrub) + '\n' + strip(report) + """
for name in ["new", "old"] {
    let part = HelpReport.read(URL(fileURLWithPath: CommandLine.arguments[1] + "/" + name + ".txt"))
    print("== " + name); print(HelpReport.text(build: "b", device: "d", log: part, game: nil, cfg: nil, title: "Game"))
}
""", encoding='utf-8')
    built = subprocess.run([swiftc, '-o', str(tmp / 't'), str(tmp / 'main.swift')], capture_output=True, text=True)
    check(built.returncode == 0, 'HelpReport.swift compiles')
    out = subprocess.run([str(tmp / 't'), str(tmp)], capture_output=True, text=True).stdout if built.returncode == 0 else ''
    new, _, old = out.partition('== old')
    check('\nEngine in this run: ' + words + '\n' in new, 'the report names the engine and who picked it, on one line')
    check('PLAYER' in old and 'Engine in this run' not in old, 'a log without the line gives a report without it')

print('OK' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
