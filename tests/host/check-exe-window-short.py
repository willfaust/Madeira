#!/usr/bin/env python3
"""[exe-window-short] the free start of a lost executable window is held for a fixed-base program.

Compiles the production decision (StikJITHelper.shortExeWindow) and checks the switch, the catalog and the wiring. The Mach
calls themselves need a device. With --require-swift a missing swiftc fails instead of skipping.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/StikJITHelper.swift').read_text(encoding='utf-8')
gen = (root / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
ntdll = (root / 'build/ntdll-unix/virtual_ios.c').read_text(encoding='utf-8')
failures = 0


def require(ok, label):
    global failures
    print(('PASS: ' if ok else 'FAIL: ') + label)
    failures += not ok


call = src.index('holdShortExeWindow(base: exeWinBase')
require('if short == "1" || (short != "0" && epicBehindHelper(' in src[call - 420:call], 'only "1" turns it on, or an Epic game that needs it (epic-exe-window); 0 turns both off')
require(src.index('"ml1034: could NOT reserve') < call < src.index('let msmNote'), 'it runs only after the full window was refused')
start = src.index('private static func holdShortExeWindow(')
body = src[start:src.index('\n    }\n', start)]
require('windowHeld' not in body, 'the pool still sees the window as not held')
require(body.index('guard firstRequest') < body.index('vm_allocate(') < body.index('setenv("WINE_IOS_EXE_WINDOW"'),
        'only the first start of an app run, and ntdll is told only after the hold succeeded')
require('ios_exe_win_size = strtoull( end + 1, NULL, 16 );' in ntdll and
        '(vm_size_t)ios_exe_win_size ) != KERN_SUCCESS' in ntdll, 'ntdll releases exactly the size it was told')
require('OVERLAY["env.MADEIRA_EXE_WINDOW_SHORT"]' in gen and
        '("env.MADEIRA_EXE_WINDOW_SHORT", "1", ' in gen, 'the catalog documents it, off by default, on for its games')

swiftc = shutil.which('swiftc')
if swiftc:
    start = src.index('    static func shortExeWindow(')
    func = src[start:src.index('\n    }\n', start) + 7]
    main = 'enum H {\n' + func + '''}
let b: UInt = 0x140000000, e: UInt = 0x148000000
precondition(H.shortExeWindow(base: b, end: e, occupantFound: true, occupant: 0x147d00000) == 0x7d00000)  // Hard Reset Redux, first run
precondition(H.shortExeWindow(base: b, end: e, occupantFound: true, occupant: 0x141d00000) == 0x1d00000)  // its other two
precondition(H.shortExeWindow(base: b, end: e, occupantFound: true, occupant: b) == 0)                    // Skyrim SE: taken at the base
precondition(H.shortExeWindow(base: b, end: e, occupantFound: true, occupant: 0x140080000) == 0)          // under 1 MB
precondition(H.shortExeWindow(base: b, end: e, occupantFound: true, occupant: 0x140105000) == 0x104000)   // whole 16 KB pages
precondition(H.shortExeWindow(base: b, end: e, occupantFound: true, occupant: 0x150000000) == 0x8000000)  // never past the window
precondition(H.shortExeWindow(base: b, end: e, occupantFound: false, occupant: 0x147d00000) == 0)
'''
    with tempfile.TemporaryDirectory() as tmp:
        f = os.path.join(tmp, 'main.swift')
        Path(f).write_text(main)
        ok = subprocess.run([swiftc, f, '-o', tmp + '/t']).returncode == 0 and subprocess.run([tmp + '/t']).returncode == 0
    require(ok, 'the size held in each case seen in player logs')
elif '--require-swift' in sys.argv:
    require(False, 'swiftc is needed')
else:
    print('SKIP: no swiftc')
sys.exit(1 if failures else 0)
