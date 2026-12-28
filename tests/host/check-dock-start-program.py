#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Madeira Dock's "Steam starts" (app/Madeira/DockStartProgram.swift).

Madeira can start only one 32-bit program per session, so Fallout: New Vegas's 32-bit
launcher ends the session when it starts the game. With a program chosen in Game
details › Steam, a Dock start keeps the launcher beside it ("<name>.madeira-launcher")
and copies the chosen program in its place; with Steam's choice the launcher goes back.

Source checks (every host): the Dock start applies the choice before its session, with
Steam's launch entry; Game details offers the choice; the file is in the Xcode project.

Swift fixture (macOS CI with --require-swift; skipped without a compiler): the real
DockStartProgram.swift on a synthetic game folder: swap, a second start changes nothing,
a Steam repair is swapped again, another choice replaces the copy, Steam's choice puts
the launcher back, a missing program or a path out of the folder fails and touches
nothing, and the choice is stored per App ID.

Unity (7 Days to Die, Nov 8 2026): a Unity program copied in under the launcher's name
looked for "<launcher>_Data" and stopped with "Data folder not found". The swap now adds
a relative link "<launcher>_Data" -> "<program>_Data"; Steam's choice, a non-Unity choice
or the switch off take out only that link; a launcher's own real data folder is kept.
"""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


source = (app / 'DockStartProgram.swift').read_text(encoding='utf-8')
content = (app / 'ContentView.swift').read_text(encoding='utf-8')
games = (app / 'SteamGames.swift').read_text(encoding='utf-8')
project = (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text(encoding='utf-8')

# ------------------------------------------------------------------ source checks
start = content[content.index('    private func startDock('):]
start = start[:start.index('MadeiraDock.requestLaunch(')]
check('let steamEntry = options.flatMap { SteamDirectStart.choose($0, installFolder: installFolder, branch: branch) }' in start and
      'var chosen = steamEntry?.launchIndex' in start, "the Dock start keeps Steam's launch entry, not only its index")
check(start.index('guard StikJITHelper.ready, wine_process_is_running() == 0') <
      start.index('DockStartProgram.apply(launcher: launcher, program: program, folder: installFolder,') <
      start.index('DockInstallers.prepare('),
      'the swap runs after the check that no session runs, before the session starts')
check('let picked = DockStartProgram.chosen(game.id)' in start and 'let program = DockStartProgram.usable(picked,' in start, "the choice is read by the game's App ID")
check('Picker("Steam starts"' in games and 'Text("Steam\'s choice").tag("")' in games and
      'DockStartProgram.setChosen(appID, next)' in games, 'Game details › Steam offers the choice and stores it')
check('dockProgram = DockStartProgram.chosen(appID)' in games, 'the page shows the stored choice')
dsp = (app / 'DockStartProgram.swift').read_text()
check('static let recommended: [Int: String] = [252490: "RustClient.exe", 244210: "acs.exe",\n                                             1086940: "bin/bg3_dx11.exe", 1158310: "binaries/ck3.exe"]' in dsp,
      'Rust, Assetto Corsa, Baldur\'s Gate 3 and Crusader Kings III have a recommended program (rust-start-client-exe, assetto-corsa-acs-exe, bg3-dock-bg3dx11, ck3-own-program)')
# (paradox-own-program) Prison Architect 0.3.23: Launcher/dowser.exe "Failed to install Paradox Launcher", exit 1; its own program ran.
check('DockStartProgram.paradoxEnabled = { MadeiraConfig.flag("MADEIRA_DOCK_START_PARADOX") }' in (app / 'MadeiraApp.swift').read_text(encoding='utf-8'),
      "the Paradox launcher rule has its switch (env.MADEIRA_DOCK_START_PARADOX = 0 turns it off)")
check('DockStartProgram.noteParadox(game.id, launcher: entry.program, folder: installFolder)' in start and
      start.index('DockStartProgram.noteParadox(') < start.index('DockStartProgram.chosen(game.id)'),
      "a Dock start looks for a Paradox game's own program before it reads the choice")
check('guard entry.startsSteamGameDirectly else { return }' in games, "the program list is read for Madeira Dock too")
check(sum('DockStartProgram.swift' in line for line in project.splitlines()) == 4,
      'DockStartProgram.swift is in the Xcode project (file, build file, group, sources)')
check('removeItem(at: folder' not in source and 'keptSuffix = ".madeira-launcher"' in source,
      'the launcher is kept, never deleted, under a name the Program picker does not list')
check('unityData: MadeiraConfig.flag("MADEIRA_DOCK_START_UNITY_DATA"))' in start,
      'the Unity data link has its switch (env.MADEIRA_DOCK_START_UNITY_DATA = 0 turns it off)')
check('dllLinks: MadeiraConfig.flag("MADEIRA_DOCK_START_DLL_LINKS")' in start and 'madeira-dlllinks' in source,
      'the DLL links of a program from another folder have their switch (env.MADEIRA_DOCK_START_DLL_LINKS = 0 turns them off) and a list of what Madeira made')
check('guard isLink(link, files: files) else { return false }' in source and
      'createSymbolicLink(atPath: link.path, withDestinationPath: destination)' in source and
      'relativePath(from: link.deletingLastPathComponent(), to: data)' in source,
      'the data link is relative, and only a link (never a real folder) is ever removed')

# ------------------------------------------------------------------ Swift fixture
main_swift = r'''
import Foundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let files = FileManager.default
func text(_ name: String) -> String {
    (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "-"
}
func say(_ label: String, _ outcome: DockStartProgram.Outcome) {
    let kept = text("FalloutNVLauncher.exe.madeira-launcher")
    let kind: String
    switch outcome {
    case .unchanged: kind = "unchanged"
    case .swapped: kind = "swapped"
    case .swappedUnity: kind = "unity"
    case .restored: kind = "restored"
    case .failed: kind = "failed"
    }
    print("\(label)=\(kind) launcher=\(text("FalloutNVLauncher.exe")) kept=\(kept)")
}
let launcher = "FalloutNVLauncher.exe"
say("none", DockStartProgram.apply(launcher: launcher, program: nil, folder: folder))
say("swap", DockStartProgram.apply(launcher: launcher, program: "FalloutNV.exe", folder: folder))
say("again", DockStartProgram.apply(launcher: launcher, program: "FalloutNV.exe", folder: folder))
// A Steam repair puts the real launcher back while the kept one is there.
try! "launcher".write(to: folder.appendingPathComponent(launcher), atomically: true, encoding: .utf8)
say("repaired", DockStartProgram.apply(launcher: launcher, program: "FalloutNV.exe", folder: folder))
say("other", DockStartProgram.apply(launcher: launcher, program: "bin/Other.exe", folder: folder))
say("same", DockStartProgram.apply(launcher: launcher, program: "falloutnvlauncher.exe", folder: folder))
say("missing", DockStartProgram.apply(launcher: launcher, program: "Nope.exe", folder: folder))
say("outside", DockStartProgram.apply(launcher: launcher, program: "../Other Game/game.exe", folder: folder))
say("steam", DockStartProgram.apply(launcher: launcher, program: nil, folder: folder))
say("after", DockStartProgram.apply(launcher: launcher, program: nil, folder: folder))

let defaults = UserDefaults(suiteName: "madeira-dock-start-program-test")!
defaults.removePersistentDomain(forName: "madeira-dock-start-program-test")
DockStartProgram.setChosen(22380, "FalloutNV.exe", defaults: defaults)
DockStartProgram.setChosen(49520, "Binaries/Win32/Borderlands2.exe", defaults: defaults)
DockStartProgram.setChosen(49520, nil, defaults: defaults)
print("stored=\(DockStartProgram.chosen(22380, defaults: defaults) ?? "nil"),\(DockStartProgram.chosen(49520, defaults: defaults) ?? "nil")")
// rust-start-client-exe / assetto-corsa-acs-exe: recommended programs until the player picks
let r0 = DockStartProgram.chosen(252490, defaults: defaults) ?? "nil"
let a0 = DockStartProgram.chosen(244210, defaults: defaults) ?? "nil"
DockStartProgram.setChosen(252490, nil, defaults: defaults)            // the player picks Steam's own
let r1 = DockStartProgram.chosen(252490, defaults: defaults) ?? "nil"
DockStartProgram.setChosen(244210, "AssettoCorsa.exe", defaults: defaults)
let a1 = DockStartProgram.chosen(244210, defaults: defaults) ?? "nil"
let b0 = DockStartProgram.chosen(1086940, defaults: defaults) ?? "nil"
DockStartProgram.setChosen(1086940, nil, defaults: defaults)           // the player picks Steam's own
let b1 = DockStartProgram.chosen(1086940, defaults: defaults) ?? "nil"
print("recommended=\(r0),\(a0),\(r1),\(a1),\(DockStartProgram.chosen(22380 + 1, defaults: defaults) ?? "nil"),\(b0),\(b1)")
defaults.removePersistentDomain(forName: "madeira-dock-start-program-test")

// Unity: 7 Days to Die's launcher 7dLauncher.exe, the game 7DaysToDie.exe + 7DaysToDie_Data.
let unity = URL(fileURLWithPath: CommandLine.arguments[2])
func link() -> String {
    (try? files.destinationOfSymbolicLink(atPath: unity.appendingPathComponent("7dLauncher_Data").path)) ?? "-"
}
func through() -> String {
    (try? String(contentsOf: unity.appendingPathComponent("7dLauncher_Data/marker.txt"), encoding: .utf8)) ?? "-"
}
func u(_ label: String, _ outcome: DockStartProgram.Outcome) {
    let kind: String
    switch outcome {
    case .unchanged: kind = "unchanged"
    case .swapped: kind = "swapped"
    case .swappedUnity: kind = "unity"
    case .restored: kind = "restored"
    case .failed: kind = "failed"
    }
    print("\(label)=\(kind) link=\(link()) through=\(through())")
}
let ul = "7dLauncher.exe"
u("u-swap", DockStartProgram.apply(launcher: ul, program: "7DaysToDie.exe", folder: unity))
u("u-again", DockStartProgram.apply(launcher: ul, program: "7DaysToDie.exe", folder: unity))
u("u-plain", DockStartProgram.apply(launcher: ul, program: "Tool.exe", folder: unity))
u("u-back", DockStartProgram.apply(launcher: ul, program: "7DaysToDie.exe", folder: unity))
u("u-off", DockStartProgram.apply(launcher: ul, program: "7DaysToDie.exe", folder: unity, unityData: false))
u("u-on", DockStartProgram.apply(launcher: ul, program: "7DaysToDie.exe", folder: unity))
u("u-steam", DockStartProgram.apply(launcher: ul, program: nil, folder: unity))
// A launcher with a real data folder of its own (a Unity launcher) keeps it.
try! files.createDirectory(at: unity.appendingPathComponent("7dLauncher_Data"), withIntermediateDirectories: true)
u("u-real", DockStartProgram.apply(launcher: ul, program: "7DaysToDie.exe", folder: unity))
u("u-realsteam", DockStartProgram.apply(launcher: ul, program: nil, folder: unity))
print("u-realkept=\(files.fileExists(atPath: unity.appendingPathComponent("7dLauncher_Data").path) ? "yes" : "no")")
// Paradox's launcher: launcher-settings.json names the game's own program.
let px = URL(fileURLWithPath: CommandLine.arguments[3])
func pp(_ launcher: String?, _ game: String) -> String { DockStartProgram.paradoxProgram(launcher: launcher, folder: px.appendingPathComponent(game)) ?? "nil" }
print("p-find=" + [pp("Launcher/dowser.exe", "prison"), pp("launcher\\dowser.exe", "ck"), pp("dowser.exe", "hoi"), pp("Dowser.exe", "hoi")].joined(separator: ","))
print("p-none=" + [pp("Launcher/dowser.exe", "missing"), pp("dowser.exe", "outside"), pp("dowser.exe", "self"), pp("dowser.exe", "broken"),
                   pp("dowser.exe", "nofile"), pp("hoi4.exe", "hoi"), pp(nil, "hoi"), pp("dowser.exe", "linux")].joined(separator: ","))
let pd = UserDefaults(suiteName: "madeira-dock-start-paradox-test")!
pd.removePersistentDomain(forName: "madeira-dock-start-paradox-test")
func now(_ id: Int) -> String { DockStartProgram.chosen(id, defaults: pd) ?? "nil" }
func note(_ id: Int, _ launcher: String, _ game: String) { DockStartProgram.noteParadox(id, launcher: launcher, folder: px.appendingPathComponent(game), defaults: pd) }
var seen = [now(233450)]
note(233450, "Launcher/dowser.exe", "prison"); seen.append(now(233450))     // found: used without a choice
DockStartProgram.paradoxEnabled = { false }; seen.append(now(233450))       // the switch
DockStartProgram.paradoxEnabled = { true }
DockStartProgram.setChosen(233450, nil, defaults: pd); seen.append(now(233450))   // Steam's choice sticks
note(233450, "Launcher/dowser.exe", "prison"); seen.append(now(233450))
DockStartProgram.setChosen(233450, "Other.exe", defaults: pd); seen.append(now(233450)) // the player's own choice wins
note(394360, "dowser.exe", "hoi"); seen.append(now(394360))
note(394360, "hoi4.exe", "hoi"); seen.append(now(394360))                   // no longer behind the launcher: forgotten
print("p-choice=" + seen.joined(separator: ","))
pd.removePersistentDomain(forName: "madeira-dock-start-paradox-test")
let pg = px.appendingPathComponent("prison")
let po = DockStartProgram.apply(launcher: "Launcher/dowser.exe", program: pp("Launcher/dowser.exe", "prison"), folder: pg, dllLinks: true)
func pt(_ n: String) -> String { (try? String(contentsOf: pg.appendingPathComponent(n), encoding: .utf8)) ?? "-" }
print("p-swap=\(po == .swapped ? "swapped" : "other"),\(pt("Launcher/dowser.exe")),\(pt("Launcher/dowser.exe.madeira-launcher")),\(pt("Launcher/steam_api64.dll")),\(pp("Launcher/dowser.exe", "prison"))")
print("u-rel=\(DockStartProgram.relativePath(from: URL(fileURLWithPath: "/g"), to: URL(fileURLWithPath: "/g/bin/Game_Data")))," +
      "\(DockStartProgram.relativePath(from: URL(fileURLWithPath: "/g/a"), to: URL(fileURLWithPath: "/g/bin/Game_Data")))")
'''

with tempfile.TemporaryDirectory(prefix='madeira-dock-start-program-') as directory:
    temporary = Path(directory)
    compiler = shutil.which('swiftc')
    if not compiler:
        if args.require_swift:
            raise SystemExit('Swift compiler required for the Dock start program fixture')
        print('SKIP: Swift compiler unavailable locally; macOS CI runs this check with --require-swift')
    else:
        (temporary / 'main.swift').write_text(main_swift)
        binary = temporary / 'dockstartprogram'
        subprocess.run([compiler, '-swift-version', '5', str(app / 'DockStartProgram.swift'), str(temporary / 'main.swift'),
                        '-o', str(binary)], check=True)
        game = temporary / 'Fallout New Vegas'
        (game / 'bin').mkdir(parents=True)
        (game / 'FalloutNVLauncher.exe').write_text('launcher')
        (game / 'FalloutNV.exe').write_text('game')
        (game / 'bin/Other.exe').write_text('other')
        (temporary / 'Other Game').mkdir()
        (temporary / 'Other Game/game.exe').write_text('elsewhere')
        unity = temporary / '7 Days To Die'
        (unity / '7DaysToDie_Data').mkdir(parents=True)
        (unity / '7DaysToDie_Data/marker.txt').write_text('unity')
        (unity / '7dLauncher.exe').write_text('launcher')
        (unity / '7DaysToDie.exe').write_text('game')
        (unity / 'Tool.exe').write_text('tool')
        paradox = temporary / 'paradox'
        for name, launcher, exe, programs in [('prison', 'Launcher', '../Prison Architect64.exe', ['Prison Architect64.exe']),
                                              ('ck', 'launcher', '..\\\\binaries\\\\ck3.exe', ['binaries/ck3.exe']),
                                              ('hoi', '', 'hoi4.exe', ['hoi4.exe']), ('missing', 'Launcher', '../Gone.exe', []),
                                              ('outside', '', '../hoi/hoi4.exe', []), ('self', '', './dowser.exe', []),
                                              ('linux', '', 'stellaris', ['stellaris'])]:
            for program in programs + [f'{launcher}/dowser.exe'.lstrip('/')]:
                (paradox / name / program).parent.mkdir(parents=True, exist_ok=True)
                (paradox / name / program).write_text('launcher' if program.endswith('dowser.exe') else 'game')
            (paradox / name / launcher / 'launcher-settings.json').write_text('{"gameId": "x", "exeArgs": ["-gdpr-compliant"], "exePath": "%s"}' % exe)
        (paradox / 'prison/steam_api64.dll').write_text('dll')
        for name in ('broken', 'nofile'):
            (paradox / name).mkdir()
            (paradox / name / 'dowser.exe').write_text('launcher')
        (paradox / 'broken/launcher-settings.json').write_text('{"exePath": ')
        out = dict(line.split('=', 1) for line in subprocess.run([str(binary), str(game), str(unity), str(paradox)], capture_output=True, text=True,
                                                                 check=True).stdout.splitlines())
        check(out['none'] == 'unchanged launcher=launcher kept=-', "Steam's choice with nothing kept changes nothing")
        check(out['swap'] == 'swapped launcher=game kept=launcher', 'the launcher is kept and the game copied in its place')
        check(out['again'] == 'unchanged launcher=game kept=launcher', 'the next start changes nothing')
        check(out['repaired'] == 'swapped launcher=game kept=launcher', 'a launcher Steam put back is swapped again')
        check(out['other'] == 'swapped launcher=other kept=launcher', 'another choice replaces the copy; the launcher stays kept')
        check(out['same'] == 'restored launcher=launcher kept=-', "choosing Steam's own program puts the launcher back")
        check(out['missing'] == 'failed launcher=launcher kept=-', 'a program not in the folder fails and touches nothing')
        check(out['outside'] == 'failed launcher=launcher kept=-', 'a program outside the folder fails and touches nothing')
        check(out['steam'] == 'unchanged launcher=launcher kept=-' and out['after'] == 'unchanged launcher=launcher kept=-',
              "Steam's choice after a restore changes nothing")
        check((game / 'FalloutNV.exe').read_text() == 'game' and (temporary / 'Other Game/game.exe').read_text() == 'elsewhere',
              "the game's own program and other folders are never changed")
        check(out['stored'] == 'FalloutNV.exe,nil', 'the choice is stored per App ID; none clears it')
        check(out.get('recommended') == 'RustClient.exe,acs.exe,nil,AssettoCorsa.exe,nil,bin/bg3_dx11.exe,nil',
              "Rust and Assetto Corsa start RustClient.exe / acs.exe until the player picks; Steam's own then sticks; other games unchanged")
        check(out['u-swap'] == 'unity link=7DaysToDie_Data through=unity',
              "a Unity program gets a relative '<launcher>_Data' link to its data folder")
        check(out['u-again'] == 'unity link=7DaysToDie_Data through=unity', 'the next start keeps the link')
        check(out['u-plain'] == 'swapped link=- through=-', 'a program without a data folder takes the link out')
        check(out['u-back'] == 'unity link=7DaysToDie_Data through=unity', 'choosing the Unity program again links again')
        check(out['u-off'] == 'swapped link=- through=-' and out['u-on'] == 'unity link=7DaysToDie_Data through=unity',
              'the switch off takes the link out; on puts it back')
        check(out['u-steam'] == 'restored link=- through=-' and (unity / '7dLauncher.exe').read_text() == 'launcher',
              "Steam's choice puts the launcher back and takes the link out")
        check(out['u-real'].startswith('unity link=- ') and out['u-realsteam'].startswith('restored link=- ') and
              out['u-realkept'] == 'yes', "a launcher's own real data folder is never replaced or removed")
        check((unity / '7DaysToDie_Data/marker.txt').read_text() == 'unity', "the game's data folder is never changed")
        check(out['p-find'] == 'Prison Architect64.exe,binaries/ck3.exe,hoi4.exe,hoi4.exe',
              "a Paradox game's own program is read from launcher-settings.json, relative to the launcher's folder")
        check(out['p-none'] == ','.join(['nil'] * 8),
              'no program: missing, outside the folder, the launcher itself, a broken or absent file, another launcher, not an .exe')
        check(out['p-choice'] == 'nil,Prison Architect64.exe,nil,nil,nil,Other.exe,hoi4.exe,nil',
              "the program found is used until the player picks; the switch, Steam's choice and the player's own choice win")
        check(out['p-swap'] == 'swapped,game,launcher,dll,Prison Architect64.exe',
              "Prison Architect: the game takes the launcher's name with its DLLs linked, the launcher is kept, and the next start finds it again")
        check(out['u-rel'] == 'bin/Game_Data,../bin/Game_Data', 'relative paths for the link')

print('FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
