#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[fex-fast-locks] FEX takes and gives back a critical section nobody else holds without leaving the JIT.

Source checks on every host. Where clang++ with an aarch64 Linux sysroot and an ARM64 CPU or qemu-aarch64 exist, the
real stubs (FEXCore Dispatcher/Arm64ECFastLocks.h) are also run: against a copy of Wine's own logic, with bad sections,
with a forced waiter in the middle of a release, and from four threads. --require-run makes a missing runner a failure.
Usage: check-fex-fast-locks.py [FEX checkout with the patch applied] [--require-run]
"""
from pathlib import Path
import platform, shutil, subprocess, sys, tempfile

here = Path(__file__).resolve().parent
args = [a for a in sys.argv[1:] if a != '--require-run']
fex = Path(args[0]) if args else here.parents[1] / 'FEX'
header = fex / 'FEXCore/Source/Interface/Core/Dispatcher/Arm64ECFastLocks.h'
if not header.exists():
    print('SKIP: build/fex-patches/apply.sh has not been run on FEX yet (0079-fex-fast-locks.patch)')
    sys.exit(0)
ok = True


def check(what, cond):
    global ok
    print(('ok   ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)


head = header.read_text()
mod = (fex / 'Source/Windows/ARM64EC/Module.cpp').read_text()
disp = (fex / 'FEXCore/Source/Interface/Core/Dispatcher/Dispatcher.cpp').read_text()
cache = (fex / 'FEXCore/Source/Interface/Core/DiskCache.cpp').read_text()
check('credit and licence are in the file', 'SPDX-License-Identifier: MIT' in head and 'AxxzyWasTaken' in head and 'e95950b27a' in head)
check('off unless MADEIRA_FEX_FAST_LOCKS = 1', 'IosFastLocksEnabled = FastLocksOpt && strcmp(FastLocksOpt, "1") == 0 && IsWine' in mod)
check('no stub is emitted while it is off', 'if (IosFastLocksEnabled) {\n    FastLocks = EmitArm64ECFastLocks(' in disp)
check('the targets are set before the dispatcher is emitted',
      -1 < mod.find('IosFastEnterCSTarget = NativeOf(') < mod.find('  CTX->InitCore();'))
check('saved code is kept apart from code made without the switch', '"MADEIRA_FEX_' in cache)

clang = shutil.which('clang++')
arm = platform.system() == 'Linux' and platform.machine() == 'aarch64'
runner = [] if arm else [shutil.which('qemu-aarch64') or shutil.which('qemu-aarch64-static')]
missing = 'clang++' if not clang else 'qemu-aarch64' if None in runner else ''
with tempfile.TemporaryDirectory() as d:
    if not missing:
        target = ['--target=aarch64-linux-gnu', '-static', '-march=armv8.1-a', '-std=c++20', '-O1', '-w', '-pthread']
        (Path(d) / 'probe.cpp').write_text('#include <vector>\nint main() { return 0; }\n')
        if subprocess.run([clang, *target, f'{d}/probe.cpp', '-o', f'{d}/probe'], capture_output=True).returncode:
            missing = 'an aarch64 Linux sysroot (g++-aarch64-linux-gnu)'
    if missing:
        print('SKIP: the stubs were not run, this host has no ' + missing)
        ok = ok and '--require-run' not in sys.argv
    else:
        inc = ['FEXCore/Source', 'FEXCore/include', 'CodeEmitter', 'FEXHeaderUtils', 'External/fmt/include']
        built = subprocess.run([clang, *target, '-DFMT_HEADER_ONLY', *(f'-I{fex / i}' for i in inc),
                                str(here / 'fex-fast-locks/stubs.cpp'), '-o', f'{d}/stubs'])
        check('the test compiles', built.returncode == 0)
        if not built.returncode:
            try:
                check('the stubs behave as Wine does', subprocess.run([*runner, f'{d}/stubs'], timeout=120).returncode == 0)
            except subprocess.TimeoutExpired:
                check('the stubs finish (a lock was never given back)', False)
sys.exit(0 if ok else 1)
