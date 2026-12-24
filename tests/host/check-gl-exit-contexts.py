#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_GL_EXIT_CONTEXTS: a program that ends deletes its OpenGL contexts.

Runs delete_process_contexts of wine/dlls/opengl32/wgl.c, cut out of the source.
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
s = read('wine/dlls/opengl32/wgl.c')
code = PRE + r"""
#define LOWORD( x ) ((x) & 0xffff)
#define UlongToHandle( x ) ((HANDLE)(long)(x))
#define GetCurrentThreadId() 7u
#define TryAcquireSRWLockExclusive( l ) (!*(l))
#define ReleaseSRWLockExclusive( l ) ((void)0)
struct context { DWORD current_tid; }; struct handle_entry { UINT handle; struct context *context; };
static struct { int lock; UINT count; struct handle_entry handles[4]; } contexts; static int deleted;
static BOOL wglDeleteContext( HANDLE h ) { deleted++; return TRUE; }
""" + func(s, 'static void delete_process_contexts(void)') + r"""
int main( int c, char **v )
{
    struct context mine = { 7 }, idle = { 0 }, busy = { 9 };
    contexts.count = 3; contexts.handles[0].handle = 0x10001; contexts.handles[0].context = &mine; contexts.handles[1].handle = 0x1ffff;
    contexts.handles[2].handle = 0x10003; contexts.handles[2].context = &idle;
    delete_process_contexts(); printf( "%d ", deleted ); deleted = 0;
    contexts.handles[2].context = &busy; delete_process_contexts(); printf( "%d ", deleted );
    contexts.handles[2].context = &idle; contexts.lock = 1; delete_process_contexts(); printf( "%d\n", deleted ); return 0;
}
"""
N = 'MADEIRA_GL_EXIT_CONTEXTS'
run(code, ((N, '1', '', '2 0 0', '1: both live contexts go; none while another thread draws or the lock is taken'), (N, None, '', '0 0 0', 'unset: none, as before'), (N, '0', '', '0 0 0', '0: the same')))
sys.exit(bool(bad))
