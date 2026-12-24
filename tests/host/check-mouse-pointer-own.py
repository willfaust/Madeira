#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_MOUSE_POINTER_OWN: EnableMouseInPointer counts for the program that called it."""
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

s = read('wine/dlls/win32u/input.c')
code = r"""
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL, LONG; typedef unsigned DWORD; typedef void *HWND;
#define WINAPI
#define TRUE 1
#define FALSE 0
#define TRACE(...) ((void)0)
#define ERROR_ACCESS_DENIED 5
#define ReadNoFence(p) (*(volatile LONG *)(p))
#define RtlSetLastWin32Error(e) (err = (e))
static int err;
typedef struct { void *Peb; } TEB; static TEB teb; static DWORD cur;
static TEB *NtCurrentTeb(void) { return &teb; } static DWORD GetCurrentProcessId(void) { return cur; }
static void program( int peb, int pid ) { teb.Peb = (void *)(long)(peb * 4096); cur = pid; err = 0; }
static LONG InterlockedCompareExchange( LONG *p, LONG x, LONG c ) { return __sync_val_compare_and_swap( p, c, x ); }
""" + (s[s.index('struct mouse_pointer_state\n'):s.index('static LONG last_frame')] if 'struct mouse_pointer_state\n' in s else 'static LONG enable_mouse_in_pointer = -1;\n') + \
 func(s, 'BOOL WINAPI NtUserEnableMouseInPointer( BOOL enable )') + func(s, 'BOOL WINAPI NtUserIsMouseInPointerEnabled(void)') + func(s, 'BOOL is_mouse_in_pointer_enabled( HWND hwnd )') + r"""
int main(void)
{
    int a, b, c, d, e, f;
    program( 1, 10 ); a = NtUserEnableMouseInPointer( 1 ) && is_mouse_in_pointer_enabled( 0 );
    program( 2, 20 ); b = is_mouse_in_pointer_enabled( 0 ) || NtUserIsMouseInPointerEnabled();  /* never asked */
    program( 3, 30 ); c = NtUserEnableMouseInPointer( 0 );
    program( 1, 10 ); d = NtUserEnableMouseInPointer( 0 ); e = is_mouse_in_pointer_enabled( 0 );   /* a second, other choice is refused */
    program( 1, 40 ); f = is_mouse_in_pointer_enabled( 0 );                                        /* a new program with the PEB of an ended one */
    printf( "%d %d %d %d %d %d\n", a, b, c, d, e, f ); return 0;
}
"""
run(code, ((None, '', '1 0 1 0 1 0', 'unset: one program turning it on changes nothing for the others'),
           ('0', '', '1 1 0 0 1 1', '0: the first program decides for all, as before')), 'MADEIRA_MOUSE_POINTER_OWN')
sys.exit(bool(bad))
