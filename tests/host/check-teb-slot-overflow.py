#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_TEB_SLOT_NONE: after 1020 threads a new one does not overwrite the slot of the first."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('build/ntdll-unix/virtual_ios.c')
code = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static uint64_t page[2048];
static void *ios_jit_rw_base_global = page, *ios_jit_rx_base_global = page;
#define sys_icache_invalidate(a, b) ((void)0)
""" + between(s, '#define IOS_JIT_PC2FH_SLOT_OFF', '/* Allocate a per-thread trampoline slot.') + '#define IOS_JIT_TRAMPOLINE_SIZE 16\n' + \
 func(s, 'int ios_jit_alloc_trampoline_slot(void)\n{') + func(s, 'void ios_jit_set_teb_slot(int slot, uintptr_t teb)\n{') + func(s, 'void *ios_jit_get_trampoline(int slot)\n{') + r"""
int main(void)
{
    enum { N = 1100 }; static uintptr_t teb[N]; static void *tr[N]; int i, wrong = 0, none = 0;
    for (i = 0; i < N; i++)   /* as signal_arm64_ios.c does for each new thread */
    {
        int slot = ios_jit_alloc_trampoline_slot();
        teb[i] = 0x10000000 + i * 0x10000; ios_jit_set_teb_slot( slot, teb[i] ); tr[i] = ios_jit_get_trampoline( slot );
    }
    for (i = 0; i < N; i++) if (!tr[i]) none++; else wrong += *(uint64_t *)((char *)tr[i] - 8) != teb[i];
    printf( "%d wrong, %d without\n", wrong, none ); return 0;
}
"""
run(code, ((None, '', '0 wrong, 80 without', 'unset: of 1100 threads none gets the TEB of another'),
           ('0', '', '80 wrong, 0 without', '0: 80 do, as before')), 'MADEIRA_TEB_SLOT_NONE')
sys.exit(bool(bad))
