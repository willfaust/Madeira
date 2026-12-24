#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_WOW_STACK_ASKED: the threads of a 32-bit program get the stack size they ask for."""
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
f = s[s.index('    size = max( reserve_size, commit_size );\n    if (size < 1024 * 1024) size = 1024 * 1024;'):]
f = f[:f.index('    size = ROUND_SIZE( 0, size, granularity_mask );')]
code = r"""
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#define WINE_IOS 1
typedef size_t SIZE_T; typedef unsigned long ULONG_PTR;
#define max(a, b) ((a) > (b) ? (a) : (b))
#define dprintf(...) ((void)0)
static SIZE_T ios_thread_stack_floor(void) { return 8 * 1024 * 1024; }
static ULONG_PTR window; static ULONG_PTR ios_wow_base(void) { return window; }
""" + (func(s, 'static int ios_wow_stack_asked(void)') if 'ios_wow_stack_asked(void)' in s else '') + r"""
static SIZE_T stack( SIZE_T reserve_size, ULONG_PTR limit_high, int guard_page )
{
    SIZE_T size, asked_size, commit_size = 4096;
""" + f + r"""
    return size >> 20;
}
int main(void)
{
    window = 0x7100000000; printf( "%zu %zu %zu ", stack( 0x100000, 0x7fffffff, 1 ), stack( 0x400000, 0x7fffffff, 1 ), stack( 0x100000, 0, 1 ) );
    window = 0; printf( "%zu\n", stack( 0x100000, 0x7fffffff, 1 ) ); return 0;
}
"""
run(code, (('1', '', '1 4 8 8', '1: 32-bit stacks as asked, 64-bit stacks still 8 MB'),
           (None, '', '8 8 8 8', 'unset: 8 MB for all, as before')), 'MADEIRA_WOW_STACK_ASKED')
sys.exit(bool(bad))
