#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""fex-fist-range (FEX, X87F64.cpp): fist and fistp of a number that does not fit store 0x8000... as an x86 does.

32-bit programs run with FEX's reduced x87 precision, where the store took ARM's conversion as it came: 0 for NaN and
the nearest limit for a large number. Runs tests/host/fex/fex-fist-range.asm when a test runner is there.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
failures = []


def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)


def fn(src, name):
    """The definition of `name` at the left margin, without its forward declarations."""
    for m in re.finditer(r'^[A-Za-z_][^\n;{}]*\b' + name + r'\s*\(', src, re.M):
        end = src.find('\n{', m.start())
        if end >= 0 and ';' not in re.sub(r'/\*.*?\*/', '', src[m.start():end], flags=re.S):
            return src[m.start():src.index('\n}', end) + 2] + '\n'
    raise SystemExit('FAIL ' + name + ' not found')


def block(src, start):
    """The brace-balanced statement that begins with the line holding `start`."""
    i = src.rindex('\n', 0, src.index(start)) + 1
    depth, j = 0, src.index('{', i)
    while True:
        depth += {'{': 1, '}': -1}.get(src[j], 0)
        j += 1
        if not depth:
            return src[i:j] + '\n'


def run(name, code, cc=('cc',), under=(), env=None, libs=()):
    with tempfile.TemporaryDirectory() as d:
        c, exe = Path(d, name + '.c'), str(Path(d, name))
        c.write_text(code)
        r = subprocess.run([*cc, '-w', '-O1', '-o', exe, str(c), '-lpthread', *libs], capture_output=True, text=True)
        if r.returncode:
            return 'BUILD ' + r.stderr[-1500:]
        try:
            r = subprocess.run([*under, exe], capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})})
        except subprocess.TimeoutExpired:
            return 'TIMEOUT'
        return r.stdout + ('' if r.returncode in (0, 1) else f'\nexit {r.returncode}')


import shutil

harness = os.environ.get('MADEIRA_FEX_HARNESS')      # a TestHarnessRunner built from this FEX tree for aarch64 Linux
qemu = shutil.which('qemu-aarch64') or shutil.which('qemu-aarch64-static')


def asm(path, **env):
    """Runs one FEX unit test; True when every register ends as the test says."""
    text = Path(path).read_text()
    bits = '32' if '32BIT' in text else '64'
    with tempfile.TemporaryDirectory() as d:
        src, out, cfg = (str(Path(d, n)) for n in ('t.asm', 't.bin', 't.cfg'))
        head = f'BITS {bits}\n' + ('org 10000h\nmov eax, 0x17\nmov ds, ax\nmov es, ax\n' if bits == '32' else '')
        Path(src).write_text(head + text + '\nret\n')
        subprocess.run(['nasm', '-w-all', '-i', str(root / 'FEX/unittests/ASM/Includes') + '/', src, '-o', out], check=True)
        subprocess.run([sys.executable, str(root / 'FEX/Scripts/json_asm_config_parse.py'), str(path), cfg], check=True)
        r = subprocess.run([qemu, '-cpu', 'max,pauth-impdef=on', harness, out, cfg], capture_output=True, text=True, timeout=60,
                           env={**os.environ, 'HUNT_HF': 'avx' if bits == '64' else 'afp', **env})
        return 'Passed? Yes' in r.stdout + r.stderr


x87 = (root / 'FEX/FEXCore/Source/Interface/Core/OpcodeDispatcher/X87F64.cpp').read_text()
body = x87[x87.index('void OpDispatchBuilder::FISTF64('):]
body = body[:body.index('\n}\n')]
check('MadeiraFistRange()' in body, 'FISTF64 checks the range')
check('MADEIRA_FEX_FIST_RANGE' in x87, 'it has an off switch')
if not (harness and qemu and shutil.which('nasm')):
    print('skip the runs: set MADEIRA_FEX_HARNESS to a TestHarnessRunner of this tree (aarch64 Linux); needs qemu-aarch64 and nasm')
else:
    t, env = root / 'tests/host/fex/fex-fist-range.asm', {'FEX_X87REDUCEDPRECISION': '1'}
    check(asm(t, **env), 'every store is what an x86 stores')
    check(not asm(t, MADEIRA_FEX_FIST_RANGE='0', **env), 'and is not with MADEIRA_FEX_FIST_RANGE=0 (the old way)')

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
