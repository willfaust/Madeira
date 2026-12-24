#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_LAZY_PH_NOTIFY: joining placeholder pieces does not make the emulator forget live code.

BeamNG.drive on 0.2.235 (player log, 2026-12-24): Chromium coalesced 0x7db7a30000-0x7dd79f0000, a 512 MB placeholder
of which only the first 16 MB were reserved; LuaJIT's page 0x7dcf7c0000 lay behind them, and the game stopped with
an execute violation on it. Compiles the switch and the front of NtFreeVirtualMemory from
wine/dlls/ntdll/signal_arm64ec.c with a one-page stand-in for the emulator's list of executable pages.
Usage: check-lazy-ph-notify.py [path to signal_arm64ec.c]
"""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
src = Path(sys.argv[1] if len(sys.argv) > 1 else root / 'wine/dlls/ntdll/signal_arm64ec.c').read_text(errors='replace')
unix = (root / 'build/ntdll-unix/virtual_ios.c').read_text(errors='replace')
a = src.index('#define IOS_LAZY_PH_MIN')
helpers = src[a:src.index('NTSTATUS SYSCALL_API NtAllocateVirtualMemory( HANDLE', a)]


def size(text, name):
    return eval(re.search(rf'#define {name}\s+(\(\(\w+\)\d+ << \d+\))', text).group(1).replace('SIZE_T', 'int').replace('size_t', 'int')
                .replace('(int)', ''))


for name in ('IOS_LAZY_PH_MIN', 'IOS_LAZY_PH_MAX', 'IOS_LAZY_PH_STEP'):
    assert size(helpers, name) == size(unix, name), f'{name} differs from virtual_ios.c'

a = src.index('NTSTATUS SYSCALL_API NtFreeVirtualMemory(')
free = src[a:src.index('/* ml386 probe', a)] + '    leave_syscall_callback();\n    return status;\n}\n'
a = src.index('NTSTATUS SYSCALL_API NtAllocateVirtualMemoryEx(')
alloc = src[a:src.index('\n}\n', a) + 3]
plain = src[src.index('NTSTATUS SYSCALL_API NtAllocateVirtualMemory( HANDLE'):a]
assert 'ios_lazy_ph' not in plain, 'a plain allocation cannot be a placeholder'

code = r'''
#include <assert.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>
typedef int BOOL; typedef unsigned int ULONG; typedef int LONG, NTSTATUS; typedef size_t SIZE_T; typedef wchar_t WCHAR;
typedef void *PVOID, *HANDLE; typedef int MEM_EXTENDED_PARAMETER;
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
#define TRUE 1
#define FALSE 0
#define SYSCALL_API
#define MEM_COMMIT 0x1000
#define MEM_RESERVE 0x2000
#define MEM_DECOMMIT 0x4000
#define MEM_RELEASE 0x8000
#define MEM_COALESCE_PLACEHOLDERS 1
#define MEM_PRESERVE_PLACEHOLDER 2
#define MEM_RESERVE_PLACEHOLDER 0x40000
enum { CrossProcessPreVirtualAlloc, CrossProcessPostVirtualAlloc, CrossProcessPreVirtualFree, CrossProcessPostVirtualFree };
static const WCHAR *env; static int logs, code_live, before, after, cross, current = 1; static NTSTATUS result;
static const uintptr_t code_page = 0x7dcf7c0000;
static void RtlInitUnicodeString( UNICODE_STRING *s, const WCHAR *w )
{ s->Buffer = (WCHAR *)w; s->Length = s->MaximumLength = wcslen( w ) * sizeof(WCHAR); }
static NTSTATUS RtlQueryEnvironmentVariable_U( void *e, UNICODE_STRING *n, UNICODE_STRING *v )
{
    assert( !e && !wcscmp( n->Buffer, L"MADEIRA_LAZY_PH_NOTIFY" ) );
    if (!env) return 0xc0000100;
    v->Length = wcslen( env ) * sizeof(WCHAR);
    if (v->Length > v->MaximumLength) return 0xc0000023;
    memcpy( v->Buffer, env, v->Length );
    return 0;
}
static LONG InterlockedIncrement( LONG *p ) { return ++*p; }
#define ERR(...) (logs++)
static BOOL RtlIsCurrentProcess( HANDLE p ) { (void)p; return current; }
static BOOL enter_syscall_callback(void) { return 1; }
static void leave_syscall_callback(void) {}
static void send_cross_process_notification( HANDLE p, int id, const void *a, SIZE_T s, int n, ... )
{ (void)p; (void)id; (void)a; (void)s; (void)n; cross++; }
/* the emulator: a free, or a report without execute rights, drops the pages it names */
static void forget( void *a, SIZE_T s )
{ if ((uintptr_t)a < code_page + 0x10000 && (uintptr_t)a + s > code_page) code_live = 0; }
static void free_note( void *a, SIZE_T s, ULONG t, BOOL done, NTSTATUS st )
{ (void)t; if (done) after++; else before++; if (done && !st) forget( a, s ); }
static void alloc_note( void *a, SIZE_T s, ULONG t, ULONG prot, BOOL done, NTSTATUS st )
{ (void)t; (void)prot; if (done && !st) forget( a, s ); }
static void (*pNotifyMemoryFree)( void*, SIZE_T, ULONG, BOOL, NTSTATUS ) = free_note;
static void (*pNotifyMemoryAlloc)( void*, SIZE_T, ULONG, ULONG, BOOL, NTSTATUS ) = alloc_note;
static NTSTATUS syscall_NtFreeVirtualMemory( HANDLE p, PVOID *a, SIZE_T *s, ULONG t ) { (void)p;(void)a;(void)s;(void)t; return result; }
static NTSTATUS syscall_NtAllocateVirtualMemoryEx( HANDLE p, PVOID *a, SIZE_T *s, ULONG t, ULONG q, MEM_EXTENDED_PARAMETER *x, ULONG n )
{ (void)p;(void)a;(void)s;(void)t;(void)q;(void)x;(void)n; return result; }
HELPERS
ALLOC
FREE
static void run_free( uintptr_t addr, SIZE_T size, ULONG type )
{ PVOID a = (PVOID)addr; code_live = 1; before = after = cross = 0; NtFreeVirtualMemory( (HANDLE)-1, &a, &size, type ); assert( size ); }
static void run_alloc( uintptr_t addr, SIZE_T size, ULONG type )
{
    PVOID a = (PVOID)addr; SIZE_T s = size;
    code_live = 1; NtAllocateVirtualMemoryEx( (HANDLE)-1, &a, &s, type, 1, NULL, 0 );
    assert( s == size );   /* the program still sees the size it asked for */
}
int main( int argc, char **argv )
{
    WCHAR w[8] = {0}; int on;
    if (argc > 1) { swprintf( w, 8, L"%hs", argv[1] ); env = w; }
    on = argc > 1 && !strcmp( argv[1], "1" );
    /* the log's coalesce */
    run_free( 0x7db7a30000, 0x1ffc0000, MEM_RELEASE | MEM_COALESCE_PLACEHOLDERS );
    assert( code_live == on && before == !on && after == !on && logs == on );
    /* every real free is reported as before */
    run_free( 0x7dcf7c0000, 0x10000, MEM_RELEASE ); assert( !code_live && before == 1 && after == 1 );
    run_free( 0x7dcf7c0000, 0x10000, MEM_DECOMMIT ); assert( !code_live );
    run_free( 0x7dcf7c0000, 0x10000, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER ); assert( !code_live );
    /* another process's memory keeps its two messages */
    current = 0; run_free( 0x7db7a30000, 0x1ffc0000, MEM_RELEASE | MEM_COALESCE_PLACEHOLDERS ); assert( cross == 2 ); current = 1;
    /* a new placeholder placed by its first 16 MB, with the code behind it */
    run_alloc( 0x7dc89f0000, 0x20000000, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER ); assert( code_live == on );
    /* below 64 MB, from 1 GB up, and anything that is no placeholder: the whole range, as before */
    run_alloc( 0x7dcf000000, 0x3ff0000, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER ); assert( !code_live );
    run_alloc( 0x7da0000000, 0x40000000, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER ); assert( !code_live );
    run_alloc( 0x7dc89f0000, 0x20000000, MEM_RESERVE ); assert( !code_live );
    result = 0xc0000017; run_alloc( 0x7dc89f0000, 0x20000000, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER ); assert( code_live );
    return 0;
}
'''.replace('HELPERS', helpers).replace('ALLOC\n', alloc + '\n', 1).replace('FREE\n', free + '\n', 1)
with tempfile.TemporaryDirectory() as tmp:
    c = Path(tmp) / 't.c'
    c.write_text(code)
    subprocess.run(['cc', '-std=gnu11', '-Wall', '-Wno-unused-function', '-o', f'{tmp}/t', str(c)], check=True)
    for value in ([], ['0'], [''], ['10'], ['yes'], ['1']):
        subprocess.run([f'{tmp}/t', *value], check=True)
gen = (root / 'build/tools/gen-config-catalog.py').read_text()
assert re.search(r'"env\.MADEIRA_LAZY_PH_NOTIFY": \("1", "risky: [^"]*", "exe:BeamNG\.drive\.x64\.exe steam:284160"\)', gen)
print('PASS: a placeholder coalesce keeps live code known to the emulator with the switch on; every real free is reported as before')
