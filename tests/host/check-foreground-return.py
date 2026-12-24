#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_FOREGROUND_RETURN: a late "you lost the front" message does not deactivate a program that has the front again."""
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

s = read('build/win32u-unix/message_ios.c')
case = between(s, '    case WM_WINE_SETACTIVEWINDOW:\n', '    case WM_WINE_KEYBOARD_LL_HOOK:')
code = r"""
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
typedef void *HWND; typedef int BOOL; typedef uintptr_t WPARAM, LPARAM, LRESULT; typedef unsigned DWORD;
#define TRUE 1
#define FALSE 0
#define WM_WINE_SETACTIVEWINDOW 1
static HWND front; static int told;
static HWND NtUserGetForegroundWindow(void) { return front; }
static DWORD GetCurrentThreadId(void) { return 7; }
static DWORD get_window_thread( HWND h, DWORD *pid ) { return !h ? 0 : (uintptr_t)h < 100 ? 7 : 9; }   /* below 100: our windows */
static BOOL set_active_window( HWND h, HWND *prev, BOOL mouse, BOOL focus, DWORD id ) { told++; *prev = 0; return TRUE; }
static LRESULT handle( HWND hwnd, unsigned msg, WPARAM wparam, LPARAM lparam )
{
    switch (msg)
    {
""" + case + r"""
    }
    return 0;
}
int main(void)
{
    HWND fronts[] = { (HWND)10, (HWND)20, (HWND)200, 0 }; int i;
    for (i = 0; i < 4; i++) { told = 0; front = fronts[i]; handle( (HWND)10, WM_WINE_SETACTIVEWINDOW, 0, 0 ); printf( "%d ", told ); }
    told = 0; handle( (HWND)10, WM_WINE_SETACTIVEWINDOW, 10, 0 ); printf( "%d\n", told ); return 0;
}
"""
run(code, ((None, '', '0 0 1 1 1', 'unset: told only when another program or nobody has the front, and when it gets the front'),
           ('0', '', '0 1 1 1 1', '0: also when another window of the same thread has it, as before')), 'MADEIRA_FOREGROUND_RETURN')
sys.exit(bool(bad))
