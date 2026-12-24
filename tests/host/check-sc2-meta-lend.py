#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[sc2-meta-lend] and [sc2-arena-top-swap] (build/ntdll-unix/virtual_ios.c); no Wine runs.

Compiles the production ios_sc2_meta_lend and ios_swap_arena_top with small models of the view tree, the page
protection table and the grant list, and checks:
  - off (unset, 0, 10), in another layout, in RDR2's geometry and for more than 1 GB nothing changes;
  - on, the first exhaustion lends libcef.dll's upper 4 GB, the second chrome_elf.dll's, the third nothing;
  - a half with one committed page is never lent, and the other one still is;
  - a region no Chromium asked for yet is lent out of the native hold;
  - the slot and the live grant shrink to 4 GB, so a later hold or grant stays off the lent part;
  - game memory in [0x7d00000000, FEX arena) counts as the guest band for the swap tier only with its switch;
and textually: the one call site (a retry after the kernel's pick failed with ENOMEM) and the four swap tests.
Needs python3 and a C compiler (AddressSanitizer/UBSan).
"""
import re, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
src = (ROOT / 'build/ntdll-unix/virtual_ios.c').read_text(encoding='utf-8', errors='replace')
failures = 0


def check(cond, text):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text)
    if not cond: failures += 1


def function(sig):
    b = src[src.index(sig):]
    return b[:b.index('\n}\n') + 3]


defs = '\n'.join(re.findall(r'^#define IOS_SC2_(?:POOL_REAL|MD_REAL|FLOOR|J2_BASE|J2L_BASE|LEND_MAX)\s+\S+', src, re.M))
harness = r'''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <pthread.h>
typedef int NTSTATUS; typedef unsigned char BYTE; typedef size_t SIZE_T;
#define KERN_SUCCESS 0
#define VPROT_COMMITTED 0x20
#define dprintf(fd, ...) (lines++, 0)
static int lines, occupant, notes;
''' + defs + r'''
enum { IOS_SC2_NONE, IOS_SC2_E, IOS_SC2_L, IOS_SC2_J2, IOS_SC2_J2L, IOS_SC2_OILPAN };
struct file_view { void *base; size_t size; int valloc; };
static struct file_view v[2];
static uint64_t committed;               /* one committed page, 0 = none */
static uint64_t dealloc_lo, dealloc_n;
static struct { uint64_t base, size; const char *what; } ios_sc2_slots[6];
static struct { uint64_t view, real; } ios_sc_grants[4];
static int ios_sc_grant_n, ios_sc_layout_mode, ios_sc2_rdr2, ios_va_occupant_force, ios_sc2_arena_top_live;
static unsigned ios_sc2_held;
static uint64_t ios_sc2_arena_lo = 0x7d00000000ULL;
static uintptr_t ios_fex_arena_base_unix = 0x7e00000000ULL;
static pthread_mutex_t ios_sc_grant_lock = PTHREAD_MUTEX_INITIALIZER;
static int mach_task_self(void) { return 0; }
static int mach_vm_deallocate( int t, uint64_t lo, uint64_t n ) { dealloc_lo = lo; dealloc_n = n; return 0; }
static void ios_va_release_note(void) { notes++; }
static void ios_va_occupant_trace( void *a, void *b, void *c, size_t w ) { assert( ios_va_occupant_force && a < b ); occupant++; }
static int is_view_valloc( const struct file_view *view ) { return view->valloc; }
static struct file_view *find_view( const void *addr, size_t size )
{
    int i;
    for (i = 0; i < 2; i++)
        if (v[i].size && (char *)v[i].base <= (char *)addr && (char *)addr + size <= (char *)v[i].base + v[i].size) return &v[i];
    return NULL;
}
static SIZE_T get_vprot_range_size( char *base, SIZE_T size, BYTE mask, BYTE *vprot )
{
    uint64_t b = (uint64_t)(uintptr_t)base;
    *vprot = 0;
    if (committed < b || committed >= b + size) return size;
    if (committed == b) { *vprot = VPROT_COMMITTED; return 0x1000; }
    return committed - b;
}
static NTSTATUS free_pages( struct file_view *view, char *base, size_t size )
{
    assert( base + size == (char *)view->base + view->size );
    view->size -= size;
    return 0;
}
''' + function('static int ios_sc2_meta_lend( size_t want )\n').replace('static int on = -1;', 'static int on; on = -1;').replace(
    'static unsigned said;', 'static unsigned said; if (reset) { said = 0; reset = 0; }') + function(
    'static int ios_swap_arena_top( uintptr_t b, size_t size )\n').replace('static int on = -1;', 'static int on; on = -1;') + r'''
static void init( const char *env )
{
    ios_sc2_slots[IOS_SC2_J2].base = IOS_SC2_J2_BASE;   ios_sc2_slots[IOS_SC2_J2].size = IOS_SC2_MD_REAL;
    ios_sc2_slots[IOS_SC2_J2L].base = IOS_SC2_J2L_BASE; ios_sc2_slots[IOS_SC2_J2L].size = IOS_SC2_MD_REAL;
    ios_sc2_slots[IOS_SC2_J2].what = ios_sc2_slots[IOS_SC2_J2L].what = "region";
    v[0] = (struct file_view){ (void *)IOS_SC2_J2_BASE, IOS_SC2_MD_REAL, 1 };
    v[1] = (struct file_view){ (void *)IOS_SC2_J2L_BASE, IOS_SC2_MD_REAL, 1 };
    ios_sc_grants[0].view = IOS_SC2_J2_BASE;  ios_sc_grants[0].real = IOS_SC2_MD_REAL;
    ios_sc_grants[1].view = IOS_SC2_J2L_BASE; ios_sc_grants[1].real = IOS_SC2_MD_REAL;
    ios_sc_grants[2].view = 0x7000000000ULL;  ios_sc_grants[2].real = IOS_SC2_POOL_REAL;
    ios_sc_grant_n = 3; ios_sc_layout_mode = 2; ios_sc2_rdr2 = 0; ios_sc2_held = 0; committed = 0;
    lines = occupant = notes = 0; dealloc_n = 0; reset = 1;
    if (env) setenv( "MADEIRA_SC2_META_LEND", env, 1 ); else unsetenv( "MADEIRA_SC2_META_LEND" );
}
static int untouched(void) { return v[0].size == IOS_SC2_MD_REAL && v[1].size == IOS_SC2_MD_REAL && !lines && !occupant && !notes; }
int main(void)
{
    const size_t mb8 = 0x810000;
    init( NULL ); assert( !ios_sc2_meta_lend( mb8 ) && untouched() );
    init( "0" );  assert( !ios_sc2_meta_lend( mb8 ) && untouched() );
    init( "10" ); assert( !ios_sc2_meta_lend( mb8 ) && untouched() );
    init( "1" ); ios_sc_layout_mode = 1; assert( !ios_sc2_meta_lend( mb8 ) && untouched() );
    init( "1" ); ios_sc2_rdr2 = 1; assert( !ios_sc2_meta_lend( mb8 ) && untouched() );
    init( "1" ); assert( !ios_sc2_meta_lend( 0x100010000ULL ) && untouched() );

    init( "1" );
    assert( ios_sc2_meta_lend( mb8 ) == 1 );
    assert( v[1].size == IOS_SC2_POOL_REAL && v[0].size == IOS_SC2_MD_REAL );
    assert( ios_sc_grants[1].real == IOS_SC2_POOL_REAL && ios_sc_grants[0].real == IOS_SC2_MD_REAL );
    assert( ios_sc2_slots[IOS_SC2_J2L].size == IOS_SC2_POOL_REAL && notes == 1 && occupant == 1 );
    assert( ios_sc2_meta_lend( mb8 ) == 1 );
    assert( v[0].size == IOS_SC2_POOL_REAL && ios_sc_grants[0].real == IOS_SC2_POOL_REAL && notes == 2 && occupant == 1 );
    assert( ios_sc2_meta_lend( mb8 ) == 0 && notes == 2 && ios_sc_grants[2].real == IOS_SC2_POOL_REAL );

    /* one committed page in libcef.dll's upper half: chrome_elf.dll's goes instead, libcef.dll's never */
    init( "1" ); committed = IOS_SC2_J2L_BASE + IOS_SC2_POOL_REAL + 0x5000;
    assert( ios_sc2_meta_lend( mb8 ) == 1 && v[1].size == IOS_SC2_MD_REAL && v[0].size == IOS_SC2_POOL_REAL );
    assert( ios_sc2_meta_lend( mb8 ) == 0 && v[1].size == IOS_SC2_MD_REAL );
    init( "1" ); committed = IOS_SC2_J2L_BASE + IOS_SC2_POOL_REAL;   /* its very first page */
    assert( ios_sc2_meta_lend( mb8 ) == 1 && v[1].size == IOS_SC2_MD_REAL );
    init( "1" ); committed = IOS_SC2_J2L_BASE + 0x3000;   /* the lower half in use is normal */
    assert( ios_sc2_meta_lend( mb8 ) == 1 && v[1].size == IOS_SC2_POOL_REAL );

    /* still our native hold */
    init( "1" ); ios_sc2_held = 1u << IOS_SC2_J2L; v[1].size = 0;
    assert( ios_sc2_meta_lend( mb8 ) == 1 && dealloc_lo == 0x7700000000ULL && dealloc_n == 0x100000000ULL );
    assert( ios_sc2_slots[IOS_SC2_J2L].size == IOS_SC2_POOL_REAL );
    /* the owner is gone and nothing holds it, or something else's view is there */
    init( "1" ); v[0].size = v[1].size = 0; assert( ios_sc2_meta_lend( mb8 ) == 0 );
    init( "1" ); v[0].valloc = v[1].valloc = 0; assert( ios_sc2_meta_lend( mb8 ) == 0 );

    unsetenv( "MADEIRA_SC2_ARENA_TOP_SWAP" ); ios_sc2_arena_top_live = 1;
    assert( !ios_swap_arena_top( 0x7d00000000ULL, 0x400000 ) );
    setenv( "MADEIRA_SC2_ARENA_TOP_SWAP", "1", 1 );
    assert( ios_swap_arena_top( 0x7d00000000ULL, 0x400000 ) && ios_swap_arena_top( 0x7dffc00000ULL, 0x400000 ) );
    assert( !ios_swap_arena_top( 0x7dffc00000ULL, 0x410000 ) && !ios_swap_arena_top( 0x7e00000000ULL, 0x10000 ) );
    assert( !ios_swap_arena_top( 0x7cfff00000ULL, 0x400000 ) && !ios_swap_arena_top( 0x7f00000000ULL, 0x10000 ) );
    ios_sc2_arena_top_live = 0; assert( !ios_swap_arena_top( 0x7d00000000ULL, 0x400000 ) );
    puts( "model OK" );
    return 0;
}
'''
harness = harness.replace('static int lines,', 'static int reset = 1;\nstatic int lines,', 1)
with tempfile.TemporaryDirectory() as d:
    c, exe = Path(d) / 't.c', Path(d) / 't'
    c.write_text(harness)
    r = subprocess.run(['cc', '-std=gnu11', '-Wall', '-Wno-unused-function', '-Wno-int-to-pointer-cast', '-Werror=implicit-function-declaration',
                        '-fsanitize=address,undefined', '-o', str(exe), str(c), '-lpthread'], capture_output=True, text=True)
    check(r.returncode == 0, 'the production functions compile in the model' + ('' if r.returncode == 0 else '\n' + r.stderr))
    if r.returncode == 0:
        r = subprocess.run([str(exe)], capture_output=True, text=True)
        check(r.returncode == 0 and 'model OK' in r.stdout, 'off / order / committed page / native hold / swap band' + r.stderr[:600])

check(src.count('ios_sc2_meta_lend( ') == 2 and re.search(
    r'if \(ptr == MAP_FAILED\)\s*\{\s*if \(errno == ENOMEM && ios_sc2_meta_lend\( view_size \)\) continue;', src) is not None,
    'one call site: the retry after the kernel had no room for a request')
check(src.count('ios_swap_arena_top( ') == 4, 'the three places that ask whether a range is the guest band know the new part')
gen = (ROOT / 'build/tools/gen-config-catalog.py').read_text(encoding='utf-8')
rows = [re.search(rf'^    "env.MADEIRA_{k}": \("1", .*"(exe:[^"]*)"\),', gen, re.M) for k in ('SC2_META_LEND', 'SC2_ARENA_TOP_SWAP')]
check(all(r and r.group(1) == 'exe:BeamNG.drive.x64.exe steam:284160' for r in rows), 'on by itself for BeamNG.drive only')
cat = (ROOT / 'app/Madeira/ConfigCatalog.generated.swift').read_text(encoding='utf-8')
check(all(f'key: "env.MADEIRA_{k}"' in cat for k in ('SC2_META_LEND', 'SC2_ARENA_TOP_SWAP')), 'Settings lists both switches')

print(f'check-sc2-meta-lend: {"OK" if not failures else f"{failures} FAILED"}')
sys.exit(1 if failures else 0)
