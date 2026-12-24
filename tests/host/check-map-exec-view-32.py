#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""map-exec-view-32 (wow64/virtual.c): FEX is told about views a 32-bit program maps for execution.

Runs the production notify_map_view_of_section with stand-ins that record what FEX is told.
"""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
failures = []


def check(cond, what):
    print(('ok   ' if cond else 'FAIL ') + what)
    if not cond:
        failures.append(what)


def fn(src, name):
    """The definition of `name` at the left margin, without its forward declarations."""
    for m in re.finditer(r'^[A-Za-z_][^\n;{}]*\b' + name + r'\s*\(', src, re.M):
        end = src.find('\n{', m.start())
        if end >= 0 and ';' not in re.sub(r'/\*.*?\*/', '', src[m.start():end], flags=re.S):
            return src[m.start():src.index('\n}', end) + 2] + '\n'
    raise SystemExit('FAIL ' + name + ' not found')


def block(src, start):
    """The brace-balanced statement that begins with the line holding `start`."""
    i = src.rindex('\n', 0, src.index(start)) + 1
    depth, j = 0, src.index('{', i)
    while True:
        depth += {'{': 1, '}': -1}.get(src[j], 0)
        j += 1
        if not depth:
            return src[i:j] + '\n'


def run(name, code, cc=('cc',), under=(), env=None, libs=()):
    with tempfile.TemporaryDirectory() as d:
        c, exe = Path(d, name + '.c'), str(Path(d, name))
        c.write_text(code)
        r = subprocess.run([*cc, '-w', '-O1', '-o', exe, str(c), '-lpthread', *libs], capture_output=True, text=True)
        if r.returncode:
            return 'BUILD ' + r.stderr[-1500:]
        try:
            r = subprocess.run([*under, exe], capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})})
        except subprocess.TimeoutExpired:
            return 'TIMEOUT'
        return r.stdout + ('' if r.returncode in (0, 1) else f'\nexit {r.returncode}')


src = (root / 'wine/dlls/wow64/virtual.c').read_text()
code = r'''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
typedef int BOOL, NTSTATUS; typedef unsigned ULONG; typedef void *HANDLE; typedef size_t SIZE_T;
typedef struct { const void *b; } UNICODE_STRING;
#define RTL_CONSTANT_STRING(s) { s }
typedef struct { unsigned short Machine; } SECTION_IMAGE_INFORMATION;
struct teb { struct { void *ArbitraryUserPointer; } Tib; } teb;
#define NtCurrentTeb() (&teb)
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define NT_SUCCESS(s) ((s) >= 0)
#define SectionImageInformation 1
#define GetCurrentProcess() ((HANDLE)-1)
#define PAGE_READONLY 2
#define PAGE_READWRITE 4
#define PAGE_EXECUTE 0x10
#define PAGE_EXECUTE_READ 0x20
#define PAGE_EXECUTE_READWRITE 0x40
#define PAGE_EXECUTE_WRITECOPY 0x80
static unsigned short current_machine = 0x14c;
static char told[200];
static BOOL madeira_env_not_0( UNICODE_STRING *n, int *c ) { return !getenv( "OFF" ); }
static NTSTATUS NtQuerySection( HANDLE h, int c, SECTION_IMAGE_INFORMATION *i, SIZE_T n, void *r ) { i->Machine = 0x14c; return 0; }
static void init_image_mapping( void *a ) { strcat( told, "I" ); }
static void NtUnmapViewOfSection( HANDLE h, void *a ) {}
static NTSTATUS map( void *u, void *a, void *v, SIZE_T s, ULONG t, ULONG p ) { strcat( told, "M" ); return 0; }
static NTSTATUS (*pBTCpuNotifyMapViewOfSection)( void *, void *, void *, SIZE_T, ULONG, ULONG ) = map;
static void prot( void *a, SIZE_T s, ULONG p, BOOL after, NTSTATUS st ) { sprintf( told + strlen( told ), "P%d", after ); }
static void (*pBTCpuNotifyMemoryProtect)( void *, SIZE_T, ULONG, BOOL, NTSTATUS ) = prot;
''' + (fn(src, 'map_exec_view') if 'static BOOL map_exec_view(void)' in src else '') + fn(src, 'notify_map_view_of_section') + r'''
static void one( ULONG protect ) { NTSTATUS s = 0; told[0] = 0; notify_map_view_of_section( 0, (void *)0x10000, 0x1000, 0, protect, &s ); printf( "%x:%s ", protect, told ); }
int main(void)
{
    one( PAGE_EXECUTE_READWRITE ); one( PAGE_EXECUTE_READ ); one( PAGE_READWRITE ); one( PAGE_READONLY );
    teb.Tib.ArbitraryUserPointer = &teb; one( PAGE_EXECUTE_READ );
    return 0;
}
'''
out = run('view', code)
check('40:P0P1 20:P0P1 ' in out, 'a view with execute access is announced, before and after: ' + out[-200:])
check('4: 2: ' in out, 'a data view is not')
check(out.endswith('20:IM '), "the loader's own image maps go the way they went")
check('40: 20: 4: 2: 20:IM' in run('view', code, env={'OFF': '1'}), 'env.MADEIRA_MAP_EXEC_VIEW = 0 brings the old way back')

print('PASS' if not failures else f'{len(failures)} FAILED')
sys.exit(bool(failures))
