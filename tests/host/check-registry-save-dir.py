#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_REG_SAVE_DIR: the registry is saved in the Wine folder whatever the current folder is.

Runs save_branch of wine/server/registry.c, cut out of the source, after another program start changed the folder.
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
s = read('wine/server/registry.c')
code = PRE + r"""
#define KEY_DIRTY 1
struct key { int flags; }; static int debug_level, config_dir_fd;
#define dump_operation( a, b, c ) ((void)0)
static void save_all_subkeys( struct key *k, FILE *f ) { fputs( "new", f ); }
static void make_clean( struct key *k ) { k->flags = 0; }
static void file_set_error(void) {}
""" + func(s, 'static int save_branch( struct key *key, const char *filename )') + r"""
static int is( const char *n, const char *want ) { char b[8] = ""; FILE *f = fopen( n, "r" ); if (!f) return want == NULL; fgets( b, 8, f ); fclose( f ); return want && !strcmp( b, want ); }
int main( int c, char **v )
{
    struct key k = { KEY_DIRTY }; FILE *f; int ret;
    mkdir( "pfx", 0755 ); mkdir( "game", 0755 ); config_dir_fd = open( "pfx", O_RDONLY );
    f = fopen( "pfx/user.reg", "w" ); fputs( "old", f ); fclose( f ); chdir( "game" );
    ret = save_branch( &k, "user.reg" ); chdir( ".." );
    printf( "%d %d %d\n", ret, is( "pfx/user.reg", "new" ), is( "game/user.reg", NULL ) );
    return 0;
}
"""
N = 'MADEIRA_REG_SAVE_DIR'
run(code, ((N, None, '', '1 1 1', 'unset: written to the Wine folder, nothing in the game folder'), (N, '1', '', '1 1 1', '1: the same'),
           (N, '0', '', '1 0 0', '0: written to the game folder, as before')))
sys.exit(bool(bad))
