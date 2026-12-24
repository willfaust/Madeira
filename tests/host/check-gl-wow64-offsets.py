#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_GL_OFFSETS: arrays of offsets and sizes of a 32-bit OpenGL program are numbers, not addresses.

Runs copy_wow64_sizes of wine/dlls/opengl32/unix_private.h, cut out of the source, and checks that the generated
thunks and their generator use it for every such array.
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
import re
s, th, mk = read('wine/dlls/opengl32/unix_private.h'), read('wine/dlls/opengl32/unix_thunks.c'), read('wine/dlls/opengl32/make_opengl')
code = PRE + r"""
static ULONG args[3] = { 0, 256, 0x10000 };
static void *ios_wow_host_ptr( UINT_PTR a ) { return a == 0x5000 ? args : a ? (void *)(0x700000000 + a) : NULL; }
""" + func(s, 'static inline void *copy_wow64_ptr32s(') + func(s, 'static inline void *copy_wow64_sizes(') + r"""
int main( int c, char **v ) { UINT_PTR *o = copy_wow64_sizes( 0x5000, 3 ); printf( "%lx %lx %lx %d\n", o[0], o[1], o[2], !copy_wow64_sizes( 0, 3 ) ); return 0; }
"""
N = 'MADEIRA_GL_OFFSETS'
run(code, ((N, None, '', '0 100 10000 1', 'unset: the numbers as they are'), (N, '0', '', '0 700000100 700010000 1', '0: turned into addresses, as before')))
ok = all('copy_wow64_sizes' in th for _ in [0]) and len(re.findall(r'copy_wow64_sizes\( params->', th)) == 4 and not re.search(r'(offsets|sizes) = copy_wow64_ptr32s', th) and 'copy_wow64_sizes' in mk
bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + 'all four arrays of the thunks use it, and the generator writes it')
sys.exit(bool(bad))
