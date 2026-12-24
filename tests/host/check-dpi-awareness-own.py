#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DPI_OWN: the DPI awareness a program sets counts for that program."""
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

s = read('build/win32u-unix/sysparams_ios.c')
new = 'struct dpi_context_state\n' in s
code = r"""
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
typedef int BOOL, LONG; typedef unsigned DWORD, UINT, ULONG; typedef void *HANDLE;
#define WINAPI
#define TRUE 1
#define FALSE 0
#define TRACE(...) ((void)0)
#define WARN(...) ((void)0)
#define ERROR_ACCESS_DENIED 5
#define ERROR_INVALID_PARAMETER 87
#define NTUSER_DPI_UNAWARE 0x6010
#define ReadNoFence(p) (*(volatile LONG *)(p))
#define RtlSetLastWin32Error(e) ((void)0)
#define GetCurrentProcess() ((HANDLE)-1)
#define NtCompareObjects(a, b) 1
static UINT system_dpi = 96; static BOOL is_valid_dpi_awareness_context( UINT c, UINT d ) { return TRUE; }
struct user_client { UINT dpi_context; }; struct user_thread_info { struct user_client *client_info; } info; static struct user_thread_info *get_user_thread_info(void) { return &info; }
typedef struct { void *Peb; } TEB; static TEB teb; static DWORD cur;
static TEB *NtCurrentTeb(void) { return &teb; } static DWORD GetCurrentProcessId(void) { return cur; }
static void program( int peb, int pid ) { teb.Peb = (void *)(long)(peb * 4096); cur = pid; }
static LONG InterlockedCompareExchange( LONG *p, LONG x, LONG c ) { return __sync_val_compare_and_swap( p, c, x ); }
""" + (s[s.index('struct dpi_context_state\n'):s.index('\n}\n', s.index('static LONG *process_dpi_context(void)')) + 3] if new else 'static LONG dpi_context;\n') + \
 func(s, 'UINT get_thread_dpi_awareness_context(void)\n{') + func(s, 'BOOL WINAPI NtUserSetProcessDpiAwarenessContext( ULONG context, ULONG unknown )') + func(s, 'ULONG WINAPI NtUserGetProcessDpiAwarenessContext( HANDLE process )') + r"""
int main(void)
{
    int a, b, c;
    program( 1, 10 ); a = NtUserSetProcessDpiAwarenessContext( 0x9010, 0 );
    program( 2, 20 ); b = get_thread_dpi_awareness_context(); c = NtUserSetProcessDpiAwarenessContext( 0x22, 0 );
    printf( "%d %x %d %x ", a, b, c, NtUserGetProcessDpiAwarenessContext( 0 ) );
    program( 1, 10 ); printf( "%x ", NtUserGetProcessDpiAwarenessContext( 0 ) );
    program( 1, 30 ); printf( "%x\n", NtUserGetProcessDpiAwarenessContext( 0 ) ); return 0;
}
"""
run(code, (('1', '', '1 6010 1 22 9010 6010', '1: each program has its own, a new one starts without'),
           (None, '', '1 9010 0 9010 9010 9010', 'unset: the first program decides for all, as before')), 'MADEIRA_DPI_OWN')
sys.exit(bool(bad))
