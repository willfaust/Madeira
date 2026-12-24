#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_INPUT_INTERNAL_SKIP: an internal input message of another thread does not hold up this thread's mouse and keys."""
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

s = read('build/wineserver/queue_ios.c')
i = s.index('                /* wake the other thread */'); step = s[i:s.index('            }\n', i)]
code = r"""
#include <stdio.h>
#include <stdlib.h>
#define QS_KEY 1
#define QS_HARDWARE 0x40000000
static void set_queue_bits( void *q, int b ) {}
struct thread { void *queue; } t, *win_thread = &t;
""" + (func(s, 'static int ios_input_internal_skip(void)\n{') if 'ios_input_internal_skip(void)' in s else '') + r"""
/* 1: the messages of this thread that follow are skipped */
static int blocks( int msg_bit ) { int got_one = 0;
""" + step + r"""
    return got_one; }
int main(void) { printf( "%d %d\n", blocks( QS_KEY ), blocks( QS_HARDWARE ) ); return 0; }
"""
run(code, ((None, '', '1 0', 'unset: a key for another thread is waited for, an internal message is not'),
           ('0', '', '1 1', '0: both are, as before')), 'MADEIRA_INPUT_INTERNAL_SKIP')
sys.exit(bool(bad))
