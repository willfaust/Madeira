#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_RAWINPUT_OWN: each Windows program has its own raw input registrations.

Runs the state lookup of wine/dlls/win32u/rawinput.c, cut out of the source. Two programs register; a later program
that gets the PEB address of an ended one starts empty.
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
s = read('wine/dlls/win32u/rawinput.c')
code = PRE + r"""
#include "wine/list.h"
typedef struct { int usage; } RAWINPUTDEVICE;
struct device { struct list entry; void *data; };
struct peb { int x; }; static struct { struct peb *Peb; } teb; static struct peb p1, p2; static DWORD cur;
#define NtCurrentTeb() (&teb)
#define GetCurrentProcessId() cur
""" + between(s, 'struct rawinput_state\n{', '\n};') + '\n};\nstatic struct rawinput_state *rawinput_states;\n' + func(s, 'static int rawinput_own_on(void)') + func(s, 'static struct rawinput_state *rawinput_state(void)') \
  + between(s, '#define registered_devices ', '\nstatic struct device *add_device(') + r"""
int main( int c, char **v )
{
    int other, reused;
    teb.Peb = &p1; cur = 8; registered_devices = calloc( 3, sizeof(RAWINPUTDEVICE) ); registered_device_count = 3;
    teb.Peb = &p2; cur = 12; other = registered_device_count; registered_devices = NULL; registered_device_count = 0;
    teb.Peb = &p1; cur = 8; printf( "%d %d ", other, registered_device_count );
    { struct device *d = calloc( 1, sizeof(*d) ); list_add_tail( &rawinput_state()->devices, &d->entry ); registered_device_count = 5; }
    cur = 20; reused = registered_device_count; printf( "%d %d\n", reused, list_count( &rawinput_state()->devices ) );
    return 0;
}
"""
N = 'MADEIRA_RAWINPUT_OWN'
run(code, ((N, None, '', '0 3 0 0', 'unset: a second program sees none, the first keeps its own, a reused PEB starts empty'),
           (N, '1', '', '0 3 0 0', '1: the same'),
           (N, '0', '', '3 0 5 1', '0: one set for all, as before')))
sys.exit(bool(bad))
