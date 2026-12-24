#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""mem-reset-reuse: compiles ios_mem_reset_reuse() out of virtual_ios.c with stand-ins and checks
which ranges it hands to madvise(MADV_FREE_REUSABLE), with the switch off and on."""
import os, re, shutil, subprocess, sys, tempfile

root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(root, "build/ntdll-unix/virtual_ios.c"), encoding="utf-8", errors="replace").read()
m = re.search(r"#ifndef MADV_FREE_REUSABLE\n.*?\nstatic int ios_mem_reset_reuse\(.*?\n}\n", src, re.S)
if not m:
    sys.exit("FAIL: ios_mem_reset_reuse not found")
if "!ios_jit_anon_alias_lookup( (uintptr_t)base ) && !ios_mem_reset_reuse( view, base, size )" not in src:
    sys.exit("FAIL: the MEM_RESET branch does not call it behind the pool alias check")

HEAD = r"""
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define VPROT_READ 1
#define VPROT_WRITE 2
#define VPROT_EXEC 4
#define VPROT_GUARD 0x10
#define VPROT_COMMITTED 0x20
#define VPROT_WRITEWATCH 0x40
#define VPROT_SYSTEM 0x200
#define SEC_COMMIT 0x8000000
#define PAGE 0x1000
typedef unsigned char BYTE;
typedef size_t SIZE_T;
struct file_view { unsigned int protect; };
static BYTE prot[1024];
static uintptr_t swap_lo, swap_hi, got_base, got_len;
static int calls, fail;
static struct { uintptr_t user_va, user_va_end; } ios_jit_anon_aliases[4];
static volatile int ios_jit_anon_alias_count;
static int is_view_valloc( const struct file_view *v ) { return !(v->protect & SEC_COMMIT); }
static SIZE_T get_vprot_range_size( char *b, SIZE_T n, BYTE mask, BYTE *v )
{
    size_t i, first = (uintptr_t)b / PAGE;
    *v = prot[first];
    for (i = 0; i < n / PAGE; i++) if ((prot[first + i] ^ *v) & mask) break;
    return i * PAGE;
}
static int ios_swap_overlaps( const void *b, size_t n ) { return (uintptr_t)b < swap_hi && (uintptr_t)b + n > swap_lo; }
static int madvise( void *b, size_t n, int a ) { calls++; got_base = (uintptr_t)b; got_len = n; return a != 7 || fail ? -1 : 0; }
"""
TAIL = r"""
static struct file_view v;
static int run( uintptr_t b, size_t n ) { calls = 0; return ios_mem_reset_reuse( &v, (void *)b, n ); }
#define CHECK(c) do { if (!(c)) { printf( "FAIL line: %s\n", #c ); return 1; } } while (0)
int main( int argc, char **argv )
{
    int on = argc > 1;
    memset( prot, VPROT_COMMITTED | VPROT_READ | VPROT_WRITE, sizeof(prot) );
    if (!on) { CHECK( !run( 0x40000, 0x20000 ) && !calls ); return 0; }
    CHECK( run( 0x40000, 0x20000 ) && calls == 1 && got_base == 0x40000 && got_len == 0x20000 );
    CHECK( run( 0x41000, 0x20000 ) && got_base == 0x44000 && got_len == 0x1c000 );      /* 16 KB inward */
    CHECK( !run( 0x41000, 0x3000 ) && !calls );                                          /* less than a device page */
    prot[0x48] |= VPROT_EXEC;      CHECK( !run( 0x40000, 0x20000 ) && !calls ); prot[0x48] &= ~VPROT_EXEC;
    prot[0x5f] = VPROT_READ;       CHECK( !run( 0x40000, 0x20000 ) && !calls ); prot[0x5f] = 0x23;
    prot[0x5f] = 0x33;             CHECK( !run( 0x40000, 0x20000 ) && !calls ); prot[0x5f] = 0x23; /* guard */
    v.protect = SEC_COMMIT;        CHECK( !run( 0x40000, 0x20000 ) && !calls );
    v.protect = VPROT_SYSTEM;      CHECK( !run( 0x40000, 0x20000 ) && !calls ); v.protect = 0;
    swap_lo = 0x5c000; swap_hi = 0x90000; CHECK( !run( 0x40000, 0x20000 ) && !calls ); swap_lo = swap_hi = 0;
    ios_jit_anon_aliases[0].user_va = 0x50000; ios_jit_anon_aliases[0].user_va_end = 0x54000; ios_jit_anon_alias_count = 1;
    CHECK( !run( 0x40000, 0x20000 ) && !calls );                                         /* alias in the middle */
    CHECK( run( 0x60000, 0x20000 ) ); ios_jit_anon_alias_count = 0;
    fail = 1; CHECK( !run( 0x40000, 0x20000 ) && calls == 1 );                           /* refused: caller falls back */
    return 0;
}
"""
cc = shutil.which("clang") or shutil.which("cc")
if not cc:
    print("SKIP: no C compiler"); sys.exit(0)
with tempfile.TemporaryDirectory() as d:
    c, exe = os.path.join(d, "t.c"), os.path.join(d, "t")
    open(c, "w").write(HEAD + m.group(0) + TAIL)
    subprocess.run([cc, "-Wall", "-Werror", "-Wno-unused-function", "-o", exe, c], check=True)
    env = {k: v for k, v in os.environ.items() if k != "MADEIRA_MEM_RESET_REUSE"}
    for value, args in ((None, []), ("0", []), ("1", ["on"])):
        e = dict(env) if value is None else dict(env, MADEIRA_MEM_RESET_REUSE=value)
        if subprocess.run([exe] + args, env=e).returncode:
            sys.exit("FAIL with MADEIRA_MEM_RESET_REUSE=%s" % value)
print("PASS: mem-reset-reuse")
