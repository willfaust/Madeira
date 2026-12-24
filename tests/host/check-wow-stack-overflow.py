#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_WOW_STACK_OVERFLOW: a 32-bit program that runs out of stack is told so."""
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

s = read('build/ntdll-unix/virtual_ios.c')
new = 'static BOOL ios_wow_thread_stack(' in s
code = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
typedef int BOOL, NTSTATUS; typedef unsigned char BYTE; typedef unsigned ULONG; typedef uintptr_t ULONG_PTR; typedef size_t SIZE_T;
#define TRUE 1
#define FALSE 0
#define max(a, b) ((a) > (b) ? (a) : (b))
#define ULongToPtr(x) ((void *)(ULONG_PTR)(ULONG)(x))
#define PtrToUlong(x) ((ULONG)(ULONG_PTR)(x))
#define STATUS_STACK_OVERFLOW ((NTSTATUS)0xC00000FD)
#define STATUS_GUARD_PAGE_VIOLATION ((NTSTATUS)0x80000001)
#define VPROT_COMMITTED 0x20
#define VPROT_GUARD 0x10
#define WIN 0x100000000ULL
typedef struct { struct { void *StackBase, *StackLimit; } Tib; void *DeallocationStack; ULONG GuaranteedStackBytes; int WowTebOffset; } TEB;
typedef struct { struct { ULONG StackBase, StackLimit; } Tib; ULONG DeallocationStack, GuaranteedStackBytes; } WOW_TEB;
struct thread_data { TEB *teb; };
struct ios_wow_window { ULONG_PTR base; };
struct thread_stack_info { char *start, *limit, *end; SIZE_T guaranteed; BOOL is_wow; };
static const BOOL is_win64 = 1; static const size_t page_size = 4096, host_page_size = 16384;
static char *B, *S; static BYTE prot[1024]; static struct ios_wow_window win;
static WOW_TEB *get_wow_teb( TEB *t ) { return t->WowTebOffset ? (WOW_TEB *)((char *)t + t->WowTebOffset) : NULL; }
static struct ios_wow_window *ios_wow_live_slot_for_addr( const void *a ) { return (char *)a >= B && (char *)a < B + WIN ? &win : NULL; }
static void set_page_vprot_bits( const void *p, size_t n, BYTE set, BYTE clr ) { size_t i = ((char *)p - S) / 4096; for (n /= 4096; n--; i++) prot[i] = (prot[i] & ~clr) | set; }
static void mprotect_range( void *p, size_t n, BYTE a, BYTE b ) {}
""" + (func(s, 'static int ios_wow_stack_overflow_on(void)') + func(s, 'static BOOL ios_wow_thread_stack(') if new else '') + \
 func(s, 'static BOOL is_inside_thread_stack( struct thread_data *data') + func(s, 'static NTSTATUS grow_thread_stack( struct thread_data *data') + \
 func(s, 'static BOOL is_inside_thread_stack_teb( void *ptr') + func(s, 'static NTSTATUS grow_thread_stack_teb( char *page') + r"""
int main( int c, char **v )
{
    char *r = mmap( 0, 3 * WIN, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0 ), *page;
    int k, wide;
    B = (char *)(((uintptr_t)r + WIN - 1) & ~(WIN - 1)); win.base = (ULONG_PTR)B;
    for (wide = 0; wide < 2; wide++) for (k = 0; k < 2; k++)   /* 32-bit then 64-bit stack; signal path then Mach path */
    {
        TEB *t = (TEB *)(B + 0x7ffd0000); WOW_TEB *w = (WOW_TEB *)((char *)t + 0x2000); struct thread_data d = { t }; struct thread_stack_info i; NTSTATUS st; BOOL in;
        S = wide ? B + WIN + 0x100000 : B + 0x1000000; page = S + host_page_size;
        memset( prot, 0, sizeof prot ); t->WowTebOffset = 0x2000;
        t->DeallocationStack = B + WIN + 0x100000; t->Tib.StackBase = B + WIN + 0x900000; t->Tib.StackLimit = B + WIN + 0x108000;
        w->DeallocationStack = 0x1000000; w->Tib.StackBase = 0x1800000; w->Tib.StackLimit = 0x1008000;
        in = k ? is_inside_thread_stack_teb( page, &i, t ) : is_inside_thread_stack( &d, page, &i );
        st = !in ? STATUS_GUARD_PAGE_VIOLATION : k ? grow_thread_stack_teb( page, &i, t ) : grow_thread_stack( &d, page, &i );
        printf( "%x %x %lx|", st, w->Tib.StackLimit, (long)((char *)t->Tib.StackLimit - B - WIN) );
    }
    puts( "" ); return 0;
}
"""
wide = 'c00000fd 1008000 104000|c00000fd 1008000 104000|'
run(code, ((None, '', 'c00000fd 1004000 108000|c00000fd 1004000 108000|' + wide, 'unset: 32-bit stack overflow with the right limit on both paths, 64-bit stacks as before'),
           ('0', '', '80000001 1008000 108000|80000001 1008000 108000|' + wide, '0: a guard page error for the 32-bit stack, as before')), 'MADEIRA_WOW_STACK_OVERFLOW')
sys.exit(bool(bad))
