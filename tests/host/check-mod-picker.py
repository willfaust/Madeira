#!/usr/bin/env python3
# mod-picker-direct (Dec 25 2026): Choose a File on the Mods page works on the first try. The source is checked, and the
# app's own ModFilePicker runs against stand-ins for UIKit (needs swiftc; not a device test).
from pathlib import Path
import shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
app = root / 'app' / 'Madeira'
failed = False
def check(ok, what):
    global failed
    print(('PASS: ' if ok else 'FAIL: ') + what); failed |= not ok
mods, wcp = ((app / n).read_text(encoding='utf-8') for n in ('ModsView.swift', 'WCPSection.swift'))
check('MadeiraConfig.flag("MADEIRA_MOD_PICKER_DIRECT")' in mods, 'off switch')
check(mods.count('choose(.file)') == 2 and mods.count('choose(.folder)') == 2, 'touch and controller both open the picker directly')
check('guard ModFilePicker.on else { picker = kind; return }' in mods, 'the old sheet only with the switch off')
check('ModFilePicker.show(folder: false, done: importPicked)' in wcp, 'Import a .wcp package uses it too')
if 'final class ModFilePicker' not in mods: check(False, 'ModFilePicker')
elif not shutil.which('swiftc'): print('SKIP: no swiftc, the picker was not run')
else:
    part = mods[mods.index('@MainActor final class ModFilePicker'):mods.index('// MARK: The install sheet')]
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / 'picker.swift').write_text('import Foundation\n' + part, encoding='utf-8')
        run = subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', f'{tmp}/picker.swift', str(root / 'tests/host/mod-picker/main.swift'), '-o', f'{tmp}/t'], capture_output=True, text=True)
        if run.returncode: check(False, 'compiles against the stand-ins\n' + run.stderr[-3000:])
        else:
            run = subprocess.run([f'{tmp}/t'], capture_output=True, text=True, timeout=60)
            print(run.stdout, end=''); check(run.returncode == 0, 'the picker answers on the first try')
print('check-mod-picker: ' + ('FAIL' if failed else 'OK')); sys.exit(1 if failed else 0)
