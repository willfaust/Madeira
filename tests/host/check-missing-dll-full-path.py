#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_FULL_PATH_MISSING: a DLL that is not at its full path is reported missing, as on Windows."""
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

s = read('wine/dlls/ntdll/loader.c')
code = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <wctype.h>
typedef int BOOL, LONG; typedef wchar_t WCHAR;
#define TRUE 1
#define FALSE 0
#define ERR(...) ((void)0)
#define debugstr_w(x) ""
#define InterlockedIncrement(p) (++*(p))
enum { RtlPathTypeRelative, RtlPathTypeDriveAbsolute, RtlPathTypeRooted };
static int RtlDetermineDosPathNameType_U( const WCHAR *p ) { return p[1] == ':' && (p[2] == '\\' || p[2] == '/') ? RtlPathTypeDriveAbsolute : p[0] == '\\' ? RtlPathTypeRooted : RtlPathTypeRelative; }
static BOOL contains_path( const WCHAR *p ) { return wcschr( p, '\\' ) || wcschr( p, '/' ); }
static int wcsnicmp( const WCHAR *a, const WCHAR *b, size_t n ) { for (; n--; a++, b++) { if (towlower( *a ) != towlower( *b )) return 1; if (!*a) break; } return 0; }
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
static void RtlInitUnicodeString( UNICODE_STRING *s, const WCHAR *w ) { s->Buffer = (WCHAR *)w; }
static int RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    char b[64]; const char *x; wcstombs( b, n->Buffer, 64 ); if (!(x = getenv( b ))) return 1;
    v->Buffer[0] = x[0]; v->Length = strlen( x ) * sizeof(WCHAR); return 0;
}
""" + (func(s, 'static BOOL madeira_full_path_missing( const WCHAR *libname )') if 'madeira_full_path_missing(' in s else '') + \
 func(s, 'static BOOL madeira_skip_folder_fallback( const WCHAR *libname )') + r"""
int main(void)
{
    const WCHAR *t[] = { L"12on7\\d3d12.dll", L"C:\\Game\\12on7\\d3d12.dll", L"d:/Game/x.dll", L"C:\\Windows\\System32\\d3d12.dll", L"c:/windows/x.dll", L"C:\\windows2\\x.dll", L"\\System32\\wintrust.dll", L"d3d12.dll" };
    int i; for (i = 0; i < 8; i++) putchar( '0' + madeira_skip_folder_fallback( t[i] ) ); puts( "" ); return 0;
}
"""
run(code, (('1', '', '11100100', '1: full paths outside the Windows folder are missing when the file is; Windows paths and bare names are as before'),
           (None, '', '10000000', 'unset: only names with a relative folder, as before')), 'MADEIRA_FULL_PATH_MISSING')
sys.exit(bool(bad))
