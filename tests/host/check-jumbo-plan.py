#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_JUMBO_PLAN: Black Ops III's big reservations get room by what they use.

Compiles the shipped code (the [jumbo-fit] / [jumbo-plan] / [pool-map] block of virtual_ios.c) against a small model
of the address space and replays the 17 big reservations a 306 player log shows, with the old line
(MADEIRA_JUMBO_FIT_GB = 4) and with the plan from the game's own list.
"""
from pathlib import Path
import re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
recs = (root / 'app/Madeira/GameRecommendations.swift').read_text()
fails = 0


def check(name, ok):
    global fails
    print(('ok   ' if ok else 'FAIL ') + name)
    fails += not ok


start = src.index('/* [jumbo-fit]: env.MADEIRA_JUMBO_FIT_GB = n')
end = src.index('/* [fex-spill] env.MADEIRA_BAND_FULL_FEX_SPILL')
block = src[start:src.rindex('#endif\n\n#ifdef WINE_IOS', start, end)]

entry = recs[recs.index('id: "black-ops-3"'):]
config = entry[:entry.index('""")')]
plan = re.search(r'^\s*env\.MADEIRA_JUMBO_PLAN = ([0-9,]+)$', config, re.M)
check("Black Ops III's list has the plan, with JUMBO_FIT_GB kept as the fallback",
      bool(plan) and 'env.MADEIRA_JUMBO_FIT_GB = 4' in config)
sizes = [int(x) for x in plan.group(1).split(',')] if plan else [0]
swap = re.search(r'^\s*env\.MADEIRA_SWAP_RESERVE_MAX_MB = (\d+)$', config, re.M)
check('the swap file can back the biggest pool', bool(swap) and int(swap.group(1)) >= max(sizes) and
      'swap-mode = 2' in config and '20, 1u << 20, (size_t)16 << 30 );' in src)
check('no other list has the plan', recs.count('env.MADEIRA_JUMBO_PLAN = ') == 1)
for fn, call in (('NtAllocateVirtualMemory', 'return NtAllocateVirtualMemory( process, ret, zero_bits, size_ptr, type, protect );'),
                 ('NtAllocateVirtualMemoryEx', 'return NtAllocateVirtualMemoryEx( process, ret, size_ptr, type, protect, parameters, count );')):
    # NtAllocateVirtualMemory is a wrapper round ios_allocate_vm() since wow-alloc-inside; the work is in the inner function
    inner = 'static NTSTATUS ios_allocate_vm( HANDLE process, PVOID *ret, ULONG_PTR zero_bits,\n                                 SIZE_T *size_ptr, ULONG type, ULONG protect )\n{'
    body = src[src.index(inner if fn == 'NtAllocateVirtualMemory' and inner in src else 'NTSTATUS WINAPI ' + fn + '( '):]
    body = body[:body.index('\n}\n')]
    again = body.find('ios_jumbo_plan_again( ios_jit_current_peb(), jumbo_size )')
    check(fn + ' asks again, smaller, before it records the reservation',
          0 < again < body.find(call) < body.find('ios_jumbo_fit_note( *ret, jumbo_size, jfit_asked )'))

harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
typedef unsigned long ULONG_PTR, SIZE_T; typedef unsigned int ULONG; typedef int BOOL; typedef unsigned short WCHAR;
typedef struct { unsigned short Length; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { UNICODE_STRING ImagePathName; } RTL_USER_PROCESS_PARAMETERS;
typedef struct { RTL_USER_PROCESS_PARAMETERS *ProcessParameters; } PEB;
typedef struct { void *ClientId; } TEB;
typedef struct { void *BaseAddress, *AllocationBase; SIZE_T RegionSize; ULONG State, Protect; } MEMORY_BASIC_INFORMATION;
#define MEM_COMMIT 0x1000
#define MEM_RESERVE 0x2000
#define MEM_FREE 0x10000
#define PAGE_NOACCESS 1
#define PAGE_GUARD 0x100
#define MemoryBasicInformation 0
#define NtCurrentProcess() 0
#define NtCurrentTeb() ((TEB *)0)
static WCHAR game[] = {'g','a','m','e'}, steam[] = {'s','t','e','a','m'};
static RTL_USER_PROCESS_PARAMETERS pg = {{8, game}}, ps = {{10, steam}};
static PEB peb_game = {&pg}, peb_steam = {&ps}, peb_two = {&pg}, *cur = &peb_game;
static PEB *ios_jit_current_peb(void) { return cur; }
static int ios_user_va_skip_image( const WCHAR *n, int len ) { return n[0] == 's'; }
/* the address space: reservations, plus one byte a 64 KB page for "committed" */
#define LO 0x7000000000ul
#define HI 0x7f00000000ul
static struct { ULONG_PTR lo, hi; } v[64]; static int nv;
static unsigned char *pages;
typedef unsigned long mach_vm_address_t, mach_vm_size_t; typedef int vm_region_basic_info_data_64_t, mach_port_t;
typedef unsigned mach_msg_type_number_t; typedef int *vm_region_info_t;
#define VM_REGION_BASIC_INFO_COUNT_64 9
#define VM_REGION_BASIC_INFO_64 9
#define MACH_PORT_NULL 0
#define KERN_SUCCESS 0
#define mach_task_self() 0
static int mach_vm_region( int t, mach_vm_address_t *a, mach_vm_size_t *sz, int f, vm_region_info_t i, unsigned *c, int *o )
{
    int k, best = -1;
    for (k = 0; k < nv; k++) if (v[k].hi > *a && (best < 0 || v[k].lo < v[best].lo)) best = k;
    if (best < 0) return 1;
    if (v[best].lo > *a) *a = v[best].lo;
    *sz = v[best].hi - *a;
    return 0;
}
static int NtQueryVirtualMemory( int p, const void *addr, int c, MEMORY_BASIC_INFORMATION *m, SIZE_T sz, SIZE_T *got )
{
    ULONG_PTR a = (ULONG_PTR)addr; int i;
    memset( m, 0, sizeof(*m) ); m->State = MEM_FREE; m->BaseAddress = (void *)(a & ~0xfffful); m->RegionSize = 0x10000;
    for (i = 0; i < nv; i++) if (a >= v[i].lo && a < v[i].hi)
    { m->AllocationBase = (void *)v[i].lo; m->State = pages[(a - LO) >> 16] ? MEM_COMMIT : MEM_RESERVE; }
    return 0;
}
'''
tail = r'''
static ULONG_PTR place( SIZE_T size )      /* first hole, bottom up */
{
    ULONG_PTR a = 0x7042da0000ul; int i, moved = 1;
    while (moved) { moved = 0; for (i = 0; i < nv; i++) if (a < v[i].hi && v[i].lo < a + size) { a = v[i].hi; moved = 1; } }
    return a + size <= HI ? a : 0;
}
static ULONG_PTR reserve( SIZE_T asked )   /* the two hooks as NtAllocateVirtualMemory has them */
{
    SIZE_T size = asked, fit = ios_jumbo_fit( &size, MEM_RESERVE, PAGE_NOACCESS, NULL, 0 );
    ULONG_PTR a = place( size );
    if (fit && !a && ios_jumbo_plan_again( ios_jit_current_peb(), size )) return reserve( fit );
    if (!a) return 0;
    v[nv].lo = a; v[nv++].hi = a + size;
    if (fit) ios_jumbo_fit_note( (void *)a, size, fit );
    return a;
}
static int commit( ULONG_PTR a )           /* 1 = the page was in use already */
{
    int was = pages[(a - LO) >> 16];
    ios_jumbo_fit_check_commit( (void *)a, 0x10000 );
    pages[(a - LO) >> 16] = 1;
    return was;
}
int main( int argc, char **argv )
{
    static const SIZE_T mb[17] = {2048,4096,18432,2048,4096,18432,2048,2048,2048,2048,2048,2048,18432,2048,2048,8192,1024};
    ULONG_PTR b[17]; unsigned i, clash = 0; SIZE_T off, sz;
    pages = calloc( 1, (HI - LO) >> 16 );
    if (argc > 1) { v[nv].lo = 0x7a00000000ul; v[nv++].hi = 0x7b00000000ul; v[nv].lo = 0x7200000000ul; v[nv++].hi = 0x7400000000ul; }
    cur = &peb_steam; sz = 0x80000000ul;
    printf( "steam=%lu\n", ios_jumbo_fit( &sz, MEM_RESERVE, PAGE_NOACCESS, NULL, 0 ) );
    cur = &peb_game;
    sz = 0x80000000ul; printf( "hinted=%lu\n", ios_jumbo_fit( &sz, MEM_RESERVE, PAGE_NOACCESS, (void *)1, 0 ) );
    for (i = 0; i < 17; i++) { b[i] = reserve( mb[i] << 20 ); if (!b[i]) printf( "null=%u\n", i + 1 ); }
    /* what the logs show in use: the zone memory (#4, #7) from its base, the texture pools to 4.3 and 12.4 GB */
    for (off = 0; off < 0x5e000000ul; off += 0x10000) { clash += commit( b[3] + off ); clash += commit( b[6] + off ); }
    for (off = 0x56000000ul; off < 0x113000000ul; off += 0x100000) clash += commit( b[2] + off );
    for (off = 0xc5000000ul; off < 0x319000000ul; off += 0x100000) clash += commit( b[5] + off );
    printf( "clash=%u\ncounted=%u\n", clash, ios_jfit_collisions );
    for (i = 0, sz = 0; i < (unsigned)nv; i++) sz += v[i].hi - v[i].lo;
    printf( "given6=%lu\nreserved=%lu\n", (v[(argc > 1 ? 2 : 0) + 5].hi - v[(argc > 1 ? 2 : 0) + 5].lo) >> 20, sz >> 20 );
    /* a second process starts its own count */
    nv = 0; cur = &peb_two; sz = 18432ul << 20; ios_jumbo_fit( &sz, MEM_RESERVE, PAGE_NOACCESS, NULL, 0 );
    printf( "second=%lu\n", sz >> 20 );
    return 0;
}
'''
cc = shutil.which('clang') or shutil.which('gcc') or shutil.which('cc')
with tempfile.TemporaryDirectory() as td:
    c, exe = Path(td) / 't.c', Path(td) / 't'
    c.write_text(harness + block + tail)
    r = subprocess.run([cc, '-Wall', '-Werror', '-Wno-unused', '-Wno-format', '-o', str(exe), str(c)], capture_output=True, text=True)
    check('the shipped block compiles with no warning', r.returncode == 0)
    if r.returncode:
        print(r.stderr[:3000]); sys.exit(1)

    def run(env, *args):
        r = subprocess.run([str(exe), *args], capture_output=True, text=True, env=env)
        return dict(l.split('=') for l in r.stdout.split()), r.stderr

    old, err = run({'MADEIRA_JUMBO_FIT_GB': '4'})
    check(f"with the old line the pools land on memory in use ({old['clash']} pages) and the log says COLLISION",
          int(old['clash']) > 100 and old['clash'] == old['counted'] and 'COLLISION #1 commit' in err)
    env = {'MADEIRA_JUMBO_FIT_GB': '4', 'MADEIRA_JUMBO_PLAN': plan.group(1) if plan else ''}
    new, err = run(env)
    check('with the plan no page has two owners', new['clash'] == new['counted'] == '0' and 'COLLISION #' not in err)
    check(f"all 17 get an address, the second texture pool 16 GB ({new['given6']} MB), {new['reserved']} MB in all",
          'null' not in new and new['given6'] == '16384' and int(new['reserved']) <= 50176)
    check("Steam's own programs and requests with an address are left alone", new['steam'] == new['hinted'] == '0')
    check('a second process starts at the first entry', new['second'] == '2048')
    tight, err = run(env, 'windows')
    check(f"with 12 GB taken by the 32-bit windows a smaller pool is given ({tight['given6']} MB) and all 17 still get an address",
          'null' not in tight and 4096 <= int(tight['given6']) < 16384)
    off, err = run({'MADEIRA_JUMBO_FIT_GB': '4', 'MADEIRA_JUMBO_PLAN': '0'})
    check('off (= 0): same as before', off == old)
    bad, err = run({'MADEIRA_JUMBO_FIT_GB': '4', 'MADEIRA_JUMBO_PLAN': '2048;x'})
    check('a value that is not a list of sizes does nothing', bad == old)
sys.exit(1 if fails else 0)
