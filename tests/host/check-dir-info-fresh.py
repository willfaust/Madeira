#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DIR_INFO_VERIFY: a remembered file is checked before a folder listing shows its size and time.

Runs ios_dir_info_current of wine/dlls/ntdll/unix/file.c, cut out of the source, on real files.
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
s = read('wine/dlls/ntdll/unix/file.c')
code = PRE + r"""
#define st_mtimespec st_mtim
#define st_ctimespec st_ctim
struct ios_dir_info { int ret; struct stat st; };
""" + func(s, 'static BOOL ios_dir_info_current(') + r"""
int main( int c, char **v )
{
    struct ios_dir_info e = {0}, d = {0}, gone = { -1 }; FILE *f;
    f = fopen( "a", "w" ); fputs( "one", f ); fclose( f ); stat( "a", &e.st ); stat( ".", &d.st );
    printf( "%d ", ios_dir_info_current( &e, "a" ) );
    f = fopen( "a", "a" ); fputs( "two", f ); fclose( f ); printf( "%d ", ios_dir_info_current( &e, "a" ) );
    printf( "%d ", ios_dir_info_current( &d, "." ) ); printf( "%d ", ios_dir_info_current( &gone, "b" ) );
    unlink( "a" ); printf( "%d %d\n", ios_dir_info_current( &e, "a" ), ios_dir_info_current( &e, "/x/drive_c/windows/a" ) );
    return 0;
}
"""
N = 'MADEIRA_DIR_INFO_VERIFY'
run(code, ((N, None, '', '1 0 1 1 0 1', 'unset: a changed or deleted file is read again; folders, missing names and C:\\windows are not checked'),
           (N, '1', '', '1 0 1 1 0 1', '1: the same'), (N, '0', '', '1 1 1 1 1 1', '0: always trusted, as before')))
sys.exit(bool(bad))
