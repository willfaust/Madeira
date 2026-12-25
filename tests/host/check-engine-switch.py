#!/usr/bin/env python3
"""(engine-switch) Engines beside the Wine ones.

Compiles the real core of app/Madeira/GameEngines.swift (registry, rules, LibraryEntry helpers) with
small stand-ins and runs it: nothing changes with no engine registered, a registered engine is offered
and started only where the rules say, the off line removes it, and bad ids are refused. Also checks by
text that the app's start, picker, quit and log sites are wired. The iOS half (OutsideEngineSession)
needs UIKit and is not compiled here. SKIP without swiftc; --require-swift makes that a failure.
"""
from pathlib import Path
import shutil, subprocess, sys, tempfile
from targets import main_project

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
read = lambda n: (app / n).read_text(encoding='utf-8')
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


engines, library, linux, content, trail = read('GameEngines.swift'), read('Library.swift'), read('ObeliskLinux.swift'), read('ContentView.swift'), read('LogTrail.swift')
catalog = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
project = main_project((root / 'app/Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8'))
check('MadeiraConfig.flag("MADEIRA_ENGINE_SWITCH", fallback: true)' in engines and '"env.MADEIRA_ENGINE_SWITCH"' in catalog, 'the switch is read and in the catalog')
check(sum('GameEngines.swift' in line for line in project.splitlines()) == 4, 'GameEngines.swift is in the Xcode project (4 lines)')
check(content.index('if let outside = entry.outsideEngine {') < content.index('if entry.runsOnWineLinux, let why = ObeliskLinuxSession.windowsEngineReason'),
      'Play asks for a registered engine before the Wine Linux and Wine iOS routes')
start = content[content.index('if let outside = entry.outsideEngine {'):content.index('// (linux-auto-windows) a game set to Wine Linux')]
check('if outside.info.needsJIT {' in start and start.index('if outside.info.needsJIT {') < start.index('jitReadyForLaunch'), 'JIT is asked for only when the engine says it needs it')
check(start.rstrip().endswith('return\n        }'.rstrip()) or 'return\n        }\n' in start, 'that route always returns')
check('ForEach(extras, id: \\.id)' in linux and 'entry.shownEngineChoice' in linux, 'the Engine picker lists registered engines')
check('if extras.isEmpty, let why = linuxWhy' in linux, 'with no engine registered the no-choice row is as before')
check(library.count('OutsideEngineSession.shared.running') >= 5 and 'func finishOutsideEngineSession()' in library, 'starting screen, quit and end follow a registered engine')
check('entry.outsideEngineWords ?? entry.engineWords(scan: true)' in trail, 'the run\'s Engine line names a registered engine')
check('exit(0)' not in engines.split('// MARK: engine-switch session')[0], 'the core never ends the app')

swiftc = shutil.which('swiftc') or next((p for p in ['/root/.local/share/swiftly/bin/swiftc', '/opt/swift/usr/bin/swiftc'] if Path(p).exists()), None)
if not swiftc:
    check('--require-swift' not in sys.argv, 'swiftc is installed')
    print('SKIP: no swiftc, the real code was not run')
    sys.exit(1 if failures else 0)

