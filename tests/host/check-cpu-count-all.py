#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_CPU_COUNT_ALL: a processor count set for the game is the count every list uses.

Runs ios_described_cpu_count of wine/dlls/ntdll/unix/system.c, cut out of the source.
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
s, t = read('wine/dlls/ntdll/unix/system.c'), read('build/ntdll-unix/thread_ios.c')
code = PRE + r"""
static ULONG cpu_count = 6, told;
static ULONG madeira_reported_cpu_count(void) { return told ? told : cpu_count; }
""" + func(s, 'unsigned int ios_described_cpu_count(void)') + r"""
int main( int c, char **v ) { int i; for (i = 0; i < 3; i++) { told = i == 1 ? 4 : i == 2 ? 16 : 0; printf( i < 2 ? "%u " : "%u\n", ios_described_cpu_count() ); } return 0; }
"""
N = 'MADEIRA_CPU_COUNT_ALL'
run(code, ((N, None, '', '6 4 6', 'unset: the set count, never more than the device has'), (N, '0', '', '6 6 6', '0: all of them, as before')))
ok = 'return cpu_id % ios_described_cpu_count();' in t and 'lcpu_no = ios_described_cpu_count();' in s
bad += not ok; print(('PASS: ' if ok else 'FAIL: ') + 'the processor list and the current processor number use it')
sys.exit(bool(bad))
