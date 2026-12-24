#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_WOW_HOOK_CHAIN: a 32-bit keyboard or mouse hook passes the event on to the next program."""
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

s = read('wine/dlls/wow64win/user.c')
code = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
typedef unsigned UINT, ULONG; typedef int INT, NTSTATUS; typedef uintptr_t WPARAM; typedef intptr_t LPARAM; typedef void *HHOOK; typedef wchar_t WCHAR;
#define WINAPI
#define HC_ACTION 0
#define WM_KEYFIRST 0x100
#define WM_KEYLAST 0x109
#define WM_MOUSEFIRST 0x200
#define WM_MOUSELAST 0x20e
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
#define RTL_CONSTANT_STRING(s) { sizeof(s) - sizeof(WCHAR), sizeof(s), s }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    char b[64]; const char *x; wcstombs( b, n->Buffer, 64 ); if (!(x = getenv( b ))) return 1;
    v->Buffer[0] = x[0]; v->Length = strlen( x ) * sizeof(WCHAR); return 0;
}
static void *guest_ptr32( ULONG p ) { return (void *)(p ? 0x7100000000 + p : 0); }
static ULONG get_ulong( UINT **a ) { return *(*a)++; }
static void *get_handle( UINT **a ) { return (void *)(intptr_t)(INT)*(*a)++; }
static LPARAM got; static NTSTATUS NtUserCallNextHookEx( HHOOK h, INT c, WPARAM w, LPARAM l ) { got = l; return 0; }
""" + (func(s, 'static LPARAM next_hook_lparam( INT code, WPARAM wparam, LPARAM lparam )') if 'next_hook_lparam(' in s else '') + \
 func(s, 'NTSTATUS WINAPI wow64_NtUserCallNextHookEx( UINT *args )') + r"""
int main(void)
{
    static UINT t[][4] = { { 1, 0, 0x100, 0x12f000 }, { 1, 0, 0x201, 0x12f000 }, { 1, 0, 0x41, 0x1e0001 }, { 1, 0, 1, 0x12f000 }, { 1, 3, 0x100, 0x12f000 } };
    int i; for (i = 0; i < 5; i++) { wow64_NtUserCallNextHookEx( t[i] ); printf( "%lx ", (long)got ); } puts( "" ); return 0;
}
"""
run(code, ((None, '', '710012f000 710012f000 1e0001 12f000 12f000', 'unset: the event of a low-level key or mouse hook is a host address; the values of other hooks stay'),
           ('0', '', '12f000 12f000 1e0001 12f000 12f000', '0: all go through as they are, as before')), 'MADEIRA_WOW_HOOK_CHAIN')
sys.exit(bool(bad))