core = engines[engines.index('// MARK: engine-switch core'):engines.index('// MARK: engine-switch session')]
stubs = '''
import Foundation
func L(_ s: String) -> String { s }
enum GameEnginesSwitch { static func read() -> Bool { true } }
struct LibraryEntry {
    var title = "Game", bits = 64
    var engine: String?, engineBy: String?
    var desktop: Bool?, bigPicture: Bool?
    var isBatch = false
    var steamAppID: Int?, epicAppName: String?, gogProductID: String?, itchGameID: Int?, eaOfferID: String?, amazonProductID: String?
    var wineLinuxCustomKey: String { gogProductID.map { "gog-" + $0 } ?? "custom-1" }
    var pickedEngine: String? { engineBy == "madeira" ? nil : engine }
    mutating func pickEngine(_ choice: String) { engine = choice == "auto" ? nil : choice; engineBy = choice == "auto" ? nil : "player" }
}
'''
main = '''
import Foundation
final class Fake: OutsideGameEngine {
    let info: GameEngineInfo
    init(_ id: String, bits: Set<Int> = [64], jit: Bool = false) { info = GameEngineInfo(id: id, name: id.capitalized, needsJIT: jit, bits: bits) }
    func blocked(_ request: EngineStartRequest) -> String? { nil }
    func start(_ request: EngineStartRequest, host: EngineSessionHost) {}
    func requestStop() {}
    func forceStop() -> Bool { true }
    func key(_ vk: Int32, down: Bool) {}
    func pointer(x: Int32, y: Int32, flags: UInt32, data: UInt32) {}
    func text(_ scalar: UInt32) {}
    func pad(slot: Int, state: EnginePadState) {}
}
var failed = 0
func expect(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failed += 1 } }

// 1. No engine registered: nothing is offered, every game stays where it was.
var game = LibraryEntry()
expect(!GameEngines.any && GameEngines.all.isEmpty, "no engine registered: none listed")
expect(game.outsideEngine == nil && game.outsideEngineWords == nil, "no engine registered: a game on Automatic has no outside engine")
game.engine = "jitless"; game.engineBy = "player"
expect(game.outsideEngine == nil && game.shownEngineChoice == "auto", "a stored engine this build lacks is ignored and shows as Automatic")
game.engine = "linux"
expect(game.outsideEngine == nil && game.shownEngineChoice == "linux", "Wine Linux picks are untouched")

// 2. Bad ids are refused.
for bad in ["", "auto", "ios", "linux", "Jitless", "jit less", "a/b", String(repeating: "x", count: 25)] {
    expect(!GameEngines.register(Fake(bad)), "id refused: '" + bad + "'")
}
expect(!GameEngines.any, "refused engines are not listed")

// 3. One engine registered.
expect(GameEngines.register(Fake("jitless")), "a well-formed engine registers")
expect(!GameEngines.register(Fake("jitless")), "the same id cannot register twice")
expect(GameEngines.all.count == 1 && GameEngines.name("jitless") == "Jitless" && GameEngines.name("ios") == nil, "it is listed by id and name")
game = LibraryEntry()
expect(game.outsideEngine == nil, "Automatic stays on the Wine engines while Wine iOS is in the build")
expect(GameEngines.wineIOSInThisBuild && GameEngines.automatic == nil, "this build has Wine iOS, so Automatic has no outside engine")
game.pickEngine("jitless")
expect(game.outsideEngine?.info.id == "jitless" && game.shownEngineChoice == "jitless", "the player's pick starts on the registered engine")
expect(game.outsideEngineWords == "Jitless, picked by the player.", "the log words name it and who picked it")
game.engineBy = "madeira"
expect(game.outsideEngine == nil, "an engine Madeira set itself is not the player's pick")
game.pickEngine("jitless"); game.desktop = true
expect(game.outsideEngine == nil, "the Desktop entry never leaves Wine iOS")
game.desktop = nil; game.bigPicture = true
expect(game.outsideEngine == nil, "Big Picture never leaves Wine iOS")
game.bigPicture = nil
game.pickEngine("ios")
expect(game.outsideEngine == nil && game.shownEngineChoice == "ios", "a Wine iOS pick stays on Wine iOS")
game.pickEngine("auto")
expect(game.engine == nil && game.outsideEngine == nil, "back to Automatic")

// 4. Madeira's own reasons before the engine is asked.
let info = GameEngines.all[0].info
game.bits = 32
expect(game.outsideEngineBlockedByMadeira(info) != nil, "a 32-bit game is refused by a 64-bit-only engine")
game.bits = 64; game.isBatch = true
expect(game.outsideEngineBlockedByMadeira(info) != nil, "a batch entry is refused")
game.isBatch = false
expect(game.outsideEngineBlockedByMadeira(info) == nil, "a 64-bit program is not refused")
expect(game.outsideEngineBlockedByMadeira(GameEngineInfo(id: "x", name: "X", bits: [32, 64])) == nil, "an engine that runs both kinds refuses neither")

// 5. Keys and stores.
game.steamAppID = 620
expect(game.engineKey == "steam-620" && game.engineStore == "steam", "Steam key and store")
game.steamAppID = nil; game.epicAppName = "Sugar"
expect(game.engineKey == "epic-Sugar" && game.engineStore == "epic", "Epic key and store")
game.epicAppName = nil; game.gogProductID = "12"
expect(game.engineKey == "gog-12" && game.engineStore == "gog", "GOG key and store")
game.gogProductID = nil
expect(game.engineKey == "custom-1" && game.engineStore == nil, "a game added by hand")

// 6. Launch arguments.
expect(GameEngines.split(arguments: "") == [], "no arguments")
expect(GameEngines.split(arguments: "-a  -b") == ["-a", "-b"], "plain arguments")
expect(GameEngines.split(arguments: "-map \\"My Map\\" -x") == ["-map", "My Map", "-x"], "quoted arguments stay together")
expect(GameEngines.split(arguments: "\\"\\" -x") == ["", "-x"], "an empty quoted argument is kept")

// 7. The off line.
game.pickEngine("jitless")
GameEngines.switchOn = false
expect(!GameEngines.any && game.outsideEngine == nil && game.shownEngineChoice == "auto", "env.MADEIRA_ENGINE_SWITCH = 0: no engine offered, the pick is ignored")
GameEngines.switchOn = true
expect(game.outsideEngine != nil, "and it is back with the switch on")

// 8. Two engines keep their order.
expect(GameEngines.register(Fake("second-1", bits: [32, 64], jit: true)), "a second engine registers")
expect(GameEngines.all.map { $0.info.id } == ["jitless", "second-1"], "engines keep the order they registered in")
GameEngines.removeAll()
expect(!GameEngines.any, "removeAll empties the list")
print(failed == 0 ? "ENGINE CASES OK" : "ENGINE CASES FAILED \\(failed)")
exit(failed == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'core.swift').write_text(stubs + core, encoding='utf-8')
    (tmp / 'main.swift').write_text(main, encoding='utf-8')
    built = subprocess.run([swiftc, '-swift-version', '5', '-o', str(tmp / 'run'), str(tmp / 'core.swift'), str(tmp / 'main.swift')], capture_output=True, text=True)
    check(built.returncode == 0, 'the core of GameEngines.swift compiles')
    if built.returncode != 0:
        print(built.stderr[-3000:])
    else:
        ran = subprocess.run([str(tmp / 'run')], capture_output=True, text=True)
        print(ran.stdout, end='')
        check(ran.returncode == 0 and 'ENGINE CASES OK' in ran.stdout, 'all engine cases ran')
        # The same core with Wine iOS compiled out: Automatic is the registered engine.
        (tmp / 'b').mkdir()
        (tmp / 'b' / 'main.swift').write_text(main[:main.index('var failed = 0')] + '''
