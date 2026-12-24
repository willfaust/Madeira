#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_ALERT_SLOT_FREE: an ended thread gives its entry in the wait table back.

Runs ios_alert_waiter_thread_exit of wine/dlls/ntdll/unix/sync.c, cut out of the source.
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
s, t = read('wine/dlls/ntdll/unix/sync.c'), read('build/ntdll-unix/thread_ios.c')
code = PRE + r"""
#define IOS_ALERT_WAITER_MAX 8
#define InterlockedExchangePointer( p, v ) __atomic_exchange_n( p, v, __ATOMIC_SEQ_CST )
static struct { void *tid; const void *addr; } ios_alert_waiters[IOS_ALERT_WAITER_MAX];
""" + func(s, 'void ios_alert_waiter_thread_exit( void *tid )') + r"""
int main( int c, char **v )
{
    int i, left = 0;
    for (i = 0; i < 8; i++) { ios_alert_waiters[i].tid = (void *)(long)(i + 1); ios_alert_waiters[i].addr = v; }
    ios_alert_waiter_thread_exit( (void *)3 ); ios_alert_waiter_thread_exit( (void *)99 ); ios_alert_waiter_thread_exit( NULL );
    for (i = 0; i < 8; i++) left += !!ios_alert_waiters[i].tid;
    printf( "%d %d\n", left, !ios_alert_waiters[2].tid ); return 0;
}
"""
N = 'MADEIRA_ALERT_SLOT_FREE'
run(code, ((N, None, '', '7 1', 'unset: the entry of the ended thread is free, the others stay'), (N, '0', '', '8 0', '0: it stays, as before')))
ok = 'ios_alert_waiter_thread_exit( NtCurrentTeb()->ClientId.UniqueThread );' in t
bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + 'called when a thread ends')
sys.exit(bool(bad))
