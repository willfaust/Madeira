#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DIRCACHE_EXACT: of two names that differ only in case, the folder cache takes the one asked for."""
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

s = read('wine/dlls/ntdll/unix/file.c')
code = r"""
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned short WCHAR; typedef int BOOL;
struct dircache_name { unsigned hash, woff, uoff; unsigned short wlen; };
struct dircache_dir { BOOL unlisted; unsigned count; struct dircache_name *names; WCHAR *wbuf; char *ubuf; };
static int up( int c ) { return c < 128 ? toupper( c ) : c; }
static int wcsnicmp( const WCHAR *a, const WCHAR *b, int n ) { for (; n--; a++, b++) if (up( *a ) != up( *b )) return 1; return 0; }
static unsigned dircache_hash_name( const WCHAR *n, int l ) { unsigned h = 0; while (l--) h = h * 31 + up( *n++ ); return h; }
""" + func(s, 'static int dircache_match( const struct dircache_dir *dir') + r"""
int main(void)
{
    static const char *disk[] = { "Data", "save", "data", "DATA" }, *ask[] = { "data", "Data", "DATA", "dAtA", "SAVE", "none" };
    struct dircache_name n[4]; WCHAR w[16], q[8]; char u[24], out[256]; struct dircache_dir d = { 0, 4, n, w, u }; int i, j;
    for (i = 0; i < 4; i++)
    {
        for (j = 0; j < 4; j++) w[i * 4 + j] = disk[i][j];
        strcpy( u + i * 5, disk[i] );
        n[i].woff = i * 4; n[i].uoff = i * 5; n[i].wlen = 4; n[i].hash = dircache_hash_name( w + i * 4, 4 );
    }
    for (i = 0; i < 6; i++) { for (j = 0; j < 4; j++) q[j] = ask[i][j]; printf( "%s ", dircache_match( &d, q, 4, out ) ? out : "-" ); }
    puts( "" ); return 0;
}
"""
run(code, ((None, '', 'data Data DATA Data save -', 'unset: the exact name, else the first that fits, else none'),
           ('0', '', 'Data Data Data Data save -', '0: always the first that fits, as before')), 'MADEIRA_DIRCACHE_EXACT')
sys.exit(bool(bad))
