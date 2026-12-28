#!/usr/bin/env python3
# mod-install-direct (Dec 27 2026): the install sheet of the Mods page is opened by UIKit over the app, so SwiftUI can't
# open it twice and close it. The app's own ModInstallWindow runs against stand-ins for UIKit (needs swiftc; not a device test).
from pathlib import Path
import shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what); failed |= not ok
mods = (root / 'app/Madeira/ModsView.swift').read_text(encoding='utf-8')
check('MadeiraConfig.flag("MADEIRA_MOD_INSTALL_DIRECT")' in mods, 'off switch')
check(0 < mods.find('if ModInstallWindow.on {') < mods.find('            installing = request\n'), 'the picked file goes to the window first')
check('busy.installSheet == nil, !repaired' in mods, 'no repair of the mod list while a mod goes in')
sheet = mods[mods.index('struct ModInstallSheet'):mods.index('/// One page of a FOMOD')]
check(sheet.count('dismiss()') == 1 and sheet.count('close() }') >= 4, 'all four buttons close it the same way')
start = mods.find('@MainActor final class ModInstallWindow')
if start < 0: check(False, 'ModInstallWindow')
elif not shutil.which('swiftc'): print('SKIP: no swiftc, the window was not run')
else:
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / 'window.swift').write_text('import Foundation\n' + mods[start:mods.index('@MainActor\nfinal class ModInstallModel')], encoding='utf-8')
        run = subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', f'{tmp}/window.swift', str(root / 'tests/host/mod-install/main.swift'), '-o', f'{tmp}/t'], capture_output=True, text=True)
        check(run.returncode == 0, 'compiles' + ('' if run.returncode == 0 else '\n' + run.stderr[-2000:]))
        if run.returncode == 0:
            run = subprocess.run([f'{tmp}/t'], capture_output=True, text=True, timeout=60)
            print(run.stdout, end=''); check(run.returncode == 0, 'the window')
print('check-mod-install: ' + ('FAIL' if failed else 'OK')); sys.exit(1 if failed else 0)
