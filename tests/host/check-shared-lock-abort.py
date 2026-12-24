#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_SHARED_LOCK_ABORT: a thread killed under a lock that every program shares releases it before it exits.

Runs shared_lock / shared_unlock of wine/dlls/win32u/win32u_private.h with the section helpers of
build/ntdll-unix/server_ios.c, cut out of the source, and a stand-in request that finds its pipe closed. Then
checks that the two files that use them, and the directory read of ntdll, are wired to them.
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
srv, w32, fil = read('build/ntdll-unix/server_ios.c'), read('wine/dlls/win32u/win32u_private.h'), read('wine/dlls/ntdll/unix/file.c')
a = srv.index('#ifdef WINE_IOS\n/* A thread killed inside an uninterrupted section')
code = PRE + r"""
static unsigned GetCurrentThreadId(void) { return (unsigned)(uintptr_t)pthread_self(); }
static void abort_thread( int s ) { pthread_exit( NULL ); }
""" + srv[a:srv.index('#endif\n', a) + 7] + func(srv, 'int ios_shared_lock_abort_on(void)') + func(srv, 'void ios_server_section_enter(void)') + func(srv, 'void ios_server_section_leave(void)') \
  + func(w32, 'static inline int shared_lock(') + func(w32, 'static inline int shared_unlock(') + r"""
static void request(void) { if (!ios_defer_section_abort()) abort_thread( 1 ); }
static pthread_mutex_t a = PTHREAD_MUTEX_INITIALIZER, b = PTHREAD_MUTEX_INITIALIZER;
static void *killed( void *x ) { shared_lock( &a ); shared_lock( &b ); request(); shared_unlock( &b ); shared_unlock( &a ); return (void *)1; }
int main( int c, char **v )
{
    pthread_t t; void *r = NULL;
    pthread_create( &t, NULL, killed, NULL ); pthread_join( t, &r );
    printf( "%d %d %d\n", !r, !pthread_mutex_trylock( &a ), !pthread_mutex_trylock( &b ) );
    return 0;
}
"""
N = 'MADEIRA_SHARED_LOCK_ABORT'
run(code, ((N, None, '', '1 1 1', 'unset: the killed thread ended and both locks are free'), (N, '1', '', '1 1 1', '1: the same'),
           (N, '0', '', '1 0 0', '0: both locks stay taken, as before')))
def has(ok, what):
    global bad
    bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + what)
for f in ('rawinput', 'clipboard'):
    s = read(f'wine/dlls/win32u/{f}.c')
    has('#define pthread_mutex_lock( mutex )   shared_lock( mutex )' in s and '#define pthread_mutex_unlock( mutex ) shared_unlock( mutex )' in s, f'{f}.c uses them')
q = func(fil, 'NTSTATUS WINAPI NtQueryDirectoryFile(')
has(q.index('ios_server_section_enter()') < q.index('mutex_lock( &dir_mutex )') < q.index('mutex_unlock( &dir_mutex )') < q.index('close( cwd )') < q.index('ios_server_section_leave()'),
    'NtQueryDirectoryFile leaves the section after the unlock and after its files are closed')
sys.exit(bool(bad))
