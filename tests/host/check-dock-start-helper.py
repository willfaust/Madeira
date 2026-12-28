#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(dock-start-helper) Lords of the Fallen (Steam 1501750) offline, off until the player turns it on.

Steam starts LOTF2.exe, which starts Easy Anti-Cheat. The game's own program must stay in LOTF2/Binaries/Win64, so instead of a
copy a small Windows program (build/start-helper) takes the launcher's name and starts it there.

- Source checks (every host).
- Swift fixture (skipped without swiftc; --require-swift): the real DockStartProgram.swift on a synthetic game folder.
- The helper itself under Wine, when wine and an x86-64 mingw compiler are there (--require-wine): folder, arguments, exit code.
"""
from pathlib import Path
import argparse, base64, os, re, shutil, struct, subprocess, sys, tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
parser.add_argument('--require-wine', action='store_true')
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


source = (app / 'DockStartProgram.swift').read_text(encoding='utf-8')
content = (app / 'ContentView.swift').read_text(encoding='utf-8')
games = (app / 'SteamGames.swift').read_text(encoding='utf-8')
code = (root / 'build/start-helper/start_helper.c').read_text(encoding='utf-8')
PROGRAM = 'LOTF2/Binaries/Win64/LOTF2-Win64-Shipping.exe'

# ------------------------------------------------------------------ source checks
check(f'static let helperPrograms: [Int: String] = [1501750: "{PROGRAM}"]' in source, 'only Lords of the Fallen uses the helper')
for table in ('recommended', 'eacOffline'):
    line = source[source.index(f'static let {table}: [Int: String] ='):]
    check('1501750' not in line[:line.index(']\n') + 1], f'it is not in `{table}`, so nothing changes until the player turns it on')
check('DockStartProgram.helperEnabled = { MadeiraConfig.flag("MADEIRA_DOCK_START_HELPER") }' in (app / 'MadeiraApp.swift').read_text(encoding='utf-8'),
      'the switch env.MADEIRA_DOCK_START_HELPER is read at start')
check('let helper = DockStartProgram.usesHelper(game.id, program)' in content and 'folder: installFolder, helper: helper,' in content,
      'a Dock start uses the helper for that program only')
check('Toggle("Play offline without Easy Anti-Cheat", isOn: offline)' in games and 'DockStartProgram.offlineOffer(appID)' in games,
      'Game details > Steam has the switch')
check('CreateProcessW( program, command, NULL, NULL, FALSE, 0, NULL, folder, &startup, &process )' in code and
      'WaitForSingleObject( process.hProcess, INFINITE )' in code and 'ExitProcess( code )' in code,
      "the helper starts the program in the program's own folder, waits, and returns its exit code")
found = re.search(r'// start-helper begin\n.*?"""\n(.*?)\n        """', source, re.S)
exe = base64.b64decode(re.sub(r'\s', '', found.group(1))) if found else b''
pe = struct.unpack_from('<I', exe, 60)[0] if len(exe) > 1024 else 0
check(pe and exe[pe:pe + 4] == b'PE\0\0' and struct.unpack_from('<H', exe, pe + 4)[0] == 0x8664 and
      struct.unpack_from('<H', exe, pe + 24 + 68)[0] == 2 and b'madeira-start-helper' in exe and len(exe) <= 65536,
      'the program inside DockStartProgram.swift is an x86-64 GUI program with the marker')

# ------------------------------------------------------------------ Swift fixture
main_swift = r'''
import Foundation
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let files = FileManager.default
let launcher = "LOTF2.exe", own = "LOTF2/Binaries/Win64/LOTF2-Win64-Shipping.exe"
func text(_ name: String) -> String {
    let url = folder.appendingPathComponent(name)
    if DockStartProgram.isHelper(url) { return "helper" }
    return (try? String(contentsOf: url, encoding: .utf8)) ?? "-"
}
func say(_ label: String, _ program: String?, helper: Bool = false) {
    let outcome = DockStartProgram.apply(launcher: launcher, program: program, folder: folder, helper: helper, dllLinks: true)
    let extra = (try? files.contentsOfDirectory(atPath: folder.path))?.filter { $0.hasSuffix(".dll") || $0.hasSuffix("dlllinks") }.count ?? -1
    print("\(label)=\(outcome) launcher=\(text(launcher)) kept=\(text("LOTF2.exe.madeira-launcher")) start=\(text("LOTF2.exe.madeira-start")) links=\(extra)")
}
func put(_ name: String, _ value: String) { try! value.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
say("off", nil)
say("on", own, helper: true)
try! files.copyItem(at: folder.appendingPathComponent(launcher), to: URL(fileURLWithPath: CommandLine.arguments[2]))
say("again", own, helper: true)
put(launcher, "madeira-start-helper older")     // the helper of an earlier Madeira
say("older", own, helper: true)
put(launcher, "launcher 2")                     // Steam updated the game while the helper was in place
say("update-on", own, helper: true)
put(launcher, "launcher 3")
say("update-off", nil)
say("on2", own, helper: true)
say("restored", nil)
say("off2", nil)
say("copy", own)                                // the switch off: a plain copy with DLL links, as for any other game
say("copy-to-helper", own, helper: true)
say("helper-to-copy", own)
say("copy-again", own)                          // the kept launcher must survive
say("copy-off", nil)
put("LOTF2.exe.madeira-start", "left over")     // a restore that stopped half way
say("left-copy", "Other.exe")
say("left-copy2", own)
say("left-off", nil)
say("missing", "LOTF2/Nope.exe", helper: true)
say("outside", "../x.exe", helper: true)
let d = UserDefaults(suiteName: "madeira-dock-start-helper-test")!
d.removePersistentDomain(forName: "madeira-dock-start-helper-test")
var seen: [String] = []
func now() { let c = DockStartProgram.chosen(1501750, defaults: d); seen.append("\(c == nil ? "steam" : "own"):\(DockStartProgram.usesHelper(1501750, c))") }
now(); DockStartProgram.setChosen(1501750, own, defaults: d); now()
DockStartProgram.helperEnabled = { false }; now(); seen.append(DockStartProgram.offlineOffer(1501750) ?? "nil"); DockStartProgram.helperEnabled = { true }
DockStartProgram.setChosen(1501750, nil, defaults: d); now()
seen.append("\(DockStartProgram.usesHelper(1501750, "lotf2\\binaries\\win64\\lotf2-win64-shipping.exe"))")
seen.append("\(DockStartProgram.usesHelper(1245620, own))"); seen.append("\(DockStartProgram.usesHelper(1501750, "LOTF2/Other.exe"))")
print("choice=" + seen.joined(separator: ","))
d.removePersistentDomain(forName: "madeira-dock-start-helper-test")
'''
child_c = r'''
#include <windows.h>
#include <stdio.h>
int main( void )
{
    WCHAR dir[1024]; char out[4096]; DWORD n;
    HANDLE f = CreateFileW( L"seen.txt", GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL );   /* lands in the working folder */
    char env[64] = "-";
    GetCurrentDirectoryW( 1024, dir ); GetEnvironmentVariableA( "SteamAppId", env, 64 );
    n = snprintf( out, sizeof(out), "%ls\n%ls\n%s\n", dir, GetCommandLineW(), env );
    WriteFile( f, out, n, &n, NULL ); CloseHandle( f );
    Sleep( 500 );
    return 37;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-start-helper-') as directory:
    temporary = Path(directory)
    swiftc = shutil.which('swiftc')
    if not swiftc:
        if args.require_swift: raise SystemExit('Swift compiler required')
        print('SKIP: Swift compiler unavailable; --require-swift runs the fixture')
    else:
        (temporary / 'main.swift').write_text(main_swift)
        subprocess.run([swiftc, '-swift-version', '5', str(app / 'DockStartProgram.swift'), str(temporary / 'main.swift'),
                        '-o', str(temporary / 'fixture')], check=True)
        game = temporary / 'Lords of the Fallen'
        inner = game / 'LOTF2/Binaries/Win64'
        inner.mkdir(parents=True)
        (game / 'LOTF2.exe').write_text('launcher')
        (game / 'Other.exe').write_text('other')
        (game / 'EasyAntiCheat').mkdir()
        (game / 'EasyAntiCheat/Settings.json').write_text('eac')
        (inner / 'LOTF2-Win64-Shipping.exe').write_text('game')
        (inner / 'bink2w64.dll').write_text('dll')
        written = temporary / 'written.exe'
        out = dict(line.split('=', 1) for line in subprocess.run([str(temporary / 'fixture'), str(game), str(written)], capture_output=True,
                                                                 text=True, check=True).stdout.splitlines())
        start = PROGRAM.replace('/', '\\')
        on = f'swapped launcher=helper kept=launcher start={start} links=0'
        for name, want, label in [
            ('off', 'unchanged launcher=launcher kept=- start=- links=0', 'not turned on: nothing changes'),
            ('on', on, 'on: the launcher is kept and the helper has its name'),
            ('again', on.replace('swapped', 'unchanged'), 'the next start changes nothing'),
            ('older', on, "an older Madeira's helper is replaced, the launcher stays kept"),
            ('update-on', on.replace('kept=launcher', 'kept=launcher 2'), 'a launcher Steam updated is the one kept from then on'),
            ('update-off', 'unchanged launcher=launcher 3 kept=- start=- links=0', 'off after an update: the new launcher stays, not the old one'),
            ('on2', on.replace('kept=launcher', 'kept=launcher 3'), 'on again'),
            ('restored', 'restored launcher=launcher 3 kept=- start=- links=0', 'off: the launcher is back and nothing of ours is left'),
            ('off2', 'unchanged launcher=launcher 3 kept=- start=- links=0', 'off again changes nothing'),
            ('copy', 'swapped launcher=game kept=launcher 3 start=- links=2', 'the switch off: a copy with DLL links, as before'),
            ('copy-to-helper', on.replace('kept=launcher', 'kept=launcher 3'), 'from a copy to the helper: links gone, launcher kept'),
            ('helper-to-copy', 'swapped launcher=game kept=launcher 3 start=- links=2', 'from the helper to a copy: launcher kept'),
            ('copy-again', 'unchanged launcher=game kept=launcher 3 start=- links=2', 'and still kept at the next start'),
            ('copy-off', 'restored launcher=launcher 3 kept=- start=- links=0', 'off from a copy puts the launcher back'),
            ('left-copy', 'swapped launcher=other kept=launcher 3 start=- links=0', 'a left-over start file goes before a copy is made'),
            ('left-copy2', 'swapped launcher=game kept=launcher 3 start=- links=2', 'so the launcher is not lost'),
            ('left-off', 'restored launcher=launcher 3 kept=- start=- links=0', 'and it goes back'),
        ]:
            check(out[name] == want, label + ('' if out[name] == want else f' (got {out[name]})'))
        check(all(out[n].startswith('failed') and out[n].endswith('launcher=launcher 3 kept=- start=- links=0') for n in ('missing', 'outside')),
              'a program that is missing or outside the folder touches nothing')
        check(out['choice'] == 'steam:false,own:true,own:false,nil,steam:false,true,false,false',
              "off by default, on by the player's choice, off by the switch, and for this game and program only")
        check((inner / 'LOTF2-Win64-Shipping.exe').read_text() == 'game' and (game / 'EasyAntiCheat/Settings.json').read_text() == 'eac' and
              sorted(p.name for p in inner.iterdir()) == ['LOTF2-Win64-Shipping.exe', 'bink2w64.dll'],
              "the game's program, its folder and the Easy Anti-Cheat files are not touched")
        check(written.read_bytes() == exe, 'the helper is written byte for byte')

    # -------------------------------------------------------------- the helper under Wine
    wine = shutil.which('wine64') or shutil.which('wine') or next((p for p in ('/usr/lib/wine/wine64',) if os.path.exists(p)), None)
    mingw = os.environ.get('LLVM_MINGW')
    cc = str(Path(mingw) / 'x86_64-w64-mingw32-clang') if mingw else shutil.which('x86_64-w64-mingw32-clang') or shutil.which('x86_64-w64-mingw32-gcc')
    if not (wine and cc):
        if args.require_wine: raise SystemExit('wine and an x86-64 mingw compiler required')
        print('SKIP: wine or mingw unavailable; --require-wine runs the helper')
    else:
        game = temporary / 'Größe & Lords (x86)'
        inner = game / 'LOTF2/Binaries/Win64'
        inner.mkdir(parents=True)
        (temporary / 'child.c').write_text(child_c)
        subprocess.run([cc, '-o', str(inner / 'LOTF2-Win64-Shipping.exe'), str(temporary / 'child.c')], check=True)
        helper = game / 'LOTF2.exe'
        helper.write_bytes(exe)
        side = game / 'LOTF2.exe.madeira-start'
        # A small environment of its own: Wine 9 from Ubuntu aborts at start with some inherited ones.
        env = {'HOME': str(temporary), 'PATH': '/usr/bin:/bin', 'WINEPREFIX': str(temporary / 'prefix'), 'WINEDEBUG': '-all',
               'SteamAppId': '1501750', 'LC_ALL': 'C.UTF-8'}

        def run(*more):
            return subprocess.run([wine, str(helper), *more], env=env, cwd=str(temporary), capture_output=True, timeout=100)
        try:
            missing = run()
            check(missing.returncode == 1 and b'no .madeira-start file' in missing.stderr, 'without its start file the helper stops with a reason')
            side.write_text('LOTF2\\Binaries\\Win64\\LOTF2-Win64-Shipping.exe', encoding='utf-8')
            result = run('-dx12', 'a b', '', 'say "hi"', 'end\\')
            seen = inner / 'seen.txt'
            lines = seen.read_text(encoding='utf-8', errors='replace').splitlines() if seen.exists() else []
            print('  ', lines, result.returncode)
            check(result.returncode == 37, "the helper returns the game's exit code (37), so it waited for it")
            check(len(lines) == 3 and not (temporary / 'seen.txt').exists() and not (game / 'seen.txt').exists(), "the working folder is the program's own")
            check(len(lines) == 3 and lines[1].endswith('LOTF2-Win64-Shipping.exe" -dx12 "a b" "" "say \\"hi\\"" end\\'), "Steam's arguments arrive unchanged")
            check(len(lines) == 3 and lines[2] == '1501750', "the program inherits Steam's environment (SteamAppId)")
            side.write_text('LOTF2\\Nope.exe')
            gone = run()
            check(gone.returncode == 3 and b'could not be started' in gone.stderr, 'a program that is not there is reported')
        finally:
            server = shutil.which('wineserver') or '/usr/lib/wine/wineserver64'
            if os.path.exists(server): subprocess.run([server, '-k'], env=env)

print('FAIL' if failures else 'PASS')
sys.exit(1 if failures else 0)