var game = LibraryEntry()
precondition(GameEngines.register(Fake("jitless")))
precondition(!GameEngines.wineIOSInThisBuild && GameEngines.automatic?.info.id == "jitless")
precondition(game.outsideEngine?.info.id == "jitless" && game.outsideEngineWords == "Jitless, chosen by Automatic.")
game.engine = "ios"; game.engineBy = "player"
precondition(game.outsideEngine?.info.id == "jitless")
game.desktop = true
precondition(game.outsideEngine == nil)
print("NO-WINE-IOS OK")
''', encoding='utf-8')
        built2 = subprocess.run([swiftc, '-swift-version', '5', '-D', 'MADEIRA_NO_WINE_IOS', '-o', str(tmp / 'run2'), str(tmp / 'core.swift'), str(tmp / 'b' / 'main.swift')], capture_output=True, text=True)
        ran2 = subprocess.run([str(tmp / 'run2')], capture_output=True, text=True) if built2.returncode == 0 else None
        if built2.returncode != 0:
            print(built2.stderr[-2000:])
        check(ran2 is not None and ran2.returncode == 0 and 'NO-WINE-IOS OK' in ran2.stdout, 'a build without Wine iOS puts every game on the registered engine')

print('OK' if not failures else f'{failures} FAILED')
sys.exit(1 if failures else 0)
