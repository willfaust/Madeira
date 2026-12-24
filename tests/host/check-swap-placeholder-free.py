#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_SWAP_FREE_ALL: memory in the swap file is given back when a program keeps the address space."""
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
code = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int BOOL, NTSTATUS; typedef uintptr_t UINT_PTR, ULONG_PTR; typedef size_t SIZE_T;
#define STATUS_SUCCESS 0
#define STATUS_INVALID_PARAMETER_3 1
#define STATUS_CONFLICTING_ADDRESSES 2
#define VPROT_PLACEHOLDER 1
#define VPROT_FREE_PLACEHOLDER 2
#define VPROT_ARM64EC 4
#define PROT_NONE 0
#define ERR(...) ((void)0)
static const size_t host_page_mask = 0x3fff;
#define ROUND_SIZE(addr, size, mask) (((SIZE_T)(size) + ((UINT_PTR)(addr) & (mask)) + (mask)) & ~(UINT_PTR)(mask))
#define ROUND_ADDR(addr, mask) ((void *)((UINT_PTR)(addr) & ~(UINT_PTR)(mask)))
struct file_view { void *base; size_t size; unsigned protect; };
static struct file_view made; static size_t backed; static int late;
static void ios_swap_release_range( void *b, size_t n, int c ) { backed -= n; }
static void ios_jit_anon_alias_release( void *b, size_t n ) {}
static void *anon_mmap_fixed( void *b, size_t n, int p, int f ) { late |= backed != 0; return b; }
static void unmap_area( void *b, size_t n ) { late |= backed != 0; }
static void set_page_vprot( const void *b, size_t n, int v ) {}
static void clear_arm64ec_range( void *b, size_t n ) {}
static void delete_view( struct file_view *v ) { backed = 0; }
static NTSTATUS remove_pages_from_view( struct file_view *v, char *b, size_t n ) { return 0; }
static NTSTATUS create_view( struct file_view **v, void *b, size_t n, unsigned p ) { made.base = b; made.size = n; made.protect = p; *v = &made; return 0; }
""" + (func(s, 'static void ios_swap_release_freed( void *base, size_t size )') if 'ios_swap_release_freed( void' in s else '') + \
 func(s, 'static NTSTATUS free_pages_preserve_placeholder( struct file_view *view, char *base, size_t size )\n{') + \
 func(s, 'static NTSTATUS free_pages( struct file_view *view, char *base, size_t size )\n{') + r"""
int main(void)
{
    char *m = (char *)0x10000000; int i, r; size_t left[4];
    for (i = 0; i < 4; i++)
    {
        struct file_view v = { m, 0x100000, VPROT_PLACEHOLDER };
        backed = i == 0 || i == 3 ? 0x100000 : 0x40000;      /* what the freed range holds in the file */
        r = i == 0 ? free_pages_preserve_placeholder( &v, m, 0x100000 ) : i == 1 ? free_pages_preserve_placeholder( &v, m + 0x40000, 0x40000 )
          : free_pages( &v, m, i == 2 ? 0x40000 : 0x100000 );
        left[i] = r ? 999 : backed;
    }
    printf( "%zx %zx %zx %zx %s\n", left[0], left[1], left[2], left[3], late ? "too late" : "before the new mapping" ); return 0;
}
"""
run(code, ((None, '', '0 0 0 0 before the new mapping', 'unset: every free gives its part of the swap file back, before the range is mapped again'),
           ('0', '', '100000 40000 40000 0 too late', '0: only a free of the whole block does, as before')), 'MADEIRA_SWAP_FREE_ALL')
sys.exit(bool(bad))
