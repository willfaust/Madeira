#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DECOMMIT_GUARD: three legal MEM_DECOMMITs that ended the thread or the app.

Cuts decommit_pages and its helpers out of build/ntdll-unix/virtual_ios.c, compiles them over real
memory with a 16 KB host page and a stand-in page table, and runs, each in its own process:
  * whole: VirtualFree( p, 0, MEM_DECOMMIT ) on 4 KB, 20 KB and 64 KB blocks;
  * noaccess: a decommit of one guest page the program had made PAGE_NOACCESS;
  * split: ios_decommit_alias_split over guest pages that were never committed (PROT_NONE).
With the switch on every case returns and the memory reads as zero; with it off (= 0) the 4 KB and
20 KB blocks, the PAGE_NOACCESS page and the split still die, which shows the cases are real.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text().replace('\r\n', '\n')
CC = os.environ.get('CC') or shutil.which('cc') or 'cc'
bad = 0


def check(ok, what):
    global bad
    print(('PASS: ' if ok else 'FAIL: ') + what)
    bad += not ok


def function(head):
    a = src.index(head)
    return src[a:src.index('\n}\n', a) + 3]


prelude = r'''
#define _GNU_SOURCE
#include <assert.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/time.h>
typedef unsigned char BYTE; typedef uintptr_t UINT_PTR; typedef size_t SIZE_T; typedef int NTSTATUS;
#define STATUS_SUCCESS 0
#define VPROT_COMMITTED 0x20
#define VPROT_RW 3
#define ROUND_ADDR(addr,mask) ((void *)((UINT_PTR)(addr) & ~(UINT_PTR)(mask)))
#define ROUND_SIZE(addr,size,mask) (((SIZE_T)(size) + ((UINT_PTR)(addr) & (mask)) + (mask)) & ~(UINT_PTR)(mask))
static const UINT_PTR page_mask = 0xfff, host_page_mask = 0x3fff;
static const size_t page_size = 0x1000, host_page_size = 0x4000;
struct file_view { void *base; size_t size; unsigned protect; };
struct ios_dc_census { unsigned long long dirty, swapped, mincore_res, resident, span, footprint; };
struct ios_jit_anon_alias { uintptr_t user_va, user_va_end, jit_rw_alias, jit_rx_alias; };
static struct ios_jit_anon_alias ios_jit_anon_aliases[4];
static int ios_jit_anon_alias_count;
static char *region; static BYTE vprot[64];
static BYTE get_page_vprot( const void *a ) { return vprot[((const char *)a - region) >> 12]; }
static BYTE get_host_page_vprot( const void *a )
{ size_t i = (((const char *)a - region) >> 14) << 2; return vprot[i] | vprot[i+1] | vprot[i+2] | vprot[i+3]; }
static int get_unix_prot( BYTE v ) { return (v & VPROT_COMMITTED) && (v & VPROT_RW) ? PROT_READ | PROT_WRITE : PROT_NONE; }
static void set_page_vprot_bits( const void *b, size_t s, BYTE set, BYTE clear )
{ size_t i; for (i = 0; i < (s + 0xfff) >> 12; i++) { BYTE *v = &vprot[(((const char *)b - region) >> 12) + i]; *v = (*v & ~clear) | set; } }
static void apply( char *b, size_t s ) { size_t i; for (i = 0; i < s; i += 0x4000) mprotect( b + i, 0x4000, get_unix_prot( get_host_page_vprot( b + i ))); }
static void mprotect_range( void *b, size_t s, BYTE set, BYTE clear ) { apply( b, s ); }
static int ios_range_writable( const void *a, size_t s ) { return get_unix_prot( get_host_page_vprot( a )) == (PROT_READ | PROT_WRITE); }
static int ios_decommit_zero_prot_on( void ) { return 1; }
static void ios_swap_late_touch( void *b, size_t s ) {}
static void ios_dc_census_take( const void *a, size_t l, struct ios_dc_census *o ) { memset( o, 0, sizeof(*o) ); }
static int ios_alias_release_enabled( void ) { return 1; }
static int ios_jit_anon_alias_overlaps( const void *b, size_t s, void *x, void *y ) { return 0; }
uintptr_t ios_jit_anon_alias_lookup( uintptr_t a ) { return 0; }
static int ios_pool_live_overlap( uintptr_t a, size_t s, size_t *o, void **p ) { return 0; }
static int ios_pool_foreign_overlap( uintptr_t a, size_t s ) { return 0; }
static int ios_swap_punch_resv( char *a, size_t s ) { return 0; }
static void ios_swap_release_range( void *b, size_t s, int c ) {}
static int ios_is_arena_addr( const void *a ) { return 0; }
static long ios_first_nonzero( const void *a, size_t n ) { size_t i; for (i = 0; i < n; i++) if (((const volatile char *)a)[i]) return i; return -1; }
static void kernel_writewatch_register_range( struct file_view *v, void *b, size_t s ) {}
static void *anon_mmap_fixed( void *start, size_t size, int prot, int flags )
{
    assert( !((UINT_PTR)start & host_page_mask) );
    assert( !(size & host_page_mask) );
    return mmap( start, size, prot, MAP_PRIVATE | MAP_ANON | MAP_FIXED | flags, -1, 0 );
}
'''
body = ''.join(function(h) for h in (
    'static int ios_decommit_guard_on(void)',
    'static size_t ios_decommit_zero_committed( char *start, char *end )',
    'static void ios_decommit_zero_part( char *start, char *end )',
    'static const char *ios_decommit_alias_split( char *base, size_t size,',
    'static NTSTATUS decommit_pages( struct file_view *view, char *base, size_t size )'))
