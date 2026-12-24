#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_EXIT_LOCK_WAIT: a taken critical section is waited for briefly while the program ends.

Runs RtlpWaitForCriticalSection of wine/dlls/ntdll/sync.c, cut out of the source, with a stand-in for the wait.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function (or block) that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, head
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def run(code, cases):
    """cases: (switch, value or None, argument, wanted output, what it shows)"""
    global bad
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', '-I', str(root / 'wine/include'), '-o', f'{t}/t', f'{t}/t.c'], check=True)
        for name, value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
            got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode}'
            bad += got != want
            print(('PASS: ' if got == want else f'FAIL (got {got}): ') + what)
PRE = r'''
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#define WINE_IOS 1
#define WINAPI
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define ERR(...) ((void)0)
#define WARN(...) ((void)0)
#define TRACE(...) ((void)0)
typedef int BOOL, LONG, NTSTATUS; typedef unsigned UINT, DWORD, ULONG, UINT32; typedef unsigned char BYTE; typedef unsigned short WORD, WCHAR;
typedef long long INT64, LONGLONG; typedef unsigned long long ULONGLONG, ULONG64; typedef uintptr_t UINT_PTR, ULONG_PTR, SIZE_T; typedef void *HANDLE, *HKEY, *HINSTANCE;
static DWORD GetEnvironmentVariableA( const char *n, char *v, DWORD s ) { const char *e = getenv( n ); if (!e) return 0; strncpy( v, e, s ); return strlen( e ); }
'''
s = read('wine/dlls/ntdll/sync.c')
f = func(s, 'NTSTATUS WINAPI RtlpWaitForCriticalSection(')
f = f[:f.index('    for (;;)\n')] + '    return 1;\n}\n'
code = PRE + r"""
typedef struct { int freed; } RTL_CRITICAL_SECTION;
#define STATUS_WAIT_0 0
#define STATUS_SUCCESS 0
#define InterlockedIncrement( p ) __sync_add_and_fetch( p, 1 )
#define RtlDllShutdownInProgress() 1
static BOOL ios_exit_lock_wait; static int waits, last;
static int wait_semaphore( RTL_CRITICAL_SECTION *c, int ms ) { waits++; last = ms; return c->freed ? 0 : 258; }
""" + f + r"""
int main( int c, char **v )
{
    static RTL_CRITICAL_SECTION sec[40]; int i;
    ios_exit_lock_wait = atoi( v[1] );
    sec[0].freed = 1; RtlpWaitForCriticalSection( &sec[0] ); RtlpWaitForCriticalSection( &sec[0] ); printf( "%d %d ", waits, last ); waits = 0;
    RtlpWaitForCriticalSection( &sec[1] ); RtlpWaitForCriticalSection( &sec[1] ); printf( "%d ", waits ); waits = 0;
    for (i = 2; i < 40; i++) RtlpWaitForCriticalSection( &sec[i] );
    printf( "%d\n", waits );
    return 0;
}
"""
N = 'MADEIRA_EXIT_LOCK_WAIT'
run(code, ((N, None, '1', '2 100 1 15', 'on: a live owner is waited for 0.1 s each time, a dead one once, at most 16 dead ones (1.6 s) in all'),
           (N, None, '0', '0 0 0 0', 'off: no wait, as before')))
ok = 'L"MADEIRA_EXIT_LOCK_WAIT"' in func(s, 'void sync_init_madeira_lean(void)') and 'BOOL ios_exit_lock_wait = TRUE;' in s
bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + 'on by default, and the switch is read at the start of the program')
sys.exit(bool(bad))
