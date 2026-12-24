#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 ft7t8drgwf-wq
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(dock-client-service) Dock starts Valve's Steam Client Service for a game without custom executables only when the player
turned it on in the game's settings and confirmed the warning. Nothing else can: no config line, list, Get Help or auto-fix."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
CC = os.environ.get('HOST_CC') or shutil.which('clang') or shutil.which('cc')
NAME = 'MADEIRA_DOCK_CLIENT_SERVICE'
failures = 0
def check(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += 0 if ok else 1
def block(text, start):
    """From `start` to the brace that closes its first one."""
    i = text.index(start); j = text.index('{', i); depth = 0
    for k in range(j, len(text)):
        depth += {'{': 1, '}': -1}.get(text[k], 0)
        if not depth: return text[i:k + 1]
    raise ValueError(start)

patch = (root / 'build/dock-patches/0020-dock-client-service.patch').read_text()
added = '\n'.join(l[1:] for l in patch.splitlines() if l.startswith('+') and not l.startswith('+++'))
check('} else if (wide_flag(L"' + NAME + '", L\'1\')) {' in added, 'Dock: runs only for 1, and not beside the CEG path')
check(re.search(r'^\s+sh_client_service_prepare\(o, module\);$', added, re.M) is not None, 'Dock: the launch ignores its result')
check('client_service_started = !before;' in added, 'Dock: a service that ran before is not marked as ours')
check('if (client_service_started) o->event("client-service-stop", stop_client_service(o));' in added, 'Dock: host exit stops the service it started')

bcd, prefs, library = ((app / f).read_text() for f in ('LibraryBCD.swift', 'LibraryPrefs.swift', 'Library.swift'))
view = block(library, 'struct SteamServiceSection: View')
check(view.count('store(true)') == 1 and 'Button(L("Yes, Turn On"), role: .destructive) { store(true) }' in view, 'only Yes stores on')
check('Button(L("No"), role: .cancel) {}' in view, 'No does nothing, so the toggle stays off')
check('if wanted { asking = true } else { store(false) }' in view, 'turning on only asks; turning off needs no question')
check(view.count('A VAC ban is permanent.') == 2, 'the page and the question both say that a ban is permanent')
writers = [f.name for f in app.glob('*.swift') if 'setSteamService(' in f.read_text()]
check(sorted(writers) == ['Library.swift', 'LibraryPrefs.swift'] and library.count('setSteamService(') == 1, 'only the toggle writes the choice')
check('team' in block(bcd, 'enum SteamService') and 'steamService' not in block(prefs, 'static func sharedSwitches')
      + block(prefs, 'static func applySharedSwitches'), 'a shared setup neither carries nor sets it')
launch = block(bcd, 'static func applyLibrary(')
check(launch.index('SteamService.apply(') < launch.index('if entry.desktop == true'), 'every launch sets the value')
never = (app / 'TestDefaults.swift').read_text()
check('"' + NAME + '"' in never[never.index('static let never:'):].split(']')[0], 'no per-game default may set it')
others = [f.name for f in list(app.glob('*.swift')) + [root / 'build/tools/gen-config-catalog.py']
          if NAME in f.read_text() and f.name not in ('LibraryBCD.swift', 'TestDefaults.swift')]
check(not others, 'no list, fix table or catalog row names it' + (': ' + ', '.join(others) if others else ''))

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    locked = block((app / 'WineProcessBridge.m').read_text(), 'static int madeira_env_is_locked(const char *name)')
    (tmp / 'l.c').write_text('#include <stdlib.h>\n#include <string.h>\n' + locked + '''
int main(void) { return !(madeira_env_is_locked("%s") && !madeira_env_is_locked("%s_X") && !madeira_env_is_locked("MADEIRA_EXE")
    && (setenv("MADEIRA_ENV_LOCKED", "MADEIRA_EXE", 1), madeira_env_is_locked("MADEIRA_EXE"))); }''' % (NAME, NAME))
    built = subprocess.run([CC, '-o', tmp / 'l', tmp / 'l.c'], capture_output=True, text=True)
    check(built.returncode == 0 and subprocess.run([tmp / 'l']).returncode == 0, 'a config line for it is ignored' + built.stderr[-500:])
    if not Path(SWIFTC).exists():
        print('SKIP: no swiftc')
    else:
        key = re.search(r'    private static let steamServiceKey.*', prefs).group(0)
        helpers = block(prefs, 'private static func dict<T>') + '\n' + block(prefs, 'private static func store<T>')
        pair = block(prefs, 'static func steamService(') + '\n' + block(prefs, 'static func setSteamService(')
        (tmp / 'main.swift').write_text('''import Foundation
enum BuildStamp { static let text = "0.3.6 (306)" }
final class LogStore { nonisolated(unsafe) static let shared = LogStore(); func log(_ s: String) {} }
enum KillList {
    struct Entry { let name: String }
    nonisolated(unsafe) static var enabled = true
    nonisolated(unsafe) static var list: [Entry]? = nil
    static func keptEntries() -> [Entry]? { list }
    static func applying(_ e: [Entry], build: String) -> [Entry] { e }
}
enum LibraryPrefs {
''' + key + '\n' + helpers + '\n' + pair + '\n}\n' + block(bcd, 'enum SteamService') + '''
func now(_ path: String, _ id: Int?) -> String { SteamService.apply(windowsPath: path, steamAppID: id); return String(cString: getenv(SteamService.name)) }
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label) }
let cs2 = "C:\\\\cs2-" + UUID().uuidString, other = "C:\\\\other-" + UUID().uuidString
setenv(SteamService.name, "1", 1)
check(now(cs2, 730) == "0", "off by default, whatever the environment held")
LibraryPrefs.setSteamService(true, for: cs2); LibraryPrefs.setSteamService(true, for: other)
check(now(cs2, 730) == "1", "on after the player confirmed it")
check(now(other, 550) == "0" && now(other, nil) == "0", "never for another game, and the last game's choice does not leak")
KillList.list = [.init(name: SteamService.name)]
check(now(cs2, 730) == "0", "the team's list keeps it off")
KillList.list = nil; LibraryPrefs.setSteamService(false, for: cs2)
check(now(cs2, 730) == "0", "off again")
''')
        built = subprocess.run([SWIFTC, '-o', tmp / 't', tmp / 'main.swift'], capture_output=True, text=True)
        check(built.returncode == 0, 'the production code compiles' + built.stderr[-1500:])
        out = subprocess.run([tmp / 't'], capture_output=True, text=True).stdout if built.returncode == 0 else ''
        print(out, end='')
        check(out.count('PASS') == 5 and 'FAIL' not in out, 'all 5 launch cases')
sys.exit(1 if failures else 0)