main = r'''
int main( int argc, char **argv )
{
    struct file_view v; size_t i, size = strtoul( argv[2], NULL, 0 );
    const void *vf = NULL; size_t vs = 0;
    char *raw = mmap( NULL, 0x50000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0 );
    region = (char *)(((UINT_PTR)raw + 0xffff) & ~(UINT_PTR)0xffff);
    memset( region, 0xaa, 0x40000 );
    v.base = region; v.size = size; v.protect = 0;
    if (!strcmp( argv[1], "whole" ))
    {
        for (i = 0; i < size >> 12; i++) vprot[i] = VPROT_COMMITTED | VPROT_RW;
        decommit_pages( &v, region, 0 );
        for (i = 0; i < size; i++) if (region[i]) return 3;
        return get_page_vprot( region ) & VPROT_COMMITTED ? 4 : 0;
    }
    if (!strcmp( argv[1], "noaccess" ))
    {
        for (i = 0; i < 16; i++) vprot[i] = VPROT_COMMITTED;   /* no access bits */
        apply( region, 0x10000 );
        decommit_pages( &v, region + 0x1000, 0x1000 );
        mprotect( region, 0x4000, PROT_READ );
        return region[0x1000] || (unsigned char)region[0x2000] != 0xaa ? 3 : 0;
    }
    /* split: host page 0 committed, 1 never */
    for (i = 0; i < 4; i++) vprot[i] = VPROT_COMMITTED | VPROT_RW;
    apply( region, 0x10000 );
    ios_decommit_alias_split( region + 0x1000, 0x5000, &vf, &vs );
    return region[0x1000] || region[0x3fff] || (unsigned char)region[0] != 0xaa ? 3 : 0;
}
'''
with tempfile.TemporaryDirectory() as t:
    c = Path(t) / 't.c'
    c.write_text(prelude + body + main)
    b = subprocess.run([CC, '-w', '-O1', '-g', '-o', f'{t}/t', str(c)], capture_output=True, text=True)
    check(b.returncode == 0, 'harness compiles' + ('' if b.returncode == 0 else '\n' + b.stderr[-3000:]))
    if b.returncode:
        sys.exit(1)

    def run(on, *a):
        e = dict(os.environ)
        e.pop('MADEIRA_DECOMMIT_GUARD', None)
        if not on:
            e['MADEIRA_DECOMMIT_GUARD'] = '0'
        return subprocess.run([f'{t}/t', *a], env=e, capture_output=True).returncode

    for a in (('whole', '0x1000'), ('whole', '0x5000'), ('noaccess', '0x10000'), ('split', '0x10000')):
        check(run(True, *a) == 0, f'on: {" ".join(a)}: returns, reads as zero')
        check(run(False, *a) < 0, f'off: {" ".join(a)}: dies as before')
    for on in (True, False):
        check(run(on, 'whole', '0x10000') == 0, f'{"on" if on else "off"}: whole 64 KB block works either way')
sys.exit(bool(bad))
