#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""pool-config-early (app): settings the JIT pool reads before the game's lines are in force, and pool-fit's sums.

[early] five env.MADEIRA_ lines that StikJITHelper reads while it makes the pool, and env.MADEIRA_MSM_CRASH_GUARD, which
        main() reads first of all, did nothing when written in a config. They are read from the files now.
[fit]   the hole of a split pool counted as used JIT memory, so a fitted pool came out too big or was given up.
[text]  two settings rows said the opposite of what the engine does.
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

helper = (root / 'app/Madeira/StikJITHelper.swift').read_text()
late = [m[1] for l in helper.split('\n') for m in [re.search(r'environment\["(MADEIRA_\w+)"\]', l)] if m and 'MadeiraConfig.early(' not in l]
check(not late, '[early] every MADEIRA_ read while the pool is made looks in the files first' + (': not ' + ', '.join(late) if late else ''))

alloc = (root / 'app/Madeira/JITAllocator.c').read_text()
code = ('#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include "' + str(root / 'build/madeira_cfg.h') + '"\n' + fn(alloc, 'madeira_msm_guard_on') +
        'int main(void) { printf( "guard %d move %d", madeira_msm_guard_on(), madeira_cfg_bool( "main-stack-move", 0 ) ); return 0; }\n')
with tempfile.TemporaryDirectory() as home:
    for sub in ('', 'Documents'):
        Path(home, sub).mkdir(exist_ok=True)
        Path(home, sub, 'madeira.cfg').write_text('main-stack-move = 1\nenv.MADEIRA_MSM_CRASH_GUARD = 0\n')
    out = run('msm', code, env={'HOME': home, 'MADEIRA_DOCS': home + '/Documents'})
check(out == 'guard 0 move 1', '[early] env.MADEIRA_MSM_CRASH_GUARD = 0 in madeira.cfg turns the guard off: ' + out[-200:])

cat = (root / 'build/tools/gen-config-catalog.py').read_text()
row = cat[cat.index('OVERLAY.setdefault("env.MADEIRA_SWAP_SMALL_MAP"'):][:500]
check('"default": "1"' in row.split('\n')[0] and 'On by default' in row, '[text] env.MADEIRA_SWAP_SMALL_MAP is on by default')
row = cat[cat.index('OVERLAY.setdefault("env.MADEIRA_X64_IMAGE_AUTO_RUN"'):][:500]
check('(x64-image-auto-run) Off by default' in row, '[text] env.MADEIRA_X64_IMAGE_AUTO_RUN is off by default')

swiftc = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swiftc:
    print('skip [fit] needs swiftc')
    check('tailBytes(s, s.tailPeak)' in (root / 'app/Madeira/JITPoolMeter.swift').read_text(), '[fit] the peaks are taken without the holes (source only)')
else:
    with tempfile.TemporaryDirectory() as d:
        Path(d, 'main.swift').write_text('''
typealias F = JITPoolFit
let MB = UInt64(1) << 20
/// `a` MB, a hole of `hole` MB, `b` MB; images fill `head`, code buffers reach `tail` MB down from the end.
func state(_ a: UInt64, _ hole: UInt64, _ b: UInt64, head: UInt64, tail: UInt64) -> JITPoolMeter.State {
    var s = JITPoolMeter.State()
    s.total = (a + hole + b) * MB; s.sizeMB = Int(a + b)
    if hole > 0 { s.holes = [JITPoolMeter.Hole(start: a * MB, end: (a + hole) * MB)] }
    s.used = head * MB; s.headPeak = s.used; s.tail = tail * MB; s.tailPeak = s.tail
    return s
}
func peaks(_ s: JITPoolMeter.State) -> String {
    let r = F.updated(F.History(runs: [F.Run(headMB: 0, tailMB: 0, poolMB: 896, seconds: 0, fitted: false, short: false)]), s, seconds: 400).runs[0]
    return "\\(r.headMB)+\\(r.tailMB)"
}
print("plain", peaks(state(896, 0, 0, head: 274, tail: 160)))
print("clear", peaks(state(752, 64, 144, head: 274, tail: 32)))
print("tail", peaks(state(752, 64, 144, head: 274, tail: 336)))
print("head", peaks(state(464, 64, 352, head: 600, tail: 32)))
print("short", F.ranShort(state(592, 128, 112, head: 274, tail: 368)), F.ranShort(state(592, 128, 112, head: 400, tail: 368)))
''')
        exe = str(Path(d, 't'))
        r = subprocess.run([swiftc, '-o', exe, str(root / 'app/Madeira/JITPoolMeter.swift'), str(Path(d, 'main.swift'))], capture_output=True, text=True)
        out = subprocess.run([exe], capture_output=True, text=True).stdout.split('\n') if not r.returncode else [r.stderr[-600:]]
    check(out[:2] == ['plain 274+160', 'clear 274+32'], '[fit] without a hole in the way nothing changes: ' + ' '.join(out[:2]))
    check('tail 274+272' in out and 'head 536+32' in out, '[fit] the hole is taken off the code buffers and the images: ' + ' '.join(out[2:4]))
    check('short false true' in out, '[fit] a fitted pool is called short only when it is: ' + out[-2])

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
