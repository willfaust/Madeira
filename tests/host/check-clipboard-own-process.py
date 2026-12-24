#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_CLIPBOARD_OWN: a program finds and empties only its own clipboard data.

Runs the list helpers of wine/dlls/win32u/clipboard.c, cut out of the source, for two programs.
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
s = read('wine/dlls/win32u/clipboard.c')
code = PRE + r"""
#include "wine/list.h"
static DWORD pid;
#define GetCurrentProcessId() pid
""" + between(s, 'struct cached_format\n{', '\n};') + '\n};\nstatic struct list cached_formats = LIST_INIT( cached_formats );\n' + func(s, 'static BOOL own_format(') \
  + func(s, 'static struct cached_format *get_cached_format(') + func(s, 'static void move_own_formats(') + r"""
int main( int c, char **v )
{
    struct cached_format a = {{0}}, b = {{0}}; struct list freed = LIST_INIT( freed ); int found;
    a.format = b.format = 13; a.pid = 8; b.pid = 12; list_add_tail( &cached_formats, &a.entry ); list_add_tail( &cached_formats, &b.entry );
    pid = 12; found = get_cached_format( 13 ) == &b; move_own_formats( &freed, &cached_formats );
    printf( "%d %d\n", found, list_count( &freed ) ); return 0;
}
"""
N = 'MADEIRA_CLIPBOARD_OWN'
run(code, ((N, None, '', '1 1', 'unset: its own handle, and only its own entry goes'), (N, '1', '', '1 1', '1: the same'),
           (N, '0', '', '0 2', "0: another program's handle, and every entry goes, as before")))
sys.exit(bool(bad))
