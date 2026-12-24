#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""(store-copy-lists) Copies from Epic, GOG and Game Pass get their game's own list and per-game switches.

Players' reports (0.2.209 to 0.2.236) of games Madeira has a list for said "a game without a list of its own", because the
store starts another program: FactoryGameEGS.exe, UplayLaunch.exe, F10.exe ... Runs the real GameRecommendations.swift,
GameRecommendationsApply.swift, RecommendedMerge.swift and TestDefaults.matches over the paths of those reports. Without
swiftc only the tables are checked.
"""
import json, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / 'app/Madeira'
defaults = (APP / 'TestDefaults.swift').read_text(encoding='utf-8')
catalog = (APP / 'ConfigCatalog.generated.swift').read_text(encoding='utf-8')
generator = (HERE.parents[1] / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')

EPIC = 'Program Files/Epic Games/'
ROCKET, FNV = EPIC + 'rocketleague/Binaries/Win64/Launcher.exe', EPIC + 'FalloutNewVegas/Launcher.exe'
TRACKMANIA, BATMAN = EPIC + 'TrackmaniaNext/UplayLaunch.exe', 'GOG Games/Batman Arkham City GOTY/Binaries/Win32/BatmanAC.exe'
MCD2, SUB2 = 'XboxGames/Minecraft Dungeons II/Dungeons.exe', 'XboxGames/Subnautica 2 (Game Preview)/Subnautica2.exe'
SILKSONG, HADES2 = 'XboxGames/Hollow Knight_ Silksong/UnityCrashHandler64.exe', 'XboxGames/Hades II/F10.exe'
SWITCHES = {
    'HEAP_TAIL_KEEP': ROCKET, 'POOL_FIT': ROCKET, 'DSOUND_LISTENER_LOCK': FNV, 'DSOUND_ZERO_ALIGN_GUARD': FNV, 'DSOUND_FREE_QUARANTINE': FNV,
    'X64_HOOK_ZONE': TRACKMANIA, 'SELF_WRITE': TRACKMANIA, 'SELF_WRITE_PRIVATE': TRACKMANIA, 'RESERVED_MERGE_GUARD': TRACKMANIA,
    'SLEEP_KERNEL_APC': TRACKMANIA, 'OVERLAPPED_SYSTEM_APC': TRACKMANIA, 'WOW_SMALL_VA_SLOTS': BATMAN, 'DXIL_DUAL_SOURCE': SUB2,
    'OPTIN_DLLS': MCD2, 'WG_64BIT': MCD2, 'EC_NATIVE_NOWRITE': HADES2, 'REPORT_HZ': SILKSONG, 'EMU_DISPATCH_GAP': SILKSONG,
}
movies = ' '.join(re.findall(r'"([^"]*)"', re.search(r'static let unrealMovies = (.*?)\n\n', defaults, re.S)[1]))
hook64 = re.search(r'_HOOK64 = \((.*?)\)\n', generator, re.S)[1]
tables = {}
for name in SWITCHES:
    row = re.search(rf'key: "env\.MADEIRA_{name}"[^\n]*testGames: "([^"]*)"', catalog)
    own = re.search(rf'\("MADEIRA_{name}", "[^"]*", ([^\n]*)', defaults)
    assert row or own, name
    if row:
        # The generator writes this file: both have to name the folder, or the next run of it drops the match.
        source = re.search(rf'"env\.MADEIRA_{name}": \("[^"]*", "[^"]*", ([^\n]*?)\),', generator)
        assert source, f'{name}: no generator row'
        games = source[1].replace('_HOOK64 +', hook64).replace('_HOOK64', hook64)
        games = ' '.join(re.findall(r'"([^"]*)"', games))
        assert set(games.split()) == set(row[1].split()), f'{name}: the generator and the catalog differ'
    tables[name] = row[1] if row else (movies if own[1].startswith('unrealMovies') else re.match(r'"([^"]*)"', own[1])[1])
print(f'PASS: {len(tables)} per-game switches, the generator and the catalog agree')

text = (HERE / 'check-game-recommendations.py').read_text(encoding='utf-8')
space = {'__file__': str(HERE / 'check-game-recommendations.py'), '__name__': 'stand-ins'}
argv, sys.argv = sys.argv, sys.argv[:1]
exec(compile(text.split("\nmain = r'''")[0], 'check-game-recommendations.py', 'exec'), space)
sys.argv = argv
stubs = space['stubs']
start = stubs.index('enum RecommendedMerge {')
stubs = stubs[:start] + stubs[stubs.index('enum SharedConfigs {'):]
matches = defaults[defaults.index('    static func matches('):]
stubs += '\nenum PerGame {\n' + matches[:matches.index('\n    }\n') + 7] + '}\n'

MAIN = r'''import Foundation
typealias R = GameRecommendations
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { exit(1) } }
for k in ["madeira.recommended.applied", "madeira.recommended.merged", "madeira.recommended.mergeDeclined", "madeira.recommended.mergePending"] {
    UserDefaults.standard.removeObject(forKey: k)
}
func entry(_ title: String, _ path: String) -> LibraryEntry { LibraryEntry(title: title, windowsPath: "C:\\" + path.replacingOccurrences(of: "/", with: "\\")) }
func id(_ path: String) -> String? { R.recommendation(for: entry("x", path))?.id }
let epic = "Program Files/Epic Games/"
// The paths of the reports.
for (path, list) in [(epic + "Satisfactory/FactoryGameEGS.exe", "satisfactory-epic"), (epic + "TrackmaniaNext/UplayLaunch.exe", "trackmania"),
                     (epic + "CitiesSkylines/dowser.exe", "cities-skylines"), ("GOG Games/Batman Arkham City GOTY/Binaries/Win32/BatmanAC.exe", "batman-arkham-city-goty"),
                     ("XboxGames/Hades II/F10.exe", "hades-ii"), ("XboxGames/Hollow Knight_ Silksong/UnityCrashHandler64.exe", "hollow-knight-silksong"),
                     ("External/XboxGames/Hollow Knight_ Silksong/Hollow Knight Silksong.exe", "hollow-knight-silksong"),
                     ("XboxGames/Subnautica 2 (Game Preview)/Subnautica2.exe", "subnautica-2"), ("XboxGames/Minecraft Dungeons II/Dungeons.exe", "minecraft-dungeons-2")] {
    check(id(path) == list, path + " gets " + list)
}
// Other games behind the same launchers and helpers.
for path in [epic + "AnnoOther/UplayLaunch.exe", epic + "OtherParadoxGame/dowser.exe", "XboxGames/Another Game/F10.exe", "Games/Hades II/F10.exe",
             "XboxGames/Another Game/UnityCrashHandler64.exe", "XboxGames/Hades II/_CommonRedist/vc_redist.x64.exe", "XboxGames/Buckshot Roulette/BuckshotRoulette.exe",
             epic + "Another/Launcher.exe"] {
    check(id(path) == "standard", path + " keeps the standard list")
}
let steam = "Program Files (x86)/Steam/steamapps/common/"
check(id(steam + "Batman Arkham City GOTY/Binaries/Win32/BatmanAC.exe") == "batman-arkham-city-goty", "Steam's Arkham City as before")
check(R.satisfactoryEpic.config == R.satisfactorySteam.config.replacingOccurrences(of: " (Steam)", with: "") && R.satisfactoryEpic.config.contains("for Satisfactory.\n"),
      "Satisfactory: the same lines under its own name")

// A player's game that has the standard list, untouched, then with Get Help's lines below it.
for (n, tail) in ["", "\n# Get Help added these on Dec 23, 2026 at 1:20 AM. Undo: Game details > Advanced > Undo Get Help\npool = 1024\n"].enumerated() {
    var e = entry("Satisfactory", "Drive\(n)/Epic Games/Satisfactory/FactoryGameEGS.exe")
    MadeiraConfig.off.insert("MADEIRA_STORE_COPY_LISTS")
    check(R.recommendation(for: e)?.id == "standard", "off: the standard list")
    _ = R.prepare(&e, new: true)
    MadeiraConfig.off.remove("MADEIRA_STORE_COPY_LISTS")
    let file = GameProfile(windowsPath: e.windowsPath)
    if !tail.isEmpty { file.text += tail }
    _ = R.prepare(&e)
    let v = GameProfile.parse(GameProfile(windowsPath: e.windowsPath).text)
    check(v["env.MADEIRA_X64_IMAGE_NOCOPY"] == "1" && v["pool-split"] == "1" && (tail.isEmpty || v["pool"] == "1024"),
          tail.isEmpty ? "an untouched standard config becomes the list" : "Get Help's lines stay below the list")
}

// The per-game switches.
let rows = try! JSONSerialization.jsonObject(with: FileManager.default.contents(atPath: CommandLine.arguments[1])!) as! [[String]]
for r in rows {
    check(PerGame.matches(r[1], exe: r[2], steamAppID: nil), r[0] + " is on for " + r[2])
    check(!PerGame.matches(r[1], exe: "Program Files/Epic Games/Another/Launcher.exe", steamAppID: nil), r[0] + " stays off for another game")
}
'''

compiler = shutil.which('swiftc')
if not compiler:
    print('SKIP: no swiftc here; the fixture was not run')
    sys.exit(0)
with tempfile.TemporaryDirectory(prefix='madeira-store-copy-') as directory:
    tmp = Path(directory)
    (tmp / 'Stubs.swift').write_text(stubs, encoding='utf-8')
    (tmp / 'main.swift').write_text(MAIN, encoding='utf-8')
    (tmp / 'rows.json').write_text(json.dumps([[k, tables[k], v] for k, v in SWITCHES.items()]), encoding='utf-8')
    for name in ('drive', 'configs', 'home'):
        (tmp / name).mkdir()
    subprocess.run([compiler, str(APP / 'GameRecommendations.swift'), str(APP / 'GameRecommendationsApply.swift'),
                    str(APP / 'RecommendedMerge.swift'), str(tmp / 'Stubs.swift'), str(tmp / 'main.swift'), '-o', str(tmp / 'run')], check=True)
    env = dict(os.environ, HOME=str(tmp / 'home'), MADEIRA_TEST_DRIVE=str(tmp / 'drive'), MADEIRA_TEST_CONFIGS=str(tmp / 'configs'))
    sys.exit(subprocess.run([str(tmp / 'run'), str(tmp / 'rows.json')], env=env).returncode)
