#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Two pointers of 32-bit programs: the class atom of WM_MDICREATE and the bitmap of ExtCreatePen.

Runs wow64_NtGdiExtCreatePen of wine/dlls/wow64win/gdi.c, cut out of the source, and checks both directions of the message.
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
g, u = read('wine/dlls/wow64win/gdi.c'), read('wine/dlls/wow64win/user.c')
code = PRE + r"""
typedef void *HBRUSH; enum { BS_SOLID, BS_NULL, BS_HATCHED, BS_PATTERN, BS_INDEXED, BS_DIBPATTERN, BS_DIBPATTERNPT };
#define get_ulong( a ) (*(*(a))++)
#define get_ptr( a ) guest_ptr32( get_ulong( a ) )
#define get_handle( a ) ((HANDLE)(long)get_ulong( a ))
#define HandleToUlong( h ) ((ULONG)(long)(h))
static void *guest_ptr32( ULONG a ) { return a ? (void *)(0x100000000 + a) : NULL; }
static ULONG_PTR seen;
static BOOL wow64win_pointers_on(void) { const char *e = getenv( "MADEIRA_WOW64WIN_POINTERS" ); return !(e && !strcmp( e, "0" )); }
static HANDLE NtGdiExtCreatePen( DWORD a, DWORD b, ULONG c, ULONG d, ULONG_PTR e, ULONG_PTR hatch, DWORD f, const DWORD *g, ULONG h, BOOL i, HBRUSH j ) { seen = hatch; return NULL; }
""" + func(g, 'NTSTATUS WINAPI wow64_NtGdiExtCreatePen(') + r"""
int main( int c, char **v )
{
    UINT a[11] = { 0, 1, BS_DIBPATTERNPT, 0, 0x5000, 0x5000 }, b[11] = { 0, 1, BS_HATCHED, 0, 3, 3 };
    wow64_NtGdiExtCreatePen( a ); printf( "%lx ", seen ); wow64_NtGdiExtCreatePen( b ); printf( "%lx\n", seen ); return 0;
}
"""
N = 'MADEIRA_WOW64WIN_POINTERS'
run(code, ((N, None, '', '100005000 3', 'unset: a bitmap address is converted, a hatch number is not'),
           (N, '1', '', '100005000 3', '1: the same'),
           (N, '0', '', '5000 3', '0: passed on as it is, as before')))
ok = 'wow64win_pointers_on() ? guest_ptr_or_intres32( cs32->szClass ) : guest_ptr32(' in u and 'wow64win_pointers_on() ? host_ptr_or_intres32( mcs64->szClass ) : host_ptr32(' in u
bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + 'WM_MDICREATE keeps an atom in both directions, and 0 is the old code')
sys.exit(bool(bad))
